//! Darwin's bulk directory API fetches metadata in the same call as names.
//! Reject unknown layouts so the caller can retry via the portable adapter.
use fm_model::{extension_of, natural_cmp, FileKind, SortField, SortOrder, SortSpec};
use std::fs::OpenOptions;
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

const ATTRIBUTES: u32 = libc::ATTR_CMN_RETURNED_ATTRS
    | libc::ATTR_CMN_NAME
    | libc::ATTR_CMN_OBJTYPE
    | libc::ATTR_CMN_CRTIME
    | libc::ATTR_CMN_MODTIME
    | libc::ATTR_CMN_ACCESSMASK;

#[derive(Debug)]
pub struct Entry {
    pub name: String,
    pub modified: i64,
    pub created: i64,
    pub size: u64,
    pub mode: u32,
    pub kind: FileKind,
}

fn word(data: &[u8], offset: usize) -> Option<u32> {
    Some(u32::from_ne_bytes(
        data.get(offset..offset + 4)?.try_into().ok()?,
    ))
}

fn long(data: &[u8], offset: usize) -> Option<i64> {
    Some(i64::from_ne_bytes(
        data.get(offset..offset + 8)?.try_into().ok()?,
    ))
}

fn parse(record: &[u8], parent: &Path) -> Option<Entry> {
    // Attribute payloads are 4-byte aligned, including the two timespecs.
    // FSOPT_PACK_INVAL_ATTRS keeps missing fields in their requested slots.
    if word(record, 4)? & ATTRIBUTES != ATTRIBUTES {
        return None;
    }
    let start = 24usize.checked_add_signed(word(record, 24)? as i32 as isize)?;
    let end = start.checked_add(word(record, 28)? as usize)?;
    let name = std::str::from_utf8(record.get(start..end)?.strip_suffix(&[0])?).ok()?;
    if name.is_empty() || name.contains(['/', '\0']) || matches!(name, "." | "..") {
        return None;
    }
    let (kind, size) = match word(record, 32)? {
        1 if word(record, 16)? & libc::ATTR_FILE_DATALENGTH != 0 => {
            (FileKind::File, u64::try_from(long(record, 72)?).ok()?)
        }
        2 => (FileKind::Dir, 0),
        5 => (
            FileKind::Symlink,
            std::fs::symlink_metadata(parent.join(name)).ok()?.len(),
        ),
        _ => return None,
    };
    Some(Entry {
        name: name.to_owned(),
        modified: long(record, 52)?,
        created: long(record, 36)?,
        mode: word(record, 68)? & 0o7777,
        kind,
        size,
    })
}

fn read(path: &Path, hidden: bool) -> Option<Vec<Entry>> {
    let dir = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NONBLOCK)
        .open(path)
        .ok()?;
    if !dir.metadata().ok()?.is_dir() {
        return None;
    }
    let mut attrs = libc::attrlist {
        bitmapcount: libc::ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: ATTRIBUTES,
        volattr: 0,
        dirattr: 0,
        fileattr: libc::ATTR_FILE_DATALENGTH,
        forkattr: 0,
    };
    let mut output = Vec::new();
    let mut buffer = vec![0u8; 128 * 1024];
    loop {
        // SAFETY: the descriptor is owned for this call. Both output and
        // attrlist pointers refer to writable storage of the stated sizes.
        let count = unsafe {
            libc::getattrlistbulk(
                dir.as_raw_fd(),
                std::ptr::from_mut(&mut attrs).cast(),
                buffer.as_mut_ptr().cast(),
                buffer.len(),
                libc::FSOPT_PACK_INVAL_ATTRS.into(),
            )
        };
        if count < 0 {
            return None;
        }
        if count == 0 {
            return Some(output);
        }
        let mut bytes = buffer.as_slice();
        for _ in 0..count {
            let len = word(bytes, 0)? as usize;
            let item = parse(bytes.get(..len)?, path)?;
            if hidden || !item.name.starts_with('.') {
                output.push(item);
            }
            bytes = bytes.get(len..)?;
        }
    }
}

pub fn list(path: &str, spec: SortSpec, query: &str, hidden: bool) -> Option<(usize, Vec<Entry>)> {
    let mut entries = read(Path::new(path), hidden)?;
    let total = entries.len();
    let needle = query.trim().to_lowercase();
    if !needle.is_empty() {
        entries.retain(|item| item.name.to_lowercase().contains(&needle));
    }
    sort(&mut entries, spec);
    Some((total, entries))
}

// A big-endian prefix preserves the ASCII ordering of natural_cmp. Numeric
// runs compare by significant digit count followed by the digits. A tie
// (including truncation or case differences) still needs the full comparator.
fn natural_prefix(name: &str) -> u128 {
    let folded;
    let bytes = if name.is_ascii() {
        name.as_bytes()
    } else {
        folded = name.to_lowercase();
        folded.as_bytes()
    };
    let mut key = [0u8; 16];
    let mut n = 0;
    let mut i = 0;
    while i < bytes.len() && n < key.len() {
        let c = bytes[i];
        if !c.is_ascii_digit() {
            key[n] = c.to_ascii_lowercase();
            n += 1;
            i += 1;
            continue;
        }
        key[n] = b'0';
        n += 1;
        if n == 16 {
            break;
        }
        while bytes[i] == b'0' && bytes.get(i + 1).is_some_and(u8::is_ascii_digit) {
            i += 1;
        }
        let start = i;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
        }
        let len = i - start;
        key[n] = len.min(255) as u8;
        n += 1;
        if len >= 255 {
            break;
        }
        let write = len.min(16 - n);
        key[n..n + write].copy_from_slice(&bytes[start..start + write]);
        n += write;
    }
    u128::from_be_bytes(key)
}
fn sort(entries: &mut [Entry], spec: SortSpec) {
    let use_key = entries.len() >= 512 && spec.field == SortField::Name;
    let kind = |item: &Entry| {
        extension_of(&item.name).unwrap_or_else(|| match item.kind {
            FileKind::File => "file".into(),
            FileKind::Dir => "dir".into(),
            FileKind::Symlink => "symlink".into(),
        })
    };
    let compare = |a: &Entry, b: &Entry| {
        if spec.folders_first && (a.kind == FileKind::Dir) != (b.kind == FileKind::Dir) {
            return (b.kind == FileKind::Dir).cmp(&(a.kind == FileKind::Dir));
        }
        let primary = match spec.field {
            SortField::Name => natural_cmp(&a.name, &b.name),
            SortField::Size => a.size.cmp(&b.size),
            SortField::Modified => a.modified.cmp(&b.modified),
            SortField::Kind => natural_cmp(&kind(a), &kind(b)),
        };
        let ordered = if spec.order == SortOrder::Ascending {
            primary
        } else {
            primary.reverse()
        };
        ordered
            .then_with(|| natural_cmp(&a.name, &b.name))
            .then_with(|| a.name.cmp(&b.name))
    };
    if !use_key {
        entries.sort_by(compare);
        return;
    }
    let key = |item: &Entry| {
        // Reserve the high bit for folders. The tie pass compares the discarded
        // low bit as well as any characters past the end of the key.
        let prefix = natural_prefix(&item.name) >> 1;
        let group = if spec.folders_first && item.kind != FileKind::Dir {
            1 << 127
        } else {
            0
        };
        let order = match spec.order {
            SortOrder::Ascending => prefix,
            SortOrder::Descending => !prefix & (u128::MAX >> 1),
        };
        group | order
    };
    // Indirect sorting keeps the comparison loop on compact fixed-width
    // keys. Resolve equal prefixes using the canonical full natural order.
    entries.sort_by_cached_key(key);
    for group in entries.chunk_by_mut(|a, b| key(a) == key(b)) {
        if group.len() > 1 {
            group.sort_by(compare);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fm_adapter::FileSystemAdapter;

    #[test]
    fn cached_name_keys_match_full_order() {
        let mut all: Vec<Entry> = Vec::new();
        for prefix in [
            "x",
            "X",
            "照片",
            "İ",
            "я",
            "α",
            "A0",
            "_",
            "000",
            "common long filename prefix_",
            "🗂️",
        ] {
            for number in (0..169).rev() {
                for suffix in ["a", "B", "01", ""] {
                    all.push(Entry {
                        name: format!("{prefix}{number}{suffix}"),
                        kind: if number % 11 == 0 {
                            FileKind::Dir
                        } else {
                            FileKind::File
                        },
                        size: number,
                        mode: 0,
                        modified: 0,
                        created: 0,
                    });
                }
            }
        }
        for order in [SortOrder::Ascending, SortOrder::Descending] {
            for folders_first in [true, false] {
                let spec = SortSpec {
                    field: SortField::Name,
                    order,
                    folders_first,
                };
                let mut expected: Vec<_> = all.iter().map(|e| (e.name.clone(), e.kind)).collect();
                expected.sort_by(|(a, ka), (b, kb)| {
                    let folders = if folders_first {
                        (*kb == FileKind::Dir).cmp(&(*ka == FileKind::Dir))
                    } else {
                        std::cmp::Ordering::Equal
                    };
                    let order = if spec.order == SortOrder::Ascending {
                        natural_cmp(a, b)
                    } else {
                        natural_cmp(b, a)
                    };
                    folders.then(order).then_with(|| a.cmp(b))
                });
                sort(&mut all, spec);
                assert!(all
                    .iter()
                    .zip(&expected)
                    .all(|(a, b)| a.name == b.0 && a.kind == b.1));
            }
        }
    }

    #[tokio::test]
    async fn bulk_matches_portable_stat_and_sort() {
        let dir = tempfile::tempdir().unwrap();
        for name in [
            "report10.txt",
            "report2.TXT",
            ".hidden",
            "中文.txt",
            "file.dat",
        ] {
            std::fs::write(dir.path().join(name), name).unwrap();
        }
        std::fs::create_dir(dir.path().join("folder")).unwrap();
        std::os::unix::fs::symlink("missing", dir.path().join("broken")).unwrap();
        let path = dir.path().to_str().unwrap();
        for field in [
            SortField::Name,
            SortField::Modified,
            SortField::Size,
            SortField::Kind,
        ] {
            for order in [SortOrder::Ascending, SortOrder::Descending] {
                let sort = SortSpec {
                    field,
                    order,
                    folders_first: true,
                };
                let (total, rows) = list(path, sort, "", true).expect("Darwin bulk attr layout");
                let ordinary = crate::LocalAdapter::new(path)
                    .list_dir(path, &sort)
                    .await
                    .unwrap();
                assert_eq!(total, ordinary.len());
                for (row, expected) in rows.iter().zip(&ordinary) {
                    assert_eq!(row.name, expected.name);
                    assert_eq!(row.kind, expected.kind);
                    assert_eq!(row.size, expected.size);
                    assert_eq!(Some(row.mode), expected.mode);
                    assert_eq!(
                        fm_model::format_unix_timestamp(row.modified),
                        expected.modified_time
                    );
                    assert_eq!(
                        Some(fm_model::format_unix_timestamp(row.created)),
                        expected.created_time
                    );
                }
            }
        }
        let (total, filtered) = list(path, SortSpec::default(), "REPORT", false).unwrap();
        assert_eq!((total, filtered.len()), (6, 2));
        assert_eq!(filtered[0].name, "report2.TXT");
        assert!(parse(&[0; 128], dir.path()).is_none());
    }
}
