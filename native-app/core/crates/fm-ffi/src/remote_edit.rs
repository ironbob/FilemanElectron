use super::*;
use devices::{timed, timed_for};
use fm_adapter::{remote_child, Remote};
use model::{CoreError, FileEntry, FileKind};
use remote_ops::{endpoint, required};
use tokio::io::AsyncReadExt;

const LIMIT: u64 = 64 * 1024 * 1024;

#[derive(uniffi::Object)]
pub struct RemoteDocument {
    device: String,
    endpoint: std::sync::Weak<dyn Remote>,
    entry: FileEntry,
    bytes: Vec<u8>,
}

fn failure(detail: impl ToString) -> CoreError {
    CoreError::Io {
        detail: detail.to_string(),
    }
}

async fn read(io: &dyn Remote, path: &str, length: u64) -> Result<Vec<u8>, CoreError> {
    if length > LIMIT {
        return Err(CoreError::FileTooLarge { max_bytes: LIMIT });
    }
    let (reader, writer) = tokio::io::duplex(128 * 1024);
    let collect = async move {
        let mut bytes = Vec::with_capacity(length as usize);
        reader
            .take(length + 1)
            .read_to_end(&mut bytes)
            .await
            .map_err(failure)?;
        if bytes.len() as u64 != length {
            return Err(failure("Document length changed"));
        }
        Ok(bytes)
    };
    let (_, bytes) = timed_for(io.read_timeout(), async {
        tokio::try_join!(io.read_into(path, Box::new(writer)), collect)
    })
    .await?;
    Ok(bytes)
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn open_remote_document(
    device_id: String,
    path: String,
) -> Result<Arc<RemoteDocument>, ffi::CoreError> {
    let state = runtime()?;
    if device_id == LOCAL_DEVICE_ID {
        return Err(failure("Expected a remote device").into());
    }
    let io = endpoint(&state, &device_id, &path, true)?;
    io.check_write(&path)?;
    let entry = required(io.as_ref(), &path).await?;
    if entry.kind != FileKind::File || entry.symlink_target.is_some() || entry.path != path {
        return Err(CoreError::ReadOnlyPath { path }.into());
    }
    let bytes = read(io.as_ref(), &path, entry.size).await?;
    if required(io.as_ref(), &path).await? != entry {
        return Err(failure("Document changed while opening").into());
    }
    Ok(Arc::new(RemoteDocument {
        device: device_id,
        endpoint: Arc::downgrade(&io),
        entry,
        bytes,
    }))
}

#[uniffi::export]
pub fn remote_document_bytes(document: Arc<RemoteDocument>) -> Vec<u8> {
    document.bytes.clone()
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn save_remote_document(
    document: Arc<RemoteDocument>,
    bytes: Vec<u8>,
) -> Result<String, ffi::CoreError> {
    let state = runtime()?;
    // A dropped UI future must not interrupt the backup / publish / rollback sequence.
    Ok(tokio::spawn(async move {
        let _guard = state.devices.edit.lock().await;
        let path = document.entry.path.as_str();
        let io = endpoint(&state, &document.device, path, true)?;
        if !document.endpoint.ptr_eq(&Arc::downgrade(&io)) {
            return Err(failure("Device reconnected during editing"));
        }
        let size = bytes.len() as u64;
        if size > LIMIT {
            return Err(CoreError::FileTooLarge { max_bytes: LIMIT });
        }
        let parent = model::parent_path(path).ok_or_else(|| failure("Missing parent"))?;
        let id = uuid::Uuid::new_v4();
        let stage = remote_child(&parent, &format!(".fileman-{id}"))?;
        let backup = remote_child(&parent, &format!("Fileman-{id}.bak"))?;
        for item in [path, &stage, &backup] {
            io.check_write(item)?;
        }
        let io = io.as_ref();
        let original = &document.entry;
        if required(io, path).await? != *original {
            return Err(failure("Document changed during editing"));
        }
        timed_for(
            io.read_timeout(),
            io.write_new(&stage, Box::new(std::io::Cursor::new(bytes)), size),
        )
        .await?;
        let result = async {
            let staged = required(io, &stage).await?;
            if staged.kind != FileKind::File || staged.size != size {
                return Err(failure("Incomplete upload"));
            }
            if let (Some(mode), Some(current)) = (original.mode, staged.mode) {
                if mode & 0o777 != current & 0o777 {
                    timed(io.set_permissions(&stage, Some(mode & 0o777), None)).await?;
                }
            }
            if read(io, path, original.size).await? != document.bytes
                || required(io, path).await? != *original
                || timed(io.stat(&backup)).await?.is_some()
            {
                return Err(failure("Document changed during editing"));
            }
            timed(io.rename(path, &backup))
                .await
                .map_err(|e| failure(format!("{e} (backup: {backup})")))?;
            let publish = async {
                if timed(io.stat(path)).await?.is_some() {
                    return Err(failure("Document recreated during save"));
                }
                timed(io.rename(&stage, path)).await
            }
            .await;
            if let Err(e) = publish {
                if matches!(timed(io.stat(path)).await, Ok(None))
                    && timed(io.rename(&backup, path)).await.is_ok()
                {
                    return Err(e);
                }
                return Err(failure(format!("{e} (backup: {backup})")));
            }
            Ok(backup)
        }
        .await;
        if result.is_err() {
            let _ = timed(io.remove(&stage, false)).await;
        }
        result
    })
    .await
    .map_err(failure)??)
}
