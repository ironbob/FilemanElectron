//! Read-only, local status for one pane. Never send an entire repository
//! snapshot to the GUI when only a single directory is visible.
use fm_model::GitStatusBadge as Badge;
use std::{
    collections::HashMap,
    path::Path,
    process::Stdio,
    sync::Mutex,
    time::{Duration, Instant},
};
use tokio::{io::AsyncReadExt, process::Command, time::timeout};

#[derive(Default, Debug)]
pub struct Status {
    pub root: String,
    pub branch: Option<String>,
    pub ahead: u32,
    pub behind: u32,
    pub entries: HashMap<String, Badge>,
}

fn badge(xy: &[u8]) -> Option<Badge> {
    match xy {
        b"??" => Some(Badge::Untracked),
        b"DD" | b"AU" | b"UD" | b"UA" | b"DU" | b"AA" | b"UU" => Some(Badge::Conflicted),
        _ if xy.contains(&b'M') || xy.contains(&b'T') => Some(Badge::Modified),
        _ if xy.contains(&b'A') || xy.contains(&b'C') => Some(Badge::Added),
        _ if xy.contains(&b'D') => Some(Badge::Deleted),
        _ if xy.contains(&b'R') => Some(Badge::Renamed),
        _ => None,
    }
}

impl Status {
    fn parse(&mut self, prefix: &Path, output: &[u8]) -> bool {
        let mut collapsed = false;
        let mut records = output.split(|&b| b == 0);
        while let Some(record) = records.next() {
            if let Some(title) = record.strip_prefix(b"## ") {
                let Ok(s) = std::str::from_utf8(title) else {
                    continue;
                };
                let (base, progress) = s.split_once(" [").unwrap_or((s, ""));
                let name = base.split("...").next().unwrap_or("");
                if !name.is_empty() && !name.starts_with("HEAD (") {
                    self.branch = Some(
                        name.strip_prefix("No commits yet on ")
                            .or_else(|| name.strip_prefix("Initial commit on "))
                            .unwrap_or(name)
                            .into(),
                    );
                }
                for item in progress.trim_end_matches(']').split(", ") {
                    if let Some(n) = item.strip_prefix("ahead ") {
                        self.ahead = n.parse().unwrap_or(0);
                    }
                    if let Some(n) = item.strip_prefix("behind ") {
                        self.behind = n.parse().unwrap_or(0);
                    }
                }
                continue;
            }
            if record.len() < 4 || record[2] != b' ' {
                continue;
            }
            let xy = &record[..2];
            if xy.contains(&b'R') || xy.contains(&b'C') {
                records.next();
            }
            let Ok(name) = std::str::from_utf8(&record[3..]) else {
                continue;
            };
            let path = Path::new(name);
            collapsed |= xy == b"??" && path == prefix;
            if path.parent() != Some(prefix) {
                continue;
            }
            if let (Some(name), Some(b)) = (path.file_name().and_then(|s| s.to_str()), badge(xy)) {
                self.entries.insert(name.into(), b);
            }
        }
        collapsed
    }
}

// Do not inherit a terminal's GIT_DIR, helper paths, credentials or filters.
// Block repository-configured external helpers and optional index writes.
async fn git(dir: &Path, args: &[&str]) -> Option<Vec<u8>> {
    let mut child= Command::new("/usr/bin/sandbox-exec")
        .args(["-p",r#"(version 1)(allow default)(deny file-write*)(allow file-write* (literal "/dev/null"))(deny network*)(deny process-fork)"#,
               "/usr/bin/git","--no-optional-locks","-c","core.fsmonitor=false","-c","core.hooksPath=/dev/null","-c","core.untrackedCache=false"])
        .args(args).current_dir(dir).env_clear().env("PATH","/usr/bin:/bin")
        .env("LC_ALL","C").env("GIT_CONFIG_NOSYSTEM","1").env("GIT_CONFIG_GLOBAL","/dev/null")
        .env("GIT_TERMINAL_PROMPT","0").env("GIT_NO_LAZY_FETCH","1")
        .stdin(Stdio::null()).stderr(Stdio::null()).stdout(Stdio::piped()).kill_on_drop(true).spawn().ok()?;
    let mut bytes = vec![];
    const MAX: usize = 8 * 1024 * 1024;
    child
        .stdout
        .take()?
        .take(MAX as u64 + 1)
        .read_to_end(&mut bytes)
        .await
        .ok()?;
    if bytes.len() > MAX || !child.wait().await.ok()?.success() {
        return None;
    }
    Some(bytes)
}

async fn probe(path: String) -> Option<Status> {
    let dir = tokio::task::spawn_blocking(move || {
        let dir = Path::new(&path).canonicalize().ok()?;
        if !dir.ancestors().any(|p| p.join(".git").exists()) {
            return None;
        }
        Some(dir)
    })
    .await
    .ok()??;
    let root = String::from_utf8(git(&dir, &["rev-parse", "--show-toplevel"]).await?).ok()?;
    let root = root.strip_suffix('\n')?.to_owned();
    let prefix = dir.strip_prefix(&root).ok()?;
    let mut status = Status {
        root: root.clone(),
        ..Default::default()
    };
    if let Some(bytes) = git(
        &dir,
        &[
            "status",
            "--porcelain=v1",
            "-z",
            "--branch",
            "--untracked-files=normal",
            "--ignore-submodules=all",
            "--",
            ".",
        ],
    )
    .await
    {
        // Git can summarize a wholly untracked working directory as a
        // single "?? path/" record. Ask only for its direct files, respecting
        // ignore rules without traversing an entire untracked tree.
        if status.parse(prefix, &bytes) {
            if let Some(files) = git(
                &dir,
                &[
                    "ls-files",
                    "--others",
                    "--exclude-standard",
                    "-z",
                    "--",
                    ":(glob)*",
                ],
            )
            .await
            {
                for name in files
                    .split(|b| *b == 0)
                    .filter_map(|b| std::str::from_utf8(b).ok())
                {
                    if !name.is_empty() && !name.contains('/') {
                        status.entries.insert(name.into(), Badge::Untracked);
                    }
                }
            }
        }
    }
    Some(status)
}

#[derive(Default)]
pub struct RepositoryCache(Mutex<HashMap<String, Instant>>);
impl RepositoryCache {
    pub async fn status(&self, path: String, refresh: bool) -> Option<Status> {
        if !Path::new(&path).is_absolute() || fm_model::is_zip_virtual_path(&path) {
            return None;
        }
        {
            let mut misses = self.0.lock().ok()?;
            if refresh {
                misses.remove(&path);
            }
            if misses
                .get(&path)
                .is_some_and(|time| time.elapsed() < Duration::from_secs(30))
            {
                return None;
            }
        }
        let result = timeout(Duration::from_secs(5), probe(path.clone()))
            .await
            .ok()
            .flatten();
        if result.is_none() {
            let mut misses = self.0.lock().ok()?;
            if misses.len() >= 512 {
                misses.clear();
            }
            misses.insert(path, Instant::now());
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn parses_branch_conflicts_rename_and_direct_children() {
        let mut s = Status::default();
        s.parse(Path::new("sub"),b"## main...origin/main [ahead 2, behind 3]\0RM sub/new\0?? sub/old\0?? sub/a\nb\0?? sub/folder/\0 M sub/folder/inner\0UU sub/merge\0!! sub/ignored\0A  another\0");
        assert_eq!(
            (s.branch.as_deref(), s.ahead, s.behind),
            (Some("main"), 2, 3)
        );
        assert_eq!(s.entries.len(), 4);
        assert_eq!(s.entries["new"], Badge::Modified);
        assert_eq!(s.entries["a\nb"], Badge::Untracked);
        assert_eq!(s.entries["folder"], Badge::Untracked);
        assert_eq!(s.entries["merge"], Badge::Conflicted);
        for pair in [b"DD", b"AU", b"UD", b"UA", b"DU", b"AA", b"UU"] {
            assert_eq!(badge(pair), Some(Badge::Conflicted));
        }
        assert_eq!(badge(b"R "), Some(Badge::Renamed));
        assert_eq!(badge(b" D"), Some(Badge::Deleted));
        assert_eq!(badge(b"A "), Some(Badge::Added));
        let mut detached = Status::default();
        detached.parse(Path::new(""), b"## HEAD (no branch)\0 M file\0");
        assert_eq!(detached.branch, None);
        assert_eq!(detached.entries["file"], Badge::Modified);
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn real_git_index_unchanged_and_misses_expire_on_watch() {
        use std::fs;
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let dir = root.join("子目录");
        fs::create_dir(&dir).unwrap();
        let path = dir.display().to_string();
        let cache = RepositoryCache::default();
        assert!(cache.status(path.clone(), false).await.is_none());
        // Only the test fixture is created and staged here. Runtime code
        // above only invokes rev-parse and status.
        let setup = |args: &[&str]| {
            assert!(std::process::Command::new("/usr/bin/git")
                .env_clear()
                .env("PATH", "/usr/bin:/bin")
                .env("HOME", &root)
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .args([
                    "-c",
                    "core.hooksPath=/dev/null",
                    "-c",
                    "user.name=Fixture",
                    "-c",
                    "user.email=test@example.invalid"
                ])
                .args(args)
                .current_dir(&root)
                .status()
                .unwrap()
                .success());
        };
        setup(&["init", "-q", "-b", "main"]);
        fs::write(dir.join("stable"), "same").unwrap();
        fs::write(dir.join("changed"), "before").unwrap();
        setup(&["add", "--", "子目录"]);
        setup(&["commit", "-qm", "fixture"]);
        fs::write(dir.join("changed"), "after").unwrap();
        fs::write(dir.join("new name"), "new").unwrap();
        let index = root.join(".git/index");
        let sub = dir.join("nested");
        fs::create_dir(&sub).unwrap();
        fs::write(sub.join("visible"), "yes").unwrap();
        fs::write(sub.join("ignored"), "no").unwrap();
        fs::write(sub.join(".gitignore"), "ignored").unwrap();
        let nested = cache.status(sub.display().to_string(), true).await.unwrap();
        assert_eq!(nested.entries["visible"], Badge::Untracked);
        assert!(!nested.entries.contains_key("ignored"));
        fs::remove_dir_all(sub).unwrap();
        let before = fs::metadata(&index).unwrap().modified().unwrap();
        assert!(cache.status(path.clone(), false).await.is_none());
        let s = cache.status(path.clone(), true).await.unwrap();
        assert_eq!(s.branch.as_deref(), Some("main"));
        assert_eq!(s.root, root.display().to_string());
        assert_eq!(s.entries.len(), 2);
        assert_eq!(s.entries["changed"], Badge::Modified);
        assert_eq!(s.entries["new name"], Badge::Untracked);
        assert_eq!(before, fs::metadata(index).unwrap().modified().unwrap());
        assert!(!root.join(".git/index.lock").exists());
    }
}
