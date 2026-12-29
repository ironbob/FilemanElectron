//! `fm-transfer` — cooperative cancellation tokens, task registry and throttled progress state.

pub mod local;
pub mod video;

use fm_model::{
    FileOperationItemResult, FileOperationProgress, FileOperationStatus, FileOperationType,
    FileTaskSnapshot, ProbeTaskStatus,
};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::Notify;

/// Minimal cancellation token (no external dependency): cancel is O(1) and wakes all waiters.
#[derive(Debug, Clone, Default)]
pub struct CancellationToken {
    inner: Arc<CancelInner>,
}

#[derive(Debug, Default)]
struct CancelInner {
    cancelled: AtomicBool,
    notify: Notify,
}

impl CancellationToken {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cancel(&self) {
        if !self.inner.cancelled.swap(true, Ordering::SeqCst) {
            self.inner.notify.notify_waiters();
        }
    }

    pub fn is_cancelled(&self) -> bool {
        self.inner.cancelled.load(Ordering::SeqCst)
    }

    pub async fn cancelled(&self) {
        loop {
            let notified = self.inner.notify.notified();
            tokio::pin!(notified);
            if self.is_cancelled() {
                return;
            }
            notified.await;
        }
    }
}

#[derive(Debug, Clone)]
struct TaskEntry {
    order: u64,
    snapshot: Option<FileTaskSnapshot>,
    probe: Option<ProbeTaskStatus>,
    token: CancellationToken,
    hidden: bool,
}

/// Thread-safe registry backing `cancel_task` and the Phase 0 progress probe.
#[derive(Debug, Default)]
pub struct TaskRegistry {
    next_order: AtomicU64,
    entries: Mutex<HashMap<String, TaskEntry>>,
    sessions: Mutex<HashMap<String, CancellationToken>>,
}

/// A transient tool owns a session only until a replacement is registered.
/// Late cancellation and cleanup must never affect the replacement.
#[derive(Debug)]
pub struct SessionRun {
    registry: Arc<TaskRegistry>,
    id: String,
    token: CancellationToken,
}

impl SessionRun {
    pub fn token(&self) -> &CancellationToken {
        &self.token
    }
}

impl Drop for SessionRun {
    fn drop(&mut self) {
        self.token.cancel();
        let mut sessions = self.registry.sessions.lock().unwrap();
        if sessions
            .get(&self.id)
            .is_some_and(|t| Arc::ptr_eq(&t.inner, &self.token.inner))
        {
            sessions.remove(&self.id);
        }
    }
}

impl TaskRegistry {
    pub fn begin_session(self: &Arc<Self>, id: String) -> SessionRun {
        let token = CancellationToken::new();
        let mut sessions = self.sessions.lock().unwrap();
        if let Some(old) = sessions.insert(id.clone(), token.clone()) {
            old.cancel();
        }
        SessionRun {
            registry: self.clone(),
            id,
            token,
        }
    }

    pub fn new() -> Self {
        Self::default()
    }

    pub fn register(&self, task: FileTaskSnapshot) -> CancellationToken {
        let token = CancellationToken::new();
        self.entries.lock().unwrap().insert(
            task.id.clone(),
            TaskEntry {
                order: self.next_order.fetch_add(1, Ordering::Relaxed),
                snapshot: Some(task),
                probe: None,
                hidden: false,
                token: token.clone(),
            },
        );
        token
    }

    pub fn history(&self) -> Vec<FileTaskSnapshot> {
        let mut tasks: Vec<_> = self
            .entries
            .lock()
            .unwrap()
            .values()
            .filter(|entry| !entry.hidden && entry.probe.is_none())
            .filter_map(|entry| Some((entry.order, entry.snapshot.clone()?)))
            .collect();
        tasks.sort_unstable_by_key(|(order, _)| std::cmp::Reverse(*order));
        tasks.into_iter().map(|(_, task)| task).collect()
    }

    pub fn register_probe(&self, task_id: &str, total_steps: u32) -> CancellationToken {
        let token = CancellationToken::new();
        let entry = TaskEntry {
            order: 0,
            snapshot: None,
            probe: Some(ProbeTaskStatus {
                task_id: task_id.to_string(),
                status: FileOperationStatus::Running,
                total_steps,
                completed_steps: 0,
                emitted_batches: 0,
            }),
            hidden: false,
            token: token.clone(),
        };
        self.entries
            .lock()
            .unwrap()
            .insert(task_id.to_string(), entry);
        token
    }

    pub fn update_probe(&self, task_id: &str, completed_steps: u32, emitted_batches: u32) {
        let mut map = self.entries.lock().unwrap();
        if let Some(entry) = map.get_mut(task_id) {
            if let Some(probe) = entry.probe.as_mut() {
                probe.completed_steps = completed_steps;
                probe.emitted_batches = emitted_batches;
            }
        }
    }

    pub fn finish_probe(
        &self,
        task_id: &str,
        status: FileOperationStatus,
        completed_steps: u32,
        emitted_batches: u32,
    ) {
        let mut map = self.entries.lock().unwrap();
        if let Some(entry) = map.get_mut(task_id) {
            if let Some(probe) = entry.probe.as_mut() {
                probe.status = status;
                probe.completed_steps = completed_steps;
                probe.emitted_batches = emitted_batches;
            }
        }
    }

    pub fn probe_status(&self, task_id: &str) -> Option<ProbeTaskStatus> {
        self.entries
            .lock()
            .unwrap()
            .get(task_id)
            .and_then(|entry| entry.probe.clone())
    }

    // The worker and cancel_task race to claim a queued job. Only one may
    // transition it out of Pending, even if its FIFO slot is still occupied.
    pub fn claim(&self, id: &str) -> Option<FileTaskSnapshot> {
        let mut entries = self.entries.lock().unwrap();
        let task = entries.get_mut(id)?.snapshot.as_mut()?;
        if task.status != FileOperationStatus::Pending {
            return None;
        }
        task.status = FileOperationStatus::Running;
        task.started_at = Some(fm_model::unix_now());
        Some(task.clone())
    }

    pub fn cancel_pending(&self, id: &str) -> Option<FileTaskSnapshot> {
        let mut entries = self.entries.lock().unwrap();
        let entry = entries.get_mut(id)?;
        if entry.probe.is_some() || entry.snapshot.as_ref()?.status != FileOperationStatus::Pending
        {
            return None;
        }
        entry.token.cancel();
        entry.order = self.next_order.fetch_add(1, Ordering::Relaxed);
        let task = entry.snapshot.as_mut()?;
        task.status = FileOperationStatus::Cancelled;
        task.completed_at = Some(fm_model::unix_now());
        let result = task.clone();
        Self::trim(&mut entries, id);
        Some(result)
    }

    fn trim(entries: &mut HashMap<String, TaskEntry>, latest: &str) {
        if entries.len() <= 100 {
            return;
        }
        let mut finished: Vec<_> = entries
            .iter()
            .filter_map(|(id, entry)| {
                if id == latest || entry.probe.is_some() {
                    return None;
                }
                let task = entry.snapshot.as_ref()?;
                (!matches!(task.status, FileOperationStatus::Running | FileOperationStatus::Pending))
                    .then(|| (!entry.hidden, entry.order, id.clone()))
            })
            .collect();
        finished.sort_unstable();
        let excess = finished.len().saturating_sub(99);
        for (_, _, id) in finished.into_iter().take(excess) {
            entries.remove(&id);
        }
    }

    pub fn upsert_snapshot(&self, snapshot: FileTaskSnapshot) {
        let mut map = self.entries.lock().unwrap();
        let id = snapshot.id.clone();
        let entry = map.entry(id.clone()).or_insert_with(|| TaskEntry {
            order: self.next_order.fetch_add(1, Ordering::Relaxed),
            snapshot: None,
            probe: None,
            hidden: false,
            token: CancellationToken::new(),
        });
        let finished = !matches!(snapshot.status, FileOperationStatus::Running | FileOperationStatus::Pending);
        entry.snapshot = Some(snapshot);
        if finished {
            entry.order = self.next_order.fetch_add(1, Ordering::Relaxed);
            Self::trim(&mut map, &id);
        }
    }

    pub fn visible(&self, task_id: &str) -> bool {
        self.entries
            .lock()
            .unwrap()
            .get(task_id)
            .is_some_and(|entry| !entry.hidden)
    }

    pub fn snapshot(&self, task_id: &str) -> Option<FileTaskSnapshot> {
        self.entries
            .lock()
            .unwrap()
            .get(task_id)
            .filter(|entry| !entry.hidden)?
            .snapshot
            .clone()
    }

    // Clearing the visible list must not steal a just-completed result
    // from a Swift continuation that is still awaiting wait_task.
    pub fn result(&self, task_id: &str) -> Option<FileTaskSnapshot> {
        self.entries
            .lock()
            .unwrap()
            .get(task_id)
            .and_then(|entry| entry.snapshot.clone())
    }

    /// Cancel a task; returns true when the task id was known. The running task
    /// observes `token.is_cancelled()` / `token.cancelled()` and exits on its own.
    pub fn cancel(&self, task_id: &str) -> bool {
        let map = self.entries.lock().unwrap();
        if let Some(entry) = map.get(task_id) {
            entry.token.cancel();
            true
        } else {
            false
        }
    }

    /// Cancel every known task (used by `shutdown`).
    pub fn cancel_all(&self) -> usize {
        let mut count = 0;
        for token in self.sessions.lock().unwrap().values() {
            if !token.is_cancelled() {
                token.cancel();
                count += 1;
            }
        }
        let map = self.entries.lock().unwrap();
        for entry in map.values() {
            if !entry.token.is_cancelled() {
                entry.token.cancel();
                count += 1;
            }
        }
        count
    }

    /// Number of tasks still logically running (probe or snapshot).
    pub fn active_count(&self) -> usize {
        self.entries
            .lock()
            .unwrap()
            .values()
            .filter(|entry| {
                if let Some(probe) = &entry.probe {
                    matches!(
                        probe.status,
                        FileOperationStatus::Pending | FileOperationStatus::Running
                    )
                } else if let Some(snapshot) = &entry.snapshot {
                    matches!(
                        snapshot.status,
                        FileOperationStatus::Pending | FileOperationStatus::Running
                    )
                } else {
                    false
                }
            })
            .count()
    }

    pub fn hide_finished(&self, id: &str) {
        if let Some(entry) = self.entries.lock().unwrap().get_mut(id) {
            if entry.snapshot.as_ref().is_some_and(|task| task.completed_at.is_some()) {
                entry.hidden = true;
            }
        }
    }

    pub fn clear_finished(&self) {
        self.entries.lock().unwrap().retain(|_, entry| {
            let probe_running = entry.probe.as_ref().is_some_and(|p| {
                matches!(
                    p.status,
                    FileOperationStatus::Pending | FileOperationStatus::Running
                )
            });
            let snapshot_running = entry.snapshot.as_ref().is_some_and(|s| {
                matches!(
                    s.status,
                    FileOperationStatus::Pending | FileOperationStatus::Running
                )
            });
            if entry.probe.is_some() {
                return probe_running;
            }
            entry.hidden = !snapshot_running;
            true
        });
    }
}

/// Build a demo task snapshot for the FFI `on_task_batch_updated` event probe.
pub fn make_probe_task_snapshot(
    id: &str,
    status: FileOperationStatus,
    completed_steps: u32,
    total_steps: u32,
    created_at: i64,
) -> FileTaskSnapshot {
    let total_bytes = 1_000_000_000u64;
    let bytes_transferred =
        (total_bytes as f64 * (completed_steps as f64 / total_steps.max(1) as f64)) as u64;
    FileTaskSnapshot {
        id: id.to_string(),
        op_type: FileOperationType::Copy,
        status,
        progress: FileOperationProgress {
            current_percent: None,
            current_file: format!("chunk-{completed_steps:04}.bin"),
            current_file_index: completed_steps,
            total_files: total_steps,
            bytes_transferred,
            total_bytes,
            speed: 64.0 * 1024.0 * 1024.0,
            item_results: Vec::<FileOperationItemResult>::new(),
        },
        source_device_id: Some("local".into()),
        target_device_id: Some("bench".into()),
        target_path: Some("/throttled-probe".into()),
        source_paths: vec!["/probe".into()],
        created_at,
        started_at: Some(created_at),
        completed_at: if status == FileOperationStatus::Completed {
            Some(created_at)
        } else {
            None
        },
        error: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    #[test]
    fn session_replacement_and_shutdown_are_isolated() {
        let registry = Arc::new(TaskRegistry::new());
        let first = registry.begin_session("a".into());
        let other = registry.begin_session("b".into());
        let next = registry.begin_session("a".into());
        assert!(first.token().is_cancelled());
        drop(first);
        assert!(!next.token().is_cancelled());
        assert!(!other.token().is_cancelled());
        assert_eq!(registry.cancel_all(), 2);
        assert!(next.token().is_cancelled() && other.token().is_cancelled());
        drop((other, next));
        assert!(registry.sessions.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn cancel_wakes_waiter_promptly() {
        let token = CancellationToken::new();
        let waiter = token.clone();
        let handle = tokio::spawn(async move {
            waiter.cancelled().await;
        });
        tokio::time::sleep(Duration::from_millis(20)).await;
        let started = Instant::now();
        token.cancel();
        handle.await.unwrap();
        assert!(started.elapsed() < Duration::from_millis(50));
        assert!(token.is_cancelled());
        // second cancel is idempotent
        token.cancel();
        token.cancelled().await;
    }

    #[tokio::test]
    async fn registry_lifecycle_and_cancel() {
        let registry = Arc::new(TaskRegistry::new());
        let token = registry.register_probe("p1", 100);
        assert_eq!(registry.active_count(), 1);
        assert_eq!(
            registry.probe_status("p1").unwrap().status,
            FileOperationStatus::Running
        );

        let reg = registry.clone();
        let waiter = token.clone();
        let worker = tokio::spawn(async move {
            waiter.cancelled().await;
            reg.finish_probe("p1", FileOperationStatus::Cancelled, 17, 2);
        });
        tokio::time::sleep(Duration::from_millis(10)).await;
        let cancel_at = Instant::now();
        assert!(registry.cancel("p1"));
        worker.await.unwrap();
        assert!(cancel_at.elapsed() < Duration::from_millis(50));
        let status = registry.probe_status("p1").unwrap();
        assert_eq!(status.status, FileOperationStatus::Cancelled);
        assert_eq!(status.completed_steps, 17);
        assert_eq!(status.emitted_batches, 2);
        assert_eq!(registry.active_count(), 0);
        assert!(!registry.cancel("missing"));
    }

    #[test]
    fn snapshot_registry_tracks_active_count() {
        let registry = TaskRegistry::new();
        let running = make_probe_task_snapshot("t1", FileOperationStatus::Running, 1, 10, 1);
        registry.upsert_snapshot(running);
        assert_eq!(registry.active_count(), 1);
        let done = make_probe_task_snapshot("t1", FileOperationStatus::Completed, 10, 10, 1);
        registry.upsert_snapshot(done);
        assert_eq!(registry.active_count(), 0);
        assert_eq!(
            registry.snapshot("t1").unwrap().status,
            FileOperationStatus::Completed
        );
        registry.clear_finished();
        assert!(registry.snapshot("t1").is_none());
    }
}
