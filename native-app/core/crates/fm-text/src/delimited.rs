//! A bounded table preview. Count records beyond the displayed prefix
//! without retaining any of their cells.
use fm_model::natural_cmp;
const ROWS: usize = 2_000;
const COLUMNS: usize = 256;
const CELLS: usize = 100_000;
const CONTENT: usize = 8 * 1024 * 1024;

pub struct Table {
    pub delimiter: char,
    pub headers: Vec<String>,
    pub rows: Vec<Vec<String>>,
    pub total: u64,
    pub clipped: bool,
}

fn detect(text: &str) -> char {
    let mut quoted = false;
    let mut candidates = [(',', 0), (';', 0), ('\t', 0), ('|', 0)];
    for c in text.chars() {
        if c == '"' {
            quoted = !quoted;
        }
        if !quoted {
            if matches!(c, '\n' | '\r') {
                break;
            }
            if let Some((_, n)) = candidates.iter_mut().find(|(sep, _)| *sep == c) {
                *n += 1;
            }
        }
    }
    candidates.iter().rev().max_by_key(|(_, n)| *n).unwrap().0
}

pub fn parse(text: &str) -> Table {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let delimiter = detect(text);
    let mut chars = text.chars().peekable();
    let mut field = String::new();
    let mut row = Vec::new();
    let mut quoted = false;
    let mut dirty = false;
    let mut records = 0;
    let mut cells = 0;
    let mut bytes = 0;
    let mut table = Table {
        delimiter,
        headers: vec![],
        rows: vec![],
        total: 0,
        clipped: false,
    };
    while let Some(ch) = chars.next() {
        if ch == '"' {
            dirty = true;
            if quoted && chars.peek() == Some(&'"') {
                chars.next();
            } else {
                quoted = !quoted;
                continue;
            }
        }
        let keep = records <= ROWS && cells < CELLS && row.len() < COLUMNS && bytes < CONTENT;
        if !quoted && (ch == delimiter || ch == '\r' || ch == '\n') {
            if keep {
                row.push(std::mem::take(&mut field));
                cells += 1;
            } else {
                table.clipped = true;
            }
            if ch == delimiter {
                dirty = true;
                continue;
            }
            if ch == '\r' && chars.peek() == Some(&'\n') {
                chars.next();
            }
            if records == 0 {
                table.headers = std::mem::take(&mut row);
            } else if !row.is_empty() {
                table.rows.push(std::mem::take(&mut row));
            }
            records += 1;
            dirty = false;
        } else {
            dirty = true;
            if keep {
                field.push(ch);
                bytes += ch.len_utf8();
            }
        }
    }
    if dirty {
        if records <= ROWS && cells < CELLS && row.len() < COLUMNS {
            row.push(field);
        } else {
            table.clipped = true;
        }
        if records == 0 {
            table.headers = row;
        } else if !row.is_empty() {
            table.rows.push(row);
        }
        records += 1;
    }
    table.clipped |= quoted || bytes >= CONTENT;
    table.total = records.saturating_sub(1) as u64;
    if let Some(max) = table.rows.iter().map(Vec::len).max() {
        table
            .headers
            .resize(max.max(table.headers.len()), String::new());
    }
    table
}

impl Table {
    pub fn order(&self, column: usize, descending: bool) -> Vec<u32> {
        let mut indices = (0..self.rows.len() as u32).collect::<Vec<_>>();
        if column >= self.headers.len() {
            return indices;
        }
        let value = |i: u32| self.rows[i as usize].get(column).map_or("", String::as_str);
        let numbers = indices
            .iter()
            .map(|i| {
                let s = value(*i).trim();
                if s.is_empty() {
                    Some(0.)
                } else {
                    s.parse::<f64>().ok().filter(|v| v.is_finite())
                }
            })
            .collect::<Option<Vec<_>>>();
        indices.sort_by(|&a, &b| {
            let order = if let Some(n) = &numbers {
                n[a as usize].partial_cmp(&n[b as usize]).unwrap()
            } else {
                natural_cmp(value(a), value(b))
            };
            if descending {
                order.reverse()
            } else {
                order
            }
        });
        indices
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn quoted_delimiters_newlines_and_stable_numbers() {
        let t = parse("\u{feff}\"label,,,\";value\r\n\"a\nb\";10\r\n\"he\"\"llo\";2\r\nz;2\r\nq;");
        assert_eq!(t.delimiter, ';');
        assert_eq!(t.headers, ["label,,,", "value"]);
        assert_eq!(t.rows[0][0], "a\nb");
        assert_eq!(t.rows[1][0], "he\"llo");
        assert_eq!(t.order(1, false), [3, 1, 2, 0]);
        assert_eq!(t.order(1, true), [0, 1, 2, 3]);
        assert_eq!(t.order(99, true), [0, 1, 2, 3]);
        assert_eq!(parse("a\tb\né\t😀").delimiter, '\t');
        assert_eq!(parse("a|b\rA10|1\rA2|2").order(0, false), [1, 0]);
    }

    #[test]
    fn limits_and_ragged_rows() {
        let t = parse(&format!("a,b\n{}", "x,y,z\n".repeat(2004)));
        assert_eq!(t.rows.len(), ROWS);
        assert_eq!(t.total, 2004);
        assert_eq!(t.headers, ["a", "b", ""]);
        assert!(t.clipped);
        assert!(parse("").rows.is_empty());
        assert!(parse("\"incomplete").clipped);
    }
}
