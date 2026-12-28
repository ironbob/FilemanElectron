//! The AFC client and its C handles stay on one blocking worker. A read and
//! a write may overlap (including a copy between two folders on one phone).
use super::{AfcClient, IosLibrary};
use async_trait::async_trait;
use fm_adapter::{remote_child, remote_entry, Input, Output, Remote};
use fm_model::{CoreError, FileEntry, FileKind};
use fm_transfer::CancellationToken;
use std::path::Path;
use std::sync::{Arc, Mutex};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::runtime::Handle;

type Result<T> = std::result::Result<T, CoreError>;
pub const READ_ONLY: &[&str] = &["/DCIM", "/PhotoData", "/Photos", "/iTunes_Control"];

fn io(err: impl ToString) -> CoreError {
    CoreError::Io {
        detail: err.to_string(),
    }
}

fn validate(path: &str, write: bool) -> Result<()> {
    if path != "/"
        && (!path.starts_with('/')
            || path[1..]
                .split('/')
                .any(|part| matches!(part, "" | "." | "..") || part.contains('\0')))
    {
        return Err(CoreError::PermissionDenied {
            detail: path.into(),
        });
    }
    if write
        && (path == "/"
            || READ_ONLY.iter().any(|prefix| {
                path[1..]
                    .split('/')
                    .next()
                    .unwrap_or_default()
                    .eq_ignore_ascii_case(&prefix[1..])
            }))
    {
        return Err(CoreError::ReadOnlyPath { path: path.into() });
    }
    Ok(())
}

fn check_parents(client: &AfcClient<'_>, path: &str) -> Result<()> {
    for parent in Path::new(path).ancestors().skip(1) {
        let parent = parent.to_str().unwrap();
        if parent != "/" && !client.stat(parent)?.is_directory {
            return Err(CoreError::PermissionDenied {
                detail: parent.into(),
            });
        }
    }
    Ok(())
}

fn entry(client: &AfcClient<'_>, path: &str) -> Result<Option<FileEntry>> {
    let info = match client.stat(path) {
        Err(CoreError::NotFound { .. }) => return Ok(None),
        other => other?,
    };
    let kind = if info.is_directory {
        FileKind::Dir
    } else if info.is_symlink {
        FileKind::Symlink
    } else {
        FileKind::File
    };
    let mut item = remote_entry(
        path.into(),
        kind,
        info.size,
        info.mtime.unwrap_or_default() as i64,
        None,
    );
    if info.mtime.is_none() {
        item.modified_time.clear();
    }
    Ok(Some(item))
}

fn vacant(client: &AfcClient<'_>, path: &str) -> Result<()> {
    if entry(client, path)?.is_some() {
        return Err(io(format!("Already exists: {path}")));
    }
    Ok(())
}

#[derive(Clone)]
pub struct IosSession {
    library: IosLibrary,
    udid: String,
    invalid: Arc<Mutex<Option<CoreError>>>,
    // A cancelled write must have closed its AFC handle before stage cleanup.
    mutation: Arc<Mutex<()>>,
}

struct CancelOnDrop(CancellationToken);
impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

impl IosSession {
    pub fn new(library: IosLibrary, udid: String) -> Self {
        Self {
            library,
            udid,
            invalid: Default::default(),
            mutation: Default::default(),
        }
    }

    async fn run<T: Send + 'static>(
        &self,
        path: &str,
        write: bool,
        work: impl FnOnce(&AfcClient<'_>, &str, &CancellationToken) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        validate(path, write)?;
        let path = path.to_string();
        let session = self.clone();
        let token = CancellationToken::new();
        let _guard = CancelOnDrop(token.clone());
        tokio::task::spawn_blocking(move || {
            let _lock = write.then(|| session.mutation.lock().unwrap());
            if token.is_cancelled() {
                return Err(CoreError::Cancelled);
            }
            let result = (|| {
                let device = session.library.connect(&session.udid)?;
                // An on-disk pair record can outlive trust on the handset.
                drop(device.lockdownd_handshake()?);
                let afc = device.open_afc()?;
                check_parents(&afc, &path)?;
                if token.is_cancelled() {
                    return Err(CoreError::Cancelled);
                }
                work(&afc, &path, &token)
            })();
            if let Err(
                err @ (CoreError::PairingRequired { .. } | CoreError::DeviceOffline { .. }),
            ) = &result
            {
                *session.invalid.lock().unwrap() = Some(err.clone());
            }
            result
        })
        .await
        .map_err(io)?
    }
}

#[async_trait]
impl Remote for IosSession {
    fn connection_error(&self) -> Option<CoreError> {
        self.invalid.lock().unwrap().clone()
    }
    fn check_write(&self, path: &str) -> Result<()> {
        validate(path, true)
    }

    async fn list(&self, path: &str) -> Result<Vec<FileEntry>> {
        self.run(path, false, |client, path, token| {
            if path != "/" && !client.stat(path)?.is_directory {
                return Err(CoreError::PermissionDenied {
                    detail: path.into(),
                });
            }
            let names = client.list_directory(path)?;
            let mut files = Vec::with_capacity(names.len());
            for name in names {
                if token.is_cancelled() {
                    return Err(CoreError::Cancelled);
                }
                let child = remote_child(path, &name)?;
                if let Some(item) = entry(client, &child)? {
                    files.push(item);
                }
            }
            Ok(files)
        })
        .await
    }

    async fn stat(&self, path: &str) -> Result<Option<FileEntry>> {
        self.run(path, false, |client, path, _| entry(client, path))
            .await
    }

    async fn read_into(&self, path: &str, mut sink: Output) -> Result<()> {
        let rt = Handle::current();
        self.run(path, false, move |client, path, token| {
            let item = entry(client, path)?
                .filter(|item| item.kind == FileKind::File)
                .ok_or_else(|| CoreError::NotFound { path: path.into() })?;
            let mut remaining = item.size;
            client.read_chunks(path, |buf| {
                if token.is_cancelled() {
                    return Err(CoreError::Cancelled);
                }
                remaining = remaining
                    .checked_sub(buf.len() as u64)
                    .ok_or_else(|| io("AFC source grew"))?;
                rt.block_on(sink.write_all(buf)).map_err(io)
            })?;
            if remaining != 0 {
                return Err(io("AFC short read"));
            }
            rt.block_on(sink.shutdown()).map_err(io)
        })
        .await
    }

    async fn write_new(&self, path: &str, mut data: Input, length: u64) -> Result<()> {
        let rt = Handle::current();
        self.run(path, true, move |client, path, token| {
            vacant(client, path)?;
            let mut remaining = length;
            client.write_chunks(path, |buf| {
                if token.is_cancelled() {
                    return Err(CoreError::Cancelled);
                }
                let n = rt.block_on(data.read(buf)).map_err(io)?;
                if n == 0 && remaining != 0 {
                    return Err(io("AFC short upload"));
                }
                remaining = remaining
                    .checked_sub(n as u64)
                    .ok_or_else(|| io("AFC source grew"))?;
                Ok(n)
            })
        })
        .await
    }

    async fn mkdir(&self, path: &str) -> Result<()> {
        self.run(path, true, |client, path, _| {
            vacant(client, path)?;
            client.mkdir(path)
        })
        .await
    }

    async fn rename(&self, path: &str, dest: &str) -> Result<()> {
        self.check_write(dest)?;
        let dest = dest.to_owned();
        self.run(path, true, move |client, path, _| {
            check_parents(client, &dest)?;
            vacant(client, &dest)?;
            client.rename(path, &dest)
        })
        .await
    }

    async fn remove(&self, path: &str, directory: bool) -> Result<()> {
        self.run(path, true, move |client, path, _| {
            let info = client.stat(path)?;
            if info.is_directory != directory
                || (directory && !client.list_directory(path)?.is_empty())
            {
                return Err(io("AFC item changed before removal"));
            }
            client.remove(path)
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn afc_boundaries() {
        for bad in ["", "var", "/../DCIM", "/a//b", "/a/./b", "/a\0b"] {
            assert!(validate(bad, false).is_err());
        }
        for protected in [
            "/",
            "/dcim",
            "/DCIM/a",
            "/iTunes_Control/x",
            "/PhotoData",
            "/PHOTOS/p",
        ] {
            assert!(validate(protected, false).is_ok());
            assert!(matches!(
                validate(protected, true),
                Err(CoreError::ReadOnlyPath { .. })
            ));
        }
        for editable in ["/Downloads", "/DCIM-copy/a", "/test/中文.png"] {
            assert!(validate(editable, true).is_ok());
        }
    }
}
