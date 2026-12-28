use fm_model::CoreError;
use std::ffi::CString;
use std::path::Path;

pub fn change_permissions(
    root: &Path,
    mode: Option<u32>,
    owner: Option<(u32, u32)>,
    recursive: bool,
) -> Result<Vec<String>, CoreError> {
    if !root.is_absolute()
        || root.file_name().is_none()
        || root
            .components()
            .any(|c| c == std::path::Component::ParentDir)
    {
        return Err(CoreError::ReadOnlyPath {
            path: root.display().to_string(),
        });
    }
    let mut failures = vec![];
    // Post-order keeps child traversal possible when directory access is reduced.
    let mut stack = vec![(root.to_owned(), false)];
    while let Some((path, visited)) = stack.pop() {
        let meta = match std::fs::symlink_metadata(&path) {
            Ok(meta) => meta,
            Err(err) => {
                failures.push(format!("{}: {err}", path.display()));
                continue;
            }
        };
        if meta.is_symlink() {
            continue;
        }
        if recursive && !visited && meta.is_dir() {
            stack.push((path.clone(), true));
            match std::fs::read_dir(&path) {
                Ok(dir) => {
                    for child in dir {
                        match child {
                            Ok(item) => stack.push((item.path(), false)),
                            Err(err) => failures.push(format!("{}: {err}", path.display())),
                        }
                    }
                }
                Err(err) => failures.push(format!("{}: {err}", path.display())),
            }
            continue;
        }
        let c = CString::new(path.as_os_str().as_encoded_bytes()).map_err(|e| CoreError::Io {
            detail: e.to_string(),
        })?;
        let status = if let Some((uid, gid)) = owner {
            unsafe { libc::lchown(c.as_ptr(), uid, gid) }
        } else if let Some(mode) = mode {
            unsafe {
                libc::fchmodat(
                    libc::AT_FDCWD,
                    c.as_ptr(),
                    (mode & 0o777) as libc::mode_t,
                    libc::AT_SYMLINK_NOFOLLOW,
                )
            }
        } else {
            continue;
        };
        if status != 0 {
            failures.push(format!(
                "{}: {}",
                path.display(),
                std::io::Error::last_os_error()
            ));
        }
    }
    Ok(failures)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{symlink, PermissionsExt};

    #[test]
    fn recursive_mask_does_not_follow_link() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().join("folder");
        std::fs::create_dir(&dir).unwrap();
        let file = dir.join("real");
        let other = root.path().join("other");
        std::fs::write(&file, b"").unwrap();
        std::fs::write(&other, b"").unwrap();
        symlink(&other, dir.join("alias")).unwrap();
        let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o7777;
        let before = mode(&other);
        let failures = change_permissions(&dir, Some(0o4751), None, true).unwrap();
        assert!(failures.is_empty(), "{failures:?}");
        assert_eq!(mode(&dir), 0o751);
        assert_eq!(mode(&file), 0o751);
        assert_eq!(mode(&other), before);
    }
}
