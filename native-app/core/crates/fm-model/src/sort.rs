use std::cmp::Ordering;

use crate::types::{FileEntry, SortField, SortOrder, SortSpec};

/// `sort_entries(entries, sort)` — Core-owned sorting (folders first, then field,
/// tie-broken by natural case-insensitive name/path ascending).
pub fn sort_entries(entries: &mut [FileEntry], spec: &SortSpec) {
    entries.sort_by(|a, b| compare_entries(a, b, spec));
}

pub trait SortSpecExt {
    fn sort_entries(&self, entries: &mut [FileEntry]);
}

impl SortSpecExt for SortSpec {
    fn sort_entries(&self, entries: &mut [FileEntry]) {
        sort_entries(entries, self);
    }
}

fn compare_entries(a: &FileEntry, b: &FileEntry, spec: &SortSpec) -> Ordering {
    if spec.folders_first && a.is_directory() != b.is_directory() {
        return if a.is_directory() {
            Ordering::Less
        } else {
            Ordering::Greater
        };
    }
    let field_order = match spec.field {
        SortField::Name => natural_cmp(&a.name, &b.name),
        SortField::Modified => a.modified_time.cmp(&b.modified_time),
        SortField::Size => a.size.cmp(&b.size),
        SortField::Kind => {
            let a_key = a.file_extension.as_deref().unwrap_or(kind_label(a));
            let b_key = b.file_extension.as_deref().unwrap_or(kind_label(b));
            natural_cmp(a_key, b_key)
        }
    };
    let ordered = match spec.order {
        SortOrder::Ascending => field_order,
        SortOrder::Descending => field_order.reverse(),
    };
    if ordered != Ordering::Equal {
        return ordered;
    }
    let name_order = natural_cmp(&a.name, &b.name);
    if name_order != Ordering::Equal {
        return name_order;
    }
    a.path.cmp(&b.path)
}

fn kind_label(entry: &FileEntry) -> &'static str {
    match entry.kind {
        crate::types::FileKind::File => "file",
        crate::types::FileKind::Dir => "dir",
        crate::types::FileKind::Symlink => "symlink",
    }
}

/// Case-insensitive natural ordering (numeric runs compare by value).
/// ASCII fast path avoids allocations for locale-independent names.
pub fn natural_cmp(a: &str, b: &str) -> Ordering {
    if a.is_ascii() && b.is_ascii() {
        return natural_cmp_bytes(a.as_bytes(), b.as_bytes());
    }
    // Mixed ASCII and Unicode names must use the same numeric ordering.
    // Otherwise "x2" < "x10" < "x11中" < "x2" violates transitivity.
    natural_cmp_bytes(a.to_lowercase().as_bytes(), b.to_lowercase().as_bytes())
}

fn natural_cmp_bytes(a: &[u8], b: &[u8]) -> Ordering {
    let (mut i, mut j) = (0usize, 0usize);
    while i < a.len() && j < b.len() {
        let ca = a[i];
        let cb = b[j];
        if ca.is_ascii_digit() && cb.is_ascii_digit() {
            let start_a = i;
            while i < a.len() && a[i].is_ascii_digit() {
                i += 1;
            }
            let start_b = j;
            while j < b.len() && b[j].is_ascii_digit() {
                j += 1;
            }
            let num_a = trim_leading_zeros(&a[start_a..i]);
            let num_b = trim_leading_zeros(&b[start_b..j]);
            let ord = num_a.len().cmp(&num_b.len()).then_with(|| num_a.cmp(num_b));
            if ord != Ordering::Equal {
                return ord;
            }
            continue;
        }
        let lowered_a = ca.to_ascii_lowercase();
        let lowered_b = cb.to_ascii_lowercase();
        if lowered_a != lowered_b {
            return lowered_a.cmp(&lowered_b);
        }
        i += 1;
        j += 1;
    }
    if i == a.len() && j == b.len() {
        Ordering::Equal
    } else if i == a.len() {
        Ordering::Less
    } else {
        Ordering::Greater
    }
}

fn trim_leading_zeros(digits: &[u8]) -> &[u8] {
    let first_non_zero = digits
        .iter()
        .position(|&d| d != b'0')
        .unwrap_or(digits.len().saturating_sub(1));
    &digits[first_non_zero..]
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::FileKind;

    fn sample() -> Vec<FileEntry> {
        let mut dir_b = FileEntry::dir("beta", "/root/beta", "2026-12-20T10:00:00Z");
        dir_b.color_tags = vec![];
        vec![
            FileEntry::file(
                "file10.txt",
                "/root/file10.txt",
                300,
                "2026-12-21T10:00:00Z",
            ),
            FileEntry::file("file2.txt", "/root/file2.txt", 100, "2026-12-23T10:00:00Z"),
            dir_b,
            FileEntry::dir("Alpha", "/root/Alpha", "2026-12-22T10:00:00Z"),
            FileEntry::file("Notes.md", "/root/Notes.md", 200, "2026-12-20T10:00:00Z"),
        ]
    }

    fn names(entries: &[FileEntry]) -> Vec<&str> {
        entries.iter().map(|e| e.name.as_str()).collect()
    }

    #[test]
    fn name_sort_folders_first_natural() {
        let mut entries = sample();
        sort_entries(&mut entries, &SortSpec::default());
        assert_eq!(
            names(&entries),
            ["Alpha", "beta", "file2.txt", "file10.txt", "Notes.md"]
        );
    }

    #[test]
    fn name_descending_keeps_folders_first() {
        let mut entries = sample();
        sort_entries(
            &mut entries,
            &SortSpec {
                field: SortField::Name,
                order: SortOrder::Descending,
                folders_first: true,
            },
        );
        assert_eq!(
            names(&entries),
            ["beta", "Alpha", "Notes.md", "file10.txt", "file2.txt"]
        );
    }

    #[test]
    fn size_and_modified_sort() {
        let mut entries = sample();
        sort_entries(
            &mut entries,
            &SortSpec {
                field: SortField::Size,
                order: SortOrder::Descending,
                folders_first: true,
            },
        );
        assert_eq!(
            names(&entries),
            ["Alpha", "beta", "file10.txt", "Notes.md", "file2.txt"]
        );

        sort_entries(
            &mut entries,
            &SortSpec {
                field: SortField::Modified,
                order: SortOrder::Ascending,
                folders_first: true,
            },
        );
        // folders first (Alpha 22nd, beta 20th), then files by mtime.
        assert_eq!(names(&entries)[..2], ["beta", "Alpha"]);
        assert_eq!(names(&entries)[2], "Notes.md");
    }

    #[test]
    fn kind_sort_and_tie_break() {
        let mut entries = vec![
            FileEntry::file("z.json", "/z.json", 1, "2026-01-01T00:00:00Z"),
            FileEntry::file("a.json", "/a.json", 1, "2026-01-01T00:00:00Z"),
            FileEntry::file("b.md", "/b.md", 1, "2026-01-01T00:00:00Z"),
        ];
        sort_entries(
            &mut entries,
            &SortSpec {
                field: SortField::Kind,
                order: SortOrder::Ascending,
                folders_first: true,
            },
        );
        assert_eq!(names(&entries), ["a.json", "z.json", "b.md"]);
    }

    #[test]
    fn natural_cmp_handles_case_and_numbers() {
        assert_eq!(natural_cmp("File2", "file10"), Ordering::Less);
        assert_eq!(natural_cmp("file02", "file2"), Ordering::Equal);
        assert_eq!(natural_cmp("abc", "ABC"), Ordering::Equal);
        assert_eq!(natural_cmp("x2", "x11中"), Ordering::Less);
        assert_eq!(natural_cmp("照片2.JPG", "照片10.jpg"), Ordering::Less);
        assert_eq!(natural_cmp("Ä2", "ä02"), Ordering::Equal);
        assert_eq!(natural_cmp("a", "aa"), Ordering::Less);
    }

    #[test]
    fn kind_extension_derivation() {
        assert_eq!(
            crate::types::extension_of("archive.tar.gz"),
            Some("gz".into())
        );
        assert_eq!(
            crate::types::extension_of(".env.example"),
            Some("example".into())
        );
        assert_eq!(crate::types::extension_of("README"), None);
        assert_eq!(crate::types::extension_of(".zshrc"), None);
        assert_eq!(crate::types::FileKind::Dir, FileKind::Dir);
    }

    #[test]
    fn sort_100k_under_budget() {
        let mut entries: Vec<FileEntry> = (0..100_000)
            .map(|i| {
                let n = (i * 7_919) % 100_000;
                let name = format!("file-{n:06}.dat");
                FileEntry::file(
                    &name,
                    format!("/bench/{name}"),
                    i as u64,
                    "2026-12-23T00:00:00Z",
                )
            })
            .collect();
        let started = std::time::Instant::now();
        sort_entries(&mut entries, &SortSpec::default());
        let elapsed = started.elapsed();
        assert_eq!(entries[0].name, "file-000000.dat");
        assert_eq!(entries[99_999].name, "file-099999.dat");
        assert!(elapsed.as_millis() < 500, "sort took {elapsed:?}");
    }
}
