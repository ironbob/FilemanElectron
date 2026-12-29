use crate::{checksum, DirectoryWalker, Skipped};
use fm_adapter::Remote;
use fm_model::{ChecksumAlgo, CoreError, FileEntry, FileKind};
use fm_transfer::CancellationToken;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use tokio::io::AsyncReadExt;

const PREFIX: usize = 4096;
const GROUP_LIMIT: usize = 5000;

enum Fingerprint {
    Complete(String),
    Prefix([u8; 32]),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DuplicateStage {
    Scan,
    Prefix,
    Full,
}

#[derive(Debug, Clone, Copy)]
pub struct DuplicateProgress {
    pub stage: DuplicateStage,
    pub files: u64,
    pub candidates: u64,
    pub processed: u64,
}

#[derive(Debug)]
pub struct DuplicateFile {
    pub path: String,
    pub modified: String,
}

#[derive(Debug)]
pub struct DuplicateGroup {
    pub hash: String,
    pub size: u64,
    pub files: Vec<DuplicateFile>,
}

impl DuplicateGroup {
    pub fn redundant_bytes(&self) -> u64 {
        self.size
            .saturating_mul(self.files.len().saturating_sub(1) as u64)
    }
}

#[derive(Debug)]
pub struct DuplicateReport {
    pub groups: Vec<DuplicateGroup>,
    pub group_count: usize,
    pub redundant_bytes: u64,
    pub files: u64,
    pub skipped: Skipped,
}

// For a longer file, close the bounded pipe as soon as the prefix arrives.
// A partial read is a filter only, never proof that files are duplicates.
async fn prefix(io: &dyn Remote, path: &str) -> Result<[u8; 32], CoreError> {
    let (mut read, write) = tokio::io::duplex(PREFIX);
    let mut bytes = [0; PREFIX];
    let consume = async {
        let read_prefix = read.read_exact(&mut bytes);
        tokio::pin!(read_prefix);
        let result = tokio::select! {
            res = &mut read_prefix => res,
            status = io.read_into(path, Box::new(write)) => {
                status?;
                read_prefix.await
            }
        };
        result.map_err(|e| CoreError::Io {
            detail: e.to_string(),
        })?;
        Ok::<_, CoreError>(())
    };
    tokio::time::timeout(io.read_timeout(), consume)
        .await
        .map_err(|_| CoreError::Io {
            detail: "Prefix read timed out".into(),
        })??;
    Ok(Sha256::digest(bytes).into())
}

async fn stat(io: &dyn Remote, file: &DuplicateFile, size: u64) -> Result<FileEntry, CoreError> {
    let entry = tokio::time::timeout(io.read_timeout(), io.stat(&file.path))
        .await
        .map_err(|_| CoreError::Io {
            detail: "File query timed out".into(),
        })??;
    entry
        .filter(|e| {
            e.kind == FileKind::File
                && e.path == file.path
                && e.size == size
                && e.modified_time == file.modified
                && e.symlink_target.is_none()
        })
        .ok_or_else(|| CoreError::Io {
            detail: "File changed while scanning".into(),
        })
}

fn finish(mut groups: Vec<DuplicateGroup>, files: u64, skipped: Skipped) -> DuplicateReport {
    groups.retain(|g| g.files.len() > 1);
    let group_count = groups.len();
    let redundant_bytes = groups
        .iter()
        .map(|g| g.redundant_bytes())
        .fold(0u64, u64::saturating_add);
    groups.sort_unstable_by(|a, b| {
        b.redundant_bytes()
            .cmp(&a.redundant_bytes())
            .then_with(|| a.hash.cmp(&b.hash))
    });
    groups.truncate(GROUP_LIMIT);
    for group in &mut groups {
        group.files.sort_unstable_by(|a, b| {
            b.modified
                .cmp(&a.modified)
                .then_with(|| a.path.cmp(&b.path))
        });
    }
    DuplicateReport {
        groups,
        group_count,
        redundant_bytes,
        files,
        skipped,
    }
}

pub async fn duplicates(
    io: &dyn Remote,
    root: &str,
    min_size: u64,
    cancel: &CancellationToken,
    mut report: impl FnMut(DuplicateProgress, &str),
) -> Result<DuplicateReport, CoreError> {
    let mut walker = DirectoryWalker::new(io, root, cancel);
    let mut progress = DuplicateProgress {
        stage: DuplicateStage::Scan,
        files: 0,
        candidates: 0,
        processed: 0,
    };
    let mut sizes: HashMap<u64, Vec<DuplicateFile>> = HashMap::new();
    report(progress, root);
    while let Some(file) = walker.next_entry().await? {
        if file.kind != FileKind::File
            || file.size < min_size
            || file
                .path
                .split('/')
                .any(|part| part == ".fileman-recycle-bin")
        {
            continue;
        }
        progress.files += 1;
        report(progress, &file.path);
        sizes.entry(file.size).or_default().push(DuplicateFile {
            path: file.path,
            modified: file.modified_time,
        });
    }
    let mut skipped = walker.skipped;
    sizes.retain(|_, files| files.len() > 1);
    progress.stage = DuplicateStage::Prefix;
    progress.candidates = sizes.values().map(|v| v.len() as u64).sum();
    report(progress, root);
    let mut prefixes: HashMap<(u64, [u8; 32]), Vec<DuplicateFile>> = HashMap::new();
    let mut full: HashMap<(u64, String), Vec<DuplicateFile>> = HashMap::new();
    for (size, files) in sizes {
        for file in files {
            let filter = async {
                let entry = stat(io, &file, size).await?;
                if size <= PREFIX as u64 {
                    // The complete file fits in the prefix. Reuse that full digest.
                    checksum(io, &entry, ChecksumAlgo::Sha256, cancel, |_| {})
                        .await
                        .map(Fingerprint::Complete)
                } else {
                    prefix(io, &file.path).await.map(Fingerprint::Prefix)
                }
            };
            let key = tokio::select! {
                biased;
                _ = cancel.cancelled() => return Err(CoreError::Cancelled),
                result = filter => result,
            };
            progress.processed += 1;
            report(progress, &file.path);
            match key {
                Ok(Fingerprint::Complete(hash)) => full.entry((size, hash)).or_default().push(file),
                Ok(Fingerprint::Prefix(hash)) => {
                    prefixes.entry((size, hash)).or_default().push(file)
                }
                Err(CoreError::Cancelled) => return Err(CoreError::Cancelled),
                Err(error) => skipped.record(&file.path, error),
            }
        }
    }
    prefixes.retain(|_, files| files.len() > 1);
    progress.stage = DuplicateStage::Full;
    progress.processed = 0;
    progress.candidates = prefixes.values().map(|v| v.len() as u64).sum();
    report(progress, root);
    for ((size, _), files) in prefixes {
        for file in files {
            let hash = async {
                let entry = stat(io, &file, size).await?;
                checksum(io, &entry, ChecksumAlgo::Sha256, cancel, |_| {}).await
            };
            let key = tokio::select! {
                biased;
                _ = cancel.cancelled() => return Err(CoreError::Cancelled),
                result = hash => result,
            };
            progress.processed += 1;
            report(progress, &file.path);
            match key {
                Ok(hash) => full.entry((size, hash)).or_default().push(file),
                Err(CoreError::Cancelled) => return Err(CoreError::Cancelled),
                Err(error) => skipped.record(&file.path, error),
            }
        }
    }
    if cancel.is_cancelled() {
        return Err(CoreError::Cancelled);
    }
    let groups = full
        .into_iter()
        .filter(|(_, files)| files.len() > 1)
        .map(|((size, hash), files)| DuplicateGroup { size, hash, files })
        .collect();
    Ok(finish(groups, progress.files, skipped))
}

#[cfg(test)]
mod tests {
    use super::*;
    use fm_adapter::{Input, Output};
    use std::sync::Mutex;
    use tokio::io::AsyncWriteExt;

    struct Tree {
        entries: Vec<FileEntry>,
        reads: Mutex<Vec<String>>,
    }

    fn fixture() -> Tree {
        let mut entries = vec![
            FileEntry::dir("root", "/root", "1"),
            FileEntry::dir("sub", "/root/sub", "1"),
            FileEntry::dir("denied", "/root/denied", "1"),
        ];
        let mut link = FileEntry::dir("loop", "/root/sub/loop", "1");
        link.symlink_target = Some("/root".into());
        entries.push(link);
        for (path, size) in [
            ("a", 8192),
            ("sub/b", 8192),
            ("other-prefix", 8192),
            ("other-tail", 8192),
            ("denied-read", 8192),
            ("only", 20),
            ("short", 3),
            ("sub/short", 3),
            ("empty", 0),
        ] {
            entries.push(FileEntry::file(
                path.rsplit('/').next().unwrap(),
                format!("/root/{path}"),
                size,
                if path == "sub/b" { "2" } else { "1" },
            ));
        }
        Tree {
            entries,
            reads: Mutex::new(Vec::new()),
        }
    }

    #[async_trait::async_trait]
    impl Remote for Tree {
        async fn list(&self, path: &str) -> Result<Vec<FileEntry>, CoreError> {
            assert!(!path.contains("loop"));
            if path.ends_with("denied") {
                return Err(CoreError::PermissionDenied {
                    detail: path.into(),
                });
            }
            Ok(self
                .entries
                .iter()
                .filter(|e| e.path.rsplit_once('/').unwrap().0 == path)
                .cloned()
                .collect())
        }
        async fn stat(&self, path: &str) -> Result<Option<FileEntry>, CoreError> {
            Ok(self.entries.iter().find(|e| e.path == path).cloned())
        }
        async fn read_into(&self, path: &str, mut output: Output) -> Result<(), CoreError> {
            self.reads.lock().unwrap().push(path.into());
            if path.ends_with("denied-read") {
                return Err(CoreError::PermissionDenied {
                    detail: path.into(),
                });
            }
            let mut bytes = vec![7; self.stat(path).await?.unwrap().size as usize];
            if path.ends_with("other-prefix") {
                bytes[0] = 2;
            }
            if path.ends_with("other-tail") {
                bytes[PREFIX] = 2;
            }
            output.write_all(&bytes).await.unwrap();
            Ok(())
        }
        async fn write_new(&self, _: &str, _: Input, _: u64) -> Result<(), CoreError> {
            unreachable!()
        }
        async fn mkdir(&self, _: &str) -> Result<(), CoreError> {
            unreachable!()
        }
        async fn rename(&self, _: &str, _: &str) -> Result<(), CoreError> {
            unreachable!()
        }
        async fn remove(&self, _: &str, _: bool) -> Result<(), CoreError> {
            unreachable!()
        }
    }

    #[tokio::test]
    async fn funnel_skips_links_errors_and_singletons() {
        let tree = fixture();
        let mut stages = vec![];
        let found = duplicates(&tree, "/root", 1, &CancellationToken::new(), |p, _| {
            if stages.last().map(|(stage, _)| *stage) != Some(p.stage) {
                stages.push((p.stage, p.candidates));
            }
        })
        .await
        .unwrap();
        assert_eq!(
            stages,
            [
                (DuplicateStage::Scan, 0),
                (DuplicateStage::Prefix, 7),
                (DuplicateStage::Full, 3)
            ]
        );
        assert_eq!(found.files, 8);
        assert_eq!(found.skipped.count, 2);
        assert_eq!(found.groups.len(), 2);
        assert_eq!(found.redundant_bytes, 8192 + 3);
        let large = &found.groups[0];
        assert_eq!(large.files.len(), 2);
        assert_eq!(large.files[0].path, "/root/sub/b");
        assert_eq!(large.files[1].path, "/root/a");
        let reads = tree.reads.lock().unwrap();
        let count = |name: &str| reads.iter().filter(|path| path.as_str() == name).count();
        assert_eq!(count("/root/only"), 0);
        assert_eq!(count("/root/other-prefix"), 1);
        assert_eq!(count("/root/short"), 1);
        assert_eq!(count("/root/other-tail"), 2);
    }

    #[tokio::test]
    async fn rejects_untrusted_children_and_cancels_all_stages() {
        for stage in [
            DuplicateStage::Scan,
            DuplicateStage::Prefix,
            DuplicateStage::Full,
        ] {
            let token = CancellationToken::new();
            let result = duplicates(&fixture(), "/root", 1, &token, |p, _| {
                if p.stage == stage {
                    token.cancel();
                }
            })
            .await;
            assert!(matches!(result, Err(CoreError::Cancelled)));
        }
        let mut tree = fixture();
        tree.entries[1].name = "..".into();
        let result = duplicates(&tree, "/root", 1, &CancellationToken::new(), |_, _| {}).await;
        assert!(matches!(result, Err(CoreError::Protocol { .. })));
    }

    #[test]
    fn truncated_report_keeps_global_total() {
        let all = (1..=GROUP_LIMIT + 1)
            .map(|n| DuplicateGroup {
                hash: n.to_string(),
                size: n as u64,
                files: ["one", "two", "three"]
                    .map(|name| DuplicateFile {
                        path: name.into(),
                        modified: "1".into(),
                    })
                    .into(),
            })
            .collect();
        let found = finish(all, 15003, Skipped::default());
        assert_eq!(found.group_count, 5001);
        assert_eq!(found.groups.len(), 5000);
        assert_eq!(found.groups.first().unwrap().size, 5001);
        assert_eq!(found.redundant_bytes, 5001 * 5002);
    }
}
