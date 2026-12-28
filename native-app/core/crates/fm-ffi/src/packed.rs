//! Compact local directory transport. See docs/02-ffi-contract.md for FML1.
//! The generic list_filtered endpoint remains available for other adapters
//! and filesystems without the full Darwin attribute set.
use super::*;
use model::{FileColorTag as Tag, FileKind};
use std::path::Path;

#[uniffi::export(async_runtime = "tokio")]
pub async fn list_local_packed(
    path: String,
    sort: ffi::SortSpec,
    query: String,
    show_hidden: bool,
) -> Result<Option<Vec<u8>>, ffi::CoreError> {
    if model::is_zip_virtual_path(&path) {
        return Ok(None);
    }
    let storage = runtime()?.storage.clone();
    metadata::blocking(move || {
        let Some((total, entries)) =
            fm_adapter_local::bulk::list(&path, sort.into(), &query, show_hidden)
        else {
            return Ok(None);
        };
        let colors = storage.tags_in(LOCAL_DEVICE_ID, &path)?;
        let mut out = Vec::with_capacity(12 + entries.len() * 52);
        out.extend_from_slice(b"FML1");
        out.extend_from_slice(&(total as u32).to_le_bytes());
        out.extend_from_slice(&(entries.len() as u32).to_le_bytes());
        let dir = Path::new(&path);
        for entry in entries {
            let target = if entry.kind == FileKind::Symlink {
                std::fs::read_link(dir.join(&entry.name))
                    .ok()
                    .map(|s| s.to_string_lossy().into_owned())
                    .unwrap_or_default()
            } else {
                String::new()
            };
            let tags = if colors.is_empty() {
                &[][..]
            } else {
                let file_path = dir.join(&entry.name);
                colors
                    .get(file_path.to_string_lossy().as_ref())
                    .map(Vec::as_slice)
                    .unwrap_or_default()
            };
            if entry.name.len() > u16::MAX as usize
                || target.len() > u16::MAX as usize
                || tags.len() > u8::MAX as usize
                || out.len() > i32::MAX as usize - 131_360
            {
                return Ok(None);
            }
            out.extend_from_slice(&entry.size.to_le_bytes());
            out.extend_from_slice(&entry.modified.to_le_bytes());
            out.extend_from_slice(&entry.created.to_le_bytes());
            out.extend_from_slice(&(entry.mode as u16).to_le_bytes());
            out.extend_from_slice(&(entry.name.len() as u16).to_le_bytes());
            out.extend_from_slice(&(target.len() as u16).to_le_bytes());
            out.push(match entry.kind {
                FileKind::File => 0,
                FileKind::Dir => 1,
                FileKind::Symlink => 2,
            });
            out.push(tags.len() as u8);
            out.extend_from_slice(entry.name.as_bytes());
            out.extend_from_slice(target.as_bytes());
            out.extend(tags.iter().map(|tag| match tag {
                Tag::Red => 0,
                Tag::Orange => 1,
                Tag::Yellow => 2,
                Tag::Green => 3,
                Tag::Blue => 4,
                Tag::Purple => 5,
                Tag::Gray => 6,
                Tag::Teal => 7,
            }));
        }
        Ok(Some(out))
    })
    .await
}
