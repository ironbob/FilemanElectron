use super::*;
mod images;
pub use images::*;
mod review;
use fm_transfer::local::{identify_sources, SourceIdentity};
use model::{FileOperationStatus as Status, FileOperationType as Op, FileTaskSnapshot};
pub use review::*;
use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;
use tokio::sync::{mpsc, watch, Notify};

#[derive(Debug, Clone, uniffi::Record)]
pub struct VideoConvertSpec {
    pub quality: String,
    pub resolution: String,
    pub suffix: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CreateTaskParams {
    pub video: Option<VideoConvertSpec>,
    pub op_type: ffi::FileOperationType,
    pub source_device_id: String,
    pub target_device_id: String,
    pub source_paths: Vec<String>,
    pub destination: Option<String>,
    pub name: Option<String>,
    pub conflict: ffi::ConflictStrategy,
    pub rename_names: Vec<String>,
}

struct Job {
    cleanup: Option<Arc<duplicates::Cleanup>>,
    remote: Option<remote_ops::Route>,
    id: String,
    identities: Vec<SourceIdentity>,
    destinations: Vec<String>,
    undo_id: Option<String>,
    install: Option<install::Plan>,
    images: Option<images::Batch>,
    video: Option<fm_transfer::video::Plan>,
    archive_name: Option<String>,
    archive_password: Option<String>,
    strategy: model::ConflictStrategy,
    token: CancellationToken,
}

#[derive(Clone)]
struct RemoteUndo {
    device: String,
    connection: std::sync::Weak<dyn fm_adapter::Remote>,
    entries: Vec<model::FileEntry>,
}

#[derive(Clone)]
struct Undo {
    remote: Option<RemoteUndo>,
    id: String,
    sources: Vec<String>,
    destinations: Vec<String>,
    identities: Vec<SourceIdentity>,
}

pub(super) struct Queue {
    undo: Mutex<VecDeque<Undo>>,
    retries: Mutex<HashMap<String, Retry>>,
    sender: mpsc::UnboundedSender<Job>,
    paused: watch::Sender<bool>,
    finished: Notify,
}

impl Queue {
    pub(super) fn cancel(&self, state: &RuntimeState, id: &str) -> bool {
        if let Some(task) = state.registry.cancel_pending(id) {
            state.listener.on_task_batch_updated(vec![(&task).into()]);
            self.finished.notify_waiters();
            return true;
        }
        state.registry.cancel(id)
    }

    pub(super) fn new(state: std::sync::Weak<RuntimeState>) -> Self {
        let (sender, mut receiver) = mpsc::unbounded_channel::<Job>();
        let (paused, mut pause_rx) = watch::channel(false);
        tokio::spawn(async move {
            while let Some(job) = receiver.recv().await {
                let Some(state) = state.upgrade() else { break };
                tokio::select! {
                    _ = job.token.cancelled() => {},
                    _ = pause_rx.wait_for(|p| !*p) => {},
                }
                let Some(task) = state.registry.claim(&job.id) else {
                    continue;
                };
                let running = task.clone();
                let worker = state.clone();
                if let Err(err) =
                    tokio::task::spawn_blocking(move || execute(worker, job, running)).await
                {
                    let mut failed = task;
                    failed.status = Status::Failed;
                    failed.completed_at = Some(model::unix_now());
                    failed.error = Some(err.to_string());
                    publish(&state, &failed);
                }
                state.queue.finished.notify_waiters();
            }
        });
        Self {
            sender,
            undo: Mutex::default(),
            retries: Mutex::default(),
            paused,
            finished: Notify::new(),
        }
    }
}

pub(super) fn publish(state: &RuntimeState, task: &FileTaskSnapshot) {
    state.registry.upsert_snapshot(task.clone());
    state.listener.on_task_batch_updated(vec![task.into()]);
}

fn execute(state: Arc<RuntimeState>, job: Job, mut task: FileTaskSnapshot) {
    if let Some(plan) = job.images {
        let result = plan.run(&state, &mut task, &job.identities, &job.token);
        finish(&state, task, result);
        return;
    }
    if let Some(plan) = job.install {
        let result =
            tokio::runtime::Handle::current().block_on(plan.run(&state, &mut task, &job.token));
        finish(&state, task, result);
        return;
    }
    if let Some(route) = job.remote {
        if task.op_type == Op::Archive {
            publish(&state, &task);
            let result = tokio::runtime::Handle::current().block_on(route.archive(
                &state,
                &mut task,
                job.archive_name.as_deref(),
                job.archive_password.as_deref(),
                &job.token,
            ));
            finish(&state, task, result);
            return;
        }
        let mut reverse = Vec::new();
        publish(&state, &task);
        let result = tokio::runtime::Handle::current().block_on(route.run(
            &state,
            &mut task,
            job.strategy,
            &job.token,
            job.cleanup.as_deref(),
            &mut reverse,
        ));
        if let Some(id) = job.undo_id {
            let mut undo = state.queue.undo.lock().unwrap();
            if let Some(step) = undo.back_mut().filter(|step| step.id == id) {
                let count = task.progress.item_results.len();
                step.sources.drain(..count);
                step.destinations.drain(..count);
                if let Some(remote) = step.remote.as_mut() {
                    remote.entries.drain(..count);
                }
                if step.sources.is_empty() {
                    undo.pop_back();
                }
            }
        } else if !reverse.is_empty() {
            let (entries, destinations): (Vec<_>, Vec<_>) = reverse.into_iter().rev().unzip();
            let sources = entries.iter().map(|file| file.path.clone()).collect();
            let mut undo = state.queue.undo.lock().unwrap();
            if undo.len() >= 50 {
                undo.pop_front();
            }
            undo.push_back(Undo {
                id: task.id.clone(),
                sources,
                destinations,
                identities: vec![],
                remote: Some(RemoteUndo {
                    device: route.from.clone(),
                    connection: Arc::downgrade(&route.source),
                    entries,
                }),
            });
        }
        if matches!(
            task.op_type,
            Op::Rename | Op::BatchRename | Op::Move | Op::Delete | Op::Recycle | Op::Restore
        ) {
            for item in &task.progress.item_results {
                if item.status != "completed" {
                    continue;
                }
                let next = if route.from == route.to {
                    item.target_path.as_deref()
                } else {
                    None
                };
                if next == Some(item.source_path.as_str()) {
                    continue;
                }
                if let Err(e) = state.storage.relocate(&route.from, &item.source_path, next) {
                    task.error = Some(e.to_string());
                }
            }
        }
        finish(&state, task, result);
        return;
    }
    let Job {
        identities,
        destinations,
        undo_id,
        video,
        archive_name,
        archive_password,
        token,
        strategy,
        ..
    } = job;
    publish(&state, &task);
    let result = if let Some(plan) = video {
        tokio::runtime::Handle::current()
            .block_on(plan.run(&mut task, &identities, &token, |t| publish(&state, t)))
    } else if task.op_type == Op::Archive {
        let sources: Vec<_> = task
            .source_paths
            .iter()
            .map(|path| model::parse_zip_virtual_path(path).0)
            .collect();
        match identify_sources(Op::Archive, &sources) {
            Ok(current) if current == identities => state.archives.run(
                &mut task,
                archive_name.as_deref(),
                archive_password.as_deref(),
                &token,
                |task| publish(&state, task),
            ),
            Ok(_) => Err(model::CoreError::Io {
                detail: "Archive source changed while queued".into(),
            }),
            Err(e) => Err(e),
        }
    } else {
        fm_transfer::local::run(
            &mut task,
            strategy,
            &identities,
            &destinations,
            &token,
            |path| {
                if let Some(cleanup) = &job.cleanup {
                    tokio::runtime::Handle::current().block_on(cleanup.check(&path, &token))?;
                }
                state
                    .host_bridge
                    .move_to_os_trash(path)
                    .map_err(|err| model::CoreError::Io {
                        detail: err.to_string(),
                    })
            },
            |task| publish(&state, task),
        )
    };
    if matches!(
        task.op_type,
        Op::Rename | Op::BatchRename | Op::Move | Op::Recycle | Op::Restore | Op::Delete
    ) {
        for item in &task.progress.item_results {
            if item.status == "completed" {
                if let Err(e) = state.storage.relocate(
                    LOCAL_DEVICE_ID,
                    &item.source_path,
                    item.target_path.as_deref(),
                ) {
                    task.error = Some(e.to_string());
                }
            }
        }
    }
    if let Some(id) = undo_id {
        let mut undo = state.queue.undo.lock().unwrap();
        if let Some(step) = undo.back_mut().filter(|step| step.id == id) {
            let count = task.progress.item_results.len();
            step.sources.drain(..count);
            step.destinations.drain(..count);
            step.identities.drain(..count);
            if step.sources.is_empty() {
                undo.pop_back();
            }
        }
    } else if matches!(
        task.op_type,
        Op::Rename | Op::BatchRename | Op::Move | Op::Recycle
    ) && strategy != model::ConflictStrategy::Overwrite
    {
        // Only reverse committed items. Keep the identity of every destination
        // so a subsequent file under the same name cannot be moved by Undo.
        let (sources, destinations): (Vec<_>, Vec<_>) = task
            .progress
            .item_results
            .iter()
            .rev()
            .filter(|item| item.status == "completed")
            .filter_map(|item| Some((item.target_path.clone()?, item.source_path.clone())))
            .unzip();
        if !sources.is_empty() {
            if let Ok(identities) = identify_sources(Op::Restore, &sources) {
                let mut undo = state.queue.undo.lock().unwrap();
                if undo.len() >= 50 {
                    undo.pop_front();
                }
                undo.push_back(Undo {
                    remote: None,
                    id: task.id.clone(),
                    sources,
                    destinations,
                    identities,
                });
            }
        }
    }
    finish(&state, task, result)
}

fn finish(state: &RuntimeState, mut task: FileTaskSnapshot, result: Result<(), model::CoreError>) {
    task.completed_at = Some(model::unix_now());
    task.progress.speed = 0.;
    task.status = match result {
        Ok(()) => Status::Completed,
        Err(model::CoreError::Cancelled) => Status::Cancelled,
        Err(error) => {
            let detail = error.to_string();
            // These workers stop at the first error. Preserve the exact source
            // for the drawer even if a child file was being streamed.
            if matches!(
                task.op_type,
                Op::Copy | Op::Move | Op::Rename | Op::BatchRename | Op::Delete
                    | Op::Recycle | Op::Restore | Op::Mkdir | Op::Touch
            ) {
                let failed_source = task.progress.current_file_index.checked_sub(1)
                    .and_then(|i| task.source_paths.get(i as usize));
                if let Some(source) = failed_source.filter(|path| {
                    !task.progress.item_results.iter().any(|item| &item.source_path == *path)
                }) {
                    task.progress.item_results.push(model::FileOperationItemResult {
                        source_path: source.clone(),
                        target_path: None,
                        status: "failed".into(),
                        error: Some(detail.clone()),
                        bytes_processed: None,
                    });
                }
            }
            task.error = Some(detail);
            Status::Failed
        }
    };
    if task.status == Status::Completed {
        let mut retries = state.queue.retries.lock().unwrap();
        let repeatable = matches!(
            task.op_type,
            Op::Copy
                | Op::ImageConvert
                | Op::VideoConvert
                | Op::Archive
                | Op::AppInstall
                | Op::Touch
                | Op::Mkdir
        );
        if !repeatable
            || retries
                .get(&task.id)
                .is_some_and(|r| r.strategy == model::ConflictStrategy::Overwrite)
        {
            retries.remove(&task.id);
        }
    }
    publish(state, &task);
}

/// Keep the archive member as the source in history. Bind the destination
/// session before enqueueing, and stage only the selected member for upload.
#[uniffi::export(async_runtime = "tokio")]
pub async fn copy_archive_member(
    path: String,
    target_device_id: String,
    directory: String,
) -> Result<String, ffi::CoreError> {
    let (archive, member) = model::parse_zip_virtual_path(&path);
    let name = member.rsplit('/').next().unwrap_or_default().to_owned();
    if !devices::valid_path(&archive)
        || !devices::valid_path(&directory)
        || !member.split('/').all(fm_transfer::local::valid_leaf)
        || member.contains("::")
    {
        return Err(ffi::CoreError::Protocol {
            detail: "Invalid archive member destination".into(),
        });
    }
    if target_device_id == LOCAL_DEVICE_ID {
        let destination = std::path::Path::new(&directory).join(&name);
        return export_for_file_promise(
            LOCAL_DEVICE_ID.into(),
            path,
            destination.to_string_lossy().into_owned(),
        )
        .await;
    }
    let state = runtime()?;
    let _guard = state.devices.edit.lock().await;
    let mut route = remote_ops::prepare(
        &state,
        Op::Copy,
        LOCAL_DEVICE_ID.into(),
        target_device_id,
        &[archive],
        Some(&directory),
    )
    .await?;
    route.promised_name = Some(name.clone());
    submit(
        &state,
        Op::Archive,
        Some(directory),
        model::ConflictStrategy::Skip,
        PreparedPaths {
            cleanup: None,
            remote: Some(route),
            paths: vec![path],
            identities: vec![],
            destinations: vec![],
            undo_id: None,
            install: None,
            images: None,
            video: None,
            archive_name: Some(name),
            archive_password: None,
        },
    )
}

/// Queue a single promised item at the exact local URL requested by AppKit.
/// Local filesystem items use plain file URLs and never pass through this API.
#[uniffi::export(async_runtime = "tokio")]
pub async fn export_for_file_promise(
    device_id: String,
    path: String,
    destination: String,
) -> Result<String, ffi::CoreError> {
    let state = runtime()?;
    let invalid = || ffi::CoreError::Protocol {
        detail: "Invalid promised file path".into(),
    };
    if !devices::valid_path(&destination) || destination == "/" {
        return Err(invalid());
    }
    let (parent, name) = destination.rsplit_once('/').ok_or_else(invalid)?;
    let parent = if parent.is_empty() { "/" } else { parent }.to_owned();
    let mut prepared = PreparedPaths {
        cleanup: None,
        paths: vec![path.clone()],
        identities: vec![],
        destinations: vec![],
        undo_id: None,
        install: None,
        images: None,
        video: None,
        archive_name: None,
        archive_password: None,
        remote: None,
    };
    if device_id == LOCAL_DEVICE_ID {
        let (archive, member) = model::parse_zip_virtual_path(&path);
        if !devices::valid_path(&archive) || member.is_empty() {
            return Err(invalid());
        }
        prepared.identities =
            metadata::blocking(move || identify_sources(Op::Archive, &[archive])).await?;
        prepared.archive_name = Some(name.to_owned());
        return submit(
            &state,
            Op::Archive,
            Some(parent),
            model::ConflictStrategy::Skip,
            prepared,
        );
    }
    let _guard = state.devices.edit.lock().await;
    let mut route = remote_ops::prepare(
        &state,
        Op::Copy,
        device_id,
        LOCAL_DEVICE_ID.into(),
        &prepared.paths,
        Some(&parent),
    )
    .await?;
    route.promised_name = Some(name.to_owned());
    prepared.remote = Some(route);
    submit(
        &state,
        Op::Copy,
        Some(parent),
        model::ConflictStrategy::Skip,
        prepared,
    )
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn enqueue_task(
    params: CreateTaskParams,
    archive_password: Option<String>,
) -> Result<String, ffi::CoreError> {
    enqueue_inner(runtime()?, params, archive_password, None).await
}

pub(super) async fn enqueue_inner(
    state: Arc<RuntimeState>,
    params: CreateTaskParams,
    archive_password: Option<String>,
    cleanup: Option<Arc<duplicates::Cleanup>>,
) -> Result<String, ffi::CoreError> {
    let local =
        params.source_device_id == LOCAL_DEVICE_ID && params.target_device_id == LOCAL_DEVICE_ID;
    let op: Op = params.op_type.into();
    let mut paths = params.source_paths;
    let mut target = params.destination;
    let invalid = || ffi::CoreError::Protocol {
        detail: "Invalid operation path or name".into(),
    };
    if paths.iter().any(|path| model::is_zip_virtual_path(path))
        || target.as_deref().is_some_and(model::is_zip_virtual_path)
    {
        return Err(ffi::CoreError::ReadOnlyPath {
            path: target.unwrap_or_default(),
        });
    }
    if archive_password.is_some() && (op != Op::Archive || (local && params.name.is_none())) {
        return Err(invalid());
    }
    if matches!(op, Op::AppInstall | Op::ImageConvert) {
        return Err(invalid());
    }
    let video = match (op, params.video) {
        (Op::VideoConvert, Some(spec))
            if local && target.is_some() && params.conflict == ffi::ConflictStrategy::Rename =>
        {
            let binary = state
                .host_bridge
                .resolve_bundled_tool(ffi::BundledTool::Ffmpeg)
                .ok_or_else(|| ffi::CoreError::ToolMissing {
                    tool_name: "ffmpeg".into(),
                })?;
            let directory = target.clone().ok_or_else(invalid)?;
            Some(
                metadata::blocking(move || {
                    fm_transfer::video::Plan::new(
                        binary,
                        directory,
                        &spec.quality,
                        &spec.resolution,
                        spec.suffix,
                    )
                })
                .await?,
            )
        }
        (Op::VideoConvert, _) | (_, Some(_)) => return Err(invalid()),
        _ => None,
    };
    let archive_name = if op == Op::Archive {
        params.name.clone()
    } else {
        None
    };
    if matches!(op, Op::Mkdir | Op::Touch | Op::Rename) {
        let name = params
            .name
            .filter(|name| fm_transfer::local::valid_leaf(name))
            .ok_or_else(invalid)?;
        let dir = if op == Op::Rename {
            if paths.len() != 1 {
                return Err(invalid());
            }
            std::path::Path::new(&paths[0]).parent()
        } else {
            target.as_deref().map(std::path::Path::new)
        }
        .ok_or_else(invalid)?;
        let path = dir.join(name).to_str().ok_or_else(invalid)?.to_owned();
        if op == Op::Rename {
            target = Some(path);
        } else {
            paths = vec![path];
        }
    }
    if paths.is_empty() {
        return Err(invalid());
    }
    if !local {
        if op == Op::Restore {
            return Err(invalid());
        }
        // Prevent disconnect or account changes between validation and registration.
        let _guard = state.devices.edit.lock().await;
        if let Some(checks) = &cleanup {
            checks.check_connection(&state, &params.source_device_id, &paths[0])?;
        }
        let mut route = remote_ops::prepare(
            &state,
            op,
            params.source_device_id,
            params.target_device_id,
            &paths,
            target.as_deref(),
        )
        .await?;
        if op == Op::Archive {
            let directory = target.as_deref().ok_or_else(invalid)?;
            remote_ops::endpoint(&state, &route.to, directory, false)?;
            if let Some(name) = archive_name.as_deref() {
                if !fm_transfer::local::valid_leaf(name) || !name.to_lowercase().ends_with(".zip") {
                    return Err(invalid());
                }
            } else if paths.len() != 1 || !paths[0].to_lowercase().ends_with(".zip") {
                return Err(invalid());
            }
        }
        if op == Op::BatchRename {
            route.rename_targets =
                remote_ops::rename_plan(&state, &route.from, &paths, &params.rename_names)
                    .await?
                    .into_iter()
                    .collect::<Option<Vec<_>>>()
                    .ok_or_else(|| ffi::CoreError::Protocol {
                        detail: "Conflicting rename targets".into(),
                    })?;
        }
        return submit(
            &state,
            op,
            target,
            params.conflict.into(),
            PreparedPaths {
                cleanup,
                paths,
                identities: vec![],
                destinations: vec![],
                undo_id: None,
                install: None,
                images: None,
                video: None,
                archive_name,
                archive_password,
                remote: Some(route),
            },
        );
    }
    let replacing = if matches!(op, Op::Copy | Op::Move)
        && matches!(params.conflict, ffi::ConflictStrategy::Overwrite)
    {
        Some(target.clone().ok_or_else(invalid)?)
    } else {
        None
    };
    let (paths, identities) = tokio::task::spawn_blocking(move || {
        if op == Op::VideoConvert {
            fm_transfer::video::validate_sources(&paths)?;
        }
        let mut identities = fm_transfer::local::identify_sources(op, &paths)?;
        if let Some(parent) = replacing {
            identities.extend(fm_transfer::local::overwrite_identities(&paths, &parent)?);
        }
        Ok::<_, model::CoreError>((paths, identities))
    })
    .await
    .map_err(|err| ffi::CoreError::Io {
        detail: err.to_string(),
    })??;
    let destinations = if op == Op::BatchRename {
        if paths.len() != params.rename_names.len() {
            return Err(invalid());
        }
        params.rename_names
    } else {
        Vec::new()
    };
    submit(
        &state,
        op,
        target,
        params.conflict.into(),
        PreparedPaths {
            cleanup,
            remote: None,
            paths,
            identities,
            destinations,
            undo_id: None,
            install: None,
            images: None,
            video,
            archive_name,
            archive_password,
        },
    )
}

#[derive(Clone)]
struct Retry {
    requires_password: bool,
    route: Option<remote_ops::Replay>,
    strategy: model::ConflictStrategy,
    prepared: PreparedPaths,
}

#[derive(Clone)]
struct PreparedPaths {
    cleanup: Option<Arc<duplicates::Cleanup>>,
    remote: Option<remote_ops::Route>,
    paths: Vec<String>,
    identities: Vec<SourceIdentity>,
    destinations: Vec<String>,
    undo_id: Option<String>,
    install: Option<install::Plan>,
    images: Option<images::Batch>,
    video: Option<fm_transfer::video::Plan>,
    archive_name: Option<String>,
    archive_password: Option<String>,
}

fn submit(
    state: &RuntimeState,
    op: Op,
    target: Option<String>,
    strategy: model::ConflictStrategy,
    prepared: PreparedPaths,
) -> Result<String, ffi::CoreError> {
    let retry = if prepared.cleanup.is_none()
        && prepared.undo_id.is_none()
        && prepared
            .remote
            .as_ref()
            .is_none_or(|r| r.promised_name.is_none())
        && !prepared.paths.iter().any(|p| model::is_zip_virtual_path(p))
        && !matches!(op, Op::Restore | Op::Delete)
    {
        let mut saved = prepared.clone();
        let route = saved.remote.take().map(|r| r.replay(state)).transpose()?;
        // Store only the prompt requirement. The password belongs to this run alone.
        let requires_password = saved.archive_password.take().is_some();
        Some(Retry {
            strategy,
            prepared: saved,
            route,
            requires_password,
        })
    } else {
        None
    };
    let PreparedPaths {
        cleanup,
        remote,
        paths,
        identities,
        destinations,
        undo_id,
        install,
        images,
        video,
        archive_name,
        archive_password,
    } = prepared;
    let source = install
        .as_ref()
        .map(|p| p.source.clone())
        .or_else(|| remote.as_ref().map(|r| r.from.clone()))
        .unwrap_or_else(|| LOCAL_DEVICE_ID.into());
    let destination = install
        .as_ref()
        .map(install::Plan::destination)
        .or_else(|| remote.as_ref().map(|r| r.to.clone()))
        .unwrap_or_else(|| LOCAL_DEVICE_ID.into());
    let mut progress = fm_transfer::local::empty_progress(paths.len());
    progress.current_file = std::path::Path::new(&paths[0])
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_default();
    let id = uuid::Uuid::new_v4().to_string();
    let task = FileTaskSnapshot {
        id: id.clone(),
        op_type: op,
        status: Status::Pending,
        progress,
        source_device_id: Some(source),
        target_device_id: Some(destination),
        target_path: target,
        source_paths: paths,
        created_at: model::unix_now(),
        started_at: None,
        completed_at: None,
        error: None,
    };
    let token = state.registry.register(task.clone());
    if let Some(value) = retry {
        let mut retries = state.queue.retries.lock().unwrap();
        retries.insert(id.clone(), value);
        if retries.len() > 100 {
            retries.retain(|key, _| state.registry.visible(key));
        }
    }
    state.listener.on_task_batch_updated(vec![(&task).into()]);
    state
        .queue
        .sender
        .send(Job {
            cleanup,
            remote,
            id: id.clone(),
            identities,
            token,
            strategy,
            destinations,
            undo_id,
            install,
            images,
            video,
            archive_name,
            archive_password,
        })
        .map_err(|_| ffi::CoreError::Cancelled)?;
    Ok(id)
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn wait_task(task_id: String) -> Result<ffi::FileTaskSnapshot, ffi::CoreError> {
    let state = runtime()?;
    loop {
        let completion = state.queue.finished.notified();
        let task = state
            .registry
            .result(&task_id)
            .ok_or_else(|| ffi::CoreError::NotFound {
                path: task_id.clone(),
            })?;
        if !matches!(task.status, Status::Running | Status::Pending) {
            return Ok((&task).into());
        }
        completion.await;
    }
}

#[uniffi::export]
pub fn can_retry(task_id: String) -> bool {
    runtime().is_ok_and(|state| {
        state.queue.retries.lock().unwrap().contains_key(&task_id)
            && state.registry.visible(&task_id)
    })
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn retry_task(task_id: String) -> Result<String, ffi::CoreError> {
    replay_task(task_id, None).await
}

#[uniffi::export]
pub fn retry_requires_password(task_id: String) -> bool {
    runtime().is_ok_and(|state| {
        state
            .queue
            .retries
            .lock()
            .unwrap()
            .get(&task_id)
            .is_some_and(|r| r.requires_password)
    })
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn retry_archive_with_password(
    task_id: String,
    password: String,
) -> Result<String, ffi::CoreError> {
    replay_task(task_id, Some(password)).await
}

async fn available_creation_path(
    state: &RuntimeState,
    device: &str,
    path: &str,
    directory: bool,
) -> Result<String, model::CoreError> {
    let io = remote_ops::endpoint(state, device, path, true)?;
    let original = std::path::Path::new(path);
    let suffix = if directory {
        None
    } else {
        original.extension().and_then(|s| s.to_str())
    };
    let base = suffix
        .and_then(|s| path.strip_suffix(&format!(".{s}")))
        .unwrap_or(path);
    for number in 1..=1000 {
        let candidate = match (number, suffix) {
            (1, _) => path.to_string(),
            (_, Some(ext)) => format!("{base} {number}.{ext}"),
            _ => format!("{base} {number}"),
        };
        if devices::timed(io.stat(&candidate)).await?.is_none() {
            return Ok(candidate);
        }
    }
    Err(model::CoreError::Io {
        detail: "No available name".into(),
    })
}

async fn replay_task(task_id: String, password: Option<String>) -> Result<String, ffi::CoreError> {
    let state = runtime()?;
    let invalid = || ffi::CoreError::Protocol {
        detail: "Task cannot be retried".into(),
    };
    let task = state
        .registry
        .snapshot(&task_id)
        .filter(|s| {
            matches!(
                s.status,
                Status::Failed | Status::Cancelled | Status::Completed
            )
        })
        .ok_or_else(invalid)?;
    let Retry {
        strategy,
        mut prepared,
        route,
        requires_password,
    } = state
        .queue
        .retries
        .lock()
        .unwrap()
        .get(&task_id)
        .cloned()
        .ok_or_else(invalid)?;
    if (requires_password && password.is_none())
        || password.as_deref().is_some_and(|key| {
            task.op_type != Op::Archive
                || key.is_empty()
                || key.len() > 1024
                || key.contains(['\r', '\n', '\0'])
        })
    {
        return Err(invalid());
    }
    prepared.archive_password = password;
    let repeat = task.status == Status::Completed;
    if repeat && strategy == model::ConflictStrategy::Overwrite {
        return Err(invalid());
    }
    let count = prepared.paths.len();
    let indices: Vec<_> = (0..count)
        .filter(|&i| {
            repeat
                || task.op_type == Op::Archive
                || task
                    .progress
                    .item_results
                    .get(i)
                    .is_none_or(|v| !matches!(v.status.as_str(), "completed" | "skipped"))
        })
        .collect();
    if indices.is_empty() {
        return Err(invalid());
    }
    prepared.paths = indices.iter().map(|&i| prepared.paths[i].clone()).collect();
    if !prepared.identities.is_empty() {
        let ids = &prepared.identities;
        let mut retained: Vec<_> = indices.iter().map(|&i| ids[i].clone()).collect();
        if ids.len() == count * 2 {
            retained.extend(indices.iter().map(|&i| ids[i + count].clone()));
        }
        prepared.identities = retained;
    }
    if !prepared.destinations.is_empty() {
        prepared.destinations = indices
            .iter()
            .map(|&i| prepared.destinations[i].clone())
            .collect();
    }
    let resubmit = |prepared, target| -> Result<String, ffi::CoreError> {
        let next = submit(&state, task.op_type, target, strategy, prepared)?;
        // Keep the old result available to waiters, but retire the history
        // row only once the replacement was accepted by the queue.
        state.registry.hide_finished(&task_id);
        state.queue.retries.lock().unwrap().remove(&task_id);
        Ok(next)
    };
    let creation = repeat && matches!(task.op_type, Op::Mkdir | Op::Touch);
    if let Some(route) = route {
        let _guard = state.devices.edit.lock().await;
        if creation {
            let id = task.source_device_id.as_deref().ok_or_else(invalid)?;
            prepared.paths[0] =
                available_creation_path(&state, id, &prepared.paths[0], task.op_type == Op::Mkdir)
                    .await?;
        }
        prepared.remote = Some(
            route
                .restore(
                    &state,
                    task.op_type,
                    &prepared.paths,
                    task.target_path.as_deref(),
                    &indices,
                )
                .await?,
        );
        return resubmit(prepared, task.target_path);
    }
    if creation {
        prepared.paths[0] = available_creation_path(
            &state,
            LOCAL_DEVICE_ID,
            &prepared.paths[0],
            task.op_type == Op::Mkdir,
        )
        .await?;
    }
    if task.op_type == Op::Archive && prepared.archive_name.is_none() {
        if let Some(key) = prepared.archive_password.take() {
            let archive = prepared.paths[0].clone();
            let worker = state.clone();
            metadata::blocking(move || worker.archives.prepare(&archive, Some(&key))).await?;
        }
    }
    // The archive writer resolves name collisions when the job actually
    // executes, including collisions introduced by other queued jobs.
    resubmit(prepared, task.target_path)
}

#[uniffi::export]
pub fn set_duplicate_word(word: String) {
    fm_transfer::local::set_duplicate_word(word);
}

#[uniffi::export]
pub fn can_undo() -> bool {
    runtime().is_ok_and(|state| {
        if state.registry.active_count() > 0 {
            return false;
        }
        let mut undo = state.queue.undo.lock().unwrap();
        undo.retain(|step| {
            step.remote
                .as_ref()
                .is_none_or(|remote| remote.connection.strong_count() != 0)
        });
        !undo.is_empty()
    })
}

#[uniffi::export]
pub fn undoable_task_id() -> Option<String> {
    if !can_undo() {
        return None;
    }
    let state = runtime().ok()?;
    let undo = state.queue.undo.lock().unwrap();
    undo.back().map(|step| step.id.clone())
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn undo_last() -> Result<String, ffi::CoreError> {
    undo_current(None).await
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn undo_task(task_id: String) -> Result<String, ffi::CoreError> {
    undo_current(Some(task_id)).await
}

async fn undo_current(expected: Option<String>) -> Result<String, ffi::CoreError> {
    let state = runtime()?;
    let step = state
        .queue
        .undo
        .lock()
        .unwrap()
        .back()
        .filter(|step| expected.as_ref().is_none_or(|id| id == &step.id))
        .cloned()
        .ok_or_else(|| ffi::CoreError::Protocol {
            detail: "No undo available".into(),
        })?;
    if let Some(remote) = &step.remote {
        let _guard = state.devices.edit.lock().await;
        let mut route = remote_ops::prepare(
            &state,
            Op::Restore,
            remote.device.clone(),
            remote.device.clone(),
            &step.sources,
            None,
        )
        .await?;
        if !remote.connection.ptr_eq(&Arc::downgrade(&route.source))
            || remote.entries != route.originals
        {
            return Err(ffi::CoreError::Io {
                detail: "Device or item changed since operation".into(),
            });
        }
        for path in &step.destinations {
            let io = remote_ops::endpoint(&state, &remote.device, path, true)?;
            io.check_write(path)?;
            if devices::timed(io.stat(path)).await?.is_some() {
                return Err(ffi::CoreError::Io {
                    detail: format!("Already exists: {path}"),
                });
            }
        }
        route.rename_targets = step.destinations;
        let undo = state.queue.undo.lock().unwrap();
        if state.registry.active_count() > 0 || undo.back().map(|item| &item.id) != Some(&step.id) {
            return Err(ffi::CoreError::Protocol {
                detail: "Operation queue has changed".into(),
            });
        }
        return submit(
            &state,
            Op::Restore,
            None,
            model::ConflictStrategy::Skip,
            PreparedPaths {
                remote: Some(route),
                cleanup: None,
                paths: step.sources,
                identities: vec![],
                destinations: vec![],
                undo_id: Some(step.id),
                install: None,
                images: None,
                video: None,
                archive_name: None,
                archive_password: None,
            },
        );
    }
    let (step, current) = metadata::blocking(move || {
        let ids = identify_sources(Op::Restore, &step.sources)?;
        Ok((step, ids))
    })
    .await?;
    if !current
        .iter()
        .zip(&step.identities)
        .all(|(a, b)| a.same_file(b))
    {
        return Err(ffi::CoreError::Io {
            detail: "The item to restore has been replaced".into(),
        });
    }
    let undo = state.queue.undo.lock().unwrap();
    if state.registry.active_count() > 0 || undo.back().map(|item| &item.id) != Some(&step.id) {
        return Err(ffi::CoreError::Protocol {
            detail: "Operation queue has changed".into(),
        });
    }
    submit(
        &state,
        Op::Restore,
        None,
        model::ConflictStrategy::Skip,
        PreparedPaths {
            remote: None,
            cleanup: None,
            paths: step.sources,
            destinations: step.destinations,
            identities: current,
            undo_id: Some(step.id),
            install: None,
            images: None,
            video: None,
            archive_name: None,
            archive_password: None,
        },
    )
}

#[uniffi::export]
pub fn pause_queue(paused: bool) -> Result<(), ffi::CoreError> {
    runtime()?.queue.paused.send_replace(paused);
    Ok(())
}

#[uniffi::export]
pub fn is_queue_paused() -> Result<bool, ffi::CoreError> {
    Ok(*runtime()?.queue.paused.borrow())
}

#[uniffi::export]
pub fn get_history() -> Result<Vec<ffi::FileTaskSnapshot>, ffi::CoreError> {
    Ok(runtime()?
        .registry
        .history()
        .iter()
        .map(Into::into)
        .collect())
}

#[uniffi::export]
pub fn clear_history() -> Result<(), ffi::CoreError> {
    let state = runtime()?;
    state.registry.clear_finished();
    state
        .queue
        .retries
        .lock()
        .unwrap()
        .retain(|id, _| state.registry.visible(id));
    // The visible task history and the file undo stack have separate lifetimes.
    Ok(())
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn stat(device_id: String, path: String) -> Result<ffi::FileEntry, ffi::CoreError> {
    if device_id != LOCAL_DEVICE_ID {
        let session = runtime()?.devices.access(&device_id, &path)?;
        return Ok(devices::timed(session.io.stat(&path))
            .await?
            .ok_or(model::CoreError::NotFound { path })?
            .into());
    }
    if model::is_zip_virtual_path(&path) {
        let state = runtime()?;
        return Ok(metadata::blocking(move || state.archives.stat(&path))
            .await?
            .into());
    }
    Ok(runtime()?.local.stat(&path).await?.into())
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn is_directory(device_id: String, path: String) -> Result<bool, ffi::CoreError> {
    if device_id != LOCAL_DEVICE_ID || model::is_zip_virtual_path(&path) {
        return Ok(stat(device_id, path).await?.kind == ffi::FileKind::Dir);
    }
    Ok(tokio::fs::metadata(&path)
        .await
        .map_err(|err| ffi::CoreError::Io {
            detail: format!("{path}: {err}"),
        })?
        .is_dir())
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn list_filtered(
    device_id: String,
    path: String,
    sort: ffi::SortSpec,
    query: String,
    show_hidden: bool,
) -> Result<ffi::DirectoryListing, ffi::CoreError> {
    let mut listing = list_dir(device_id.clone(), path, sort).await?;
    let needle = query.trim().to_lowercase();
    if !show_hidden {
        listing.entries.retain(|entry| !entry.name.starts_with('.'));
    }
    listing.total_count = listing.entries.len() as u64;
    if !needle.is_empty() {
        listing
            .entries
            .retain(|entry| entry.name.to_lowercase().contains(&needle));
    }
    let storage = runtime()?.storage.clone();
    let directory = listing.directory_path.clone();
    let mut colors = metadata::blocking(move || storage.tags_in(&device_id, &directory)).await?;
    if !colors.is_empty() {
        for item in &mut listing.entries {
            if let Some(tags) = colors.remove(&item.path) {
                item.color_tags = tags.into_iter().map(Into::into).collect();
            }
        }
    }
    Ok(listing)
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn enqueue_apk_install(
    source_device_id: String,
    serial: String,
    port: Option<u16>,
    paths: Vec<String>,
) -> Result<String, ffi::CoreError> {
    let state = runtime()?;
    let plan = install::Plan::prepare(&state, source_device_id, serial, port, &paths).await?;
    submit_install(&state, plan, paths)
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn enqueue_hap_install(
    source_device_id: String,
    target: String,
    paths: Vec<String>,
) -> Result<String, ffi::CoreError> {
    let state = runtime()?;
    let plan = install::Plan::prepare_hap(&state, source_device_id, target, &paths).await?;
    submit_install(&state, plan, paths)
}

fn submit_install(
    state: &RuntimeState,
    plan: install::Plan,
    paths: Vec<String>,
) -> Result<String, ffi::CoreError> {
    submit(
        state,
        Op::AppInstall,
        None,
        model::ConflictStrategy::Rename,
        PreparedPaths {
            paths,
            install: Some(plan),
            cleanup: None,
            remote: None,
            identities: vec![],
            destinations: vec![],
            undo_id: None,
            images: None,
            video: None,
            archive_name: None,
            archive_password: None,
        },
    )
}
