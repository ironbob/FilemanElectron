//! Read only the active Chromium tables and journal. Never modify the
//! Electron profile, take its lock, or replay records from obsolete tables.
use serde_json::{Map, Value};
use std::{
    collections::{BTreeSet, HashMap},
    fs,
    io::Read,
    os::unix::fs::OpenOptionsExt,
    path::Path,
};

const LIMIT: usize = 32 << 20;
const KEYS: [&str; 16] = [
    "fileman-hex-prefs",
    "fileman-list-col-widths",
    "fileman-finder-sidebar-width",
    "fileman-task-drawer-width",
    "fileman-apk-install-target",
    "fileman-hap-install-target",
    "fileman-tabs-state",
    "locale",
    "fileman.logAnalysis.activeSchemeId",
    "fileman.logAnalysis.customLevelWords",
    "fileman.logAnalysis.filterHistory",
    "fileman-search-history",
    "theme",
    "fileman-recent-locations",
    "fileman.logAnalysis.customSchemes",
    "fileman.logAnalysis.filterFavorites",
];

fn load(path: &Path) -> Option<Vec<u8>> {
    let f = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .ok()?;
    if !f.metadata().ok()?.is_file() {
        return None;
    }
    let mut data = Vec::new();
    f.take((LIMIT + 1) as u64).read_to_end(&mut data).ok()?;
    (data.len() <= LIMIT).then_some(data)
}

fn take<'a>(src: &mut &'a [u8], n: usize) -> Option<&'a [u8]> {
    let (a, b) = src.split_at_checked(n)?;
    *src = b;
    Some(a)
}

fn number(src: &mut &[u8], n: usize) -> Option<usize> {
    let mut a = [0u8; 8];
    a.get_mut(..n)?.copy_from_slice(take(src, n)?);
    Some(u64::from_le_bytes(a) as usize)
}

fn var(src: &mut &[u8]) -> Option<usize> {
    let mut n = 0usize;
    for i in (0..=63).step_by(7) {
        let byte = number(src, 1)?;
        if i == 63 && byte > 1 {
            return None;
        }
        n |= (byte & 127) << i;
        if byte < 128 {
            return Some(n);
        }
    }
    None
}

fn slice<'a>(src: &mut &'a [u8]) -> Option<&'a [u8]> {
    let n = var(src)?;
    take(src, n)
}

fn records(data: &[u8], mut visit: impl FnMut(&[u8]) -> Option<()>) -> Option<()> {
    let mut joined = Vec::new();
    for mut block in data.chunks(32768) {
        while block.len() >= 7 {
            take(&mut block, 4)?;
            let n = number(&mut block, 2)?;
            let kind = number(&mut block, 1)?;
            if kind == 0 {
                break;
            }
            let payload = take(&mut block, n)?;
            match kind {
                1 => visit(payload)?,
                2 => {
                    joined.clear();
                    joined.extend_from_slice(payload);
                }
                3 => joined.extend_from_slice(payload),
                4 => {
                    joined.extend_from_slice(payload);
                    visit(&joined)?;
                    joined.clear();
                }
                _ => return None,
            }
        }
    }
    Some(())
}

fn uncompress(mut src: &[u8]) -> Option<Vec<u8>> {
    let size = var(&mut src)?;
    if size > LIMIT {
        return None;
    }
    let mut out = Vec::with_capacity(size);
    while !src.is_empty() && out.len() < size {
        let tag = number(&mut src, 1)?;
        let len = tag >> 2;
        let kind = tag & 3;
        if kind == 0 {
            let n = if len < 60 {
                len
            } else {
                number(&mut src, len - 59)?
            } + 1;
            if n > size - out.len() {
                return None;
            }
            out.extend_from_slice(take(&mut src, n)?);
        } else {
            let (len, offset) = if kind == 1 {
                (4 + (len & 7), ((tag & 224) << 3) | number(&mut src, 1)?)
            } else {
                (1 + len, number(&mut src, 1 << (kind - 1))?)
            };
            if offset == 0 || offset > out.len() || len > size - out.len() {
                return None;
            }
            for _ in 0..len {
                out.push(out[out.len() - offset]);
            }
        }
    }
    (out.len() == size && src.is_empty()).then_some(out)
}

fn block(file: &[u8], mut handle: &[u8]) -> Option<Vec<u8>> {
    let start = var(&mut handle)?;
    let end = start.checked_add(var(&mut handle)?)?;
    let bytes = file.get(start..end)?;
    match file.get(end)? {
        0 => Some(bytes.to_vec()),
        1 => uncompress(bytes),
        _ => None,
    }
}

fn entries(mut src: &[u8], mut visit: impl FnMut(&[u8], &[u8]) -> Option<()>) -> Option<()> {
    let end = src.len().checked_sub(4)?;
    let restarts = u32::from_le_bytes(src[end..].try_into().ok()?) as usize;
    src = src.get(..end.checked_sub(restarts * 4)?)?;
    let mut key = Vec::new();
    while !src.is_empty() {
        let shared = var(&mut src)?;
        let suffix = var(&mut src)?;
        let len = var(&mut src)?;
        if shared > key.len() {
            return None;
        }
        key.truncate(shared);
        key.extend_from_slice(take(&mut src, suffix)?);
        visit(&key, take(&mut src, len)?)?;
    }
    Some(())
}

#[derive(Default)]
struct Values(HashMap<String, (usize, Option<Value>)>);

impl Values {
    fn put(&mut self, key: &[u8], seq: usize, value: Option<&[u8]>) {
        let Some(key) = key.strip_prefix(b"_file://\0\x01") else {
            return;
        };
        let Ok(key) = std::str::from_utf8(key) else {
            return;
        };
        if !KEYS.contains(&key) || self.0.get(key).is_some_and(|v| v.0 >= seq) {
            return;
        }
        let decoded = value.and_then(|v| {
            if v.len() > 4 << 20 {
                return None;
            }
            let (kind, bytes) = v.split_first()?;
            let text: String = match *kind {
                1 => bytes.iter().copied().map(char::from).collect(),
                0 if bytes.len() % 2 == 0 => String::from_utf16(
                    &bytes
                        .chunks_exact(2)
                        .map(|pair| u16::from_le_bytes([pair[0], pair[1]]))
                        .collect::<Vec<_>>(),
                )
                .ok()?,
                _ => return None,
            };
            if (matches!(
                key,
                "locale"
                    | "fileman.logAnalysis.activeSchemeId"
                    | "fileman-apk-install-target"
                    | "fileman-hap-install-target"
            ) && text.len() <= 200)
                || key == "theme" && matches!(text.as_str(), "light" | "dark" | "system")
            {
                return Some(Value::String(text));
            }
            serde_json::from_str(&text).ok()
        });
        self.0.insert(key.into(), (seq, decoded));
    }

    fn table(&mut self, file: &[u8]) -> Option<()> {
        let mut footer = file.get(file.len().checked_sub(48)?..)?;
        if footer[40..] != 0xdb4775248b80fb57u64.to_le_bytes() {
            return None;
        }
        var(&mut footer)?;
        var(&mut footer)?;
        let index = block(file, footer)?;
        let mut remaining = LIMIT * 3;
        entries(&index, |_, handle| {
            let data = block(file, handle)?;
            remaining = remaining.checked_sub(data.len())?;
            entries(&data, |key, val| {
                let (name, mut trailer) = key.split_at_checked(key.len().checked_sub(8)?)?;
                let tag = number(&mut trailer, 8)?;
                self.put(name, tag >> 8, (tag & 255 == 1).then_some(val));
                Some(())
            })
        })
    }

    fn log(&mut self, file: &[u8]) -> Option<()> {
        records(file, |mut data| {
            let first = number(&mut data, 8)?;
            let count = number(&mut data, 4)?;
            for index in 0..count {
                let kind = number(&mut data, 1)?;
                let key = slice(&mut data)?;
                let value = match kind {
                    1 => Some(slice(&mut data)?),
                    0 => None,
                    _ => return None,
                };
                self.put(key, first.checked_add(index)?, value);
            }
            Some(())
        })
    }
}

fn extract(dir: &Path) -> Option<Value> {
    let current = load(&dir.join("CURRENT"))?;
    let name = std::str::from_utf8(&current).ok()?.trim();
    name.strip_prefix("MANIFEST-")?.parse::<u64>().ok()?;
    let manifest = load(&dir.join(name))?;
    let mut tables = BTreeSet::new();
    let (mut log, mut previous) = (0, 0);
    records(&manifest, |mut src| {
        while !src.is_empty() {
            match var(&mut src)? {
                1 => {
                    slice(&mut src)?;
                }
                2 => log = var(&mut src)?,
                3 | 4 => {
                    var(&mut src)?;
                }
                5 => {
                    var(&mut src)?;
                    slice(&mut src)?;
                }
                6 => {
                    var(&mut src)?;
                    tables.remove(&var(&mut src)?);
                }
                7 => {
                    var(&mut src)?;
                    tables.insert(var(&mut src)?);
                    var(&mut src)?;
                    slice(&mut src)?;
                    slice(&mut src)?;
                }
                9 => previous = var(&mut src)?,
                _ => return None,
            }
        }
        Some(())
    })?;
    let mut values = Values::default();
    let mut remaining = LIMIT * 4;
    for id in tables {
        let file = load(&dir.join(format!("{id:06}.ldb")))
            .or_else(|| load(&dir.join(format!("{id:06}.sst"))))?;
        remaining = remaining.checked_sub(file.len())?;
        values.table(&file)?;
    }
    for entry in fs::read_dir(dir).ok()? {
        let file = entry.ok()?.path();
        if file.extension().and_then(|s| s.to_str()) != Some("log") {
            continue;
        }
        let Some(id) = file
            .file_stem()
            .and_then(|s| s.to_str())
            .and_then(|s| s.parse::<usize>().ok())
        else {
            continue;
        };
        if id >= log || id == previous {
            let bytes = load(&file)?;
            remaining = remaining.checked_sub(bytes.len())?;
            values.log(&bytes)?;
        }
    }
    if load(&dir.join("CURRENT"))? != current || load(&dir.join(name))? != manifest {
        return None;
    }
    let mut result = Map::new();
    for (key, (_, value)) in values.0 {
        if let Some(value) = value {
            result.insert(key, value);
        }
    }
    Some(Value::Object(result))
}

pub(super) fn read(dir: &Path) -> Value {
    if !dir.exists() {
        return Value::Object(Map::new());
    }
    if dir.is_symlink() || dir.parent().is_some_and(Path::is_symlink) {
        return Value::Null;
    }
    extract(dir).unwrap_or(Value::Null)
}
