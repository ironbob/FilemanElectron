//! Breadth-first walk shared by content tools. Never trust a server-supplied
//! path to identify a child of the directory just listed.
use fm_adapter::{remote_child, Remote};
use fm_model::{CoreError, FileEntry, FileKind};
use fm_transfer::CancellationToken;
use std::collections::{HashSet, VecDeque};

#[derive(Default, Debug)]
pub struct Skipped {
    pub count: u64,
    pub examples: Vec<String>,
}

impl Skipped {
    pub fn record(&mut self, path: &str, error: impl std::fmt::Display) {
        self.count += 1;
        if self.examples.len() < 10 {
            self.examples.push(format!("{path} — {error}"));
        }
    }
}

pub struct DirectoryWalker<'a> {
    io: &'a dyn Remote,
    cancel: &'a CancellationToken,
    root: &'a str,
    pending: VecDeque<String>,
    entries: std::vec::IntoIter<FileEntry>,
    consecutive_errors: u32,
    pub skipped: Skipped,
}

impl<'a> DirectoryWalker<'a> {
    pub fn new(io: &'a dyn Remote, root: &'a str, cancel: &'a CancellationToken) -> Self {
        Self {
            io,
            cancel,
            root,
            pending: VecDeque::from([root.to_owned()]),
            entries: Vec::new().into_iter(),
            consecutive_errors: 0,
            skipped: Skipped::default(),
        }
    }

    async fn children(&self, path: &str) -> Result<Vec<FileEntry>, CoreError> {
        // Recheck a queued directory in case it was replaced by a link.
        if !self
            .io
            .stat(path)
            .await?
            .is_some_and(|e| e.kind == FileKind::Dir && e.symlink_target.is_none())
        {
            return Err(CoreError::PermissionDenied {
                detail: path.into(),
            });
        }
        let mut items = self.io.list(path).await?;
        let mut names = HashSet::new();
        for item in &items {
            if item.path != remote_child(path, &item.name)? || !names.insert(&item.name) {
                return Err(CoreError::Protocol {
                    detail: "Invalid or duplicate directory entry".into(),
                });
            }
        }
        items.retain(|e| e.kind != FileKind::Symlink && e.symlink_target.is_none());
        Ok(items)
    }

    /// Yields both directories and files, excluding the root and all links.
    pub async fn next_entry(&mut self) -> Result<Option<FileEntry>, CoreError> {
        loop {
            if self.cancel.is_cancelled() {
                return Err(CoreError::Cancelled);
            }
            if let Some(entry) = self.entries.next() {
                if entry.kind == FileKind::Dir {
                    self.pending.push_back(entry.path.clone());
                }
                return Ok(Some(entry));
            }
            let Some(path) = self.pending.pop_front() else {
                return Ok(None);
            };
            let result = tokio::select! {
                biased;
                _ = self.cancel.cancelled() => return Err(CoreError::Cancelled),
                res = tokio::time::timeout(self.io.read_timeout(), self.children(&path)) =>
                    res.unwrap_or_else(|_| Err(CoreError::Io { detail: "Directory request timed out".into() })),
            };
            match result {
                Ok(entries) => {
                    self.consecutive_errors = 0;
                    self.entries = entries.into_iter();
                }
                Err(error) => {
                    self.consecutive_errors += 1;
                    if path == self.root
                        || self.consecutive_errors >= 20
                        || matches!(
                            error,
                            CoreError::Cancelled | CoreError::DeviceOffline { .. }
                        )
                    {
                        return Err(error);
                    }
                    self.skipped.record(&path, error);
                }
            }
        }
    }
}
