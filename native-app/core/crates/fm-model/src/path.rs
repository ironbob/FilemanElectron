use crate::types::PathSegment;

/// ZIP virtual path separator (single source of truth mirrors shared/zipPath.ts).
pub const ZIP_PATH_SEP: &str = "::";

/// Path is a ZIP virtual path iff it contains the `::` separator.
pub fn is_zip_virtual_path(path: &str) -> bool {
    path.contains(ZIP_PATH_SEP)
}

fn normalize_inner_path(inner: &str) -> String {
    inner.trim_end_matches('/').to_string()
}

/// Parse `<zipFilePath>::<innerPath>`; plain filesystem paths yield
/// `(path, "")`. `innerPath` has no trailing '/'; empty means ZIP root.
pub fn parse_zip_virtual_path(path: &str) -> (String, String) {
    match path.find(ZIP_PATH_SEP) {
        None => (path.to_string(), String::new()),
        Some(idx) => {
            let zip_file = path[..idx].to_string();
            let raw_inner = &path[idx + ZIP_PATH_SEP.len()..];
            (zip_file, normalize_inner_path(raw_inner))
        }
    }
}

/// Build `<zipFilePath>::<normalizedInner>`; empty/'/' inner yields `<zip>::`.
pub fn join_zip_path(zip_file_path: &str, inner_path: &str) -> String {
    let inner = normalize_inner_path(inner_path);
    if inner.is_empty() {
        format!("{zip_file_path}{ZIP_PATH_SEP}")
    } else {
        format!("{zip_file_path}{ZIP_PATH_SEP}{inner}")
    }
}

fn fs_parent(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() {
        return "/".to_string();
    }
    match trimmed.rfind('/') {
        Some(0) => "/".to_string(),
        Some(idx) => trimmed[..idx].to_string(),
        None => "/".to_string(),
    }
}

/// Go-up semantics for ZIP virtual paths (mirrors `zipVirtualParent`):
/// - inner non-root → drop the last inner component;
/// - inner root (`<zip>::`) → exit to the ZIP file's filesystem parent ('/' fallback).
pub fn zip_virtual_parent(path: &str) -> String {
    let (zip_file, inner) = parse_zip_virtual_path(path);
    let parts: Vec<&str> = inner.split('/').filter(|s| !s.is_empty()).collect();
    if parts.is_empty() {
        return fs_parent(&zip_file);
    }
    let parent_inner = parts[..parts.len() - 1].join("/");
    join_zip_path(&zip_file, &parent_inner)
}

/// Core `parent_path(device_id, path)` semantics (ZIP-aware, no device I/O):
/// root returns None; `<zip>::dir` → `<zip>::`; `<zip>::` → ZIP file's fs parent.
pub fn parent_path(path: &str) -> Option<String> {
    if path.is_empty() || path == "/" {
        return None;
    }
    if is_zip_virtual_path(path) {
        let (zip_file, inner) = parse_zip_virtual_path(path);
        let parts: Vec<&str> = inner.split('/').filter(|s| !s.is_empty()).collect();
        if parts.is_empty() {
            return Some(fs_parent(&zip_file));
        }
        let parent_inner = parts[..parts.len() - 1].join("/");
        return Some(join_zip_path(&zip_file, &parent_inner));
    }
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() {
        return None;
    }
    match trimmed.rfind('/') {
        None => None,
        Some(0) => Some("/".to_string()),
        Some(idx) => Some(trimmed[..idx].to_string()),
    }
}

fn filesystem_segments(path: &str, root_label: &str) -> Vec<PathSegment> {
    let mut segments = vec![PathSegment {
        label: root_label.to_string(),
        full_path: "/".to_string(),
        is_archive_root: false,
        is_inside_archive: false,
    }];
    let mut current = String::new();
    for part in path.split('/').filter(|s| !s.is_empty()) {
        current.push('/');
        current.push_str(part);
        segments.push(PathSegment {
            label: part.to_string(),
            full_path: current.clone(),
            is_archive_root: false,
            is_inside_archive: false,
        });
    }
    segments
}

/// Core-owned breadcrumb segmentation for a device path (02-ffi-contract §2).
/// UI must never split paths on `::` itself. `root_label` is the display label
/// of the device/volume root (e.g. `Macintosh HD` or `Studio NAS`).
///
/// Archive layout: the filesystem segment corresponding to the ZIP file is
/// promoted into the archive-root node (`full_path = "<zip>::"`,
/// `is_archive_root = true`); inner components follow as
/// `is_inside_archive = true` with full virtual paths.
pub fn path_segments(path: &str, root_label: &str) -> Vec<PathSegment> {
    let root_label = if root_label.is_empty() {
        "/"
    } else {
        root_label
    };
    if !is_zip_virtual_path(path) {
        return filesystem_segments(path, root_label);
    }
    let (zip_file, inner) = parse_zip_virtual_path(path);
    let mut segments = filesystem_segments(&zip_file, root_label);
    let archive_full = format!("{zip_file}{ZIP_PATH_SEP}");
    if segments.len() > 1 {
        if let Some(last) = segments.last_mut() {
            last.full_path = archive_full.clone();
            last.is_archive_root = true;
            last.is_inside_archive = false;
        }
    } else {
        segments.push(PathSegment {
            label: zip_file
                .rsplit('/')
                .find(|s| !s.is_empty())
                .unwrap_or("archive")
                .to_string(),
            full_path: archive_full.clone(),
            is_archive_root: true,
            is_inside_archive: false,
        });
    }
    let mut current_inner = String::new();
    for part in inner.split('/').filter(|s| !s.is_empty()) {
        if !current_inner.is_empty() {
            current_inner.push('/');
        }
        current_inner.push_str(part);
        segments.push(PathSegment {
            label: part.to_string(),
            full_path: format!("{archive_full}{current_inner}"),
            is_archive_root: false,
            is_inside_archive: true,
        });
    }
    segments
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zip_path_contract_roundtrip() {
        assert!(!is_zip_virtual_path("/Users/a/file.txt"));
        assert!(is_zip_virtual_path("/Users/a/archive.zip::dir"));

        assert_eq!(
            parse_zip_virtual_path("/Users/a/file.txt"),
            ("/Users/a/file.txt".to_string(), String::new())
        );
        assert_eq!(
            parse_zip_virtual_path("/Users/a/archive.zip::dir/sub/"),
            ("/Users/a/archive.zip".to_string(), "dir/sub".to_string())
        );
        assert_eq!(
            join_zip_path("/Users/a/archive.zip", "dir/"),
            "/Users/a/archive.zip::dir"
        );
        assert_eq!(
            join_zip_path("/Users/a/archive.zip", ""),
            "/Users/a/archive.zip::"
        );
        assert_eq!(
            join_zip_path("/Users/a/archive.zip", "/"),
            "/Users/a/archive.zip::"
        );

        let raw = "/Users/a/archive.zip::dir///";
        let (zip, inner) = parse_zip_virtual_path(raw);
        assert_eq!(join_zip_path(&zip, &inner), "/Users/a/archive.zip::dir");
    }

    #[test]
    fn zip_virtual_parent_matches_ts() {
        assert_eq!(
            zip_virtual_parent("/Users/a/archive.zip::dir/file"),
            "/Users/a/archive.zip::dir"
        );
        assert_eq!(
            zip_virtual_parent("/Users/a/archive.zip::dir"),
            "/Users/a/archive.zip::"
        );
        assert_eq!(zip_virtual_parent("/Users/a/archive.zip::"), "/Users/a");
        assert_eq!(zip_virtual_parent("archive.zip::"), "/");
        assert_eq!(
            zip_virtual_parent("/Volumes/Data/archive.zip::a/b/c"),
            "/Volumes/Data/archive.zip::a/b"
        );
    }

    #[test]
    fn parent_path_filesystem_and_zip() {
        assert_eq!(parent_path("/"), None);
        assert_eq!(parent_path(""), None);
        assert_eq!(parent_path("/Users"), Some("/".to_string()));
        assert_eq!(
            parent_path("/Users/alice/Work"),
            Some("/Users/alice".to_string())
        );
        assert_eq!(
            parent_path("/Users/alice/Work/"),
            Some("/Users/alice".to_string())
        );
        assert_eq!(
            parent_path("/Users/a/archive.zip::dir/sub"),
            Some("/Users/a/archive.zip::dir".to_string())
        );
        assert_eq!(
            parent_path("/Users/a/archive.zip::dir"),
            Some("/Users/a/archive.zip::".to_string())
        );
        assert_eq!(
            parent_path("/Users/a/archive.zip::"),
            Some("/Users/a".to_string())
        );
        assert_eq!(parent_path("archive.zip::"), Some("/".to_string()));
    }

    #[test]
    fn path_segments_local_and_remote_roots() {
        let local = path_segments("/Users/alice/Work", "Macintosh HD");
        let labels: Vec<&str> = local.iter().map(|s| s.label.as_str()).collect();
        assert_eq!(labels, ["Macintosh HD", "Users", "alice", "Work"]);
        assert_eq!(local[0].full_path, "/");
        assert_eq!(local[3].full_path, "/Users/alice/Work");
        assert!(local
            .iter()
            .all(|s| !s.is_archive_root && !s.is_inside_archive));

        let remote = path_segments("/媒体库/2026", "Studio NAS");
        let labels: Vec<&str> = remote.iter().map(|s| s.label.as_str()).collect();
        assert_eq!(labels, ["Studio NAS", "媒体库", "2026"]);
        assert_eq!(remote[0].full_path, "/");
        assert_eq!(remote[2].full_path, "/媒体库/2026");

        let root = path_segments("/", "Studio NAS");
        assert_eq!(root.len(), 1);
        assert_eq!(root[0].label, "Studio NAS");
        assert_eq!(root[0].full_path, "/");
    }

    #[test]
    fn path_segments_zip_root_and_inner() {
        let root = path_segments("/Users/a/archive.zip::", "Macintosh HD");
        let labels: Vec<&str> = root.iter().map(|s| s.label.as_str()).collect();
        assert_eq!(labels, ["Macintosh HD", "Users", "a", "archive.zip"]);
        let archive = root.last().unwrap();
        assert_eq!(archive.full_path, "/Users/a/archive.zip::");
        assert!(archive.is_archive_root);
        assert!(!archive.is_inside_archive);

        let inner = path_segments("/Users/a/archive.zip::dir/sub", "Macintosh HD");
        let labels: Vec<&str> = inner.iter().map(|s| s.label.as_str()).collect();
        assert_eq!(
            labels,
            ["Macintosh HD", "Users", "a", "archive.zip", "dir", "sub"]
        );
        assert!(inner[3].is_archive_root);
        assert!(!inner[4].is_archive_root && inner[4].is_inside_archive);
        assert_eq!(inner[4].full_path, "/Users/a/archive.zip::dir");
        assert_eq!(inner[5].full_path, "/Users/a/archive.zip::dir/sub");
    }
}
