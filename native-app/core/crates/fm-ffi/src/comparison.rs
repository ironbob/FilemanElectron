use super::*;
use fm_adapter::Remote;
use model::{CoreError, FileEntry, FileKind};

#[derive(uniffi::Record)]
pub struct ComparedItem {
    pub path: String,
    pub name: String,
    pub kind: ffi::FileKind,
    pub size: u64,
    pub modified: String,
}

impl From<FileEntry> for ComparedItem {
    fn from(value: FileEntry) -> Self {
        Self {
            path: value.path,
            name: value.name,
            kind: value.kind.into(),
            size: value.size,
            modified: value.modified_time,
        }
    }
}

#[derive(uniffi::Record)]
pub struct ComparedPair {
    pub left: Option<ComparedItem>,
    pub right: Option<ComparedItem>,
    pub status: String,
}

fn row(pair: fm_compare::Pair) -> ComparedPair {
    use fm_compare::Status::*;
    let tag = match pair.status {
        OnlyLeft => "onlyLeft",
        OnlyRight => "onlyRight",
        Conflict => "conflict",
        TypeMismatch => "typeMismatch",
        Unscanned => "unscanned",
        Unverified => "unverified",
        LeftNewer => "leftNewer",
        RightNewer => "rightNewer",
        Different => "different",
        Unsupported => "unsupported",
        UnknownTime => "unknownTime",
    };
    ComparedPair {
        left: pair.left.map(Into::into),
        right: pair.right.map(Into::into),
        status: tag.into(),
    }
}

fn changed(path: &str) -> CoreError {
    CoreError::Io {
        detail: format!("File changed. Reload: {path}"),
    }
}

fn connected(state: &RuntimeState, file: &ToolFile, io: &Arc<dyn Remote>) -> Result<(), CoreError> {
    if file.device_id != LOCAL_DEVICE_ID
        && !Arc::ptr_eq(io, &state.devices.access(&file.device_id, &file.path)?.io)
    {
        return Err(changed(&file.path));
    }
    Ok(())
}

async fn children(
    state: &RuntimeState,
    folder: Option<&ToolFile>,
) -> Result<Vec<FileEntry>, CoreError> {
    let Some(folder) = folder else {
        return Ok(vec![]);
    };
    let io = remote_ops::endpoint(state, &folder.device_id, &folder.path, false)?;
    let entry = remote_ops::required(io.as_ref(), &folder.path).await?;
    if entry.kind != FileKind::Dir || entry.symlink_target.is_some() {
        return Err(changed(&folder.path));
    }
    let list = devices::timed(io.list(&folder.path)).await?;
    for item in &list {
        if fm_adapter::remote_child(&folder.path, &item.name)? != item.path {
            return Err(CoreError::Protocol {
                detail: "Invalid child path".into(),
            });
        }
    }
    connected(state, folder, &io)?;
    Ok(list)
}

#[uniffi::export(async_runtime = "tokio")]
impl FileToolRun {
    pub async fn compare_level(
        &self,
        left: Option<ToolFile>,
        right: Option<ToolFile>,
        case_sensitive: bool,
    ) -> Result<Vec<ComparedPair>, ffi::CoreError> {
        let state = self.state.upgrade().ok_or(ffi::CoreError::Cancelled)?;
        let token = self.run.token();
        let read = async {
            let a = children(&state, left.as_ref())
                .await
                .map_err(|e| CoreError::Io {
                    detail: format!("← {} · {e}", left.as_ref().map_or("", |f| &f.path)),
                })?;
            let b = children(&state, right.as_ref())
                .await
                .map_err(|e| CoreError::Io {
                    detail: format!("→ {} · {e}", right.as_ref().map_or("", |f| &f.path)),
                })?;
            tokio::task::spawn_blocking(move || {
                fm_compare::pair(a, b, case_sensitive)
                    .into_iter()
                    .map(row)
                    .collect()
            })
            .await
            .map_err(|_| CoreError::Cancelled)
        };
        tokio::select! {
            biased;
            _=token.cancelled()=>Err(ffi::CoreError::Cancelled),
            _=state.devices.shutdown.cancelled()=>Err(ffi::CoreError::Cancelled),
            result=read=>result.map_err(Into::into),
        }
    }

    pub async fn compare_stat(&self, file: ToolFile) -> Result<ComparedItem, ffi::CoreError> {
        let state = self.state.upgrade().ok_or(ffi::CoreError::Cancelled)?;
        let token = self.run.token();
        let io = remote_ops::endpoint(&state, &file.device_id, &file.path, false)?;
        tokio::select! {
            biased;
            _=token.cancelled()=>Err(ffi::CoreError::Cancelled),
            _=state.devices.shutdown.cancelled()=>Err(ffi::CoreError::Cancelled),
            result=remote_ops::required(io.as_ref(),&file.path)=>{
                let item=result?;
                connected(&state,&file,&io)?;
                Ok(item.into())
            }
        }
    }

    pub async fn verify_pair(
        &self,
        files: Vec<ToolFile>,
        sizes: Vec<u64>,
        modified: Vec<String>,
        observer: Box<dyn ChecksumObserver>,
    ) -> Result<bool, ffi::CoreError> {
        let state = self.state.upgrade().ok_or(ffi::CoreError::Cancelled)?;
        let token = self.run.token();
        let read = async {
            if files.len() != 2 || sizes.len() != 2 || modified.len() != 2 {
                return Err(CoreError::Protocol {
                    detail: "Expected two files".into(),
                });
            }
            let mut sources = Vec::new();
            for (i, file) in files.iter().enumerate() {
                let io = remote_ops::endpoint(&state, &file.device_id, &file.path, false)?;
                let entry = remote_ops::required(io.as_ref(), &file.path).await?;
                if entry.kind != FileKind::File
                    || entry.symlink_target.is_some()
                    || entry.size != sizes[i]
                    || entry.modified_time != modified[i]
                {
                    return Err(changed(&file.path));
                }
                if file.device_id != LOCAL_DEVICE_ID
                    && state.devices.access(&file.device_id, &file.path)?.kind
                        == model::DeviceType::Ohos
                    && entry.size > 32 * 1024 * 1024
                {
                    return Err(CoreError::FileTooLarge {
                        max_bytes: 32 * 1024 * 1024,
                    });
                }
                sources.push((io, entry));
            }
            let mut hashes = Vec::new();
            for (i, (io, e)) in sources.iter().enumerate() {
                let mut last = Instant::now();
                observer.on_bytes(i as u32, 0, e.size);
                let hash =
                    fm_search::checksum(io.as_ref(), e, model::ChecksumAlgo::Sha256, token, |n| {
                        if n == e.size || last.elapsed() >= Duration::from_millis(EVENT_THROTTLE_MS)
                        {
                            observer.on_bytes(i as u32, n, e.size);
                            last = Instant::now();
                        }
                    })
                    .await?;
                hashes.push(hash);
            }
            for ((io, e), file) in sources.iter().zip(&files) {
                if remote_ops::required(io.as_ref(), &file.path).await? != *e {
                    return Err(changed(&file.path));
                }
                connected(&state, file, io)?;
            }
            Ok(hashes[0] == hashes[1])
        };
        tokio::select! {
            biased;
            _=token.cancelled()=>Err(ffi::CoreError::Cancelled),
            _=state.devices.shutdown.cancelled()=>Err(ffi::CoreError::Cancelled),
            result=read=>result.map_err(Into::into),
        }
    }
}

#[derive(uniffi::Record)]
pub struct InlineChange {
    pub line: u32,
    pub start: u32,
    pub end: u32,
    pub other_start: u32,
    pub other_end: u32,
}

#[derive(uniffi::Record)]
pub struct DiffBlock {
    pub left: u32,
    pub right: u32,
    pub removed: u32,
    pub inserted: u32,
    pub spans: Vec<InlineChange>,
}

#[uniffi::export]
pub fn compute_file_diff(
    left: String,
    right: String,
    trim: bool,
) -> Result<Vec<DiffBlock>, ffi::CoreError> {
    Ok(fm_compare::diff(&left, &right, trim)?
        .into_iter()
        .map(|d| DiffBlock {
            left: d.left,
            right: d.right,
            removed: d.removed,
            inserted: d.inserted,
            spans: d
                .spans
                .into_iter()
                .map(|s| InlineChange {
                    line: s.line,
                    start: s.start,
                    end: s.end,
                    other_start: s.other_start,
                    other_end: s.other_end,
                })
                .collect(),
        })
        .collect())
}
