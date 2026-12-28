//! Reference-counted, non-recursive local subscriptions. Each directory has
//! one FSEvents stream even when it is visible in several windows.
use notify::{RecommendedWatcher, RecursiveMode, Watcher};
use std::{collections::HashMap, path::Path, sync::Mutex};

struct Entry {
    users: usize,
    _watcher: RecommendedWatcher,
}

#[derive(Default)]
pub struct Subscriptions(Mutex<HashMap<String, Entry>>);

impl Subscriptions {
    pub fn watch(&self, path: String, changed: impl Fn() + Send + 'static) -> notify::Result<()> {
        let mut entries = self.0.lock().unwrap();
        if let Some(handle) = entries.get_mut(&path) {
            handle.users += 1;
            return Ok(());
        }
        let real = Path::new(&path).canonicalize()?;
        let root = real.clone();
        let mut watcher =
            notify::recommended_watcher(move |event: notify::Result<notify::Event>| match event {
                Ok(e) if e.kind.is_access() => {}
                Ok(e)
                    if e.paths.is_empty()
                        || e.paths
                            .iter()
                            .any(|p| p == &root || p.parent() == Some(&root)) =>
                {
                    changed()
                }
                Err(_) => changed(),
                _ => {}
            })?;
        watcher.watch(&real, RecursiveMode::NonRecursive)?;
        entries.insert(
            path,
            Entry {
                users: 1,
                _watcher: watcher,
            },
        );
        Ok(())
    }

    pub fn unwatch(&self, path: &str) {
        let mut entries = self.0.lock().unwrap();
        if let Some(handle) = entries.get_mut(path) {
            handle.users -= 1;
            if handle.users == 0 {
                let stopped = entries.remove(path);
                drop(entries);
                drop(stopped);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn watch_lifetime_and_change() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().display().to_string();
        let (tx, rx) = std::sync::mpsc::channel();
        let subs = Subscriptions::default();
        subs.watch(path.clone(), move || {
            let _ = tx.send(());
        })
        .unwrap();
        subs.watch(path.clone(), || {}).unwrap();
        assert_eq!(subs.0.lock().unwrap().len(), 1);
        subs.unwatch(&path);
        std::fs::write(tmp.path().join("file.txt"), b"data").unwrap();
        rx.recv_timeout(std::time::Duration::from_secs(3)).unwrap();
        subs.unwatch(&path);
        assert!(subs.0.lock().unwrap().is_empty());
    }
}
