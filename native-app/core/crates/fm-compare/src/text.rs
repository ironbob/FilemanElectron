use fm_model::CoreError;
use similar::{capture_diff_slices_deadline, Algorithm, DiffTag};
use std::time::{Duration, Instant};

#[derive(Debug)]
pub struct Delta {
    pub left: u32,
    pub right: u32,
    pub removed: u32,
    pub inserted: u32,
    pub spans: Vec<Inline>,
}
#[derive(Debug)]
pub struct Inline {
    pub line: u32,
    pub start: u32,
    pub end: u32,
    pub other_start: u32,
    pub other_end: u32,
}

const LIMIT: usize = 10 * 1024 * 1024;

fn lines(s: &str, trim: bool) -> Result<Vec<&str>, CoreError> {
    if s.len() > LIMIT {
        return Err(CoreError::FileTooLarge {
            max_bytes: LIMIT as u64,
        });
    }
    let mut result = Vec::new();
    // A final empty row distinguishes a missing newline from a terminated file.
    for line in s.split('\n') {
        if result.len() >= 250_000 || line.len() > 131072 {
            return Err(CoreError::UnsupportedCapability {
                cap: "Diff limit: 250000 lines, 128 KiB per line".into(),
            });
        }
        result.push(if trim { line.trim_end() } else { line });
    }
    Ok(result)
}

fn chars(s: &str) -> (Vec<char>, Vec<u32>) {
    let mut index = vec![0];
    let mut chars = vec![];
    for c in s.chars() {
        index.push(index.last().unwrap() + c.len_utf16() as u32);
        chars.push(c);
    }
    (chars, index)
}

/// Return only changes. The native view retains the strings and constructs visible
/// rows on demand. Bound both edit search and the number of character highlights.
pub fn diff(left: &str, right: &str, trim: bool) -> Result<Vec<Delta>, CoreError> {
    let (a, b) = (lines(left, trim)?, lines(right, trim)?);
    let deadline = Instant::now() + Duration::from_millis(900);
    let ops = capture_diff_slices_deadline(Algorithm::Myers, &a, &b, Some(deadline));
    let mut result = vec![];
    let mut remaining = 100_000;
    for op in ops {
        if op.tag() == DiffTag::Equal {
            continue;
        }
        let (x, y) = (op.old_range(), op.new_range());
        let mut spans = vec![];
        for (line, (one, two)) in a[x.clone()].iter().zip(&b[y.clone()]).enumerate() {
            if remaining == 0 || Instant::now() >= deadline {
                break;
            }
            if one.len() + two.len() > 16384 {
                continue;
            }
            let (p, i) = chars(one);
            let (q, j) = chars(two);
            for change in capture_diff_slices_deadline(Algorithm::Myers, &p, &q, Some(deadline)) {
                if change.tag() == DiffTag::Equal {
                    continue;
                }
                let (l, r) = (change.old_range(), change.new_range());
                spans.push(Inline {
                    line: line as u32,
                    start: i[l.start],
                    end: i[l.end],
                    other_start: j[r.start],
                    other_end: j[r.end],
                });
                remaining -= 1;
                if remaining == 0 {
                    break;
                }
            }
        }
        result.push(Delta {
            left: x.start as u32,
            right: y.start as u32,
            removed: x.len() as u32,
            inserted: y.len() as u32,
            spans,
        });
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn edits_preserve_empty_rows_and_utf16_offsets() {
        let changes = diff("a\n🌲x\nc\n", "a\n🌲y\nc", false).unwrap();
        assert_eq!(changes.len(), 2);
        let span = &changes[0].spans[0];
        assert_eq!((span.start, span.end), (2, 3));
        assert_eq!(
            (changes[1].left, changes[1].removed, changes[1].inserted),
            (3, 1, 0)
        );
        assert!(diff("a \n", "a\t\n", true).unwrap().is_empty());
        assert_eq!(diff("a", "a\nb", false).unwrap()[0].inserted, 1);
    }
    #[test]
    fn bounds_before_expansion() {
        assert!(diff(&"x".repeat(131073), "", false).is_err());
        assert!(diff(&"\n".repeat(250000), "", false).is_err());
    }
}
