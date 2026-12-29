//! Central-directory browsing and bounded, on-demand ZIP previews. Never
//! follow an archive symlink or use an archive name as an absolute path.
mod seven;
pub use seven::ArchiveEngine;
mod write;
pub use write::run;

use fm_model::{
    extension_of, join_zip_path, parse_zip_virtual_path, sort_entries, CoreError, FileEntry,
    FileKind, PreviewFileHandle, SortSpec,
};
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, Read};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use tempfile::TempDir;
use zip::ZipArchive;

pub const MAX_PREVIEW: u64 = 256 * 1024 * 1024;

pub fn zip_container(path: &str) -> bool {
    let ext = Path::new(path)
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if matches!(
        ext.as_str(),
        "zip"
            | "jar"
            | "war"
            | "ear"
            | "aar"
            | "apk"
            | "hap"
            | "ipa"
            | "docx"
            | "xlsx"
            | "pptx"
            | "docm"
            | "xlsm"
            | "pptm"
            | "odt"
            | "ods"
            | "odp"
            | "epub"
            | "cbz"
            | "pages"
            | "numbers"
            | "whl"
            | "vsix"
            | "xpi"
            | "nupkg"
            | "sar"
            | "kmz"
    ) {
        return true;
    }
    let mut bytes = [0u8; 4];
    File::options()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW)
        .open(path)
        .and_then(|mut file| file.read_exact(&mut bytes))
        .is_ok()
        && matches!(&bytes, b"PK\x03\x04" | b"PK\x05\x06" | b"PK\x07\x08")
}

fn io_error(e: impl ToString) -> CoreError {
    CoreError::Io {
        detail: e.to_string(),
    }
}

fn invalid(path: &str) -> CoreError {
    CoreError::Protocol {
        detail: format!("Invalid archive entry: {path}"),
    }
}

fn open(path: &str) -> Result<ZipArchive<File>, CoreError> {
    let reader = File::options()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(path)
        .map_err(io_error)?;
    if !reader.metadata().map_err(io_error)?.is_file() {
        return Err(invalid(path));
    }
    ZipArchive::new(reader).map_err(io_error)
}

fn checked_name(name: &str) -> Result<&str, CoreError> {
    let key = name.strip_suffix('/').unwrap_or(name);
    if name.contains(['\\', '\0', ':']) || key.split('/').any(|c| matches!(c, "" | "." | "..")) {
        return Err(invalid(name));
    }
    Ok(key)
}

pub fn list(path: &str, sort: &SortSpec) -> Result<Vec<FileEntry>, CoreError> {
    let (archive_path, parent) = parse_zip_virtual_path(path);
    let mut archive = open(&archive_path)?;
    let mut found = parent.is_empty();
    let prefix = if found {
        String::new()
    } else {
        format!("{}/", checked_name(&parent)?)
    };
    let mut entries: HashMap<String, FileEntry> = HashMap::new();
    for i in 0..archive.len() {
        let member = archive.by_index_raw(i).map_err(io_error)?;
        let full = checked_name(member.name())?;
        if member.is_symlink() {
            continue;
        }
        if member.is_dir() && full == parent {
            found = true;
            continue;
        }
        let Some(rest) = full.strip_prefix(&prefix) else {
            continue;
        };
        found = true;
        let (name, nested) = rest
            .split_once('/')
            .map(|(name, _)| (name, true))
            .unwrap_or((rest, false));
        if nested && entries.contains_key(name) {
            continue;
        }
        let folder = nested || member.is_dir();
        let modified_time = member
            .last_modified()
            .map(|stamp| {
                format!(
                    "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
                    stamp.year(),
                    stamp.month(),
                    stamp.day(),
                    stamp.hour(),
                    stamp.minute(),
                    stamp.second()
                )
            })
            .unwrap_or_else(|| fm_model::format_unix_timestamp(0));
        let entry = FileEntry {
            name: name.to_owned(),
            path: join_zip_path(&archive_path, &format!("{prefix}{name}")),
            kind: if folder {
                FileKind::Dir
            } else {
                FileKind::File
            },
            size: if folder { 0 } else { member.size() },
            modified_time,
            created_time: None,
            mode: member.unix_mode().map(|m| m & 0o7777),
            file_extension: extension_of(name),
            symlink_target: None,
            git_status: None,
            color_tags: vec![],
        };
        entries.insert(name.to_string(), entry);
    }
    if !found {
        return Err(CoreError::NotFound {
            path: path.to_owned(),
        });
    }
    let mut result: Vec<_> = entries.into_values().collect();
    sort_entries(&mut result, sort);
    Ok(result)
}

pub fn stat(path: &str) -> Result<FileEntry, CoreError> {
    let (zip, key) = parse_zip_virtual_path(path);
    if key.is_empty() {
        open(&zip)?;
        return Ok(root_entry(path, &zip));
    }
    let parent = fm_model::zip_virtual_parent(path);
    list(&parent, &SortSpec::default())?
        .into_iter()
        .find(|row| row.path == path)
        .ok_or_else(|| CoreError::NotFound { path: path.into() })
}

fn root_entry(path: &str, zip: &str) -> FileEntry {
    FileEntry {
        name: Path::new(&zip)
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned(),
        path: path.to_owned(),
        kind: FileKind::Dir,
        size: 0,
        modified_time: fm_model::format_unix_timestamp(0),
        created_time: None,
        mode: None,
        file_extension: None,
        symlink_target: None,
        git_status: None,
        color_tags: vec![],
    }
}

pub struct Previews {
    root: PathBuf,
    active: Mutex<HashMap<String, TempDir>>,
}

impl Previews {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self {
            root: root.into(),
            active: Mutex::default(),
        }
    }

    pub fn resolve(&self, path: &str) -> Result<PreviewFileHandle, CoreError> {
        let (zip, key) = parse_zip_virtual_path(path);
        let mut archive = open(&zip)?;
        let mut member = archive.by_name(checked_name(&key)?).map_err(io_error)?;
        if !member.is_file() || member.is_symlink() {
            return Err(invalid(&key));
        }
        let size = member.size();
        if size > MAX_PREVIEW {
            return Err(CoreError::FileTooLarge {
                max_bytes: MAX_PREVIEW,
            });
        }
        let dir = tempfile::Builder::new()
            .prefix("zip-preview-")
            .tempdir_in(&self.root)
            .map_err(io_error)?;
        let dst = dir
            .path()
            .join(Path::new(&key).file_name().ok_or_else(|| invalid(&key))?);
        let mut output = File::create_new(&dst).map_err(io_error)?;
        let written = io::copy(&mut (&mut member).take(size + 1), &mut output).map_err(io_error)?;
        if written != size {
            return Err(invalid(&key));
        }
        Ok(self.retain(dir, &dst, size))
    }

    pub fn temporary_directory(&self) -> Result<TempDir, CoreError> {
        tempfile::Builder::new()
            .prefix("remote-preview-")
            .tempdir_in(&self.root)
            .map_err(io_error)
    }

    pub fn retain(&self, dir: TempDir, dst: &Path, size: u64) -> PreviewFileHandle {
        let id = uuid::Uuid::new_v4().to_string();
        self.active.lock().unwrap().insert(id.clone(), dir);
        PreviewFileHandle {
            id,
            local_path: dst.to_string_lossy().into_owned(),
            is_temp_cache: true,
            size,
        }
    }

    pub fn release(&self, handle: &PreviewFileHandle) {
        let mut active = self.active.lock().unwrap();
        if let Some(dir) = active.get(&handle.id) {
            if Path::new(&handle.local_path).parent() == Some(dir.path()) {
                active.remove(&handle.id);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fm_model::{FileOperationStatus, FileOperationType};
    use fm_transfer::{make_probe_task_snapshot, CancellationToken};
    use std::io::Write;
    use zip::{write::SimpleFileOptions, ZipWriter};

    fn fixture(path: &Path, name: &str) {
        let mut zip = ZipWriter::new(File::create_new(path).unwrap());
        zip.start_file(name, SimpleFileOptions::default()).unwrap();
        zip.write_all("some bytes".as_bytes()).unwrap();
        zip.finish().unwrap();
    }

    #[test]
    fn implicit_directories_and_scoped_preview_lifetime() {
        let temp = tempfile::tempdir().unwrap();
        let zip = temp.path().join("data.zip");
        fixture(&zip, "docs/说明.txt");
        let root = join_zip_path(zip.to_str().unwrap(), "");
        let docs = &list(&root, &SortSpec::default()).unwrap()[0];
        assert_eq!(docs.kind, FileKind::Dir);
        let inner = &list(&docs.path, &SortSpec::default()).unwrap()[0];
        assert_eq!(stat(&inner.path).unwrap().size, 10);
        let cache = Previews::new(temp.path());
        let handle = cache.resolve(&inner.path).unwrap();
        assert_eq!(
            fs::read_to_string(&handle.local_path).unwrap(),
            "some bytes"
        );
        let mut forged = handle.clone();
        forged.local_path = zip.to_string_lossy().into_owned();
        cache.release(&forged);
        assert!(zip.exists() && Path::new(&handle.local_path).exists());
        cache.release(&handle);
        assert!(!Path::new(&handle.local_path).exists());
        assert!(zip.exists());
    }

    #[test]
    fn export_only_the_requested_zip_tree() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("export.zip");
        let mut zip = ZipWriter::new(File::create_new(&path).unwrap());
        let options = SimpleFileOptions::default();
        zip.add_directory("docs/empty/", options).unwrap();
        for (file, data) in [
            ("docs/child/a", "first"),
            ("docs2/b", "second"),
            ("b", "root"),
        ] {
            zip.start_file(file, options).unwrap();
            zip.write_all(data.as_bytes()).unwrap();
        }
        zip.finish().unwrap();
        let mut task = make_probe_task_snapshot("export", FileOperationStatus::Running, 0, 1, 0);
        task.op_type = FileOperationType::Archive;
        task.source_paths = vec![join_zip_path(path.to_str().unwrap(), "docs")];
        task.target_path = Some(tmp.path().to_string_lossy().into_owned());
        let token = CancellationToken::new();
        run(&mut task, Some("renamed"), &token, |_| {}).unwrap();
        let target = tmp.path().join("renamed");
        assert_eq!(fs::read_to_string(target.join("child/a")).unwrap(), "first");
        assert!(target.join("empty").is_dir());
        assert_eq!(fs::read_dir(target).unwrap().count(), 2);
        assert_eq!(task.progress.total_files, 2);
        assert_eq!(task.progress.total_bytes, 5);
        assert_eq!(task.progress.bytes_transferred, 5);
        assert!(run(&mut task, Some("renamed"), &token, |_| {}).is_err());
        task.source_paths = vec![join_zip_path(path.to_str().unwrap(), "docs/empty")];
        run(&mut task, Some("empty"), &token, |_| {}).unwrap();
        assert!(tmp.path().join("empty").is_dir());
    }

    #[test]
    fn cancelled_or_unsafe_promise_never_publishes() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("export.zip");
        let mut zip = ZipWriter::new(File::create_new(&path).unwrap());
        let options = SimpleFileOptions::default();
        zip.start_file("docs/file", options).unwrap();
        zip.write_all(b"keep").unwrap();
        zip.add_symlink("docs/link", "../escape", options).unwrap();
        zip.finish().unwrap();
        let mut task = make_probe_task_snapshot("export", FileOperationStatus::Running, 0, 1, 0);
        task.op_type = FileOperationType::Archive;
        task.target_path = Some(tmp.path().to_string_lossy().into_owned());
        for member in ["docs", "docs/link", "missing", ""] {
            task.source_paths = vec![join_zip_path(path.to_str().unwrap(), member)];
            assert!(run(&mut task, Some("output"), &CancellationToken::new(), |_| {}).is_err());
        }
        task.source_paths = vec![join_zip_path(path.to_str().unwrap(), "docs/file")];
        let token = CancellationToken::new();
        token.cancel();
        assert!(matches!(
            run(&mut task, Some("output"), &token, |_| {}),
            Err(CoreError::Cancelled)
        ));
        assert_eq!(fs::read_dir(tmp.path()).unwrap().count(), 1);
    }

    #[test]
    fn rejects_unsafe_members_and_cleans_staging_area() {
        let temp = tempfile::tempdir().unwrap();
        for (i, name) in [
            "../escape",
            "/absolute",
            "foo/../../escape",
            "x\\bad",
            "C:/windows",
            "archive::nested",
        ]
        .iter()
        .enumerate()
        {
            let zip = temp.path().join(format!("bad{i}.zip"));
            fixture(&zip, name);
            let root = join_zip_path(zip.to_str().unwrap(), "");
            assert!(list(&root, &SortSpec::default()).is_err());
            let mut task = make_probe_task_snapshot("a", FileOperationStatus::Running, 0, 1, 0);
            task.op_type = FileOperationType::Archive;
            task.source_paths = vec![zip.to_string_lossy().into_owned()];
            task.target_path = Some(temp.path().to_string_lossy().into_owned());
            assert!(run(&mut task, None, &CancellationToken::new(), |_| {}).is_err());
            assert_eq!(fs::read_dir(temp.path()).unwrap().count(), i + 1);
        }
    }
}
