//! `fm-adapter` — device adapter contract shared by local/remote implementations.
//! Business decisions (capability gating, ZIP path parsing, sorting) live in `fm-model`.

use async_trait::async_trait;
use fm_model::{CoreError, Device, DeviceCapabilities, FileEntry, PathSegment, SortSpec};

pub const LOCAL_DEVICE_ID: &str = "local";

#[async_trait]
pub trait FileSystemAdapter: Send + Sync {
    fn device(&self) -> &Device;

    fn capabilities(&self) -> &DeviceCapabilities {
        &self.device().capabilities
    }

    async fn list_dir(&self, path: &str, sort: &SortSpec) -> Result<Vec<FileEntry>, CoreError>;

    async fn stat(&self, path: &str) -> Result<FileEntry, CoreError>;

    async fn path_segments(&self, path: &str) -> Result<Vec<PathSegment>, CoreError>;

    async fn parent_path(&self, path: &str) -> Result<Option<String>, CoreError>;
}

/// Capability gate helper used by command handlers and menus.
pub fn require_capability(
    device: &Device,
    capability: impl FnOnce(&DeviceCapabilities) -> bool,
    capability_name: &str,
) -> Result<(), CoreError> {
    if capability(&device.capabilities) {
        Ok(())
    } else {
        Err(CoreError::UnsupportedCapability {
            cap: capability_name.to_string(),
        })
    }
}

/// Remote paths are absolute in the adapter's own namespace. Stream endpoints
/// remain on the Rust side of the bridge, including remote-to-remote copies.
pub type Input = Box<dyn tokio::io::AsyncRead + Unpin + Send>;
pub type Output = Box<dyn tokio::io::AsyncWrite + Unpin + Send>;

#[async_trait]
pub trait Remote: Send + Sync {
    /// A live transport may lose authorization before the next discovery poll.
    fn connection_error(&self) -> Option<CoreError> {
        None
    }
    fn check_write(&self, _path: &str) -> Result<(), CoreError> {
        Ok(())
    }
    /// Staged downloads can spend several minutes before the first byte.
    fn read_timeout(&self) -> std::time::Duration {
        std::time::Duration::from_secs(30)
    }

    async fn list(&self, path: &str) -> Result<Vec<FileEntry>, CoreError>;
    async fn stat(&self, path: &str) -> Result<Option<FileEntry>, CoreError>;
    /// Optional fixed-string prefilter. False means a confirmed miss. A
    /// missing shell, unsuitable namespace or command failure returns None.
    async fn contains_literal(
        &self,
        _file: &FileEntry,
        _pattern: &str,
        _exact: bool,
    ) -> Option<bool> {
        None
    }
    async fn read_into(&self, path: &str, sink: Output) -> Result<(), CoreError>;
    async fn write_new(&self, path: &str, data: Input, length: u64) -> Result<(), CoreError>;
    async fn set_permissions(
        &self,
        _path: &str,
        _mode: Option<u32>,
        _owner: Option<(u32, u32)>,
    ) -> Result<(), CoreError> {
        Err(CoreError::UnsupportedCapability {
            cap: "permissions".into(),
        })
    }
    async fn create_link(&self, _path: &str, _target: &str, _probe: &str) -> Result<(), CoreError> {
        Err(CoreError::UnsupportedCapability {
            cap: "symlink".into(),
        })
    }
    async fn mkdir(&self, path: &str) -> Result<(), CoreError>;
    async fn rename(&self, path: &str, dest: &str) -> Result<(), CoreError>;
    /// Only called for files or directories whose children were already removed.
    async fn remove(&self, path: &str, directory: bool) -> Result<(), CoreError>;
}

/// Never include arbitrary file names or search terms as executable shell
/// syntax. POSIX printf reconstructs the two byte strings as quoted arguments.
pub fn literal_probe(file: &FileEntry, pattern: &str, exact: bool) -> Option<String> {
    if !file.path.starts_with('/')
        || file.path.len() + pattern.len() > 750
        || file.path.contains(['\0', '\n', '\r'])
        || pattern.contains(['\0', '\n', '\r'])
        || pattern.is_empty()
        || !pattern.is_ascii()
        || file.kind != fm_model::FileKind::File
    {
        return None;
    }
    let octal = |s: &str| s.bytes().map(|b| format!("\\{b:03o}")).collect::<String>();
    let path = octal(&file.path);
    let needle = octal(pattern);
    let flag = if exact { "" } else { "-i" };
    // Verify size and file type before reading. Only exit code 1 means
    // absent. Non-ASCII text may require Unicode case folding on the host.
    let unicode = if exact {
        ""
    } else {
        r#"if [ "$r" = 1 ]; then grep -q '[^[:ascii:]]' "$p" 2>/dev/null; [ "$?" = 1 ] || r=2; fi; "#
    };
    Some(format!(
        r#"export LC_ALL=C; p=$(printf '{path}'); q=$(printf '{needle}'); [ -f "$p" ] && [ ! -L "$p" ] && [ "$(wc -c < "$p")" -eq {} ] && {{ grep -F -q {flag} -e "$q" "$p"; r=$?; {unicode}printf 'FM_GREP_%d' "$r"; }}"#,
        file.size
    ))
}

pub fn literal_result(bytes: &[u8]) -> Option<bool> {
    match bytes {
        b"FM_GREP_0" => Some(true),
        b"FM_GREP_1" => Some(false),
        _ => None,
    }
}

pub fn remote_child(parent: &str, name: &str) -> Result<String, CoreError> {
    if matches!(name, "" | "." | "..") || name.contains(['/', '\0']) {
        return Err(CoreError::Protocol {
            detail: "Invalid remote filename".into(),
        });
    }
    Ok(format!("{}/{name}", parent.trim_end_matches('/')))
}

pub fn remote_entry(
    path: String,
    kind: fm_model::FileKind,
    size: u64,
    secs: i64,
    mode: Option<u32>,
) -> FileEntry {
    let name = path.rsplit('/').next().unwrap_or_default().to_owned();
    FileEntry {
        file_extension: fm_model::extension_of(&name),
        name,
        path,
        kind,
        size: if kind == fm_model::FileKind::Dir {
            0
        } else {
            size
        },
        modified_time: fm_model::format_unix_timestamp(secs),
        created_time: None,
        mode: mode.map(|bits| bits & 0o7777),
        symlink_target: None,
        git_status: None,
        color_tags: Vec::new(),
    }
}

/// Run only a trusted tool selected by the host. No host shell, interactive
/// prompts or unbounded subprocess output. Dropping the request kills the client.
pub async fn run_mobile_tool(
    tool: &std::path::Path,
    args: &[&str],
    shutdown: &fm_transfer::CancellationToken,
    timeout: std::time::Duration,
) -> Result<String, CoreError> {
    Ok(run_mobile_tool_output(tool, args, shutdown, timeout)
        .await?
        .0)
}

/// Some clients report command status on stderr even when the process exits 0.
/// Keep both streams separate so diagnostic text cannot forge a shell marker.
pub async fn run_mobile_tool_output(
    tool: &std::path::Path,
    args: &[&str],
    shutdown: &fm_transfer::CancellationToken,
    timeout: std::time::Duration,
) -> Result<(String, String), CoreError> {
    use std::process::Stdio;
    use tokio::io::AsyncReadExt;
    fn io(error: std::io::Error) -> CoreError {
        CoreError::Io {
            detail: error.to_string(),
        }
    }
    async fn bounded(
        pipe: impl tokio::io::AsyncRead + Unpin,
        max: u64,
    ) -> Result<Vec<u8>, CoreError> {
        let mut bytes = vec![];
        pipe.take(max + 1)
            .read_to_end(&mut bytes)
            .await
            .map_err(io)?;
        if bytes.len() as u64 > max {
            return Err(CoreError::Protocol {
                detail: "Device response too large".into(),
            });
        }
        Ok(bytes)
    }
    let run = async {
        let mut child = tokio::process::Command::new(tool)
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .map_err(io)?;
        let out = child.stdout.take().unwrap();
        let err = child.stderr.take().unwrap();
        let (stdout, stderr, status) = tokio::try_join!(
            bounded(out, 16 * 1024 * 1024),
            bounded(err, 128 * 1024),
            async { child.wait().await.map_err(io) }
        )?;
        if !status.success() {
            let message =
                String::from_utf8_lossy(if stderr.is_empty() { &stdout } else { &stderr });
            return Err(CoreError::Protocol {
                detail: format!(
                    "Device helper ({status}) {}",
                    message.chars().take(300).collect::<String>()
                ),
            });
        }
        let text = String::from_utf8(stdout).map_err(|_| CoreError::Protocol {
            detail: "Invalid device response encoding".into(),
        })?;
        Ok((text, String::from_utf8_lossy(&stderr).into_owned()))
    };
    tokio::select! {
        biased;
        _ = shutdown.cancelled() => Err(CoreError::Cancelled),
        result = tokio::time::timeout(timeout, run) => result.map_err(|_| CoreError::Io {
            detail: "Device helper timed out".into()
        })?,
    }
}
