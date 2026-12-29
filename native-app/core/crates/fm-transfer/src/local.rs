//! Local operations run on a blocking worker. Publish staged copies atomically,
//! and never traverse a symbolic link while copying or removing a tree.
use crate::CancellationToken;
use fm_model::{
    ConflictStrategy, CoreError, FileOperationItemResult, FileOperationProgress,
    FileOperationType as Op, FileTaskSnapshot,
};
use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::{symlink, MetadataExt, OpenOptionsExt};
use std::path::{Component, Path, PathBuf};
use std::time::Instant;

fn failure(detail: impl ToString) -> CoreError {
    CoreError::Io {
        detail: detail.to_string(),
    }
}

fn at(path: &Path, error: io::Error) -> CoreError {
    let detail = format!("{}: {error}", path.display());
    match error.kind() {
        io::ErrorKind::PermissionDenied => CoreError::PermissionDenied { detail },
        io::ErrorKind::NotFound => CoreError::NotFound {
            path: path.display().to_string(),
        },
        _ => failure(detail),
    }
}

fn check(token: &CancellationToken) -> Result<(), CoreError> {
    if token.is_cancelled() {
        Err(CoreError::Cancelled)
    } else {
        Ok(())
    }
}

pub fn valid_leaf(name: &str) -> bool {
    !matches!(name, "" | "." | "..") && !name.contains(['/', '\0'])
}

fn validate(path: &Path) -> Result<(), CoreError> {
    if !path.is_absolute()
        || path.file_name().is_none()
        || path.components().any(|c| c == Component::ParentDir)
        || path.as_os_str().as_encoded_bytes().ends_with(b"/.")
        || path.as_os_str().as_encoded_bytes().ends_with(b"/")
    {
        return Err(failure(format!("Invalid file path: {}", path.display())));
    }
    Ok(())
}

#[cfg(target_os = "macos")]
pub fn exclusive_rename(source: &Path, dest: &Path) -> io::Result<()> {
    use std::ffi::CString;
    let src = CString::new(source.as_os_str().as_encoded_bytes())?;
    let dst = CString::new(dest.as_os_str().as_encoded_bytes())?;
    // RENAME_EXCL checks for a pre-existing target inside the filesystem operation.
    if unsafe { libc::renamex_np(src.as_ptr(), dst.as_ptr(), libc::RENAME_EXCL) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(target_os = "linux")]
pub fn exclusive_rename(source: &Path, dest: &Path) -> io::Result<()> {
    use std::ffi::CString;
    let src = CString::new(source.as_os_str().as_encoded_bytes())?;
    let dst = CString::new(dest.as_os_str().as_encoded_bytes())?;
    if unsafe {
        libc::renameat2(
            libc::AT_FDCWD,
            src.as_ptr(),
            libc::AT_FDCWD,
            dst.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn copy_metadata(source: &Path, dest: &Path) -> io::Result<()> {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        let src = CString::new(source.as_os_str().as_encoded_bytes())?;
        let dst = CString::new(dest.as_os_str().as_encoded_bytes())?;
        // Preserve ACLs, Finder tags, resource forks, quarantine, dates and permissions.
        let flags = libc::COPYFILE_METADATA | libc::COPYFILE_NOFOLLOW;
        if unsafe { libc::copyfile(src.as_ptr(), dst.as_ptr(), std::ptr::null_mut(), flags) } != 0 {
            return Err(io::Error::last_os_error());
        }
    }
    #[cfg(not(target_os = "macos"))]
    fs::set_permissions(dest, fs::symlink_metadata(source)?.permissions())?;
    Ok(())
}

fn tree_bytes(path: &Path, token: &CancellationToken) -> Result<u64, CoreError> {
    check(token)?;
    let meta = fs::symlink_metadata(path).map_err(|e| at(path, e))?;
    if meta.is_file() {
        return Ok(meta.len());
    }
    if meta.is_symlink() {
        return Ok(0);
    }
    if !meta.is_dir() {
        return Err(CoreError::UnsupportedCapability {
            cap: path.display().to_string(),
        });
    }
    let mut total = 0u64;
    for child in fs::read_dir(path).map_err(|e| at(path, e))? {
        total = total.saturating_add(tree_bytes(&child.map_err(|e| at(path, e))?.path(), token)?);
    }
    Ok(total)
}

fn copy_tree(
    src: &Path,
    dst: &Path,
    token: &CancellationToken,
    buffer: &mut [u8],
    advance: &mut dyn FnMut(u64),
) -> Result<(), CoreError> {
    check(token)?;
    let meta = fs::symlink_metadata(src).map_err(|e| at(src, e))?;
    if meta.is_symlink() {
        let link = fs::read_link(src).map_err(|e| at(src, e))?;
        return symlink(link, dst).map_err(|e| at(dst, e));
    }
    if meta.is_dir() {
        fs::create_dir(dst).map_err(|e| at(dst, e))?;
        for child in fs::read_dir(src).map_err(|e| at(src, e))? {
            let entry = child.map_err(|e| at(src, e))?;
            copy_tree(
                &entry.path(),
                &dst.join(entry.file_name()),
                token,
                buffer,
                advance,
            )?;
        }
    } else if meta.is_file() {
        let mut input = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(src)
            .map_err(|e| at(src, e))?;
        let mut output = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(dst)
            .map_err(|e| at(dst, e))?;
        let mut bytes = 0u64;
        loop {
            check(token)?;
            let count = input.read(buffer).map_err(|e| at(src, e))?;
            if count == 0 {
                break;
            }
            output.write_all(&buffer[..count]).map_err(|e| at(dst, e))?;
            bytes += count as u64;
            advance(count as u64);
        }
        let after = input.metadata().map_err(|e| at(src, e))?;
        if bytes != meta.len()
            || after.ino() != meta.ino()
            || after.dev() != meta.dev()
            || after.modified().ok() != meta.modified().ok()
        {
            return Err(failure(format!(
                "Source changed during copy: {}",
                src.display()
            )));
        }
        output.sync_all().map_err(|e| at(dst, e))?;
    } else {
        return Err(CoreError::UnsupportedCapability {
            cap: src.display().to_string(),
        });
    }
    copy_metadata(src, dst).map_err(|e| at(dst, e))
}

// The desktop has one language setting shared by all windows. Take a
// snapshot per name search so a language switch never changes the sequence.
static DUPLICATE_WORD: std::sync::RwLock<String> = std::sync::RwLock::new(String::new());

pub fn set_duplicate_word(word: String) {
    if valid_leaf(&word) && word.len() <= 64 {
        *DUPLICATE_WORD.write().unwrap() = word;
    }
}

pub fn duplicate_word() -> String {
    let word = DUPLICATE_WORD.read().unwrap();
    if word.is_empty() { "copy".into() } else { word.clone() }
}

pub fn numbered_name(stem: &str, suffix: &str, word: Option<&str>, n: usize) -> String {
    match word {
        Some(label) if n == 1 => format!("{stem} {label}{suffix}"),
        Some(label) => format!("{stem} {label} {n}{suffix}"),
        None => format!("{stem} {n}{suffix}"),
    }
}

fn target_for(
    src: &Path,
    parent: &Path,
    strategy: ConflictStrategy,
) -> Result<Option<PathBuf>, CoreError> {
    let target = parent.join(src.file_name().unwrap());
    if !target.try_exists().map_err(|e| at(&target, e))? && !target.is_symlink() {
        return Ok(Some(target));
    }
    match strategy {
        ConflictStrategy::Skip => Ok(None),
        ConflictStrategy::Rename => {
            let is_folder = fs::symlink_metadata(src).map_err(|e| at(src, e))?.is_dir();
            let stem = if is_folder {
                src.file_name()
            } else {
                src.file_stem()
            }
            .unwrap()
            .to_string_lossy();
            let suffix = if is_folder { None } else { src.extension() }
                .map(|s| format!(".{}", s.to_string_lossy()))
                .unwrap_or_default();
            let word = (src == target.as_path()).then(duplicate_word);
            let first = if word.is_some() { 1 } else { 2 };
            for n in first..=100_000 {
                let candidate = parent.join(numbered_name(&stem, &suffix, word.as_deref(), n));
                if !candidate.try_exists().map_err(|e| at(&candidate, e))?
                    && !candidate.is_symlink()
                {
                    return Ok(Some(candidate));
                }
            }
            Err(failure("No free destination name"))
        }
        ConflictStrategy::Overwrite => {
            let a = fs::symlink_metadata(src).map_err(|e| at(src, e))?;
            let b = fs::symlink_metadata(&target).map_err(|e| at(&target, e))?;
            if a.is_dir() || b.is_dir() || (a.ino(), a.dev()) == (b.ino(), b.dev()) {
                return Err(failure(format!("Cannot replace {}", target.display())));
            }
            Ok(Some(target))
        }
    }
}

fn transfer(
    src: &Path,
    dst: &Path,
    moving: bool,
    replace: Option<&SourceIdentity>,
    token: &CancellationToken,
    advance: &mut dyn FnMut(u64),
    trash: &dyn Fn(String) -> Result<String, CoreError>,
) -> Result<(), CoreError> {
    let parent = dst.parent().unwrap();
    let meta = fs::symlink_metadata(src).map_err(|e| at(src, e))?;
    if meta.is_dir() {
        let root = src.canonicalize().map_err(|e| at(src, e))?;
        let resolved = parent.canonicalize().map_err(|e| at(parent, e))?;
        if resolved.starts_with(root) {
            return Err(failure("Cannot transfer a directory into itself"));
        }
    }
    let publish = |path: &Path| {
        if let Some(expected) = replace {
            if &identify(dst).map_err(io::Error::other)? != expected {
                return Err(io::Error::other(format!(
                    "Destination changed while queued: {}",
                    dst.display()
                )));
            }
            fs::rename(path, dst)
        } else {
            exclusive_rename(path, dst)
        }
    };
    if moving {
        match publish(src) {
            Ok(()) => return Ok(()),
            Err(e) if e.raw_os_error() == Some(libc::EXDEV) => {}
            Err(e) => return Err(at(dst, e)),
        }
    }
    let stage = tempfile::Builder::new()
        .prefix(".fileman-")
        .tempdir_in(parent)
        .map_err(|e| at(parent, e))?;
    let payload = stage.path().join("payload");
    copy_tree(src, &payload, token, &mut vec![0; 512 * 1024], advance)?;
    check(token)?;
    publish(&payload).map_err(|e| at(dst, e))?;
    if moving {
        // A cross-volume move cannot be atomic. Keep the original recoverable
        // and never delete a replacement which appeared during the copy.
        let after = fs::symlink_metadata(src).map_err(|e| at(src, e))?;
        if (meta.dev(), meta.ino(), meta.modified().ok())
            != (after.dev(), after.ino(), after.modified().ok())
        {
            return Err(failure("Source changed during move; both copies retained"));
        }
        trash(src.display().to_string())?;
    }
    Ok(())
}

/// Capture directory entry identities when an operation is queued. A name
/// may have been reused by the time a paused or slow queue reaches it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SourceIdentity(u64, u64, i64, i64, Option<std::time::SystemTime>);

impl SourceIdentity {
    pub fn same_file(&self, other: &Self) -> bool {
        (self.0, self.1, self.4) == (other.0, other.1, other.4)
    }
}

fn identify(path: &Path) -> Result<SourceIdentity, CoreError> {
    validate(path)?;
    let meta = fs::symlink_metadata(path).map_err(|e| at(path, e))?;
    Ok(SourceIdentity(
        meta.dev(),
        meta.ino(),
        meta.ctime(),
        meta.ctime_nsec(),
        meta.created().ok(),
    ))
}

pub fn identify_sources(op: Op, paths: &[String]) -> Result<Vec<SourceIdentity>, CoreError> {
    if matches!(op, Op::Touch | Op::Mkdir) {
        return Ok(vec![]);
    }
    paths.iter().map(|path| identify(Path::new(path))).collect()
}

/// Replacement jobs hold a second, parallel set of identities. Do not allow
/// an absent destination to turn into permission to replace a later arrival.
pub fn overwrite_identities(
    paths: &[String],
    parent: &str,
) -> Result<Vec<SourceIdentity>, CoreError> {
    paths
        .iter()
        .map(|path| {
            let name = Path::new(path)
                .file_name()
                .ok_or_else(|| failure("Expected source name"))?;
            let dst = Path::new(parent).join(name);
            if !fs::symlink_metadata(&dst)
                .map_err(|e| at(&dst, e))?
                .is_file()
            {
                return Err(failure(format!("Not an ordinary file: {}", dst.display())));
            }
            identify(&dst)
        })
        .collect()
}

pub fn batch_conflicts(paths: &[String], names: &[String]) -> Vec<bool> {
    let mut conflict = fm_model::rename::rename_conflicts(paths, names);
    for (index, (path, name)) in paths.iter().zip(names).enumerate() {
        let source = Path::new(path);
        if !valid_leaf(name) || name.len() > 255 || validate(source).is_err() {
            conflict[index] = true;
            continue;
        }
        let target = source.with_file_name(name);
        if source != target
            && !matches!(fs::symlink_metadata(&target), Err(e) if e.kind() == io::ErrorKind::NotFound)
        {
            conflict[index] = true;
        }
    }
    conflict
}

/// Process items sequentially, reporting each committed destination. An error
/// stops subsequent items and the already committed paths stay in the snapshot.
pub fn run(
    task: &mut FileTaskSnapshot,
    strategy: ConflictStrategy,
    identities: &[SourceIdentity],
    destinations: &[String],
    token: &CancellationToken,
    trash: impl Fn(String) -> Result<String, CoreError>,
    mut emit: impl FnMut(&FileTaskSnapshot),
) -> Result<(), CoreError> {
    let paths: Vec<_> = task.source_paths.iter().map(PathBuf::from).collect();
    let target = task.target_path.as_deref().map(PathBuf::from);
    if paths.is_empty() {
        return Err(failure("Missing path"));
    }
    let op = task.op_type;
    if op == Op::BatchRename
        && (paths.len() != destinations.len()
            || batch_conflicts(&task.source_paths, destinations).contains(&true))
    {
        return Err(failure("Conflicting or invalid batch rename"));
    }
    for (index, src) in paths.iter().enumerate() {
        task.progress.current_file_index = index as u32 + 1;
        validate(src)?;
        check(token)?;
        if matches!(op, Op::Copy | Op::Move) {
            task.progress.total_bytes = task
                .progress
                .total_bytes
                .saturating_add(tree_bytes(src, token)?);
        }
    }
    let started = Instant::now();
    let mut last = started;
    for (index, src) in paths.iter().enumerate() {
        check(token)?;
        task.progress.current_file = src.file_name().unwrap().to_string_lossy().into_owned();
        task.progress.current_file_index = index as u32 + 1;
        if !matches!(op, Op::Touch | Op::Mkdir) && identities.get(index) != Some(&identify(src)?) {
            return Err(failure(format!(
                "Source changed while queued: {}",
                src.display()
            )));
        }
        let before = task.progress.bytes_transferred;
        let mut status = "completed";
        let destination = match op {
            Op::Mkdir => {
                fs::create_dir(src).map_err(|e| at(src, e))?;
                Some(src.clone())
            }
            Op::Touch => {
                OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(src)
                    .map_err(|e| at(src, e))?;
                Some(src.clone())
            }
            Op::Recycle => Some(PathBuf::from(trash(src.display().to_string())?)),
            Op::Delete => {
                let meta = fs::symlink_metadata(src).map_err(|e| at(src, e))?;
                if meta.is_dir() {
                    fs::remove_dir_all(src)
                } else {
                    fs::remove_file(src)
                }
                .map_err(|e| at(src, e))?;
                None
            }
            Op::Rename | Op::BatchRename | Op::Restore => {
                let dest = if op == Op::BatchRename {
                    src.with_file_name(&destinations[index])
                } else if op == Op::Restore && destinations.len() == paths.len() {
                    PathBuf::from(&destinations[index])
                } else {
                    target
                        .clone()
                        .filter(|_| paths.len() == 1)
                        .ok_or_else(|| failure("Missing target"))?
                };
                validate(&dest)?;
                if op != Op::Restore && src.parent() != dest.parent() {
                    return Err(failure("Invalid rename target"));
                }
                if src != &dest {
                    exclusive_rename(src, &dest).map_err(|e| at(&dest, e))?;
                } else {
                    status = "skipped";
                }
                Some(dest)
            }
            Op::Move | Op::Copy => {
                let parent = target
                    .as_ref()
                    .filter(|p| p.is_absolute() && p.is_dir())
                    .ok_or_else(|| failure("Invalid destination directory"))?;
                if op == Op::Move
                    && src.parent().and_then(|p| p.canonicalize().ok())
                        == parent.canonicalize().ok()
                {
                    status = "skipped";
                    None
                } else if let Some(dest) = target_for(src, parent, strategy)? {
                    transfer(
                        src,
                        &dest,
                        op == Op::Move,
                        if strategy == ConflictStrategy::Overwrite {
                            Some(
                                identities
                                    .get(paths.len() + index)
                                    .ok_or_else(|| failure("Missing destination identity"))?,
                            )
                        } else {
                            None
                        },
                        token,
                        &mut |n| {
                            task.progress.bytes_transferred += n;
                            if last.elapsed().as_millis() >= 90 {
                                task.progress.speed = task.progress.bytes_transferred as f64
                                    / started.elapsed().as_secs_f64();
                                emit(task);
                                last = Instant::now();
                            }
                        },
                        &trash,
                    )?;
                    Some(dest)
                } else {
                    status = "skipped";
                    None
                }
            }
            _ => {
                return Err(CoreError::UnsupportedCapability {
                    cap: format!("{op:?}"),
                })
            }
        };
        task.progress.item_results.push(FileOperationItemResult {
            source_path: src.display().to_string(),
            target_path: destination.map(|path| path.display().to_string()),
            status: status.to_string(),
            error: None,
            bytes_processed: Some(task.progress.bytes_transferred - before),
        });
        if last.elapsed().as_millis() >= 90 {
            emit(task);
            last = Instant::now();
        }
    }
    Ok(())
}

pub fn empty_progress(count: usize) -> FileOperationProgress {
    FileOperationProgress {
        current_percent: None,
        current_file: String::new(),
        current_file_index: 0,
        total_files: count as u32,
        bytes_transferred: 0,
        total_bytes: 0,
        speed: 0.,
        item_results: vec![],
    }
}

#[cfg(test)]
mod overwrite_tests {
    use super::*;
    #[test]
    fn reject_a_replacement_during_staging() {
        let tmp = tempfile::tempdir().unwrap();
        let source = tmp.path().join("from");
        let dest = tmp.path().join("to");
        fs::write(&source, b"new").unwrap();
        fs::write(&dest, b"old").unwrap();
        let original = identify(&dest).unwrap();
        let trash = |_: String| unreachable!();
        let token = CancellationToken::new();
        let result = transfer(
            &source,
            &dest,
            false,
            Some(&original),
            &token,
            &mut |_| {
                fs::remove_file(&dest).unwrap();
                fs::write(&dest, b"other").unwrap();
            },
            &trash,
        );
        assert!(result.is_err());
        assert_eq!(fs::read(&dest).unwrap(), b"other");
        assert_eq!(fs::read(&source).unwrap(), b"new");
        let approved = identify(&dest).unwrap();
        transfer(
            &source,
            &dest,
            false,
            Some(&approved),
            &token,
            &mut |_| {},
            &trash,
        )
        .unwrap();
        assert_eq!(fs::read(&dest).unwrap(), b"new");
        assert_eq!(fs::read(&source).unwrap(), b"new");
    }
}
