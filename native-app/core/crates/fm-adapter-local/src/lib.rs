//! `fm-adapter-local` — macOS local filesystem adapter (async, zero blocking on caller thread).
#[cfg(target_os = "macos")]
pub mod bulk;
pub mod git;
mod permissions;
pub use permissions::change_permissions;

use async_trait::async_trait;
use fm_adapter::{FileSystemAdapter, LOCAL_DEVICE_ID};
use fm_model::{
    extension_of, format_unix_timestamp, parent_path, path_segments, sort_entries, CoreError,
    Device, DeviceCapabilities, DeviceStatus, DeviceType, FileEntry, FileKind, PathSegment,
    PreviewFileHandle, SortSpec,
};
use std::io::ErrorKind;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::time::UNIX_EPOCH;
use uuid::Uuid;

const LOCAL_ROOT_LABEL: &str = "Macintosh HD";

#[derive(Debug, Clone)]
pub struct LocalAdapter {
    device: Device,
}

impl LocalAdapter {
    pub fn new(root_path: impl Into<String>) -> Self {
        let root_path = root_path.into();
        Self {
            device: Device {
                id: LOCAL_DEVICE_ID.to_string(),
                device_type: DeviceType::Local,
                name: "This Mac".to_string(),
                status: DeviceStatus::Connected,
                root_path: root_path.clone(),
                config: None,
                pairing_status: Some(fm_model::PairingStatus::Paired),
                model: None,
                capabilities: DeviceCapabilities::local(),
            },
        }
    }

    pub fn for_current_user() -> Self {
        let home = std::env::var("HOME").unwrap_or_else(|_| "/".to_string());
        Self::new(home)
    }

    pub async fn resolve_preview_path(&self, path: &str) -> Result<PreviewFileHandle, CoreError> {
        let meta = tokio::fs::metadata(path)
            .await
            .map_err(|e| map_io(path, e))?;
        if meta.is_dir() {
            return Err(CoreError::UnsupportedCapability {
                cap: "preview directory".into(),
            });
        }
        Ok(PreviewFileHandle {
            id: Uuid::new_v4().to_string(),
            local_path: path.to_string(),
            is_temp_cache: false,
            size: meta.len(),
        })
    }

    pub async fn release_preview_handle(
        &self,
        _handle: &PreviewFileHandle,
    ) -> Result<(), CoreError> {
        // Local handles never own files. A caller-supplied cache flag cannot authorize deletion.
        Ok(())
    }
}

fn map_io(path: &str, err: std::io::Error) -> CoreError {
    match err.kind() {
        ErrorKind::NotFound => CoreError::NotFound {
            path: path.to_string(),
        },
        ErrorKind::PermissionDenied => CoreError::PermissionDenied {
            detail: format!("{path}: {err}"),
        },
        _ => CoreError::Io {
            detail: format!("{path}: {err}"),
        },
    }
}

fn system_time_to_rfc3339(time: std::time::SystemTime) -> Option<String> {
    let secs = time.duration_since(UNIX_EPOCH).ok()?.as_secs() as i64;
    Some(format_unix_timestamp(secs))
}

fn entry_from_path(path: &Path, display_name: Option<String>) -> Result<FileEntry, CoreError> {
    let path_str = path.to_string_lossy().into_owned();
    let meta = std::fs::symlink_metadata(path).map_err(|e| map_io(&path_str, e))?;
    let file_type = meta.file_type();
    let kind = if file_type.is_symlink() {
        FileKind::Symlink
    } else if file_type.is_dir() {
        FileKind::Dir
    } else {
        FileKind::File
    };
    let name = display_name.unwrap_or_else(|| {
        path.file_name()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| path_str.clone())
    });
    let modified_time = meta
        .modified()
        .ok()
        .and_then(system_time_to_rfc3339)
        .unwrap_or_else(|| format_unix_timestamp(0));
    let created_time = meta.created().ok().and_then(system_time_to_rfc3339);
    let mode = Some(meta.permissions().mode() & 0o7777);
    let symlink_target = if kind == FileKind::Symlink {
        std::fs::read_link(path)
            .ok()
            .map(|target| target.to_string_lossy().into_owned())
    } else {
        None
    };
    let size = if kind == FileKind::Dir { 0 } else { meta.len() };
    Ok(FileEntry {
        name,
        path: path_str,
        kind,
        size,
        modified_time,
        created_time,
        mode,
        file_extension: extension_of(
            path.file_name()
                .map(|s| s.to_string_lossy().into_owned())
                .unwrap_or_default()
                .as_str(),
        ),
        symlink_target,
        git_status: None,
        color_tags: Vec::new(),
    })
}

#[async_trait]
impl FileSystemAdapter for LocalAdapter {
    fn device(&self) -> &Device {
        &self.device
    }

    async fn list_dir(&self, path: &str, sort: &SortSpec) -> Result<Vec<FileEntry>, CoreError> {
        // One blocking job per directory, not one Tokio dispatch per inode.
        let (path, sort) = (path.to_owned(), *sort);
        tokio::task::spawn_blocking(move || {
            let mut entries = Vec::new();
            for item in std::fs::read_dir(&path).map_err(|e| map_io(&path, e))? {
                let item = item.map_err(|e| map_io(&path, e))?;
                let name = item.file_name().into_string().map_err(|_| CoreError::Io {
                    detail: format!("Non-UTF8 filename in {path}"),
                })?;
                match entry_from_path(&item.path(), Some(name)) {
                    Ok(item) => entries.push(item),
                    Err(CoreError::NotFound { .. }) => continue,
                    Err(err) => return Err(err),
                }
            }
            sort_entries(&mut entries, &sort);
            Ok(entries)
        })
        .await
        .map_err(|e| CoreError::Io {
            detail: e.to_string(),
        })?
    }

    async fn stat(&self, path: &str) -> Result<FileEntry, CoreError> {
        let path = path.to_owned();
        tokio::task::spawn_blocking(move || entry_from_path(Path::new(&path), None))
            .await
            .map_err(|e| CoreError::Io {
                detail: e.to_string(),
            })?
    }

    async fn path_segments(&self, path: &str) -> Result<Vec<PathSegment>, CoreError> {
        Ok(path_segments(path, LOCAL_ROOT_LABEL))
    }

    async fn parent_path(&self, path: &str) -> Result<Option<String>, CoreError> {
        Ok(parent_path(path))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fm_model::{SortField, SortOrder};

    #[tokio::test]
    async fn lists_sorted_entries_and_symlink() {
        let dir = tempfile::tempdir().unwrap();
        tokio::fs::create_dir(dir.path().join("beta"))
            .await
            .unwrap();
        tokio::fs::create_dir(dir.path().join("Alpha"))
            .await
            .unwrap();
        tokio::fs::write(dir.path().join("note10.txt"), b"ten")
            .await
            .unwrap();
        tokio::fs::write(dir.path().join("note2.txt"), b"two")
            .await
            .unwrap();
        std::os::unix::fs::symlink("note2.txt", dir.path().join("latest")).unwrap();

        let adapter = LocalAdapter::new(dir.path().to_string_lossy());
        let path = dir.path().to_string_lossy().into_owned();
        let entries = adapter.list_dir(&path, &SortSpec::default()).await.unwrap();
        let names: Vec<&str> = entries.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(
            names,
            ["Alpha", "beta", "latest", "note2.txt", "note10.txt"]
        );
        assert_eq!(entries[0].kind, FileKind::Dir);
        assert_eq!(entries[0].file_extension, None);
        assert_eq!(entries[2].kind, FileKind::Symlink);
        assert_eq!(entries[2].symlink_target.as_deref(), Some("note2.txt"));
        assert_eq!(entries[3].file_extension.as_deref(), Some("txt"));
        assert_eq!(entries[3].size, 3);
        assert!(entries[3].modified_time.ends_with('Z'));

        let by_size = adapter
            .list_dir(
                &path,
                &SortSpec {
                    field: SortField::Size,
                    order: SortOrder::Descending,
                    folders_first: true,
                },
            )
            .await
            .unwrap();
        assert_eq!(by_size[0].name, "Alpha");
        assert_eq!(by_size[1].name, "beta");
        assert_eq!(by_size[2].name, "latest");
        assert_eq!(by_size[3].name, "note2.txt");
        assert_eq!(by_size[4].name, "note10.txt");
    }

    #[tokio::test]
    async fn stat_preview_and_errors() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("clip.mkv");
        tokio::fs::write(&file, b"0123456789").await.unwrap();
        let adapter = LocalAdapter::new(dir.path().to_string_lossy());
        let path = file.to_string_lossy().into_owned();

        let stat = adapter.stat(&path).await.unwrap();
        assert_eq!(stat.name, "clip.mkv");
        assert_eq!(stat.size, 10);
        assert_eq!(stat.file_extension.as_deref(), Some("mkv"));

        let handle = adapter.resolve_preview_path(&path).await.unwrap();
        assert_eq!(handle.local_path, path);
        assert!(!handle.is_temp_cache);
        assert_eq!(handle.size, 10);
        adapter.release_preview_handle(&handle).await.unwrap();
        assert!(tokio::fs::metadata(&path).await.is_ok());

        let missing = dir.path().join("missing.txt");
        let err = adapter.stat(&missing.to_string_lossy()).await.unwrap_err();
        assert!(matches!(err, CoreError::NotFound { .. }));

        let dir_err = adapter
            .resolve_preview_path(&dir.path().to_string_lossy())
            .await
            .unwrap_err();
        assert!(matches!(dir_err, CoreError::UnsupportedCapability { .. }));
    }

    #[tokio::test]
    async fn path_helpers_are_zip_aware() {
        let adapter = LocalAdapter::new("/");
        let segments = adapter
            .path_segments("/Users/demo/Archive.zip::docs/readme.md")
            .await
            .unwrap();
        let labels: Vec<&str> = segments.iter().map(|s| s.label.as_str()).collect();
        assert_eq!(
            labels,
            [
                "Macintosh HD",
                "Users",
                "demo",
                "Archive.zip",
                "docs",
                "readme.md"
            ]
        );
        assert!(segments[3].is_archive_root);
        assert!(segments[4].is_inside_archive);
        assert_eq!(
            adapter
                .parent_path("/Users/demo/Archive.zip::docs")
                .await
                .unwrap(),
            Some("/Users/demo/Archive.zip::".to_string())
        );
    }
}
