//! A queued copy is bound to the same live sessions used during validation.
//! Both endpoints stream through bounded pipes, including device-to-device.
use super::*;
use devices::{timed, timed_for, valid_path};
use fm_adapter::{remote_child, Input, Output, Remote};
use model::{
    ConflictStrategy, CoreError, FileEntry, FileKind, FileOperationType as Op, FileTaskSnapshot,
};
use std::path::Path;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

fn failure(err: impl ToString) -> CoreError {
    CoreError::Io {
        detail: err.to_string(),
    }
}
fn check(token: &CancellationToken) -> Result<(), CoreError> {
    if token.is_cancelled() {
        Err(CoreError::Cancelled)
    } else {
        Ok(())
    }
}

struct Mac(LocalAdapter);
#[async_trait::async_trait]
impl Remote for Mac {
    async fn stat(&self, path: &str) -> Result<Option<FileEntry>, CoreError> {
        match self.0.stat(path).await {
            Ok(meta) => Ok(Some(meta)),
            Err(CoreError::NotFound { .. }) => Ok(None),
            Err(e) => Err(e),
        }
    }
    async fn list(&self, path: &str) -> Result<Vec<FileEntry>, CoreError> {
        self.0.list_dir(path, &Default::default()).await
    }
    async fn read_into(&self, path: &str, mut sink: Output) -> Result<(), CoreError> {
        let mut file = tokio::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path)
            .await
            .map_err(failure)?;
        if !file.metadata().await.map_err(failure)?.is_file() {
            return Err(failure("Not a regular file"));
        }
        tokio::io::copy(&mut file, &mut sink)
            .await
            .map_err(failure)?;
        sink.shutdown().await.map_err(failure)
    }
    async fn write_new(&self, path: &str, mut data: Input, length: u64) -> Result<(), CoreError> {
        let mut file = tokio::fs::File::create_new(path).await.map_err(failure)?;
        let written = tokio::io::copy(&mut data, &mut file)
            .await
            .map_err(failure)?;
        if written != length {
            return Err(failure("Incomplete download"));
        }
        file.flush().await.map_err(failure)?;
        file.sync_all().await.map_err(failure)
    }
    async fn mkdir(&self, path: &str) -> Result<(), CoreError> {
        tokio::fs::create_dir(path).await.map_err(failure)
    }
    async fn rename(&self, path: &str, dest: &str) -> Result<(), CoreError> {
        fm_transfer::local::exclusive_rename(Path::new(path), Path::new(dest)).map_err(failure)
    }
    async fn remove(&self, path: &str, directory: bool) -> Result<(), CoreError> {
        if directory {
            tokio::fs::remove_dir(path).await
        } else {
            tokio::fs::remove_file(path).await
        }
        .map_err(failure)
    }
}

#[derive(Clone)]
pub(super) struct Route {
    pub from: String,
    pub to: String,
    pub(super) promised_name: Option<String>,
    pub(super) source: Arc<dyn Remote>,
    target: Arc<dyn Remote>,
    pub(super) originals: Vec<FileEntry>,
    pub(super) rename_targets: Vec<String>,
    replacements: std::collections::HashMap<String, FileEntry>,
    local_identities: Vec<fm_transfer::local::SourceIdentity>,
}

pub(super) fn endpoint(
    state: &RuntimeState,
    id: &str,
    path: &str,
    protect_root: bool,
) -> Result<Arc<dyn Remote>, CoreError> {
    if !valid_path(path) || (protect_root && path == "/") {
        return Err(failure("Invalid device path"));
    }
    if id == LOCAL_DEVICE_ID {
        return Ok(Arc::new(Mac(state.local.clone())));
    }
    let session = state.devices.access(id, path)?;
    if protect_root && session.root == path {
        return Err(CoreError::ReadOnlyPath { path: path.into() });
    }
    Ok(session.io.clone())
}

pub(super) async fn required(io: &dyn Remote, path: &str) -> Result<FileEntry, CoreError> {
    timed(io.stat(path))
        .await?
        .ok_or_else(|| CoreError::NotFound { path: path.into() })
}
// Plan using the device's namespace, never the host filesystem. A target that
// is another source is occupied too, so partially completed jobs cannot clobber it.
pub(super) async fn rename_plan(
    state: &RuntimeState,
    id: &str,
    paths: &[String],
    names: &[String],
) -> Result<Vec<Option<String>>, CoreError> {
    if paths.len() != names.len() || id == LOCAL_DEVICE_ID {
        return Err(failure("Invalid remote rename request"));
    }
    let mut seen = std::collections::HashMap::new();
    let mut sources = std::collections::HashSet::new();
    let mut targets = Vec::with_capacity(paths.len());
    for (index, (path, name)) in paths.iter().zip(names).enumerate() {
        let io = endpoint(state, id, path, true)?;
        io.check_write(path)?;
        if !sources.insert(path) {
            return Err(failure("Repeated rename source"));
        }
        let parent = model::parent_path(path).ok_or_else(|| failure("Missing parent"))?;
        if !fm_transfer::local::valid_leaf(name) {
            targets.push(None);
            continue;
        }
        let dest = remote_child(&parent, name)?;
        endpoint(state, id, &dest, true)?;
        io.check_write(&dest)?;
        if let Some(previous) = seen.insert(dest.to_lowercase(), index) {
            targets[previous] = None;
            targets.push(None);
        } else if &dest != path && timed(io.stat(&dest)).await?.is_some() {
            targets.push(None);
        } else {
            targets.push(Some(dest));
        }
    }
    Ok(targets)
}

pub(super) async fn prepare(
    state: &RuntimeState,
    op: Op,
    from: String,
    to: String,
    paths: &[String],
    dest: Option<&str>,
) -> Result<Route, CoreError> {
    if !(matches!(op, Op::Copy | Op::Move)
        || from == to
            && matches!(
                op,
                Op::Mkdir
                    | Op::Touch
                    | Op::Delete
                    | Op::Rename
                    | Op::BatchRename
                    | Op::Recycle
                    | Op::Restore
                    | Op::Archive
            ))
    {
        return Err(CoreError::UnsupportedCapability {
            cap: format!("{op:?}"),
        });
    }
    let source = endpoint(state, &from, &paths[0], true)?;
    let target = match op {
        Op::Copy | Op::Move | Op::Rename => endpoint(
            state,
            &to,
            dest.ok_or_else(|| failure("Destination missing"))?,
            op == Op::Rename,
        )?,
        _ => source.clone(),
    };
    let mut originals = Vec::new();
    for path in paths {
        endpoint(state, &from, path, true)?;
        if op != Op::Copy {
            source.check_write(path)?;
        }
        if let Some(destination) = dest {
            if op == Op::Rename {
                target.check_write(destination)?;
            } else if matches!(op, Op::Copy | Op::Move) {
                let leaf = path.rsplit('/').next().unwrap_or_default();
                target.check_write(&remote_child(destination, leaf)?)?;
            }
        }
        if !matches!(op, Op::Touch | Op::Mkdir) {
            let item = required(source.as_ref(), path).await?;
            if from == to
                && item.kind == FileKind::Dir
                && dest.is_some_and(|d| Path::new(d).starts_with(path))
            {
                return Err(failure("Cannot transfer a folder into itself"));
            }
            originals.push(item);
        }
    }
    let local_identities = if op == Op::Move && from == LOCAL_DEVICE_ID {
        let items = paths.to_owned();
        tokio::task::spawn_blocking(move || fm_transfer::local::identify_sources(op, &items))
            .await
            .map_err(failure)??
    } else {
        Vec::new()
    };
    Ok(Route {
        promised_name: None,
        rename_targets: Vec::new(),
        replacements: Default::default(),
        local_identities,
        from,
        to,
        source,
        target,
        originals,
    })
}

async fn recycle_destination(io: &dyn Remote, path: &str, task: &str) -> Result<String, CoreError> {
    let parent = model::parent_path(path).ok_or_else(|| failure("Missing parent"))?;
    let leaf = path
        .rsplit('/')
        .next()
        .ok_or_else(|| failure("Missing filename"))?;
    if path.split('/').any(|part| part == ".fileman-recycle-bin") {
        return Err(failure("Item already in the recycle bin"));
    }
    let bin = remote_child(&parent, ".fileman-recycle-bin")?;
    let folder = remote_child(&bin, task)?;
    for dir in [&bin, &folder] {
        io.check_write(dir)?;
        if timed(io.stat(dir)).await?.is_none() {
            timed(io.mkdir(dir)).await?;
        }
        let entry = required(io, dir).await?;
        if entry.kind != FileKind::Dir || entry.symlink_target.is_some() {
            return Err(failure("Invalid recycle directory"));
        }
    }
    let dest = remote_child(&folder, leaf)?;
    io.check_write(&dest)?;
    Ok(dest)
}

async fn tree(
    io: &dyn Remote,
    root: FileEntry,
    token: &CancellationToken,
) -> Result<Vec<FileEntry>, CoreError> {
    let mut all = vec![root];
    let mut idx = 0;
    while idx < all.len() {
        check(token)?;
        if all[idx].kind == FileKind::Dir {
            let path = all[idx].path.clone();
            let children = timed(io.list(&path)).await?;
            for child in &children {
                if child.path != remote_child(&path, &child.name)? || child.path.len() > 16384 {
                    return Err(failure("Invalid directory entry"));
                }
            }
            all.extend(children);
        }
        idx += 1;
    }
    Ok(all)
}

// History owns validation metadata only. A retry must use a freshly resolved
// connection to the same endpoint, and cannot inherit new replacement rights.
#[derive(Clone)]
pub(super) struct Replay {
    from: String,
    to: String,
    profiles: Vec<(model::DeviceConfig, Option<String>)>,
    originals: Vec<FileEntry>,
    names: Vec<String>,
    replacements: std::collections::HashMap<String, FileEntry>,
    local_ids: Vec<fm_transfer::local::SourceIdentity>,
}

impl Replay {
    fn profiles(
        state: &RuntimeState,
        a: &str,
        b: &str,
    ) -> Result<Vec<(model::DeviceConfig, Option<String>)>, CoreError> {
        Ok(state
            .storage
            .connections()?
            .into_iter()
            .filter(|c| c.config.id == a || c.config.id == b)
            .map(|c| (c.config, c.fingerprint))
            .collect())
    }
    pub(super) async fn restore(
        &self,
        state: &RuntimeState,
        op: Op,
        paths: &[String],
        dest: Option<&str>,
        indices: &[usize],
    ) -> Result<Route, CoreError> {
        if self.profiles != Self::profiles(state, &self.from, &self.to)? {
            return Err(failure("Device settings changed since the original task"));
        }
        let mut route = prepare(state, op, self.from.clone(), self.to.clone(), paths, dest).await?;
        for (i, old) in indices.iter().copied().enumerate() {
            if route.originals.get(i) != self.originals.get(old)
                || route.local_identities.get(i) != self.local_ids.get(old)
            {
                return Err(failure("Source changed since the original task"));
            }
        }
        if op == Op::BatchRename {
            let names: Vec<_> = indices.iter().map(|&i| self.names[i].clone()).collect();
            route.rename_targets = rename_plan(state, &self.from, paths, &names)
                .await?
                .into_iter()
                .collect::<Option<Vec<_>>>()
                .ok_or_else(|| failure("Conflicting rename targets"))?;
        }
        route.replacements = self.replacements.clone();
        Ok(route)
    }
}

impl Route {
    pub(super) fn replay(&self, state: &RuntimeState) -> Result<Replay, CoreError> {
        Ok(Replay {
            from: self.from.clone(),
            to: self.to.clone(),
            profiles: Replay::profiles(state, &self.from, &self.to)?,
            originals: self.originals.clone(),
            names: self
                .rename_targets
                .iter()
                .map(|p| p.rsplit('/').next().unwrap_or_default().to_string())
                .collect(),
            replacements: self.replacements.clone(),
            local_ids: self.local_identities.clone(),
        })
    }

    pub(super) async fn review(&mut self, parent: &str) -> Result<(Vec<String>, bool), CoreError> {
        let mut collisions = vec![];
        let mut unique = std::collections::HashSet::new();
        let mut safe = true;
        for src in &self.originals {
            let path = remote_child(parent, &src.name)?;
            if !unique.insert(path.to_lowercase()) {
                safe = false;
            }
            if let Some(old) = timed(self.target.stat(&path)).await? {
                collisions.push(path.clone());
                if src.kind != FileKind::File
                    || old.kind != FileKind::File
                    || (self.from == self.to
                        && self
                            .originals
                            .iter()
                            .any(|entry| entry.path.to_lowercase() == path.to_lowercase()))
                {
                    safe = false;
                }
                self.replacements.insert(path, old);
            }
        }
        Ok((collisions, safe && !self.replacements.is_empty()))
    }

    pub(super) fn confirm(
        &mut self,
        state: &RuntimeState,
        parent: &str,
        strategy: ConflictStrategy,
    ) -> Result<(), CoreError> {
        for (id, path, io) in [
            (&self.from, self.originals[0].path.as_str(), &self.source),
            (&self.to, parent, &self.target),
        ] {
            if id != LOCAL_DEVICE_ID && !Arc::ptr_eq(&state.devices.access(id, path)?.io, io) {
                return Err(failure("Connection changed during transfer confirmation"));
            }
        }
        if strategy != ConflictStrategy::Overwrite {
            self.replacements.clear();
        }
        Ok(())
    }

    // Never remove the previous file before publishing its replacement.
    // Keep a unique recovery path if another writer or a disconnect blocks rollback.
    async fn publish_file(&self, staged: &str, dest: &str) -> Result<(), CoreError> {
        let target = self.target.as_ref();
        let Some(expected) = self.replacements.get(dest) else {
            return timed(target.rename(staged, dest)).await;
        };
        if &required(target, dest).await? != expected {
            return Err(failure("Destination changed after confirmation"));
        }
        let staged_file = required(target, staged).await?;
        if staged_file.kind != FileKind::File {
            return Err(failure("Expected a staged regular file"));
        }
        let parent = model::parent_path(dest).ok_or_else(|| failure("Missing parent"))?;
        let backup = remote_child(
            &parent,
            &format!(".fileman-backup-{}", uuid::Uuid::new_v4()),
        )?;
        if let Err(e) = timed(target.rename(dest, &backup)).await {
            return Err(failure(format!(
                "{e}. Check original and recovery path: {backup}"
            )));
        }
        let publish = async {
            let moved = required(target, &backup).await?;
            if moved.kind != FileKind::File
                || moved.size != expected.size
                || moved.modified_time != expected.modified_time
            {
                return Err(failure("Destination changed during replacement"));
            }
            timed(target.rename(staged, dest)).await?;
            let result = required(target, dest).await?;
            if result.kind != FileKind::File || result.size != staged_file.size {
                return Err(failure("Incomplete replacement"));
            }
            Ok(())
        }
        .await;
        if let Err(e) = publish {
            if timed(target.rename(&backup, dest)).await.is_err() {
                return Err(failure(format!("{e}. Original retained at {backup}")));
            }
            return Err(e);
        }
        if let Err(e) = timed(target.remove(&backup, false)).await {
            return Err(failure(format!(
                "Replacement published. Check backup {backup}: {e}"
            )));
        }
        Ok(())
    }

    async fn destination(
        &self,
        source: &FileEntry,
        parent: &str,
        strategy: ConflictStrategy,
        creating_archive: bool,
    ) -> Result<Option<String>, CoreError> {
        // Finder has already assigned the final filename, including any suffix.
        // The final exclusive rename also protects against races after stat.
        let dst = remote_child(
            parent,
            self.promised_name.as_deref().unwrap_or(&source.name),
        )?;
        let existing = timed(self.target.stat(&dst)).await?;
        if let Some(expected) = self.replacements.get(&dst) {
            if existing.as_ref() != Some(expected) {
                return Err(failure("Destination changed after confirmation"));
            }
            return Ok(Some(dst));
        }
        if existing.is_none() {
            return Ok(Some(dst));
        }
        if self.promised_name.is_some() {
            return Err(failure(format!("Already exists: {dst}")));
        }
        match strategy {
            ConflictStrategy::Skip => return Ok(None),
            ConflictStrategy::Overwrite => return Err(failure(format!("Already exists: {dst}"))),
            ConflictStrategy::Rename => {}
        }
        let name = Path::new(&source.name);
        let mut stem = source.name.as_str();
        if source.kind == FileKind::File {
            stem = name.file_stem().and_then(|x| x.to_str()).unwrap_or(stem);
        }
        let ext = &source.name[stem.len()..];
        let word = (creating_archive || (self.from == self.to && dst == source.path))
            .then(fm_transfer::local::duplicate_word);
        let first = if word.is_some() { 1 } else { 2 };
        for i in first..=10_000 {
            let name = fm_transfer::local::numbered_name(stem, ext, word.as_deref(), i);
            let candidate = remote_child(parent, &name)?;
            if timed(self.target.stat(&candidate)).await?.is_none() {
                return Ok(Some(candidate));
            }
        }
        Err(failure("No free destination name"))
    }

    async fn stream(
        &self,
        source: &FileEntry,
        dest: &str,
        mut progress: impl FnMut(u64),
    ) -> Result<(), CoreError> {
        let (mut read, writer) = tokio::io::duplex(256 * 1024);
        let (reader, mut write) = tokio::io::duplex(256 * 1024);
        let transfer = async move {
            let mut count = 0u64;
            let mut buf = vec![0u8; 128 * 1024];
            loop {
                let n = timed_for(self.source.read_timeout(), async {
                    read.read(&mut buf).await.map_err(failure)
                })
                .await?;
                if n == 0 {
                    break;
                }
                count += n as u64;
                if count > source.size {
                    return Err(failure("Source grew during copy"));
                }
                timed(async { write.write_all(&buf[..n]).await.map_err(failure) }).await?;
                progress(n as u64);
            }
            if count != source.size {
                return Err(failure("Source truncated during copy"));
            }
            write.shutdown().await.map_err(failure)
        };
        tokio::try_join!(
            self.source.read_into(&source.path, Box::new(writer)),
            transfer,
            self.target.write_new(dest, Box::new(reader), source.size)
        )?;
        Ok(())
    }
    // A matching size alone cannot authorize deletion. Compare bytes while the
    // destination is still staged, with bounded buffering on both endpoints.
    async fn verify(
        &self,
        item: &FileEntry,
        path: &str,
        token: &CancellationToken,
    ) -> Result<(), CoreError> {
        let (mut left, left_sink) = tokio::io::duplex(128 * 1024);
        let (mut right, right_sink) = tokio::io::duplex(128 * 1024);
        let compare = async move {
            let mut a = vec![0u8; 128 * 1024];
            let mut b = vec![0u8; 128 * 1024];
            let mut remaining = item.size;
            while remaining > 0 {
                let n = remaining.min(a.len() as u64) as usize;
                timed_for(
                    self.source.read_timeout().max(self.target.read_timeout()),
                    async {
                        tokio::try_join!(
                            left.read_exact(&mut a[..n]),
                            right.read_exact(&mut b[..n])
                        )
                        .map_err(failure)?;
                        Ok(())
                    },
                )
                .await?;
                if a[..n] != b[..n] {
                    return Err(failure("Move verification failed. The source was kept."));
                }
                remaining -= n as u64;
            }
            let lengths = timed_for(
                self.source.read_timeout().max(self.target.read_timeout()),
                async { tokio::try_join!(left.read(&mut a), right.read(&mut b)).map_err(failure) },
            )
            .await?;
            if lengths != (0, 0) {
                return Err(failure("File grew during verification"));
            }
            Ok(())
        };
        tokio::select! {
            _ = token.cancelled() => Err(CoreError::Cancelled),
            result = async {
                tokio::try_join!(
                    self.source.read_into(&item.path, Box::new(left_sink)),
                    self.target.read_into(path, Box::new(right_sink)),
                    compare
                )
            } => result.map(|_| ())
        }
    }

    async fn finish_move(
        &self,
        state: &RuntimeState,
        index: usize,
        entries: &[FileEntry],
        dest: &str,
        token: &CancellationToken,
    ) -> Result<(), CoreError> {
        let root = &entries[0].path;
        // Some servers can acknowledge MOVE without publishing all descendants.
        // Recheck both trees before removing even one source file.
        for expected in entries {
            check(token)?;
            let path = format!("{}{}", dest, &expected.path[root.len()..]);
            let actual = required(self.target.as_ref(), &path).await?;
            if actual.kind != expected.kind || actual.size != expected.size {
                return Err(failure("Destination changed. The source was kept."));
            }
        }
        let mut current = tree(
            self.source.as_ref(),
            required(self.source.as_ref(), root).await?,
            token,
        )
        .await?;
        let mut snapshot: Vec<_> = entries.iter().collect();
        current.sort_by(|a, b| a.path.cmp(&b.path));
        snapshot.sort_by(|a, b| a.path.cmp(&b.path));
        if !current.iter().eq(snapshot) {
            return Err(failure("Source changed. Both copies were kept."));
        }
        check(token)?;
        if self.from == LOCAL_DEVICE_ID {
            let identity =
                fm_transfer::local::identify_sources(Op::Move, std::slice::from_ref(root))?;
            if identity.first() != self.local_identities.get(index) {
                return Err(failure("Source was replaced. Both copies were kept."));
            }
            state
                .host_bridge
                .move_to_os_trash(root.clone())
                .map_err(failure)?;
            state.storage.relocate(LOCAL_DEVICE_ID, root, None)?;
        } else {
            for entry in entries.iter().rev() {
                check(token)?;
                if entry.kind == FileKind::Dir {
                    if !timed(self.source.list(&entry.path)).await?.is_empty() {
                        return Err(failure("Source folder changed during move"));
                    }
                } else if required(self.source.as_ref(), &entry.path).await? != *entry {
                    return Err(failure("Source file changed during move"));
                }
                timed(self.source.remove(&entry.path, entry.kind == FileKind::Dir)).await?;
            }
        }
        Ok(())
    }

    async fn copy(
        &self,
        state: &RuntimeState,
        task: &mut FileTaskSnapshot,
        entries: &[FileEntry],
        dest: &str,
        token: &CancellationToken,
    ) -> Result<(), CoreError> {
        let parent = model::parent_path(dest).ok_or_else(|| failure("Missing parent"))?;
        let stage = remote_child(&parent, &format!(".fileman-{}", uuid::Uuid::new_v4()))?;
        if entries.iter().any(|f| f.kind == FileKind::Symlink) {
            return Err(failure("Cannot stream a symbolic link"));
        }
        task.progress.total_bytes += entries.iter().map(|f| f.size).sum::<u64>();
        let mut staged = Vec::new();
        let mut last = Instant::now();
        let mut bytes = 0;
        let write = async {
            for entry in entries {
                check(token)?;
                let path = format!("{}{}", stage, &entry.path[entries[0].path.len()..]);
                task.progress.current_file.clone_from(&entry.name);
                let directory = entry.kind == FileKind::Dir;
                if directory {
                    timed(self.target.mkdir(&path)).await?;
                    staged.push((path, true));
                } else {
                    staged.push((path.clone(), false));
                    tokio::select! {
                        _=token.cancelled()=>return Err(CoreError::Cancelled),
                        result=self.stream(entry,&path,|n|{
                            task.progress.bytes_transferred+=n;
                            bytes+=n;
                            let elapsed=last.elapsed();
                            if elapsed.as_millis()>=u128::from(EVENT_THROTTLE_MS){
                                task.progress.speed=bytes as f64/elapsed.as_secs_f64();
                                last=Instant::now();
                                bytes=0;
                                operations::publish(state,task);
                            }
                        })=>result?,
                    }
                    if required(self.target.as_ref(), &path).await?.size != entry.size {
                        return Err(failure("Incomplete destination"));
                    }
                    if task.op_type == Op::Move || self.replacements.contains_key(dest) {
                        self.verify(entry, &path, token).await?;
                    }
                }
            }
            check(token)?;
            self.publish_file(&stage, dest).await
        }
        .await;
        if write.is_err() {
            for (path, is_dir) in staged.into_iter().rev() {
                let _ = timed(self.target.remove(&path, is_dir)).await;
            }
        }
        write
    }

    // Keep all archive I/O local to a private scratch directory. Only publish
    // the finished archive or extracted tree, using the normal exclusive copy.
    pub(super) async fn archive(
        &self,
        state: &RuntimeState,
        task: &mut FileTaskSnapshot,
        name: Option<&str>,
        password: Option<&str>,
        token: &CancellationToken,
    ) -> Result<(), CoreError> {
        let output = task
            .target_path
            .clone()
            .ok_or_else(|| failure("Missing output directory"))?;
        let scratch = state.previews.temporary_directory()?;
        let source_dir = scratch.path().join("sources");
        let result_dir = scratch.path().join("result");
        std::fs::create_dir(&source_dir).map_err(failure)?;
        std::fs::create_dir(&result_dir).map_err(failure)?;
        let mut download = self.clone();
        download.to = LOCAL_DEVICE_ID.into();
        download.target = Arc::new(Mac(state.local.clone()));
        let mut local = task.clone();
        local.source_paths.clear();
        for item in &self.originals {
            check(token)?;
            let item_now = required(self.source.as_ref(), &item.path).await?;
            if &item_now != item {
                return Err(failure("Archive source changed"));
            }
            if self.from == LOCAL_DEVICE_ID && self.to != LOCAL_DEVICE_ID {
                let path = &task.source_paths[0];
                let (archive, member) = model::parse_zip_virtual_path(path);
                if archive != item.path || member.is_empty() || self.promised_name.is_none() {
                    return Err(failure("Invalid archive export"));
                }
                local.source_paths.push(path.clone());
                continue;
            }
            let target = remote_child(
                source_dir
                    .to_str()
                    .ok_or_else(|| failure("Invalid cache"))?,
                &item.name,
            )?;
            let entries = tree(self.source.as_ref(), item_now, token).await?;
            download.copy(state, task, &entries, &target, token).await?;
            local.source_paths.push(target);
        }
        local.target_path = Some(result_dir.to_string_lossy().into_owned());
        if name.is_none() && password.is_some() {
            state.archives.prepare(&local.source_paths[0], password)?;
        }
        state
            .archives
            .run(&mut local, name, password, token, |progress| {
                task.progress
                    .current_file
                    .clone_from(&progress.progress.current_file);
                operations::publish(state, task);
            })?;
        check(token)?;
        let generated = local
            .progress
            .item_results
            .first()
            .and_then(|i| i.target_path.as_ref())
            .ok_or_else(|| failure("Archive output missing"))?;
        let mut upload = self.clone();
        upload.from = LOCAL_DEVICE_ID.into();
        upload.source = download.target;
        let result = required(upload.source.as_ref(), generated).await?;
        let dest = upload
            .destination(&result, &output, ConflictStrategy::Rename, name.is_some())
            .await?
            .ok_or_else(|| failure("Destination conflict"))?;
        self.target.check_write(&dest)?;
        let items = tree(upload.source.as_ref(), result, token).await?;
        upload.copy(state, task, &items, &dest, token).await?;
        task.progress.current_file_index = task.source_paths.len() as u32;
        task.progress
            .item_results
            .push(model::FileOperationItemResult {
                source_path: task.source_paths[0].clone(),
                target_path: Some(dest),
                status: "completed".into(),
                error: None,
                bytes_processed: Some(task.progress.bytes_transferred),
            });
        Ok(())
    }

    pub async fn run(
        &self,
        state: &RuntimeState,
        task: &mut FileTaskSnapshot,
        strategy: ConflictStrategy,
        token: &CancellationToken,
        cleanup: Option<&duplicates::Cleanup>,
        reverse: &mut Vec<(FileEntry, String)>,
    ) -> Result<(), CoreError> {
        for (index, path) in task.source_paths.clone().into_iter().enumerate() {
            check(token)?;
            let intent = task.op_type;
            task.progress.current_file_index = index as u32 + 1;
            task.progress.current_file = path.rsplit('/').next().unwrap_or_default().to_owned();
            let mut dst = task.target_path.clone();
            let mut status = "completed";
            let start = task.progress.bytes_transferred;
            let target = self.target.as_ref();
            if matches!(intent, Op::Mkdir | Op::Touch) {
                if timed(target.stat(&path)).await?.is_some() {
                    return Err(failure(format!("Already exists: {path}")));
                }
                if intent == Op::Mkdir {
                    timed(target.mkdir(&path)).await?;
                } else {
                    let stage = remote_child(
                        &model::parent_path(&path).ok_or_else(|| failure("Missing parent"))?,
                        &format!(".fileman-{}", uuid::Uuid::new_v4()),
                    )?;
                    let result = async {
                        timed(target.write_new(&stage, Box::new(tokio::io::empty()), 0)).await?;
                        check(token)?;
                        timed(target.rename(&stage, &path)).await
                    }
                    .await;
                    if let Err(e) = result {
                        let _ = timed(target.remove(&stage, false)).await;
                        return Err(e);
                    }
                }
                dst = Some(path.clone());
            } else {
                let original = required(self.source.as_ref(), &path).await?;
                if original != self.originals[index] {
                    return Err(failure("Source changed while queued"));
                }
                match intent {
                    Op::Delete if cleanup.is_some() => {
                        dst = None;
                        if original.kind != FileKind::File {
                            return Err(failure("Duplicate is no longer a file"));
                        }
                        if let Some(checks) = cleanup {
                            checks.check(&path, token).await?;
                        }
                        timed(target.remove(&path, false)).await?;
                    }
                    Op::Delete => {
                        dst = None;
                        for entry in tree(self.source.as_ref(), original, token)
                            .await?
                            .into_iter()
                            .rev()
                        {
                            check(token)?;
                            timed(target.remove(&entry.path, entry.kind == FileKind::Dir)).await?;
                        }
                    }
                    Op::Rename | Op::BatchRename | Op::Recycle | Op::Restore => {
                        if intent == Op::Recycle {
                            if let Some(checks) = cleanup {
                                if original.kind != FileKind::File {
                                    return Err(failure("Duplicate is no longer a file"));
                                }
                                checks.check(&path, token).await?;
                            }
                            dst = Some(recycle_destination(target, &path, &task.id).await?);
                        } else if matches!(intent, Op::BatchRename | Op::Restore) {
                            dst = self.rename_targets.get(index).cloned();
                        }
                        let dest = dst
                            .as_deref()
                            .ok_or_else(|| failure("Destination missing"))?;
                        if path != dest {
                            if timed(target.stat(dest)).await?.is_some() {
                                return Err(failure(format!("Already exists: {dest}")));
                            }
                            check(token)?;
                            timed(target.rename(&path, dest)).await?;
                        }
                    }
                    Op::Move | Op::Copy => {
                        dst = self
                            .destination(
                                &original,
                                dst.as_deref()
                                    .ok_or_else(|| failure("Destination missing"))?,
                                strategy,
                                false,
                            )
                            .await?;
                        if let Some(dest) = &dst {
                            if intent == Op::Move && self.from == self.to {
                                self.publish_file(&path, dest).await?;
                            } else {
                                let entries = tree(self.source.as_ref(), original, token).await?;
                                self.copy(state, task, &entries, dest, token).await?;
                                if intent == Op::Move {
                                    self.finish_move(state, index, &entries, dest, token)
                                        .await?;
                                }
                            }
                        } else {
                            status = "skipped"
                        }
                    }
                    _ => return Err(failure("Unsupported operation")),
                }
            }
            if status == "completed"
                && self.from == self.to
                && strategy != ConflictStrategy::Overwrite
                && matches!(
                    intent,
                    Op::Rename | Op::BatchRename | Op::Move | Op::Recycle
                )
            {
                if let Some(dest) = dst.as_deref().filter(|dest| *dest != path.as_str()) {
                    if let Ok(entry) = required(target, dest).await {
                        if entry.kind == self.originals[index].kind && entry.path == dest {
                            reverse.push((entry, path.clone()));
                        }
                    }
                }
            }
            task.progress
                .item_results
                .push(model::FileOperationItemResult {
                    source_path: path,
                    target_path: dst,
                    status: status.into(),
                    error: None,
                    bytes_processed: Some(task.progress.bytes_transferred - start),
                });
            operations::publish(state, task);
        }
        Ok(())
    }
}
