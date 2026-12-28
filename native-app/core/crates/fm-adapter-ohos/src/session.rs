use crate::{output, HdcTool};
use async_trait::async_trait;
use fm_adapter::{remote_child, remote_entry, run_mobile_tool, Input, Output, Remote};
use fm_model::{CoreError, FileEntry, FileKind};
use fm_transfer::CancellationToken;
use std::{path::Path, time::Duration};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

const SHORT: Duration = Duration::from_secs(25);
const FILE: Duration = Duration::from_secs(300);
const STAT: &str = "stat -c '%n|%F|%s|%Y|%a'";

fn protocol(detail: &str) -> CoreError {
    CoreError::Protocol {
        detail: format!("hdc: {detail}"),
    }
}
fn io(error: std::io::Error) -> CoreError {
    CoreError::Io {
        detail: error.to_string(),
    }
}

impl HdcTool {
    pub async fn screenshot(
        &self,
        target: &str,
        nonce: &str,
        shutdown: &CancellationToken,
    ) -> Result<Vec<u8>, CoreError> {
        if nonce.len() != 32 || !nonce.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(protocol("Invalid screenshot name"));
        }
        let remote = format!("/data/local/tmp/fileman-{nonce}.jpeg");
        let folder = tempfile::tempdir().map_err(io)?;
        let local = folder.path().join("screen.jpeg");
        let session =
            OhosSession::connect(self.clone(), target, "/data/local/tmp", shutdown.clone()).await?;
        let capture = async {
            session
                .shell(&format!("snapshot_display -f {}", quote(&remote)))
                .await?;
            let info = session
                .stat(&remote)
                .await?
                .filter(|file| file.kind == FileKind::File && file.size > 0)
                .ok_or_else(|| protocol("Missing screenshot"))?;
            const MAX: u64 = 32 * 1024 * 1024;
            if info.size > MAX {
                return Err(CoreError::FileTooLarge { max_bytes: MAX });
            }
            let path = local
                .to_str()
                .ok_or_else(|| protocol("Invalid temporary directory"))?;
            tokio::time::timeout(
                Duration::from_secs(120),
                session.transfer("recv", &remote, path),
            )
            .await
            .map_err(|_| protocol("Screenshot transfer timed out"))??;
            let file = tokio::fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(&local)
                .await
                .map_err(io)?;
            let mut bytes = Vec::new();
            file.take(MAX + 1)
                .read_to_end(&mut bytes)
                .await
                .map_err(io)?;
            if bytes.len() as u64 != info.size {
                return Err(protocol("Incomplete screenshot"));
            }
            Ok(bytes)
        }
        .await;
        // Use a separate token so app cancellation does not skip cleanup.
        let cleanup = format!("rm -f {}", quote(&remote));
        let _ = run_mobile_tool(
            self.path(),
            &["-t", target, "shell", &cleanup],
            &CancellationToken::new(),
            Duration::from_secs(5),
        )
        .await;
        capture
    }

    pub async fn log_snapshot(
        &self,
        target: &str,
        shutdown: &CancellationToken,
    ) -> Result<String, CoreError> {
        if !output::valid_target(target) {
            return Err(protocol("Invalid target"));
        }
        let command = format!(r#"hilog -x; printf '\n{}%d' "$?""#, output::EXIT_MARKER);
        let response = run_mobile_tool(
            self.path(),
            &["-t", target, "shell", &command],
            shutdown,
            Duration::from_secs(15),
        )
        .await?;
        let text = output::shell_output(&response)?;
        if text.trim_start().starts_with("[Fail]") {
            return Err(protocol("hilog failed"));
        }
        Ok(text.to_owned())
    }

    pub async fn install_hap(
        &self,
        target: &str,
        path: &str,
        on_device: bool,
        shutdown: &CancellationToken,
    ) -> Result<(), CoreError> {
        validate(path)?;
        if !output::valid_target(target) || !path.to_ascii_lowercase().ends_with(".hap") {
            return Err(protocol("Invalid package or target"));
        }
        let command;
        let args: &[&str] = if on_device {
            let arg = quote(path);
            command = format!(
                r#"{}[ ! -L {arg} ] && [ -f {arg} ] && bm install -p {arg} -r; printf '\n{}%d' "$?""#,
                OhosSession::parents(path),
                output::EXIT_MARKER
            );
            &["-t", target, "shell", &command]
        } else {
            &["-t", target, "install", "-r", path]
        };
        let (stdout, stderr) = fm_adapter::run_mobile_tool_output(
            self.path(),
            args,
            shutdown,
            Duration::from_secs(120),
        )
        .await?;
        let message = if on_device {
            output::shell_output(&stdout)?
        } else {
            &stdout
        };
        output::install_result(message, &stderr)
    }

    pub async fn targets(&self, shutdown: &CancellationToken) -> Result<Vec<String>, CoreError> {
        let result = run_mobile_tool(self.path(), &["list", "targets"], shutdown, SHORT).await?;
        if result.contains("[Fail]") {
            return Err(protocol("Cannot list devices"));
        }
        Ok(output::targets(&result))
    }
}

pub struct OhosSession {
    tool: HdcTool,
    target: String,
    root: String,
    shutdown: CancellationToken,
}

fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn validate(path: &str) -> Result<(), CoreError> {
    if path.len() > 4096
        || path.contains(['\0', '\n', '\r'])
        || (path != "/"
            && (!path.starts_with('/')
                || path[1..].split('/').any(|s| matches!(s, "" | "." | ".."))))
    {
        return Err(protocol("Invalid remote path"));
    }
    Ok(())
}

fn entry(row: &str, expected: &str) -> Result<FileEntry, CoreError> {
    let stat = output::stat_row(row)?;
    if stat.path != expected {
        return Err(protocol("Unexpected stat path"));
    }
    Ok(remote_entry(
        stat.path.into(),
        stat.kind,
        stat.bytes,
        stat.seconds,
        Some(stat.mode),
    ))
}

impl OhosSession {
    pub async fn connect(
        tool: HdcTool,
        target: &str,
        root: &str,
        shutdown: CancellationToken,
    ) -> Result<Self, CoreError> {
        validate(root)?;
        if !output::valid_target(target)
            || !tool.targets(&shutdown).await?.iter().any(|t| t == target)
        {
            return Err(CoreError::DeviceOffline {
                device_id: target.into(),
            });
        }
        Ok(Self {
            tool,
            target: target.into(),
            root: root.into(),
            shutdown,
        })
    }

    fn check(&self, path: &str, write: bool) -> Result<(), CoreError> {
        validate(path)?;
        if !Path::new(path).starts_with(&self.root) {
            return Err(CoreError::PermissionDenied {
                detail: path.into(),
            });
        }
        if write
            && (path == self.root
                || !["/storage", "/data/local/tmp"]
                    .iter()
                    .any(|p| path != *p && Path::new(path).starts_with(p)))
        {
            return Err(CoreError::ReadOnlyPath { path: path.into() });
        }
        Ok(())
    }

    async fn shell(&self, script: &str) -> Result<String, CoreError> {
        let command = format!(r#"{script}; printf '\n{}%d' "$?""#, output::EXIT_MARKER);
        let result = run_mobile_tool(
            self.tool.path(),
            &["-t", &self.target, "shell", &command],
            &self.shutdown,
            SHORT,
        )
        .await?;
        Ok(output::shell_output(&result)?.into())
    }

    // Reject symlink parents on the device, including paths entered manually.
    // This script has no user-provided code. Each path is a single quoted word.
    fn parents(path: &str) -> String {
        let path = quote(path);
        format!("p={path}; while [ \"$p\" != / ]; do p=${{p%/*}}; [ -n \"$p\" ] || break; [ ! -L \"$p\" ] || break; done; [ ! -L \"$p\" ] && ")
    }

    async fn transfer(&self, op: &str, src: &str, dst: &str) -> Result<(), CoreError> {
        let result = run_mobile_tool(
            self.tool.path(),
            &["-t", &self.target, "file", op, src, dst],
            &self.shutdown,
            FILE,
        )
        .await?;
        if result.contains("[Fail]") || !result.contains("FileTransfer finish") {
            return Err(protocol("Incomplete file transfer"));
        }
        Ok(())
    }
}

#[async_trait]
impl Remote for OhosSession {
    fn check_write(&self, path: &str) -> Result<(), CoreError> {
        self.check(path, true)
    }
    fn read_timeout(&self) -> Duration {
        FILE + SHORT + SHORT
    }

    async fn list(&self, path: &str) -> Result<Vec<FileEntry>, CoreError> {
        self.check(path, false)?;
        let dir = quote(path);
        let raw = self
            .shell(&format!(
                "{}[ ! -L {dir} ] && [ -d {dir} ] && ls -1A {dir}",
                Self::parents(path)
            ))
            .await?;
        let mut paths = vec![];
        for name in raw.lines() {
            let child = remote_child(path, name)?;
            self.check(&child, false)?;
            paths.push(child);
        }
        let mut entries = Vec::with_capacity(paths.len());
        let mut remaining = paths.as_slice();
        while !remaining.is_empty() {
            let mut command = STAT.to_owned();
            let mut count = 0;
            for name in remaining.iter().take(64) {
                let arg = quote(name);
                if count > 0 && command.len() + arg.len() > 3500 {
                    break;
                }
                command.push(' ');
                command.push_str(&arg);
                count += 1;
            }
            let result = self.shell(&command).await?;
            let mut lines = result.lines();
            for expected in &remaining[..count] {
                entries.push(entry(
                    lines.next().ok_or_else(|| protocol("Missing stat row"))?,
                    expected,
                )?);
            }
            if lines.next().is_some() {
                return Err(protocol("Extra stat row"));
            }
            remaining = &remaining[count..];
        }
        Ok(entries)
    }

    async fn stat(&self, path: &str) -> Result<Option<FileEntry>, CoreError> {
        self.check(path, false)?;
        let arg = quote(path);
        let result = self
            .shell(&format!(
                "{}if [ -e {arg} ] || [ -L {arg} ]; then {STAT} {arg}; else printf MISSING; fi",
                Self::parents(path)
            ))
            .await?;
        if result == "MISSING" {
            return Ok(None);
        }
        entry(result.trim_end_matches(['\r', '\n']), path).map(Some)
    }

    async fn read_into(&self, path: &str, mut sink: Output) -> Result<(), CoreError> {
        let file = self
            .stat(path)
            .await?
            .filter(|f| f.kind == FileKind::File)
            .ok_or_else(|| CoreError::NotFound { path: path.into() })?;
        let temp = tempfile::tempdir().map_err(io)?;
        let local = temp.path().join("recv");
        self.transfer(
            "recv",
            path,
            local
                .to_str()
                .ok_or_else(|| protocol("Invalid temporary folder"))?,
        )
        .await?;
        let mut source = tokio::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(&local)
            .await
            .map_err(io)?;
        let meta = source.metadata().await.map_err(io)?;
        if !meta.is_file()
            || meta.len() != file.size
            || tokio::io::copy(&mut source, &mut sink).await.map_err(io)? != file.size
        {
            return Err(protocol("Download size mismatch"));
        }
        sink.shutdown().await.map_err(io)
    }

    async fn write_new(&self, path: &str, data: Input, length: u64) -> Result<(), CoreError> {
        self.check(path, true)?;
        let temp = tempfile::tempdir().map_err(io)?;
        let local = temp.path().join("send");
        let mut out = tokio::fs::File::create_new(&local).await.map_err(io)?;
        if tokio::io::copy(&mut data.take(length.saturating_add(1)), &mut out)
            .await
            .map_err(io)?
            != length
        {
            return Err(protocol("Upload size mismatch"));
        }
        out.flush().await.map_err(io)?;
        drop(out);
        if self.stat(path).await?.is_some() {
            return Err(protocol("Destination exists"));
        }
        self.transfer(
            "send",
            local
                .to_str()
                .ok_or_else(|| protocol("Invalid temporary folder"))?,
            path,
        )
        .await?;
        if !self
            .stat(path)
            .await?
            .is_some_and(|f| f.kind == FileKind::File && f.size == length)
        {
            return Err(protocol("Incomplete upload"));
        }
        Ok(())
    }

    async fn set_permissions(
        &self,
        path: &str,
        mode: Option<u32>,
        owner: Option<(u32, u32)>,
    ) -> Result<(), CoreError> {
        let Some(bits) = mode.filter(|_| owner.is_none()).map(|n| n & 0o777) else {
            return Err(CoreError::UnsupportedCapability {
                cap: "chown".into(),
            });
        };
        self.check(path, true)?;
        let p = quote(path);
        self.shell(&format!(
            "{}[ ! -L {p} ] && chmod {bits:03o} {p}",
            Self::parents(path)
        ))
        .await?;
        Ok(())
    }

    async fn mkdir(&self, path: &str) -> Result<(), CoreError> {
        self.check(path, true)?;
        self.shell(&format!("{}mkdir {}", Self::parents(path), quote(path)))
            .await?;
        Ok(())
    }

    async fn rename(&self, path: &str, dest: &str) -> Result<(), CoreError> {
        self.check(path, true)?;
        self.check(dest, true)?;
        let (a, b) = (quote(path), quote(dest));
        let src_guard = Self::parents(path);
        let dst_guard = Self::parents(dest);
        self.shell(&format!(
            "{src_guard}{{ {dst_guard}[ ! -e {b} ] && [ ! -L {b} ] && mv -n {a} {b} && [ ! -e {a} ] && [ ! -L {a} ]; }}"
        )).await?;
        Ok(())
    }

    async fn remove(&self, path: &str, directory: bool) -> Result<(), CoreError> {
        self.check(path, true)?;
        let cmd = if directory { "rmdir" } else { "rm" };
        self.shell(&format!("{}{cmd} {}", Self::parents(path), quote(path)))
            .await?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn check_storage_and_read_only_boundaries() {
        let mut session = OhosSession {
            tool: HdcTool::new("/bin/echo").unwrap(),
            target: "test".into(),
            root: "/".into(),
            shutdown: CancellationToken::new(),
        };
        for invalid in [
            "/",
            "/system/bin",
            "/vendor/x",
            "/storage",
            "/storage2/x",
            "/data/local/tmp",
            "/data/local/tmp2/a",
            "/storage/../secret",
            "/storage/bad\nname",
            "/storage//a",
        ] {
            assert!(session.check_write(invalid).is_err());
        }
        assert!(session.check("/vendor/x", false).is_ok());
        assert!(session.check_write("/data/local/tmp/dir").is_ok());
        session.root = "/storage/media".into();
        assert!(session.check_write("/storage/media").is_err());
        assert!(session.check("/storage/media2", false).is_err());
        assert!(session.check_write("/storage/media/abc' | #").is_ok());
    }

    #[test]
    fn validates_quoted_arguments_and_stat_identity() {
        assert_eq!(quote("a'b $x"), "'a'\\''b $x'");
        assert!(entry("/b|regular file|1|0|644", "/a").is_err());
        assert_eq!(entry("/a|regular file|1|0|644", "/a").unwrap().size, 1);
    }

    #[tokio::test]
    async fn limits_child_lifetime_on_timeout_and_shutdown() {
        let shutdown = CancellationToken::new();
        let run = |limit| run_mobile_tool(Path::new("/bin/sleep"), &["20"], &shutdown, limit);
        assert!(matches!(
            run(Duration::from_millis(50)).await,
            Err(CoreError::Io { .. })
        ));
        let (result, _) = tokio::join!(run(SHORT), async {
            tokio::time::sleep(Duration::from_millis(50)).await;
            shutdown.cancel();
        });
        assert_eq!(result, Err(CoreError::Cancelled));
    }
}
