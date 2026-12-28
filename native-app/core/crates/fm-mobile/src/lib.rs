//! Local APK metadata for Get Info and the installation confirmation.
mod resources;

use resources::{dword, word, Chunk, Table};
use std::fs::File;
use std::io::Read;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use zip::ZipArchive;

#[derive(Default, Debug)]
pub struct ApkInfo {
    pub package: String,
    pub label: Option<String>,
    pub version_name: Option<String>,
    pub version_code: Option<u32>,
    pub min_sdk: Option<u32>,
    pub target_sdk: Option<u32>,
    pub icon: Option<Vec<u8>>,
}

#[derive(Default)]
struct Manifest {
    info: ApkInfo,
    label_id: Option<u32>,
    version_id: Option<u32>,
    icon_id: Option<u32>,
}

fn parse_manifest(data: &[u8]) -> Option<Manifest> {
    let root = Chunk::read(data)?;
    if root.kind != 3 {
        return None;
    }
    let pool = root.children().find(|c| c.kind == 1)?;
    let mut result = Manifest::default();
    let mut depth = 0usize;
    for c in root.children() {
        if c.kind == 0x103 {
            depth = depth.checked_sub(1)?;
            continue;
        }
        if c.kind != 0x102 {
            continue;
        }
        depth += 1;
        if depth > 2 {
            continue;
        }
        let body = c.data.get(c.header..)?;
        let tag = pool.string(dword(body, 4)?)?;
        if !matches!(
            (depth, tag.as_str()),
            (1, "manifest") | (2, "uses-sdk" | "application")
        ) {
            continue;
        }
        let start = word(body, 8)? as usize;
        let stride = word(body, 10)? as usize;
        let count = word(body, 12)? as usize;
        if stride < 20 || start < 20 || count > 512 {
            return None;
        }
        for i in 0..count {
            let attr = body.get(start + stride * i..start + stride * (i + 1))?;
            let name = pool.string(dword(attr, 4)?)?;
            let namespace = dword(attr, 0)?;
            if name == "package" {
                if namespace != u32::MAX {
                    continue;
                }
            } else if pool.string(namespace).as_deref()
                != Some("http://schemas.android.com/apk/res/android")
            {
                continue;
            }
            let value = dword(attr, 16)?;
            let kind = attr[15];
            let literal = || match kind {
                3 => pool.string(value),
                0 => pool.string(dword(attr, 8)?),
                _ => None,
            };
            let integer = || match kind {
                0x10 | 0x11 => Some(value),
                _ => literal()?.parse().ok(),
            };
            match (tag.as_str(), name.as_str()) {
                ("manifest", "package") => result.info.package = literal()?,
                ("manifest", "versionCode") => result.info.version_code = integer(),
                ("manifest", "versionName") if kind == 1 => result.version_id = Some(value),
                ("manifest", "versionName") => result.info.version_name = literal(),
                ("uses-sdk", "minSdkVersion") => result.info.min_sdk = integer(),
                ("uses-sdk", "targetSdkVersion") => result.info.target_sdk = integer(),
                ("application", "label") if kind == 1 => result.label_id = Some(value),
                ("application", "label") => result.info.label = literal(),
                ("application", "icon") if kind == 1 => result.icon_id = Some(value),
                _ => {}
            }
        }
    }
    (depth == 0 && !result.info.package.is_empty()).then_some(result)
}

fn entry(zip: &mut ZipArchive<File>, name: &str, limit: u64) -> Option<Vec<u8>> {
    let item = zip.by_name(name).ok()?;
    let size = item.size();
    if size > limit || !item.is_file() {
        return None;
    }
    let mut bytes = Vec::with_capacity(size as usize);
    item.take(limit + 1).read_to_end(&mut bytes).ok()?;
    (bytes.len() as u64 == size).then_some(bytes)
}

pub fn inspect(path: &Path, locale: &str) -> Option<ApkInfo> {
    if !path.is_absolute() || !path.extension()?.to_str()?.eq_ignore_ascii_case("apk") {
        return None;
    }
    let file = File::options()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .ok()?;
    if !file.metadata().ok()?.is_file() {
        return None;
    }
    let mut zip = ZipArchive::new(file).ok()?;
    let mut manifest = parse_manifest(&entry(&mut zip, "AndroidManifest.xml", 4 << 20)?)?;
    if manifest.label_id.is_none() && manifest.icon_id.is_none() && manifest.version_id.is_none() {
        return Some(manifest.info);
    }
    let Some(data) = entry(&mut zip, "resources.arsc", 32 << 20) else {
        return Some(manifest.info);
    };
    let Some(table) = Table::read(&data) else {
        return Some(manifest.info);
    };
    let (lang, country) = locale.split_once('-').unwrap_or((locale, ""));
    if let Some(id) = manifest.label_id {
        manifest.info.label = table.label(id, lang, country);
    }
    if let Some(id) = manifest.version_id {
        manifest.info.version_name = table.label(id, lang, country);
    }
    if let Some(id) = manifest.icon_id {
        manifest.info.icon = table.icons(id).into_iter().find_map(|name| {
            let bytes = entry(&mut zip, &name, 256 << 10)?;
            (bytes.starts_with(b"\x89PNG\r\n\x1a\n")
                || (bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP")))
            .then_some(bytes)
        });
    }
    Some(manifest.info)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn invalid_manifest() {
        assert!(parse_manifest(b"not a manifest").is_none());
        assert!(parse_manifest(&[3, 0, 8, 0, 8, 0, 0, 0]).is_none());
    }
}
