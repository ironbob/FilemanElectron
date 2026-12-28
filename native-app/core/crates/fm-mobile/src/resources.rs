//! Bounded views into Android binary XML and resource tables. Only decode
//! strings and type entries referenced by the manifest.
use std::cmp::Reverse;

pub fn word(data: &[u8], i: usize) -> Option<u16> {
    Some(u16::from_le_bytes(data.get(i..i + 2)?.try_into().ok()?))
}
pub fn dword(data: &[u8], i: usize) -> Option<u32> {
    Some(u32::from_le_bytes(data.get(i..i + 4)?.try_into().ok()?))
}

#[derive(Clone, Copy)]
pub struct Chunk<'a> {
    pub kind: u16,
    pub header: usize,
    pub data: &'a [u8],
}
impl<'a> Chunk<'a> {
    pub fn read(data: &'a [u8]) -> Option<Self> {
        let kind = word(data, 0)?;
        let header = word(data, 2)? as usize;
        let size = dword(data, 4)? as usize;
        if header < 8 || header > size {
            return None;
        }
        Some(Self {
            kind,
            header,
            data: data.get(..size)?,
        })
    }
    pub fn children(self) -> impl Iterator<Item = Self> {
        let mut rest = &self.data[self.header..];
        std::iter::from_fn(move || {
            let chunk = Self::read(rest)?;
            rest = &rest[chunk.data.len()..];
            Some(chunk)
        })
    }

    pub fn string(self, index: u32) -> Option<String> {
        let data = self.data;
        if self.kind != 1 || self.header < 28 || index >= dword(data, 8)? {
            return None;
        }
        let offset = dword(data, self.header + 4 * index as usize)? as usize;
        let start = dword(data, 20)? as usize;
        let bytes = data.get(start + offset..)?;
        if dword(data, 16)? & 0x100 != 0 {
            // UTF-8 strings have both a UTF-16 unit count and a byte count.
            let i = if bytes.first()? & 0x80 != 0 { 2 } else { 1 };
            let high = *bytes.get(i)? as usize;
            let (pos, len) = if high & 0x80 != 0 {
                (i + 2, ((high & 127) << 8) | *bytes.get(i + 1)? as usize)
            } else {
                (i + 1, high)
            };
            if len > 4096 || *bytes.get(pos + len)? != 0 {
                return None;
            }
            Some(
                std::str::from_utf8(bytes.get(pos..pos + len)?)
                    .ok()?
                    .to_owned(),
            )
        } else {
            let len = word(bytes, 0)? as usize;
            // Extended lengths exceed the metadata field budget.
            if len > 4096 || word(bytes, 2 + len * 2)? != 0 {
                return None;
            }
            String::from_utf16(
                &bytes[2..2 + len * 2]
                    .chunks_exact(2)
                    .map(|b| u16::from_le_bytes([b[0], b[1]]))
                    .collect::<Vec<_>>(),
            )
            .ok()
        }
    }

    // Return the typed value, without following resource aliases.
    fn value(self, index: usize) -> Option<(u8, u32)> {
        let data = self.data;
        if self.header < 36 || dword(data, 20)? < 16 {
            return None;
        }
        let flags = data[9];
        let count = dword(data, 12)? as usize;
        let base = dword(data, 16)? as usize;
        let offsets = data.get(self.header..base)?;
        let offset = if flags & 1 != 0 {
            // Sparse pairs are sorted by entry index.
            let keys = offsets.get(..4 * count)?;
            let (mut lo, mut hi) = (0, count);
            while lo < hi {
                let mid = (lo + hi) / 2;
                if (word(keys, 4 * mid)? as usize) < index {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            if lo == count || word(keys, 4 * lo)? as usize != index {
                return None;
            }
            word(keys, 4 * lo + 2)? as usize * 4
        } else if index >= count {
            return None;
        } else if flags & 2 != 0 {
            let raw = word(offsets, 2 * index)?;
            if raw == u16::MAX {
                return None;
            }
            raw as usize * 4
        } else {
            dword(offsets, 4 * index)? as usize
        };
        let entry = data.get(base + offset..)?;
        let flags = word(entry, 2)?;
        if flags & 1 != 0 {
            return None;
        }
        if flags & 8 != 0 {
            return Some(((flags >> 8) as u8, dword(entry, 4)?));
        }
        let size = word(entry, 0)? as usize;
        if size < 8 || word(entry, size)? < 8 {
            return None;
        }
        Some((*entry.get(size + 3)?, dword(entry, size + 4)?))
    }
}

pub struct Table<'a> {
    root: Chunk<'a>,
    pool: Chunk<'a>,
}
impl<'a> Table<'a> {
    pub fn read(data: &'a [u8]) -> Option<Self> {
        let root = Chunk::read(data)?;
        if root.kind != 2 {
            return None;
        }
        let pool = root.children().find(|c| c.kind == 1)?;
        Some(Self { root, pool })
    }

    fn candidates(&self, id: u32) -> impl Iterator<Item = (Chunk<'a>, u8, u32)> + '_ {
        self.root
            .children()
            .filter(move |p| {
                p.kind == 0x200 && p.header >= 284 && dword(p.data, 8) == Some(id >> 24)
            })
            .flat_map(move |p| {
                let shift = if p.header >= 288 {
                    dword(p.data, 284).unwrap_or(0)
                } else {
                    0
                };
                p.children().filter_map(move |c| {
                    if c.kind != 0x201
                        || shift.checked_add(*c.data.get(8)? as u32)? != (id >> 16) & 255
                    {
                        return None;
                    }
                    let (kind, value) = c.value((id & 65535) as usize)?;
                    Some((c, kind, value))
                })
            })
            .take(4096)
    }

    pub fn label(&self, id: u32, language: &str, country: &str) -> Option<String> {
        self.lookup(id, language, country, true)
    }
    fn lookup(&self, id: u32, language: &str, country: &str, alias: bool) -> Option<String> {
        let (kind, value) = self
            .candidates(id)
            .filter(|(_, kind, _)| *kind == 3 || (*kind == 1 && alias))
            .min_by_key(|(c, _, _)| {
                let (lang, region) = (&c.data[28..30], &c.data[30..32]);
                if lang == language.as_bytes() && region == country.as_bytes() {
                    0
                } else if lang == language.as_bytes() && region == [0, 0] {
                    1
                } else if lang == [0, 0] && region == [0, 0] {
                    2
                } else {
                    3
                }
            })
            .map(|(_, kind, value)| (kind, value))?;
        if kind == 1 {
            self.lookup(value, language, country, false)
        } else {
            self.pool.string(value)
        }
    }

    pub fn icons(&self, id: u32) -> Vec<String> {
        let mut ranked: Vec<_> = self
            .candidates(id)
            .filter_map(|(c, kind, value)| {
                if kind != 3 {
                    return None;
                }
                let density = word(c.data, 34)?;
                Some((Reverse(if density >= 0xfffe { 1 } else { density }), value))
            })
            .collect();
        ranked.sort_by_key(|v| v.0);
        ranked
            .into_iter()
            .filter_map(|(_, v)| self.pool.string(v))
            .filter(|s| s.starts_with("res/") && (s.ends_with(".png") || s.ends_with(".webp")))
            .take(16)
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    macro_rules! table {
        ($name:literal) => {
            Table::read(include_bytes!(concat!(
                "../../../../../tests/fixtures/apk-resources/",
                $name,
                ".arsc"
            )))
            .unwrap()
        };
    }
    #[test]
    fn locale_and_alias() {
        let table = table!("zh-rCN");
        for (lang, region, expected) in [
            ("zh", "CN", "区域应用"),
            ("zh", "TW", "Locale App"),
            ("en", "US", "English App"),
        ] {
            assert_eq!(
                table.label(0x7f020000, lang, region).as_deref(),
                Some(expected)
            );
        }
        assert_eq!(
            table!("default-only")
                .label(0x7f020001, "en", "US")
                .as_deref(),
            Some("Default App")
        );
    }
    #[test]
    fn sparse_and_density() {
        let table = table!("sparse");
        assert_eq!(
            table.label(0x7f010026, "en", "US").as_deref(),
            Some("English 7")
        );
        assert_eq!(
            table.label(0x7f010023, "en", "US").as_deref(),
            Some("Default 4")
        );
        let icons = table!("icons").icons(0x7f030000);
        assert_eq!(icons.len(), 3);
        assert_eq!(icons[0], "res/mipmap-xhdpi-v4/ic_launcher.png");
    }
    #[test]
    fn truncated() {
        let bytes = include_bytes!("../../../../../tests/fixtures/apk-resources/icons.arsc");
        for n in 0..bytes.len() {
            assert!(Table::read(&bytes[..n]).is_none());
        }
    }
}
