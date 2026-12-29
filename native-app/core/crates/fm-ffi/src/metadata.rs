use super::*;
use std::path::Path;

fn local(device_id: &str) -> Result<Arc<RuntimeState>, ffi::CoreError> {
    if device_id != LOCAL_DEVICE_ID {
        return Err(ffi::CoreError::DeviceOffline {
            device_id: device_id.to_owned(),
        });
    }
    runtime()
}

pub(super) async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> Result<T, model::CoreError> + Send + 'static,
) -> Result<T, ffi::CoreError> {
    Ok(tokio::task::spawn_blocking(work)
        .await
        .map_err(|e| ffi::CoreError::Io {
            detail: e.to_string(),
        })??)
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ApkSummary {
    pub package: String,
    pub label: Option<String>,
    pub version_name: Option<String>,
    pub version_code: Option<u32>,
    pub min_sdk: Option<u32>,
    pub target_sdk: Option<u32>,
    pub icon: Option<Vec<u8>>,
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn inspect_apk(
    path: String,
    locale: String,
) -> Result<Option<ApkSummary>, ffi::CoreError> {
    if model::is_zip_virtual_path(&path) {
        return Ok(None);
    }
    blocking(move || {
        Ok(
            fm_mobile::inspect(Path::new(&path), &locale).map(|v| ApkSummary {
                package: v.package,
                label: v.label,
                version_name: v.version_name,
                version_code: v.version_code,
                min_sdk: v.min_sdk,
                target_sdk: v.target_sdk,
                icon: v.icon,
            }),
        )
    })
    .await
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn watch_dir(device_id: String, path: String) -> Result<(), ffi::CoreError> {
    let state = local(&device_id)?;
    if model::is_zip_virtual_path(&path) {
        return Err(ffi::CoreError::UnsupportedCapability {
            cap: "watch archive".into(),
        });
    }
    blocking(move || {
        let listener = Arc::downgrade(&state.listener);
        state
            .watchers
            .watch(path.clone(), move || {
                if let Some(listener) = listener.upgrade() {
                    listener.on_dir_changed(ffi::WatchChangeEvent {
                        device_id: device_id.clone(),
                        dir_path: path.clone(),
                    });
                }
            })
            .map_err(|e| model::CoreError::Io {
                detail: e.to_string(),
            })
    })
    .await
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn unwatch_dir(device_id: String, path: String) -> Result<(), ffi::CoreError> {
    let state = local(&device_id)?;
    blocking(move || {
        state.watchers.unwatch(&path);
        Ok(())
    })
    .await
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn edit_favorite(
    device_id: String,
    path: String,
    name: Option<String>,
    up: bool,
) -> Result<(), ffi::CoreError> {
    let state = runtime()?;
    blocking(move || state.storage.edit_bookmark(&device_id, &path, name, up)).await
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn get_favorites(device_id: String) -> Result<Vec<String>, ffi::CoreError> {
    let state = runtime()?;
    blocking(move || state.storage.favorites(&device_id)).await
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn set_favorite(
    device_id: String,
    path: String,
    enabled: bool,
) -> Result<(), ffi::CoreError> {
    let state = runtime()?;
    if enabled && device_id != LOCAL_DEVICE_ID {
        state.devices.access(&device_id, &path)?;
    }
    blocking(move || state.storage.set_favorite(&device_id, &path, enabled)).await
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn set_file_tags(
    device_id: String,
    paths: Vec<String>,
    tags: Vec<ffi::FileColorTag>,
) -> Result<(), ffi::CoreError> {
    let state = runtime()?;
    if device_id != LOCAL_DEVICE_ID {
        for path in &paths {
            state.devices.access(&device_id, path)?;
        }
    }
    blocking(move || {
        let colors: Vec<_> = tags.into_iter().map(Into::into).collect();
        state.storage.set_tags(&device_id, &paths, &colors)
    })
    .await
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn find_files_by_tags(
    device_id: String,
    tag: ffi::FileColorTag,
) -> Result<Vec<ffi::FileEntry>, ffi::CoreError> {
    let state = runtime()?;
    let storage = state.storage.clone();
    let id = device_id.clone();
    let (paths, mut colors) = blocking(move || {
        let paths = storage.find_by_tag(&id, tag.into())?;
        let mut parents = std::collections::HashSet::new();
        let mut colors = std::collections::HashMap::new();
        for path in &paths {
            let parent = std::path::Path::new(path)
                .parent()
                .and_then(std::path::Path::to_str)
                .unwrap_or("/");
            if parents.insert(parent) {
                colors.extend(storage.tags_in(&id, parent)?);
            }
        }
        Ok((paths, colors))
    })
    .await?;
    let mut entries = vec![];
    for path in paths {
        let result = if device_id == LOCAL_DEVICE_ID {
            state.local.stat(&path).await
        } else {
            let session = state.devices.access(&device_id, &path)?;
            match devices::timed(session.io.stat(&path)).await {
                Ok(None) => continue,
                Ok(Some(entry)) => Ok(entry),
                Err(error) => Err(error),
            }
        };
        match result {
            Ok(mut entry) => {
                entry.color_tags = colors.remove(&path).unwrap_or_default();
                entries.push(entry.into());
            }
            Err(model::CoreError::NotFound { .. }) => {}
            Err(e) => return Err(e.into()),
        }
    }
    Ok(entries)
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn create_clipboard_file(
    device_id: String,
    directory: String,
    name: String,
    bytes: Vec<u8>,
) -> Result<String, ffi::CoreError> {
    use devices::timed;
    use fm_adapter::remote_child;
    let state = runtime()?;
    let path = remote_child(&directory, &name)?;
    let io = remote_ops::endpoint(&state, &device_id, &path, true)?;
    io.check_write(&path)?;
    let occupied = || model::CoreError::Io {
        detail: format!("Already exists: {path}"),
    };
    if timed(io.stat(&path)).await?.is_some() {
        return Err(occupied().into());
    }
    let stage = remote_child(&directory, &format!(".fileman-{}", uuid::Uuid::new_v4()))?;
    io.check_write(&stage)?;
    let count = bytes.len() as u64;
    let result = async {
        timed(io.write_new(&stage, Box::new(std::io::Cursor::new(bytes)), count)).await?;
        let staged = remote_ops::required(io.as_ref(), &stage).await?;
        if staged.kind != model::FileKind::File || staged.size != count {
            return Err(model::CoreError::Io {
                detail: "Incomplete clipboard file".into(),
            });
        }
        if timed(io.stat(&path)).await?.is_some() {
            return Err(occupied());
        }
        timed(io.rename(&stage, &path)).await
    }
    .await;
    if let Err(error) = result {
        let _ = timed(io.remove(&stage, false)).await;
        return Err(error.into());
    }
    Ok(path)
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn symlink(
    device_id: String,
    directory: String,
    name: String,
    target: String,
) -> Result<(), ffi::CoreError> {
    let state = runtime()?;
    if !fm_transfer::local::valid_leaf(&name)
        || target.is_empty()
        || target.contains('\0')
        || !Path::new(&directory).is_absolute()
    {
        return Err(ffi::CoreError::Protocol {
            detail: "Invalid symbolic link".into(),
        });
    }
    if device_id != LOCAL_DEVICE_ID {
        let session = state.devices.access(&device_id, &directory)?;
        if session.kind != model::DeviceType::Ssh {
            return Err(model::CoreError::UnsupportedCapability {
                cap: "symlink".into(),
            }
            .into());
        }
        let dest = fm_adapter::remote_child(&directory, &name)?;
        session.io.check_write(&dest)?;
        verify_parents(&session, &dest).await?;
        if devices::timed(session.io.stat(&dest)).await?.is_some() {
            return Err(model::CoreError::Io {
                detail: format!("Already exists: {dest}"),
            }
            .into());
        }
        let probe = fm_adapter::remote_child(
            &directory,
            &format!(".fileman-link-{}", uuid::Uuid::new_v4()),
        )?;
        return Ok(devices::timed(session.io.create_link(&dest, &target, &probe)).await?);
    }
    blocking(move || {
        std::os::unix::fs::symlink(target, Path::new(&directory).join(name)).map_err(|e| {
            model::CoreError::Io {
                detail: e.to_string(),
            }
        })
    })
    .await
}

// Recheck the component chain inside the configured root before each
// mutation. Never recurse through links or accept a server-provided path
// outside the directory currently being enumerated.
async fn verify_parents(session: &devices::Session, child: &str) -> Result<(), model::CoreError> {
    for parent in Path::new(child).ancestors().skip(1) {
        if parent == Path::new(&session.root) {
            return Ok(());
        }
        let path = parent
            .to_str()
            .ok_or_else(|| model::CoreError::ReadOnlyPath { path: child.into() })?;
        if !devices::timed(session.io.stat(path))
            .await?
            .is_some_and(|e| e.kind == model::FileKind::Dir)
        {
            return Err(model::CoreError::ReadOnlyPath { path: path.into() });
        }
    }
    Err(model::CoreError::ReadOnlyPath { path: child.into() })
}

async fn remote_permissions(
    id: &str,
    root: &str,
    mode: Option<u32>,
    owner: Option<(u32, u32)>,
    recursive: bool,
) -> Result<Vec<String>, ffi::CoreError> {
    use model::{CoreError, DeviceType, FileKind};
    let state = runtime()?;
    let session = state.devices.access(id, root)?;
    if root == session.root
        || !matches!(
            session.kind,
            DeviceType::Ssh | DeviceType::Android | DeviceType::Ohos
        )
        || (owner.is_some() && session.kind != DeviceType::Ssh)
    {
        return Err(CoreError::ReadOnlyPath { path: root.into() }.into());
    }
    let mut stack = vec![(root.to_owned(), false)];
    let mut failures = Vec::new();
    while let Some((path, visited)) = stack.pop() {
        if state.devices.shutdown.is_cancelled()
            || !state
                .devices
                .access(id, &path)
                .is_ok_and(|current| Arc::ptr_eq(&current, &session))
        {
            failures.push(format!("{path}: disconnected"));
            break;
        }
        let outcome: Result<(), CoreError> = async {
            session.io.check_write(&path)?;
            verify_parents(&session, &path).await?;
            let current = devices::timed(session.io.stat(&path))
                .await?
                .ok_or_else(|| CoreError::NotFound { path: path.clone() })?;
            if current.kind == FileKind::Symlink || (visited && current.kind != FileKind::Dir) {
                return Err(CoreError::ReadOnlyPath { path: path.clone() });
            }
            if recursive && !visited && current.kind == FileKind::Dir {
                let children = devices::timed(session.io.list(&path)).await?;
                stack.push((path.clone(), true));
                for child in children {
                    if child.kind == FileKind::Symlink {
                        continue;
                    }
                    if fm_adapter::remote_child(&path, &child.name)? != child.path {
                        return Err(CoreError::Protocol {
                            detail: "Unexpected child path".into(),
                        });
                    }
                    stack.push((child.path, false));
                }
                return Ok(());
            }
            devices::timed(session.io.set_permissions(&path, mode, owner)).await
        }
        .await;
        if let Err(error) = outcome {
            failures.push(format!("{path}: {error}"));
        }
    }
    Ok(failures)
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn chmod(
    device_id: String,
    path: String,
    mode: u32,
    recursive: bool,
) -> Result<Vec<String>, ffi::CoreError> {
    if device_id != LOCAL_DEVICE_ID {
        return remote_permissions(&device_id, &path, Some(mode & 0o777), None, recursive).await;
    }
    local(&device_id)?;
    blocking(move || {
        fm_adapter_local::change_permissions(Path::new(&path), Some(mode & 0o777), None, recursive)
    })
    .await
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn chown(
    device_id: String,
    path: String,
    uid: u32,
    gid: u32,
    recursive: bool,
) -> Result<Vec<String>, ffi::CoreError> {
    if device_id != LOCAL_DEVICE_ID {
        return remote_permissions(&device_id, &path, None, Some((uid, gid)), recursive).await;
    }
    local(&device_id)?;
    blocking(move || {
        fm_adapter_local::change_permissions(Path::new(&path), None, Some((uid, gid)), recursive)
    })
    .await
}

#[uniffi::export]
pub fn relative_paths(from_dir: String, paths: Vec<String>) -> Vec<String> {
    let base: Vec<_> = Path::new(&from_dir).components().collect();
    paths
        .iter()
        .map(|path| {
            let target: Vec<_> = Path::new(path).components().collect();
            let common = base.iter().zip(&target).take_while(|(a, b)| a == b).count();
            let mut out = std::path::PathBuf::new();
            for _ in common..base.len() {
                out.push("..");
            }
            for part in &target[common..] {
                out.push(part.as_os_str());
            }
            if out.as_os_str().is_empty() {
                ".".to_string()
            } else {
                out.display().to_string()
            }
        })
        .collect()
}

#[derive(uniffi::Record)]
pub struct GitDirectory {
    pub root: String,
    pub branch: Option<String>,
    pub ahead: u32,
    pub behind: u32,
    pub entries: std::collections::HashMap<String, ffi::GitStatusBadge>,
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn git_directory(device_id: String, path: String, refresh: bool) -> Option<GitDirectory> {
    use fm_adapter_local::git::RepositoryCache;
    static CACHE: OnceLock<RepositoryCache> = OnceLock::new();
    if device_id != LOCAL_DEVICE_ID {
        return None;
    }
    let item = CACHE
        .get_or_init(RepositoryCache::default)
        .status(path, refresh)
        .await?;
    Some(GitDirectory {
        root: item.root,
        branch: item.branch,
        ahead: item.ahead,
        behind: item.behind,
        entries: item
            .entries
            .into_iter()
            .map(|(key, value)| (key, value.into()))
            .collect(),
    })
}
