//! `fm-ffi` — UniFFI 0.28 bridge for Fileman Native Rust Core (Phase 0).
//! Exposes init/shutdown, HostBridge/CoreEventListener callbacks and the first
//! async file-system command batch, plus the Phase 0 progress probe.

mod comparison;
pub use comparison::*;
mod devices;
mod ffi_types;
pub use devices::*;
mod duplicates;
mod grep;
mod inspection;
mod migration;
pub use migration::*;
mod logs;
pub use logs::*;
mod structured;
pub use grep::*;
pub use inspection::*;
pub use structured::*;
mod install;
mod operations;
#[cfg(target_os = "macos")]
mod packed;
mod remote_edit;
mod remote_ops;
pub use remote_edit::*;
mod tools;
pub use duplicates::*;
#[cfg(target_os = "macos")]
pub use packed::*;
pub use tools::*;
mod rename;
pub use rename::*;
mod metadata;
pub use metadata::*;
pub use operations::*;

use ffi_types as ffi;
use fm_adapter::FileSystemAdapter;
use fm_adapter_local::LocalAdapter;
use fm_model as model;
use fm_transfer::{make_probe_task_snapshot, CancellationToken, TaskRegistry};
use std::sync::{Arc, OnceLock, RwLock};
use std::time::{Duration, Instant};

uniffi::setup_scaffolding!();

pub const LOCAL_DEVICE_ID: &str = "local";
pub const BENCH_DEVICE_ID: &str = "bench";
pub const BENCH_PATH: &str = "/100k";
pub const EVENT_THROTTLE_MS: u64 = 90;

// ============ Callback interfaces ============

/// Implemented by Swift (`FilemanHost`). Sensitive values only cross this boundary;
/// credentials never touch SQLite or logs.
#[uniffi::export(with_foreign)]
pub trait HostBridge: Send + Sync {
    fn keychain_get(&self, key: String) -> Option<String>;
    fn keychain_set(&self, key: String, value: String) -> Result<(), ffi::CoreError>;
    fn keychain_delete(&self, key: String) -> Result<(), ffi::CoreError>;
    fn resolve_bundled_tool(&self, tool: ffi::BundledTool) -> Option<String>;
    fn move_to_os_trash(&self, local_path: String) -> Result<String, ffi::CoreError>;
    fn is_app_active(&self) -> bool;
}

/// Core → UI event listener. Rust emits coalesced batches (90ms window); the foreign
/// implementation must marshal to `@MainActor` once without blocking the callback.
#[uniffi::export(callback_interface)]
pub trait CoreEventListener: Send + Sync {
    fn on_device_list_changed(&self, devices: Vec<ffi::Device>);
    fn on_dir_changed(&self, event: ffi::WatchChangeEvent);
    fn on_task_batch_updated(&self, tasks: Vec<ffi::FileTaskSnapshot>);
    fn on_tool_progress(&self, event: ffi::ToolProgressEvent);
}

// ============ Runtime state ============

struct RuntimeState {
    host_bridge: Arc<dyn HostBridge>,
    listener: Arc<dyn CoreEventListener>,
    storage: Arc<fm_storage::Storage>,
    devices: devices::Connections,
    watchers: fm_watch::Subscriptions,
    previews: Arc<fm_archive::Previews>,
    archives: fm_archive::ArchiveEngine,
    registry: Arc<TaskRegistry>,
    queue: operations::Queue,
    local: LocalAdapter,
    bench: OnceLock<Arc<Vec<model::FileEntry>>>,
}

impl RuntimeState {
    fn bench_entries(&self) -> Arc<Vec<model::FileEntry>> {
        self.bench
            .get_or_init(|| Arc::new(generate_bench_entries()))
            .clone()
    }
}

static RUNTIME: OnceLock<RwLock<Option<Arc<RuntimeState>>>> = OnceLock::new();

fn slot() -> &'static RwLock<Option<Arc<RuntimeState>>> {
    RUNTIME.get_or_init(|| RwLock::new(None))
}

fn runtime() -> Result<Arc<RuntimeState>, ffi::CoreError> {
    slot().read().unwrap().clone().ok_or(ffi::CoreError::Io {
        detail: "core not initialized (call init_core first)".into(),
    })
}

/// Build the deterministic 100,000-entry fixture directory used by the Phase 0 FFI
/// latency POC. Entries are intentionally permuted so every `list_dir` truly sorts.
fn generate_bench_entries() -> Vec<model::FileEntry> {
    const TOTAL: usize = 100_000;
    let modified = "2026-12-23T00:00:00Z";
    let mut entries = Vec::with_capacity(TOTAL);
    for i in 0..TOTAL {
        let n = (i * 7_919) % TOTAL;
        if n.is_multiple_of(1_000) {
            let name = format!("batch-{:03}", n / 1_000);
            entries.push(model::FileEntry::dir(
                &name,
                format!("{BENCH_PATH}/{name}"),
                modified,
            ));
        } else {
            let name = format!("file-{n:06}.dat");
            let mut entry = model::FileEntry::file(
                &name,
                format!("{BENCH_PATH}/{name}"),
                (n as u64 * 1_237) % 268_435_456 + 4_096,
                modified,
            );
            entry.mode = Some(0o644);
            entries.push(entry);
        }
    }
    entries
}

// ============ Lifecycle ============

#[uniffi::export(async_runtime = "tokio")]
pub async fn init_core(
    data_dir: String,
    cache_dir: String,
    host_bridge: Arc<dyn HostBridge>,
    event_listener: Box<dyn CoreEventListener>,
) -> Result<(), ffi::CoreError> {
    tokio::fs::create_dir_all(&data_dir)
        .await
        .map_err(|e| ffi::CoreError::Io {
            detail: format!("create data_dir {data_dir}: {e}"),
        })?;
    tokio::fs::create_dir_all(&cache_dir)
        .await
        .map_err(|e| ffi::CoreError::Io {
            detail: format!("create cache_dir {cache_dir}: {e}"),
        })?;
    let storage = metadata::blocking(move || {
        fm_storage::Storage::open(&std::path::Path::new(&data_dir).join("fileman.sqlite3"))
    })
    .await?;
    let state = Arc::new_cyclic(|weak| RuntimeState {
        queue: operations::Queue::new(weak.clone()),
        archives: fm_archive::ArchiveEngine::new(
            host_bridge.resolve_bundled_tool(ffi::BundledTool::SevenZ),
        ),
        host_bridge,
        listener: event_listener.into(),
        devices: Default::default(),
        watchers: Default::default(),
        previews: Arc::new(fm_archive::Previews::new(cache_dir)),
        storage: Arc::new(storage),
        registry: Arc::new(TaskRegistry::new()),
        local: LocalAdapter::for_current_user(),
        bench: OnceLock::new(),
    });
    *slot().write().unwrap() = Some(state);
    Ok(())
}

#[uniffi::export]
pub fn shutdown() -> Result<(), ffi::CoreError> {
    if let Some(state) = slot().write().unwrap().take() {
        state.registry.cancel_all();
        state.devices.shutdown.cancel();
        state.archives.shutdown();
    }
    Ok(())
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn probe_host_bridge() -> Result<ffi::HostBridgeProbe, ffi::CoreError> {
    let state = runtime()?;
    let app_active = state.host_bridge.is_app_active();
    let key = "fileman.poc.hostbridge.probe";
    let token = format!("probe-{}", uuid::Uuid::new_v4());
    let keychain_roundtrip = match state.host_bridge.keychain_set(key.into(), token.clone()) {
        Ok(()) => {
            let got = state.host_bridge.keychain_get(key.into());
            let _ = state.host_bridge.keychain_delete(key.into());
            got.as_deref() == Some(token.as_str())
        }
        Err(_) => false,
    };
    let ffmpeg_path = state
        .host_bridge
        .resolve_bundled_tool(ffi::BundledTool::Ffmpeg);
    Ok(ffi::HostBridgeProbe {
        app_active,
        keychain_roundtrip,
        ffmpeg_path,
    })
}

// ============ Devices & filesystem (first Phase 0/1 batch) ============

#[uniffi::export(async_runtime = "tokio")]
pub async fn list_devices() -> Result<Vec<ffi::Device>, ffi::CoreError> {
    let state = runtime()?;
    Ok(devices::snapshot(&state)?)
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn list_dir(
    device_id: String,
    path: String,
    sort: ffi::SortSpec,
) -> Result<ffi::DirectoryListing, ffi::CoreError> {
    let state = runtime()?;
    let model_sort: model::SortSpec = sort.into();
    if device_id == BENCH_DEVICE_ID {
        if path != BENCH_PATH && path != "100k" {
            return Err(model::CoreError::NotFound { path }.into());
        }
        let base = state.bench_entries();
        // Deliberately sort on every call so the POC includes 100k sorting + FFI lifting.
        let mut sorted: Vec<model::FileEntry> = (*base).clone();
        model::sort_entries(&mut sorted, &model_sort);
        let total_count = sorted.len() as u64;
        let entries = sorted.into_iter().map(ffi::FileEntry::from).collect();
        return Ok(ffi::DirectoryListing {
            directory_path: BENCH_PATH.to_string(),
            entries,
            total_count,
        });
    }
    let entries = if device_id != LOCAL_DEVICE_ID {
        let session = state.devices.access(&device_id, &path)?;
        let result = devices::timed(session.io.list(&path)).await;
        devices::mark_connection(&state, &device_id, &session, result.as_ref().err());
        let mut entries = result?;
        model::sort_entries(&mut entries, &model_sort);
        entries
    } else if model::is_zip_virtual_path(&path) {
        let archive = path.clone();
        metadata::blocking(move || state.archives.list(&archive, &model_sort)).await?
    } else {
        state.local.list_dir(&path, &model_sort).await?
    };
    let total_count = entries.len() as u64;
    Ok(ffi::DirectoryListing {
        directory_path: path,
        entries: entries.into_iter().map(ffi::FileEntry::from).collect(),
        total_count,
    })
}

#[uniffi::export]
pub fn archive_root(path: String) -> Result<String, ffi::CoreError> {
    if model::is_zip_virtual_path(&path)
        || (![".7z", ".rar"]
            .iter()
            .any(|ext| path.to_ascii_lowercase().ends_with(ext))
            && !fm_archive::zip_container(&path))
    {
        return Err(ffi::CoreError::UnsupportedCapability { cap: path });
    }
    Ok(model::join_zip_path(&path, ""))
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn prepare_archive(path: String, password: Option<String>) -> Result<(), ffi::CoreError> {
    archive_root(path.clone())?;
    let state = runtime()?;
    metadata::blocking(move || state.archives.prepare(&path, password.as_deref())).await
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn path_segments(
    device_id: String,
    path: String,
) -> Result<Vec<ffi::PathSegment>, ffi::CoreError> {
    let root_label = match device_id.as_str() {
        LOCAL_DEVICE_ID => "Macintosh HD".to_string(),
        BENCH_DEVICE_ID => "Benchmark Dataset".to_string(),
        other => {
            let session = runtime()?.devices.access(other, &path)?;
            let mut segments = model::path_segments(&path, &session.name);
            segments.retain(|seg| std::path::Path::new(&seg.full_path).starts_with(&session.root));
            if let Some(first) = segments.first_mut() {
                first.label = session.name.clone();
            }
            return Ok(segments.into_iter().map(Into::into).collect());
        }
    };
    Ok(model::path_segments(&path, &root_label)
        .into_iter()
        .map(ffi::PathSegment::from)
        .collect())
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn parent_path(
    device_id: String,
    path: String,
) -> Result<Option<String>, ffi::CoreError> {
    if device_id != LOCAL_DEVICE_ID
        && device_id != BENCH_DEVICE_ID
        && runtime()?.devices.access(&device_id, &path)?.root == path
    {
        return Ok(None);
    }
    Ok(model::parent_path(&path))
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn sort_entries(
    entries: Vec<ffi::FileEntry>,
    sort: ffi::SortSpec,
) -> Result<Vec<ffi::FileEntry>, ffi::CoreError> {
    let mut model_entries: Vec<model::FileEntry> = entries.into_iter().map(Into::into).collect();
    let model_sort: model::SortSpec = sort.into();
    model::sort_entries(&mut model_entries, &model_sort);
    Ok(model_entries
        .into_iter()
        .map(ffi::FileEntry::from)
        .collect())
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn resolve_preview_file(
    device_id: String,
    path: String,
) -> Result<ffi::PreviewFileHandle, ffi::CoreError> {
    let state = runtime()?;
    if device_id != LOCAL_DEVICE_ID {
        let session = state.devices.access(&device_id, &path)?;
        return Ok(devices::preview(&state, &session, &path).await?.into());
    }
    let handle = if model::is_zip_virtual_path(&path) {
        let previews = state.previews.clone();
        metadata::blocking(move || state.archives.preview(&previews, &path)).await?
    } else {
        state.local.resolve_preview_path(&path).await?
    };
    Ok(handle.into())
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn release_preview_file(handle: ffi::PreviewFileHandle) -> Result<(), ffi::CoreError> {
    let state = runtime()?;
    let model_handle: model::PreviewFileHandle = handle.into();
    if model_handle.is_temp_cache {
        let previews = state.previews.clone();
        metadata::blocking(move || {
            previews.release(&model_handle);
            Ok(())
        })
        .await?;
    } else {
        state.local.release_preview_handle(&model_handle).await?;
    }
    Ok(())
}

// ============ Tasks & Phase 0 progress-probe (throttled 90ms) ============

#[uniffi::export]
pub fn cancel_task(task_id: String) -> bool {
    runtime()
        .map(|state| state.queue.cancel(&state, &task_id))
        .unwrap_or(false)
}

#[uniffi::export]
pub fn probe_status(task_id: String) -> Option<ffi::ProbeTaskStatus> {
    runtime()
        .ok()
        .and_then(|state| state.registry.probe_status(&task_id))
        .map(Into::into)
}

#[uniffi::export]
pub fn active_task_count() -> u32 {
    runtime()
        .map(|state| state.registry.active_count() as u32)
        .unwrap_or(0)
}

struct ProbeEmitter<'a> {
    state: &'a RuntimeState,
    task_id: &'a str,
    steps: u32,
    created_at: i64,
    emitted: u32,
    last_emit: Option<Instant>,
}

impl ProbeEmitter<'_> {
    fn emit(&mut self, status: model::FileOperationStatus, completed: u32) {
        let snapshot =
            make_probe_task_snapshot(self.task_id, status, completed, self.steps, self.created_at);
        self.state.registry.upsert_snapshot(snapshot.clone());
        self.emitted += 1;
        self.state
            .registry
            .update_probe(self.task_id, completed, self.emitted);
        let ffi_snapshot = ffi::FileTaskSnapshot::from(&snapshot);
        self.state
            .listener
            .on_task_batch_updated(vec![ffi_snapshot]);
        self.last_emit = Some(Instant::now());
    }
}

async fn run_progress_probe(
    state: Arc<RuntimeState>,
    task_id: String,
    token: CancellationToken,
    steps: u32,
    step_ms: u64,
    created_at: i64,
) {
    use model::FileOperationStatus::{Cancelled, Completed, Running};

    let mut completed = 0u32;
    let mut emitter = ProbeEmitter {
        state: &state,
        task_id: &task_id,
        steps,
        created_at,
        emitted: 0,
        last_emit: None,
    };
    emitter.emit(Running, 0);

    if steps == 0 {
        emitter.emit(Completed, 0);
        state
            .registry
            .finish_probe(&task_id, Completed, 0, emitter.emitted);
        return;
    }

    for step in 1..=steps {
        tokio::select! {
            _ = token.cancelled() => {
                emitter.emit(Cancelled, completed);
                state.registry.finish_probe(&task_id, Cancelled, completed, emitter.emitted);
                return;
            }
            _ = tokio::time::sleep(Duration::from_millis(step_ms.max(1))) => {}
        }
        completed = step;
        let throttle_due = emitter
            .last_emit
            .map(|last| last.elapsed() >= Duration::from_millis(EVENT_THROTTLE_MS))
            .unwrap_or(true);
        if step == steps || throttle_due {
            let status = if step == steps { Completed } else { Running };
            emitter.emit(status, completed);
            if step == steps {
                // Final status must be emitted immediately (contract: terminal events never throttled).
                state
                    .registry
                    .finish_probe(&task_id, Completed, completed, emitter.emitted);
                return;
            }
        }
    }
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn start_progress_probe(steps: u32, step_ms: u64) -> Result<String, ffi::CoreError> {
    let state = runtime()?;
    let task_id = uuid::Uuid::new_v4().to_string();
    let token = state.registry.register_probe(&task_id, steps);
    let created_at = model::unix_now();
    tokio::spawn(run_progress_probe(
        state,
        task_id.clone(),
        token,
        steps,
        step_ms,
        created_at,
    ));
    Ok(task_id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    static TEST_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    #[derive(Default)]
    struct RecordingListener {
        batches: Mutex<Vec<Vec<ffi::FileTaskSnapshot>>>,
        tool_events: Mutex<Vec<ffi::ToolProgressEvent>>,
    }

    impl CoreEventListener for RecordingListener {
        fn on_device_list_changed(&self, _devices: Vec<ffi::Device>) {}
        fn on_dir_changed(&self, _event: ffi::WatchChangeEvent) {}
        fn on_task_batch_updated(&self, tasks: Vec<ffi::FileTaskSnapshot>) {
            self.batches.lock().unwrap().push(tasks);
        }
        fn on_tool_progress(&self, event: ffi::ToolProgressEvent) {
            self.tool_events.lock().unwrap().push(event);
        }
    }

    struct ListenerProxy(Arc<RecordingListener>);
    impl CoreEventListener for ListenerProxy {
        fn on_device_list_changed(&self, devices: Vec<ffi::Device>) {
            self.0.on_device_list_changed(devices)
        }
        fn on_dir_changed(&self, event: ffi::WatchChangeEvent) {
            self.0.on_dir_changed(event)
        }
        fn on_task_batch_updated(&self, tasks: Vec<ffi::FileTaskSnapshot>) {
            self.0.on_task_batch_updated(tasks)
        }
        fn on_tool_progress(&self, event: ffi::ToolProgressEvent) {
            self.0.on_tool_progress(event)
        }
    }

    struct NullHostBridge;

    impl HostBridge for NullHostBridge {
        fn keychain_get(&self, _key: String) -> Option<String> {
            None
        }
        fn keychain_set(&self, _key: String, _value: String) -> Result<(), ffi::CoreError> {
            Ok(())
        }
        fn keychain_delete(&self, _key: String) -> Result<(), ffi::CoreError> {
            Ok(())
        }
        fn resolve_bundled_tool(&self, _tool: ffi::BundledTool) -> Option<String> {
            None
        }
        fn move_to_os_trash(&self, local_path: String) -> Result<String, ffi::CoreError> {
            Ok(local_path)
        }
        fn is_app_active(&self) -> bool {
            true
        }
    }

    fn test_listener() -> Arc<RecordingListener> {
        Arc::new(RecordingListener::default())
    }

    #[test]
    fn bench_generator_is_permuted_and_unique() {
        let entries = generate_bench_entries();
        assert_eq!(entries.len(), 100_000);
        assert_eq!(entries[0].name, "batch-000");
        let names: std::collections::HashSet<&str> =
            entries.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names.len(), 100_000);
    }

    #[test]
    fn probe_snapshot_conversion_and_error_mapping() {
        let snapshot = make_probe_task_snapshot(
            "probe-1",
            model::FileOperationStatus::Running,
            10,
            50,
            1_797_990_000,
        );
        let ffi_snapshot = ffi::FileTaskSnapshot::from(&snapshot);
        assert_eq!(ffi_snapshot.op_type, ffi::FileOperationType::Copy);
        assert_eq!(ffi_snapshot.progress.bytes_transferred, 200_000_000);
        let err: ffi::CoreError = model::CoreError::Cancelled.into();
        assert_eq!(err, ffi::CoreError::Cancelled);
        assert_eq!(ffi::BundledTool::Ffmpeg as u8, 3);
    }

    #[tokio::test]
    async fn runtime_list_dir_bench_and_paths() {
        let _guard = TEST_LOCK.lock().await;
        let listener = test_listener();
        // SAFETY: test-only global reset; tests in this module serialize via TEST_LOCK.
        *slot().write().unwrap() = Some(Arc::new_cyclic(|weak| RuntimeState {
            queue: operations::Queue::new(weak.clone()),
            archives: Default::default(),
            host_bridge: Arc::new(NullHostBridge),
            listener: Arc::new(ListenerProxy(listener.clone())),
            storage: Arc::new(fm_storage::Storage::open(std::path::Path::new(":memory:")).unwrap()),
            devices: Default::default(),
            watchers: Default::default(),
            previews: Arc::new(fm_archive::Previews::new(std::env::temp_dir())),
            registry: Arc::new(TaskRegistry::new()),
            local: LocalAdapter::for_current_user(),
            bench: OnceLock::new(),
        }));
        let t0 = std::time::Instant::now();
        let listing = list_dir(
            BENCH_DEVICE_ID.into(),
            BENCH_PATH.into(),
            ffi::SortSpec {
                field: ffi::SortField::Name,
                order: ffi::SortOrder::Ascending,
                folders_first: true,
            },
        )
        .await
        .unwrap();
        if std::env::var_os("FM_BENCH_PRINT").is_some() {
            eprintln!(
                "RUST_FM_FFI_LIST_DIR_MS={:.1}",
                t0.elapsed().as_secs_f64() * 1000.0
            );
        }
        assert_eq!(listing.total_count, 100_000);
        assert_eq!(listing.entries.len(), 100_000);
        assert_eq!(listing.entries[0].name, "batch-000");
        assert_eq!(listing.entries[0].kind, ffi::FileKind::Dir);

        let segs = path_segments("local".into(), "/Users/a.zip::dir/x".into())
            .await
            .unwrap();
        assert_eq!(segs[0].label, "Macintosh HD");
        assert_eq!(segs.len(), 5);
        assert!(segs[2].is_archive_root);
        assert_eq!(segs[2].full_path, "/Users/a.zip::");
        assert_eq!(segs[3].full_path, "/Users/a.zip::dir");
        assert!(segs[3].is_inside_archive);
        assert_eq!(segs[4].full_path, "/Users/a.zip::dir/x");
        assert_eq!(
            parent_path("local".into(), "/Users/a.zip::dir/x".into())
                .await
                .unwrap(),
            Some("/Users/a.zip::dir".to_string())
        );
        let local = list_devices().await.unwrap();
        assert_eq!(local.len(), 1);
        assert_eq!(local[0].id, "local");
        *slot().write().unwrap() = None;
        drop(listener);
    }

    #[tokio::test]
    async fn probe_throttles_and_cancels() {
        let _guard = TEST_LOCK.lock().await;
        let listener = Arc::new(RecordingListener::default());
        *slot().write().unwrap() = Some(Arc::new_cyclic(|weak| RuntimeState {
            queue: operations::Queue::new(weak.clone()),
            archives: Default::default(),
            host_bridge: Arc::new(NullHostBridge),
            listener: Arc::new(ListenerProxy(listener.clone())),
            storage: Arc::new(fm_storage::Storage::open(std::path::Path::new(":memory:")).unwrap()),
            devices: Default::default(),
            watchers: Default::default(),
            previews: Arc::new(fm_archive::Previews::new(std::env::temp_dir())),
            registry: Arc::new(TaskRegistry::new()),
            local: LocalAdapter::for_current_user(),
            bench: OnceLock::new(),
        }));

        // ~450ms task with 5ms steps -> throttled batches far below step count.
        let task_id = start_progress_probe(90, 5).await.unwrap();
        let mut status = probe_status(task_id.clone()).unwrap();
        for _ in 0..200 {
            if status.status == ffi::FileOperationStatus::Completed {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
            status = probe_status(task_id.clone()).unwrap();
        }
        assert_eq!(status.status, ffi::FileOperationStatus::Completed);
        assert_eq!(status.completed_steps, 90);
        let batches = listener.batches.lock().unwrap().clone();
        assert!(
            batches.len() >= 4 && batches.len() <= 9,
            "batches={}",
            batches.len()
        );
        assert!(batches.len() < 20);

        // Cancel probe: must reach Cancelled promptly.
        let cancel_id = start_progress_probe(10_000, 5).await.unwrap();
        tokio::time::sleep(Duration::from_millis(25)).await;
        let started = Instant::now();
        assert!(cancel_task(cancel_id.clone()));
        let mut cancelled_ms = None;
        for _ in 0..100 {
            if let Some(st) = probe_status(cancel_id.clone()) {
                if st.status == ffi::FileOperationStatus::Cancelled {
                    cancelled_ms = Some(started.elapsed().as_secs_f64() * 1000.0);
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
        assert!(cancelled_ms.unwrap() < 50.0);
        assert_eq!(active_task_count(), 0);
        shutdown().unwrap();
    }
}
