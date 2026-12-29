//! Session-scoped read-only tools. Register synchronously, before launching
//! Swift tasks, so a delayed start can never cancel a newer request.
use super::*;
use fm_adapter::Remote;
use model::{CoreError, DeviceType, FileKind};
use std::sync::Weak;

#[derive(uniffi::Record)]
pub struct ToolFile {
    pub device_id: String,
    pub path: String,
}

#[uniffi::export(callback_interface)]
pub trait ChecksumObserver: Send + Sync {
    fn on_bytes(&self, index: u32, completed: u64, total: u64);
}

#[derive(uniffi::Object)]
pub struct FileToolRun {
    pub(super) state: Weak<RuntimeState>,
    pub(super) run: fm_transfer::SessionRun,
}

#[uniffi::export]
pub fn begin_file_tool(session_id: String) -> Result<Arc<FileToolRun>, ffi::CoreError> {
    let state = runtime()?;
    Ok(Arc::new(FileToolRun {
        state: Arc::downgrade(&state),
        run: state.registry.begin_session(session_id),
    }))
}

pub(super) fn reader(state: &RuntimeState, file: &ToolFile) -> Result<Arc<dyn Remote>, CoreError> {
    if file.device_id == LOCAL_DEVICE_ID {
        return remote_ops::endpoint(state, LOCAL_DEVICE_ID, &file.path, false);
    }
    let session = state.devices.access(&file.device_id, &file.path)?;
    if session.kind == DeviceType::Ios {
        return Err(CoreError::UnsupportedCapability {
            cap: "iOS content tools".into(),
        });
    }
    Ok(session.io.clone())
}

#[uniffi::export]
impl FileToolRun {
    pub fn cancel(&self) {
        self.run.token().cancel();
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl FileToolRun {
    /// Only progress events are throttled. The return value or error is
    /// the terminal event, even for an empty file or immediate cancellation.
    pub async fn checksums(
        &self,
        files: Vec<ToolFile>,
        algorithm: ffi::ChecksumAlgo,
        observer: Box<dyn ChecksumObserver>,
    ) -> Result<Vec<String>, ffi::CoreError> {
        let state = self.state.upgrade().ok_or(ffi::CoreError::Cancelled)?;
        let token = self.run.token();
        let compute = async {
            if !(1..=2).contains(&files.len()) {
                return Err(CoreError::UnsupportedCapability {
                    cap: "Select one or two files".into(),
                });
            }
            let mut sources = Vec::new();
            for file in &files {
                // AFC supports bounded sequential reads for hashing. Content search still
                // uses reader(), which has its own backend capability requirements.
                let io = remote_ops::endpoint(&state, &file.device_id, &file.path, false)?;
                let entry = remote_ops::required(io.as_ref(), &file.path).await?;
                if entry.kind != FileKind::File {
                    return Err(CoreError::UnsupportedCapability {
                        cap: "Regular files only".into(),
                    });
                }
                sources.push((io, entry));
            }
            let mut results = Vec::new();
            for (index, (io, entry)) in sources.iter().enumerate() {
                let mut last = Instant::now();
                observer.on_bytes(index as u32, 0, entry.size);
                let hash =
                    fm_search::checksum(io.as_ref(), entry, algorithm.into(), token, |count| {
                        if count == entry.size
                            || last.elapsed() >= Duration::from_millis(EVENT_THROTTLE_MS)
                        {
                            observer.on_bytes(index as u32, count, entry.size);
                            last = Instant::now();
                        }
                    })
                    .await?;
                results.push(hash);
            }
            // The first file may have changed while reading the second.
            if sources.len() == 2 {
                let (io, first) = &sources[0];
                if remote_ops::required(io.as_ref(), &first.path).await? != *first {
                    return Err(CoreError::Io {
                        detail: "File changed during comparison".into(),
                    });
                }
            }
            Ok(results)
        };
        tokio::select! {
            biased;
            _ = token.cancelled() => Err(ffi::CoreError::Cancelled),
            _ = state.devices.shutdown.cancelled() => Err(ffi::CoreError::Cancelled),
            hashes = compute => {
                if token.is_cancelled() { return Err(ffi::CoreError::Cancelled); }
                hashes.map_err(Into::into)
            }
        }
    }
}
