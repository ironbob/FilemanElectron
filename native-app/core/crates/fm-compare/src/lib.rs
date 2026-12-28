//! Compare only direct children. The caller owns traversal and can cancel between directories.
mod text;
use fm_model::{natural_cmp, FileEntry, FileKind};
use std::collections::BTreeMap;
pub use text::*;
use time::{format_description::well_known::Rfc3339, OffsetDateTime};
use unicode_normalization::UnicodeNormalization;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    OnlyLeft,
    OnlyRight,
    Conflict,
    TypeMismatch,
    Unscanned,
    Unverified,
    LeftNewer,
    RightNewer,
    Different,
    Unsupported,
    UnknownTime,
}

#[derive(Debug)]
pub struct Pair {
    pub left: Option<FileEntry>,
    pub right: Option<FileEntry>,
    pub status: Status,
}
impl Pair {
    fn entry(&self) -> &FileEntry {
        self.left.as_ref().or(self.right.as_ref()).unwrap()
    }
}

pub fn quick(a: &FileEntry, b: &FileEntry) -> Status {
    use Status::*;
    if a.kind != b.kind {
        return TypeMismatch;
    }
    match a.kind {
        FileKind::Dir => Unscanned,
        FileKind::Symlink => Unsupported,
        FileKind::File if a.size != b.size => Different,
        _ => {
            let parse = |v: &str| OffsetDateTime::parse(v, &Rfc3339);
            let (Ok(x), Ok(y)) = (parse(&a.modified_time), parse(&b.modified_time)) else {
                return UnknownTime;
            };
            if (x - y).abs() <= time::Duration::seconds(2) {
                Unverified
            } else if x > y {
                LeftNewer
            } else {
                RightNewer
            }
        }
    }
}

/// On mixed volumes every member of an ambiguous group is reported separately.
/// Never discard entries or choose a destination by directory enumeration order.
pub fn pair(left: Vec<FileEntry>, right: Vec<FileEntry>, case_sensitive: bool) -> Vec<Pair> {
    let mut buckets = BTreeMap::<String, [Vec<FileEntry>; 2]>::new();
    for (side, items) in [left, right].into_iter().enumerate() {
        for e in items {
            let n: String = e.name.nfc().collect();
            let key = if case_sensitive { n } else { n.to_lowercase() };
            buckets.entry(key).or_default()[side].push(e);
        }
    }
    let mut rows = Vec::with_capacity(buckets.len());
    for [mut a, mut b] in buckets.into_values() {
        if a.len() > 1 || b.len() > 1 {
            rows.extend(a.into_iter().map(|e| Pair {
                left: Some(e),
                right: None,
                status: Status::Conflict,
            }));
            rows.extend(b.into_iter().map(|e| Pair {
                left: None,
                right: Some(e),
                status: Status::Conflict,
            }));
        } else {
            let left = a.pop();
            let right = b.pop();
            let status = match (&left, &right) {
                (Some(a), Some(b)) => quick(a, b),
                (Some(_), None) => Status::OnlyLeft,
                _ => Status::OnlyRight,
            };
            rows.push(Pair {
                left,
                right,
                status,
            });
        }
    }
    rows.sort_by(|x, y| {
        let (a, b) = (x.entry(), y.entry());
        (b.kind == FileKind::Dir)
            .cmp(&(a.kind == FileKind::Dir))
            .then_with(|| natural_cmp(&a.name, &b.name))
            .then_with(|| a.name.cmp(&b.name))
    });
    rows
}

#[cfg(test)]
mod tests {
    use super::*;
    fn file(n: &str, t: i64) -> FileEntry {
        FileEntry::file(n, n, 3, fm_model::format_unix_timestamp(t))
    }
    #[test]
    fn tolerance_crosses_calendar_boundaries_without_claiming_equality() {
        let a = file("a", 86399);
        let mut b = file("a", 86401);
        assert_eq!(quick(&a, &b), Status::Unverified);
        b.modified_time = "1970-01-02T00:00:01.001Z".into();
        assert_eq!(quick(&a, &b), Status::RightNewer);
        assert_eq!(quick(&b, &a), Status::LeftNewer);
        b.modified_time.clear();
        assert_eq!(quick(&b, &a), Status::UnknownTime);
        b.size = 5;
        assert_eq!(quick(&b, &a), Status::Different);
        b.kind = FileKind::Dir;
        assert_eq!(quick(&b, &a), Status::TypeMismatch);
        assert_eq!(quick(&b, &b), Status::Unscanned);
        b.kind = FileKind::Symlink;
        assert_eq!(quick(&b, &b), Status::Unsupported);
    }
    #[test]
    fn canonical_names_and_case_collisions() {
        let left = vec![file("e\u{301}", 0), file("A", 0), file("a", 0)];
        let right = vec![file("é", 0), file("a", 0)];
        let rows = pair(left.clone(), right.clone(), false);
        assert_eq!(rows.len(), 4);
        assert_eq!(
            rows.iter().filter(|r| r.status == Status::Conflict).count(),
            3
        );
        assert_eq!(
            rows.iter()
                .find(|r| r.status == Status::Unverified)
                .unwrap()
                .entry()
                .name,
            "e\u{301}"
        );
        let rows = pair(left, right, true);
        assert_eq!(rows.len(), 3);
        assert_eq!(
            rows.iter().filter(|r| r.status == Status::OnlyLeft).count(),
            1
        );
    }
}
