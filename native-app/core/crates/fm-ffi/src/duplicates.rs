//! Only IDs into an immutable scan can be selected for cleanup. No paths,
//! hashes or choice of operation are accepted from the presentation layer.
use super::*;
use fm_adapter::Remote;
use fm_model::{ChecksumAlgo, CoreError, FileKind};
use fm_search::{DuplicateReport, DuplicateStage};
use std::{
    collections::{HashMap, HashSet},
    path::Path,
    sync::Weak,
};

#[derive(uniffi::Enum)]
pub enum ScanStage {
    Scan,
    Prefix,
    Full,
}

#[uniffi::export(callback_interface)]
pub trait DuplicateObserver: Send + Sync {
    fn on_scan(&self, stage: ScanStage, files: u64, candidates: u64, processed: u64, path: String);
}

#[derive(uniffi::Record)]
pub struct DuplicateMember {
    pub id: u64,
    pub path: String,
    pub modified: String,
}

#[derive(uniffi::Record)]
pub struct DuplicateSet {
    pub hash: String,
    pub size: u64,
    pub files: Vec<DuplicateMember>,
}

#[derive(uniffi::Record)]
pub struct DuplicateSummary {
    pub groups: Vec<DuplicateSet>,
    pub total_groups: u64,
    pub redundant_bytes: u64,
    pub files: u64,
    pub skipped: u64,
    pub examples: Vec<String>,
}

#[derive(uniffi::Object)]
pub struct DuplicateScan {
    state: Weak<RuntimeState>,
    root: ToolFile,
    io: Weak<dyn Remote>,
    report: Arc<DuplicateReport>,
}

#[uniffi::export(async_runtime = "tokio")]
impl FileToolRun {
    pub async fn find_duplicates(
        &self,
        root: ToolFile,
        min_size: u64,
        observer: Box<dyn DuplicateObserver>,
    ) -> Result<Arc<DuplicateScan>, ffi::CoreError> {
        let state = self.state.upgrade().ok_or(ffi::CoreError::Cancelled)?;
        let token = self.run.token();
        let io = remote_ops::endpoint(&state, &root.device_id, &root.path, false)?;
        let mut last = Instant::now();
        let mut previous = None;
        let report = tokio::select! {
            biased;
            _ = token.cancelled() => return Err(ffi::CoreError::Cancelled),
            _ = state.devices.shutdown.cancelled() => return Err(ffi::CoreError::Cancelled),
            result = fm_search::duplicates(io.as_ref(),&root.path,min_size,token,|p,path| {
                if previous != Some(p.stage) || last.elapsed() >= Duration::from_millis(EVENT_THROTTLE_MS) {
                    let stage = match p.stage {
                        DuplicateStage::Scan => ScanStage::Scan,
                        DuplicateStage::Prefix => ScanStage::Prefix,
                        DuplicateStage::Full => ScanStage::Full,
                    };
                    observer.on_scan(stage,p.files,p.candidates,p.processed,path.into());
                    last = Instant::now();
                    previous = Some(p.stage);
                }
            }) => result?,
        };
        if token.is_cancelled() {
            return Err(ffi::CoreError::Cancelled);
        }
        Ok(Arc::new(DuplicateScan {
            state: self.state.clone(),
            root,
            io: Arc::downgrade(&io),
            report: Arc::new(report),
        }))
    }
}

fn invalid() -> CoreError {
    CoreError::Protocol {
        detail: "Select existing copies and keep at least one file per group".into(),
    }
}

#[uniffi::export]
impl DuplicateScan {
    pub fn summary(&self) -> DuplicateSummary {
        let mut next = 0;
        let groups = self
            .report
            .groups
            .iter()
            .map(|g| DuplicateSet {
                hash: g.hash.clone(),
                size: g.size,
                files: g
                    .files
                    .iter()
                    .map(|file| {
                        let id = next;
                        next += 1;
                        DuplicateMember {
                            id,
                            path: file.path.clone(),
                            modified: file.modified.clone(),
                        }
                    })
                    .collect(),
            })
            .collect();
        DuplicateSummary {
            groups,
            total_groups: self.report.group_count as u64,
            redundant_bytes: self.report.redundant_bytes,
            files: self.report.files,
            skipped: self.report.skipped.count,
            examples: self.report.skipped.examples.clone(),
        }
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl DuplicateScan {
    pub async fn enqueue_cleanup(
        &self,
        selected: Vec<u64>,
        permanent: bool,
    ) -> Result<String, ffi::CoreError> {
        let state = self.state.upgrade().ok_or(ffi::CoreError::Cancelled)?;
        let local = self.root.device_id == LOCAL_DEVICE_ID;
        if (local && permanent) || selected.is_empty() {
            return Err(invalid().into());
        }
        let mut chosen: HashSet<_> = selected.iter().copied().collect();
        if selected.len() != chosen.len() {
            return Err(invalid().into());
        }
        let mut paths = Vec::new();
        let mut checks = HashMap::new();
        let mut offset = 0u64;
        for (group_index, group) in self.report.groups.iter().enumerate() {
            let keeper = (0..group.files.len())
                .find(|i| !chosen.contains(&(offset + *i as u64)))
                .ok_or_else(invalid)?;
            for (file_index, file) in group.files.iter().enumerate() {
                if chosen.remove(&(offset + file_index as u64)) {
                    paths.push(file.path.clone());
                    checks.insert(file.path.clone(), (group_index, file_index, keeper));
                }
            }
            offset += group.files.len() as u64;
        }
        if !chosen.is_empty() || paths.len() != checks.len() {
            return Err(invalid().into());
        }
        // Retaining a result tab must not keep a disconnected transport or
        // its credentials alive. The remote must be the same live connection.
        let io = if local {
            tools::reader(&state, &self.root)?
        } else {
            self.io.upgrade().ok_or_else(|| CoreError::DeviceOffline {
                device_id: self.root.device_id.clone(),
            })?
        };
        let cleanup = Arc::new(Cleanup {
            io,
            root: self.root.path.clone(),
            report: self.report.clone(),
            checks,
        });
        operations::enqueue_inner(
            state,
            CreateTaskParams {
                op_type: if !permanent {
                    ffi::FileOperationType::Recycle
                } else {
                    ffi::FileOperationType::Delete
                },
                source_device_id: self.root.device_id.clone(),
                target_device_id: self.root.device_id.clone(),
                source_paths: paths,
                destination: None,
                name: None,
                conflict: ffi::ConflictStrategy::Skip,
                rename_names: vec![],
                video: None,
            },
            None,
            Some(cleanup),
        )
        .await
    }
}

pub(super) struct Cleanup {
    io: Arc<dyn Remote>,
    root: String,
    report: Arc<DuplicateReport>,
    checks: HashMap<String, (usize, usize, usize)>,
}

impl Cleanup {
    pub fn check_connection(
        &self,
        state: &RuntimeState,
        id: &str,
        path: &str,
    ) -> Result<(), CoreError> {
        if !Arc::ptr_eq(&self.io, &state.devices.access(id, path)?.io) {
            return Err(CoreError::DeviceOffline {
                device_id: id.into(),
            });
        }
        Ok(())
    }

    /// Run on the serial file queue immediately before each mutation. A
    /// surviving file must still have the same content, even after a pause.
    pub async fn check(&self, path: &str, token: &CancellationToken) -> Result<(), CoreError> {
        let &(g, candidate, keeper) = self.checks.get(path).ok_or_else(invalid)?;
        let group = &self.report.groups[g];
        let changed = || CoreError::Io {
            detail: format!("Duplicate set changed: {path}"),
        };
        let io = self.io.as_ref();
        let verify = async {
            let mut before = Vec::new();
            for index in [keeper, candidate] {
                let file = &group.files[index];
                let relative = Path::new(&file.path)
                    .strip_prefix(&self.root)
                    .map_err(|_| invalid())?;
                let mut parent = Path::new(&self.root).to_path_buf();
                for component in relative.components() {
                    let dir =
                        remote_ops::required(io, parent.to_str().ok_or_else(invalid)?).await?;
                    if dir.kind != FileKind::Dir || dir.symlink_target.is_some() {
                        return Err(changed());
                    }
                    parent.push(component);
                }
                let entry = remote_ops::required(io, &file.path).await?;
                if entry.kind != FileKind::File
                    || entry.path != file.path
                    || entry.size != group.size
                    || entry.modified_time != file.modified
                    || entry.symlink_target.is_some()
                    || fm_search::checksum(io, &entry, ChecksumAlgo::Sha256, token, |_| {}).await?
                        != group.hash
                {
                    return Err(changed());
                }
                before.push(entry);
            }
            for entry in before {
                if remote_ops::required(io, &entry.path).await? != entry {
                    return Err(changed());
                }
            }
            if token.is_cancelled() {
                return Err(CoreError::Cancelled);
            }
            Ok(())
        };
        tokio::select! {
            biased;
            _ = token.cancelled() => Err(CoreError::Cancelled),
            result = verify => result,
        }
    }
}
