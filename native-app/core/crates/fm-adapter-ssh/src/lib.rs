//! `fm-adapter-ssh` — russh + russh-sftp client with streaming read/write and cooperative
//! cancellation. Large-file POC never buffers whole files; it streams fixed 256 KiB chunks.

use fm_adapter::{remote_child, remote_entry, Input, Output, Remote};
use fm_model::{CoreError, DeviceCapabilities};
use fm_model::{FileEntry, FileKind};
use fm_transfer::CancellationToken;
use russh::client;
use russh::keys::{load_secret_key, PrivateKeyWithHashAlg, PublicKeyOrCertificate};
use russh_sftp::client::SftpSession;
use russh_sftp::protocol::OpenFlags;
use std::sync::{Arc, OnceLock};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

const STREAM_CHUNK: usize = 256 * 1024;

#[derive(Clone)]
pub struct SshTarget {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub password: Option<String>,
    pub private_key_path: Option<String>,
    /// SHA-256 fingerprint explicitly confirmed for this connection.
    pub fingerprint: Option<String>,
}

impl SshTarget {
    pub fn new(host: impl Into<String>, port: u16, username: impl Into<String>) -> Self {
        Self {
            host: host.into(),
            port,
            username: username.into(),
            password: None,
            private_key_path: None,
            fingerprint: None,
        }
    }

    pub fn with_fingerprint(mut self, fingerprint: impl Into<String>) -> Self {
        self.fingerprint = Some(fingerprint.into());
        self
    }

    pub fn with_private_key(mut self, path: impl Into<String>) -> Self {
        self.private_key_path = Some(path.into());
        self
    }

    pub fn with_password(mut self, password: impl Into<String>) -> Self {
        self.password = Some(password.into());
        self
    }
}

pub fn capabilities() -> DeviceCapabilities {
    DeviceCapabilities::ssh()
}

struct ClientHandler {
    expected: Option<String>,
    seen: Arc<OnceLock<String>>,
}

impl client::Handler for ClientHandler {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        server_public_key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        let fingerprint = server_public_key
            .public_key()
            .fingerprint(russh::keys::HashAlg::Sha256)
            .to_string();
        let accepted = self.expected.as_ref() == Some(&fingerprint);
        let _ = self.seen.set(fingerprint);
        Ok(accepted)
    }
}

pub struct SshSession {
    handle: client::Handle<ClientHandler>,
    sftp: SftpSession,
}

impl SshSession {
    /// This handshake intentionally rejects the key and sends no credentials.
    pub async fn fingerprint(host: &str, port: u16) -> Result<String, CoreError> {
        let seen = Arc::new(OnceLock::new());
        let handler = ClientHandler {
            expected: None,
            seen: seen.clone(),
        };
        let result =
            client::connect(Arc::new(client::Config::default()), (host, port), handler).await;
        seen.get().cloned().ok_or_else(|| CoreError::Io {
            detail: result
                .err()
                .map(|e| e.to_string())
                .unwrap_or_else(|| "No SSH host key".into()),
        })
    }

    pub async fn connect(target: &SshTarget) -> Result<Self, CoreError> {
        let Some(expected) = target.fingerprint.clone() else {
            return Err(CoreError::Protocol {
                detail: "Confirm the SSH host key first".into(),
            });
        };
        let mut config = client::Config::default();
        config.keepalive_interval = Some(Duration::from_secs(20));
        let seen = Arc::new(OnceLock::new());
        let handler = ClientHandler {
            expected: Some(expected.clone()),
            seen: seen.clone(),
        };
        let mut handle = client::connect(
            Arc::new(config),
            (target.host.as_str(), target.port),
            handler,
        )
        .await
        .map_err(|err| {
            if seen.get().is_some_and(|key| key != &expected) {
                CoreError::Protocol {
                    detail: "SSH host key changed. Connection rejected.".into(),
                }
            } else {
                CoreError::Io {
                    detail: format!("SSH: {err}"),
                }
            }
        })?;

        let mut authenticated = false;
        if let Some(password) = target
            .password
            .as_ref()
            .filter(|_| target.private_key_path.is_none())
        {
            let result = handle
                .authenticate_password(&target.username, password)
                .await
                .map_err(|e| CoreError::Protocol {
                    detail: format!("ssh password auth: {e}"),
                })?;
            authenticated = result.success();
        }
        if !authenticated {
            if let Some(key_path) = &target.private_key_path {
                let key = load_secret_key(key_path, target.password.as_deref()).map_err(|e| {
                    CoreError::AuthRequired {
                        device_id: format!("ssh key {key_path}: {e}"),
                    }
                })?;
                let hash = handle
                    .best_supported_rsa_hash()
                    .await
                    .map_err(|e| CoreError::Protocol {
                        detail: format!("ssh rsa hash negotiation: {e}"),
                    })?
                    .flatten();
                let result = handle
                    .authenticate_publickey(
                        &target.username,
                        PrivateKeyWithHashAlg::new(Arc::new(key), hash),
                    )
                    .await
                    .map_err(|e| CoreError::Protocol {
                        detail: format!("ssh publickey auth: {e}"),
                    })?;
                authenticated = result.success();
            }
        }
        if !authenticated {
            return Err(CoreError::AuthRequired {
                device_id: format!("{}@{}:{}", target.username, target.host, target.port),
            });
        }

        let channel = handle
            .channel_open_session()
            .await
            .map_err(|e| CoreError::Protocol {
                detail: format!("ssh open session: {e}"),
            })?;
        channel
            .request_subsystem(true, "sftp")
            .await
            .map_err(|e| CoreError::Protocol {
                detail: format!("ssh request sftp subsystem: {e}"),
            })?;
        let sftp =
            SftpSession::new(channel.into_stream())
                .await
                .map_err(|e| CoreError::Protocol {
                    detail: format!("sftp init: {e}"),
                })?;
        Ok(Self { handle, sftp })
    }

    pub async fn close(self) {
        let _ = self.sftp.close().await;
        let _ = self
            .handle
            .disconnect(russh::Disconnect::ByApplication, "done", "en")
            .await;
    }

    pub async fn canonicalize(&self, path: &str) -> Result<String, CoreError> {
        self.sftp
            .canonicalize(path)
            .await
            .map(|s| s.to_string())
            .map_err(sftp_err)
    }

    /// Stream `size` deterministic bytes to `remote_path` without holding the payload in RAM.
    /// Returns bytes written; on cancellation the partial remote file is removed.
    pub async fn upload_synthetic(
        &self,
        remote_path: &str,
        size: u64,
        cancel: Option<&CancellationToken>,
        mut on_progress: impl FnMut(u64),
    ) -> Result<u64, CoreError> {
        let flags = OpenFlags::CREATE | OpenFlags::TRUNCATE | OpenFlags::WRITE;
        let mut file = self
            .sftp
            .open_with_flags(remote_path, flags)
            .await
            .map_err(sftp_err)?;
        let mut buf = vec![0u8; STREAM_CHUNK];
        // Deterministic non-zero pattern makes accidental sparse-zero transfers visible.
        for (index, byte) in buf.iter_mut().enumerate() {
            *byte = ((index % 251) + 1) as u8;
        }
        let mut written = 0u64;
        while written < size {
            if cancel.is_some_and(CancellationToken::is_cancelled) {
                drop(file);
                let _ = self.sftp.remove_file(remote_path).await;
                return Err(CoreError::Cancelled);
            }
            let remaining = (size - written) as usize;
            let chunk = remaining.min(STREAM_CHUNK);
            if let Err(err) = file.write_all(&buf[..chunk]).await {
                drop(file);
                return Err(sftp_err(err.into()));
            }
            written += chunk as u64;
            on_progress(written);
        }
        file.flush().await.map_err(|e| sftp_err(e.into()))?;
        file.shutdown().await.map_err(|e| sftp_err(e.into()))?;
        Ok(written)
    }

    /// Stream a remote file in fixed chunks, discarding bytes after counting (for 1GB POC).
    pub async fn download_count(
        &self,
        remote_path: &str,
        cancel: Option<&CancellationToken>,
        mut on_progress: impl FnMut(u64),
    ) -> Result<u64, CoreError> {
        let mut file = self
            .sftp
            .open_with_flags(remote_path, OpenFlags::READ)
            .await
            .map_err(sftp_err)?;
        let mut buf = vec![0u8; STREAM_CHUNK];
        let mut total = 0u64;
        loop {
            if cancel.is_some_and(CancellationToken::is_cancelled) {
                return Err(CoreError::Cancelled);
            }
            let read = match cancel {
                Some(token) => tokio::select! {
                    _ = token.cancelled() => return Err(CoreError::Cancelled),
                    r = file.read(&mut buf) => r.map_err(|e| sftp_err(e.into()))?,
                },
                None => file.read(&mut buf).await.map_err(|e| sftp_err(e.into()))?,
            };
            if read == 0 {
                break;
            }
            total += read as u64;
            on_progress(total);
        }
        Ok(total)
    }

    pub async fn download_to_file(
        &self,
        remote_path: &str,
        local_path: &std::path::Path,
        cancel: Option<&CancellationToken>,
    ) -> Result<u64, CoreError> {
        let mut file = self
            .sftp
            .open_with_flags(remote_path, OpenFlags::READ)
            .await
            .map_err(sftp_err)?;
        let mut out = tokio::fs::File::create(local_path)
            .await
            .map_err(|e| CoreError::Io {
                detail: format!("create {}: {e}", local_path.display()),
            })?;
        let mut buf = vec![0u8; STREAM_CHUNK];
        let mut total = 0u64;
        loop {
            if cancel.is_some_and(CancellationToken::is_cancelled) {
                return Err(CoreError::Cancelled);
            }
            let read = match cancel {
                Some(token) => tokio::select! {
                    _ = token.cancelled() => return Err(CoreError::Cancelled),
                    r = file.read(&mut buf) => r.map_err(|e| sftp_err(e.into()))?,
                },
                None => file.read(&mut buf).await.map_err(|e| sftp_err(e.into()))?,
            };
            if read == 0 {
                break;
            }
            out.write_all(&buf[..read])
                .await
                .map_err(|e| CoreError::Io {
                    detail: format!("write {}: {e}", local_path.display()),
                })?;
            total += read as u64;
        }
        out.flush().await.map_err(|e| CoreError::Io {
            detail: format!("flush: {e}"),
        })?;
        Ok(total)
    }

    pub async fn remove_file(&self, remote_path: &str) -> Result<(), CoreError> {
        self.sftp.remove_file(remote_path).await.map_err(sftp_err)
    }

    pub async fn metadata_size(&self, remote_path: &str) -> Result<u64, CoreError> {
        self.sftp
            .metadata(remote_path)
            .await
            .map(|meta| meta.size.unwrap_or(0))
            .map_err(sftp_err)
    }
}

fn entry(path: String, attrs: russh_sftp::protocol::FileAttributes) -> FileEntry {
    let kind = if attrs.is_symlink() {
        FileKind::Symlink
    } else if attrs.is_dir() {
        FileKind::Dir
    } else {
        FileKind::File
    };
    remote_entry(
        path,
        kind,
        attrs.size.unwrap_or_default(),
        attrs.mtime.unwrap_or_default().into(),
        attrs.permissions,
    )
}

fn io_err(err: std::io::Error) -> CoreError {
    CoreError::Io {
        detail: err.to_string(),
    }
}

#[async_trait::async_trait]
impl Remote for SshSession {
    async fn contains_literal(&self, file: &FileEntry, pattern: &str, exact: bool) -> Option<bool> {
        use russh::ChannelMsg;
        let probe = fm_adapter::literal_probe(file, pattern, exact)?;
        let mut channel = self.handle.channel_open_session().await.ok()?;
        channel.exec(true, probe.into_bytes()).await.ok()?;
        channel.eof().await.ok()?;
        let mut output = Vec::new();
        let mut ok = false;
        while let Some(message) = channel.wait().await {
            match message {
                ChannelMsg::Data { data } if output.len() + data.len() <= 32 => {
                    output.extend_from_slice(&data)
                }
                ChannelMsg::ExitStatus { exit_status: 0 } => ok = true,
                ChannelMsg::Success | ChannelMsg::Eof | ChannelMsg::WindowAdjusted { .. } => {}
                ChannelMsg::Close => break,
                _ => return None,
            }
        }
        if ok {
            fm_adapter::literal_result(&output)
        } else {
            None
        }
    }

    async fn list(&self, path: &str) -> Result<Vec<FileEntry>, CoreError> {
        let mut result = Vec::new();
        for item in self.sftp.read_dir(path).await.map_err(sftp_err)? {
            let name = item.file_name();
            let name = std::str::from_utf8(name.as_bytes()).map_err(|_| CoreError::Protocol {
                detail: "Non-UTF8 SFTP name".into(),
            })?;
            if name == "." || name == ".." {
                continue;
            }
            let mut child = entry(remote_child(path, name)?, item.metadata());
            if child.kind == FileKind::Symlink {
                if let Ok(target) = self.sftp.read_link(child.path.as_str()).await {
                    child.symlink_target = std::str::from_utf8(target.as_bytes())
                        .ok()
                        .map(String::from);
                }
            }
            result.push(child);
        }
        Ok(result)
    }
    async fn stat(&self, path: &str) -> Result<Option<FileEntry>, CoreError> {
        match self.sftp.symlink_metadata(path).await {
            Ok(meta) => Ok(Some(entry(path.to_owned(), meta))),
            Err(russh_sftp::client::error::Error::Status(status))
                if status.status_code == russh_sftp::protocol::StatusCode::NoSuchFile =>
            {
                Ok(None)
            }
            Err(e) => Err(sftp_err(e)),
        }
    }
    async fn read_into(&self, path: &str, mut sink: Output) -> Result<(), CoreError> {
        let mut input = self.sftp.open(path).await.map_err(sftp_err)?;
        tokio::io::copy(&mut input, &mut sink)
            .await
            .map_err(io_err)?;
        input.close().await.map_err(io_err)?;
        sink.shutdown().await.map_err(io_err)
    }
    async fn write_new(&self, path: &str, mut data: Input, length: u64) -> Result<(), CoreError> {
        let mut file = self
            .sftp
            .open_with_flags(
                path,
                OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::EXCLUDE,
            )
            .await
            .map_err(sftp_err)?;
        let count = tokio::io::copy(&mut data, &mut file)
            .await
            .map_err(io_err)?;
        file.flush().await.map_err(io_err)?;
        file.close().await.map_err(io_err)?;
        if count != length {
            return Err(CoreError::Io {
                detail: "Incomplete SFTP upload".into(),
            });
        }
        Ok(())
    }
    async fn set_permissions(
        &self,
        path: &str,
        mode: Option<u32>,
        owner: Option<(u32, u32)>,
    ) -> Result<(), CoreError> {
        let current = self.sftp.symlink_metadata(path).await.map_err(sftp_err)?;
        if current.is_symlink() || current.permissions.is_none() {
            return Err(CoreError::ReadOnlyPath { path: path.into() });
        }
        // Never send stale size or timestamps back in SSH_FXP_SETSTAT.
        let mut attrs = russh_sftp::protocol::FileAttributes::empty();
        attrs.permissions = mode.map(|bits| bits & 0o777);
        if let Some((uid, gid)) = owner {
            attrs.uid = Some(uid);
            attrs.gid = Some(gid);
        }
        self.sftp.set_metadata(path, attrs).await.map_err(sftp_err)
    }
    async fn create_link(&self, path: &str, target: &str, probe: &str) -> Result<(), CoreError> {
        // OpenSSH reverses the SFTP v3 SYMLINK fields. Determine order
        // with two unique sibling names before passing any user paths.
        let other = format!("{probe}-target");
        self.sftp
            .symlink(probe, other.as_str())
            .await
            .map_err(sftp_err)?;
        let reversed = match self.stat(probe).await? {
            Some(item) if item.kind == FileKind::Symlink => false,
            None if self
                .stat(&other)
                .await?
                .is_some_and(|e| e.kind == FileKind::Symlink) =>
            {
                true
            }
            _ => {
                return Err(CoreError::Protocol {
                    detail: "Unknown SFTP symlink order".into(),
                })
            }
        };
        let (link, expected) = if reversed {
            (other.as_str(), probe)
        } else {
            (probe, other.as_str())
        };
        let value = self.sftp.read_link(link).await.map_err(sftp_err)?;
        if value.as_bytes() != expected.as_bytes() {
            return Err(CoreError::Protocol {
                detail: "Unexpected SFTP symlink target".into(),
            });
        }
        self.remove_file(link).await?;
        let (a, b) = if reversed {
            (target, path)
        } else {
            (path, target)
        };
        self.sftp.symlink(a, b).await.map_err(sftp_err)
    }
    async fn mkdir(&self, path: &str) -> Result<(), CoreError> {
        self.sftp.create_dir(path).await.map_err(sftp_err)
    }
    async fn rename(&self, path: &str, dest: &str) -> Result<(), CoreError> {
        self.sftp.rename(path, dest).await.map_err(sftp_err)
    }
    async fn remove(&self, path: &str, directory: bool) -> Result<(), CoreError> {
        if directory {
            self.sftp.remove_dir(path).await.map_err(sftp_err)
        } else {
            self.remove_file(path).await
        }
    }
}

fn sftp_err(err: russh_sftp::client::error::Error) -> CoreError {
    CoreError::Protocol {
        detail: format!("sftp: {err}"),
    }
}

/// Peak RSS of the current process in bytes (macOS: ru_maxrss is bytes).
pub fn peak_rss_bytes() -> u64 {
    let mut usage = std::mem::MaybeUninit::<libc::rusage>::uninit();
    let rc = unsafe { libc::getrusage(libc::RUSAGE_SELF, usage.as_mut_ptr()) };
    if rc != 0 {
        return 0;
    }
    let usage = unsafe { usage.assume_init() };
    #[cfg(target_os = "macos")]
    {
        usage.ru_maxrss.max(0) as u64
    }
    #[cfg(not(target_os = "macos"))]
    {
        (usage.ru_maxrss.max(0) as u64) * 1024
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn target_constructors_and_capabilities() {
        let target = SshTarget::new("127.0.0.1", 2222, "alice")
            .with_private_key("/tmp/key")
            .with_password("secret");
        assert_eq!(target.host, "127.0.0.1");
        assert_eq!(target.port, 2222);
        assert_eq!(target.username, "alice");
        assert_eq!(target.private_key_path.as_deref(), Some("/tmp/key"));
        assert_eq!(target.password.as_deref(), Some("secret"));
        assert!(target.fingerprint.is_none());

        let caps = capabilities();
        assert!(caps.can_stream && caps.can_symlink && caps.can_chmod && caps.can_chown);
        assert!(!caps.can_capture_screenshot);
    }

    #[test]
    fn peak_rss_is_nonzero() {
        assert!(peak_rss_bytes() > 1024 * 1024);
    }
}
