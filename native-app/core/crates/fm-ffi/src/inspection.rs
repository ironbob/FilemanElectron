use super::*;
use model::{CoreError, DeviceType, FileKind};

#[derive(uniffi::Record)]
pub struct SpaceEntry {
    pub name: String,
    pub path: String,
    pub bytes: u64,
    pub files: u64,
    pub directories: u64,
    pub others: u64,
}

#[derive(uniffi::Record)]
pub struct SpaceReport {
    pub bytes: u64,
    pub files: u64,
    pub directories: u64,
    pub skipped: u64,
    pub examples: Vec<String>,
    pub entries: Vec<SpaceEntry>,
}

#[derive(uniffi::Record)]
pub struct SpaceTile {
    pub index: u32,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[uniffi::export]
pub fn layout_space(sizes: Vec<u64>, width: f64, height: f64) -> Vec<SpaceTile> {
    if sizes.len() > 201 {
        return Vec::new();
    }
    fm_search::squarify(&sizes, width, height)
        .into_iter()
        .map(|v| SpaceTile {
            index: v.index as u32,
            x: v.x,
            y: v.y,
            width: v.width,
            height: v.height,
        })
        .collect()
}

#[uniffi::export(callback_interface)]
pub trait SpaceObserver: Send + Sync {
    fn on_directory(&self, files: u64, directories: u64, bytes: u64, path: String);
}

#[derive(uniffi::Record)]
pub struct ByteWindow {
    pub offset: u64,
    pub data: Vec<u8>,
    pub modified: String,
}

#[uniffi::export(async_runtime = "tokio")]
impl FileToolRun {
    pub async fn analyze_space(
        &self,
        root: ToolFile,
        observer: Box<dyn SpaceObserver>,
    ) -> Result<SpaceReport, ffi::CoreError> {
        let state = self.state.upgrade().ok_or(ffi::CoreError::Cancelled)?;
        let token = self.run.token();
        let io = remote_ops::endpoint(&state, &root.device_id, &root.path, false)?;
        let mut last = Instant::now();
        let report = tokio::select! {
            biased;
            _ = token.cancelled() => return Err(ffi::CoreError::Cancelled),
            _ = state.devices.shutdown.cancelled() => return Err(ffi::CoreError::Cancelled),
            result = fm_search::analyze_space(io.as_ref(), &root.path, token, |stats, path| {
                if path == root.path || last.elapsed() >= Duration::from_millis(EVENT_THROTTLE_MS) {
                    observer.on_directory(stats.files,stats.directories,stats.bytes,path.into());
                    last = Instant::now();
                }
            }) => result?,
        };
        if token.is_cancelled() {
            return Err(ffi::CoreError::Cancelled);
        }
        Ok(SpaceReport {
            files: report.usage.files,
            bytes: report.usage.bytes,
            directories: report.usage.directories,
            skipped: report.skipped.count,
            examples: report.skipped.examples,
            entries: report
                .items
                .into_iter()
                .map(|item| SpaceEntry {
                    name: item.name,
                    path: item.path,
                    files: item.usage.files,
                    directories: item.usage.directories,
                    bytes: item.usage.bytes,
                    others: item.others,
                })
                .collect(),
        })
    }

    pub async fn read_chunk(
        &self,
        file: ToolFile,
        expected_size: u64,
        offset: u64,
        length: u32,
        modified: Option<String>,
    ) -> Result<ByteWindow, ffi::CoreError> {
        let state = self.state.upgrade().ok_or(ffi::CoreError::Cancelled)?;
        let token = self.run.token();
        let read = async {
            let local = file.device_id == LOCAL_DEVICE_ID;
            let (io, staged) = if local {
                (
                    remote_ops::endpoint(&state, &file.device_id, &file.path, false)?,
                    false,
                )
            } else {
                let session = state.devices.access(&file.device_id, &file.path)?;
                (session.io.clone(), session.kind == DeviceType::Ohos)
            };
            let entry = remote_ops::required(io.as_ref(), &file.path).await?;
            let changed = || CoreError::Io {
                detail: "File changed during preview".into(),
            };
            if entry.kind != FileKind::File
                || entry.symlink_target.is_some()
                || entry.size != expected_size
                || modified.as_ref().is_some_and(|m| *m != entry.modified_time)
            {
                return Err(changed());
            }
            let chunk = if local {
                fm_hex::local(&file.path, expected_size, offset, length).await?
            } else {
                devices::timed_for(
                    io.read_timeout(),
                    fm_hex::remote(io.as_ref(), &entry, offset, length, staged),
                )
                .await?
            };
            if remote_ops::required(io.as_ref(), &file.path).await? != entry {
                return Err(changed());
            }
            if !local && !Arc::ptr_eq(&io, &state.devices.access(&file.device_id, &file.path)?.io) {
                return Err(changed());
            }
            Ok::<_, CoreError>(ByteWindow {
                offset: chunk.offset,
                data: chunk.data,
                modified: entry.modified_time,
            })
        };
        tokio::select! {
            biased;
            _ = token.cancelled() => Err(ffi::CoreError::Cancelled),
            _ = state.devices.shutdown.cancelled() => Err(ffi::CoreError::Cancelled),
            result = read => result.map_err(Into::into),
        }
    }
}
