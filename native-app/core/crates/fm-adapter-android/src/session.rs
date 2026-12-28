use super::{unix_mtime_u32, AdbClient};
use async_trait::async_trait;
use fm_adapter::{remote_child, remote_entry, Input, Output, Remote};
use fm_model::{CoreError, FileEntry, FileKind};

pub struct AndroidSession {
    client: AdbClient,
    serial: String,
}

fn quote(path: &str) -> String {
    format!("'{}'", path.replace('\'', "'\\''"))
}
fn item(path: String, mode: u32, size: u32, time: u32) -> FileEntry {
    let kind = match mode & 0o170000 {
        0o040000 => FileKind::Dir,
        0o100000 => FileKind::File,
        _ => FileKind::Symlink,
    };
    remote_entry(path, kind, size.into(), time.into(), Some(mode))
}

impl AndroidSession {
    pub fn new(client: AdbClient, serial: String) -> Self {
        Self { client, serial }
    }

    async fn command(&self, command: String) -> Result<(), CoreError> {
        let output = self
            .client
            .shell(&self.serial, &format!("{command} && printf FILEMAN_OK"))
            .await?;
        if output != b"FILEMAN_OK" {
            return Err(CoreError::Io {
                detail: format!("ADB: {}", String::from_utf8_lossy(&output)),
            });
        }
        Ok(())
    }
}

#[async_trait]
impl Remote for AndroidSession {
    async fn contains_literal(&self, file: &FileEntry, pattern: &str, exact: bool) -> Option<bool> {
        let probe = fm_adapter::literal_probe(file, pattern, exact)?;
        let bytes = self.client.shell(&self.serial, &probe).await.ok()?;
        fm_adapter::literal_result(&bytes)
    }

    async fn list(&self, path: &str) -> Result<Vec<FileEntry>, CoreError> {
        let entries = self.client.sync_list(&self.serial, path).await?;
        let mut result = Vec::new();
        for file in entries {
            if file.name == "." || file.name == ".." {
                continue;
            }
            result.push(item(
                remote_child(path, &file.name)?,
                file.mode,
                file.size,
                file.mtime,
            ));
        }
        // LIST v1 can return an empty result when opendir is denied.
        if result.is_empty() {
            let dir = quote(path);
            self.command(format!("[ -d {dir} ] && [ -r {dir} ]"))
                .await?;
        }
        Ok(result)
    }
    async fn stat(&self, path: &str) -> Result<Option<FileEntry>, CoreError> {
        let meta = self.client.sync_stat(&self.serial, path).await?;
        Ok((meta.mode != 0).then(|| item(path.into(), meta.mode, meta.size, meta.mtime)))
    }
    async fn read_into(&self, path: &str, mut sink: Output) -> Result<(), CoreError> {
        self.client
            .sync_recv(&self.serial, path, &mut sink, None)
            .await?;
        Ok(())
    }
    async fn write_new(&self, path: &str, mut data: Input, length: u64) -> Result<(), CoreError> {
        if length > u32::MAX as u64 {
            return Err(CoreError::FileTooLarge {
                max_bytes: u32::MAX.into(),
            });
        }
        if self.stat(path).await?.is_some() {
            return Err(CoreError::Io {
                detail: format!("Already exists: {path}"),
            });
        }
        let count = self
            .client
            .sync_send(&self.serial, path, &mut data, unix_mtime_u32(), None)
            .await?;
        if count != length {
            return Err(CoreError::Io {
                detail: "Incomplete ADB upload".into(),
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
        let Some(bits) = mode.filter(|_| owner.is_none()).map(|n| n & 0o777) else {
            return Err(CoreError::UnsupportedCapability {
                cap: "chown".into(),
            });
        };
        let p = quote(path);
        self.command(format!("[ ! -L {p} ] && chmod {bits:03o} {p}"))
            .await
    }

    async fn mkdir(&self, path: &str) -> Result<(), CoreError> {
        self.command(format!("mkdir {}", quote(path))).await
    }
    async fn rename(&self, path: &str, dest: &str) -> Result<(), CoreError> {
        let (src, dst) = (quote(path), quote(dest));
        self.command(format!("[ ! -e {dst} ] && [ ! -L {dst} ] && mv -nT {src} {dst} && [ ! -e {src} ] && [ ! -L {src} ]")).await
    }
    async fn remove(&self, path: &str, directory: bool) -> Result<(), CoreError> {
        let op = if directory { "rmdir" } else { "rm" };
        self.command(format!("{op} {}", quote(path))).await
    }
}

#[test]
fn quote_shell_names() {
    assert_eq!(
        quote("/sdcard/'$(whoami)'"),
        "'/sdcard/'\\''$(whoami)'\\'''"
    );
}
