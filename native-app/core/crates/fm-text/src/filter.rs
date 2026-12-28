//! Read-only log filtering. The syntax matches src/utils/textFilter, including
//! case-sensitive predicate names and UTF-16 diagnostic positions.
use regex::{Regex, RegexBuilder};
use std::collections::HashMap;

pub type Vocabulary = HashMap<String, Vec<String>>;

fn default_words(name: &str) -> &'static [&'static str] {
    match name {
        "error" => &[
            "error",
            "err",
            "fatal",
            "critical",
            "severe",
            "exception",
            "panic",
        ],
        "warn" => &["warn", "warning", "caution"],
        "info" => &["info", "information", "notice", "log"],
        "debug" => &["debug", "trace", "verbose", "finest", "fine", "finer"],
        _ => &[],
    }
}

#[derive(Debug)]
pub struct Diagnostic {
    pub position: u32,
    pub detail: String,
}

#[derive(Debug)]
pub enum Expression {
    All,
    And(Vec<Expression>),
    Or(Vec<Expression>),
    Not(Box<Expression>),
    Lines(u32, u32),
    Pattern(Regex),
    Never,
}

impl Expression {
    pub fn parse(query: &str, levels: &Vocabulary) -> Result<Self, Diagnostic> {
        let mut p = Parser {
            query,
            levels,
            offset: 0,
            remaining: 128,
        };
        if query.len() > 16384 || levels.len() > 256 {
            return Err(p.error("Expression exceeds limit"));
        }
        p.skip();
        if p.done() {
            return Ok(Self::All);
        }
        let result = p.disjunction(0)?;
        p.skip();
        if !p.done() {
            return Err(p.error("Expected AND, OR or end of expression"));
        }
        Ok(result)
    }
    pub fn matches(&self, text: &str, line: u32) -> bool {
        match self {
            Self::All => true,
            Self::And(items) => items.iter().all(|x| x.matches(text, line)),
            Self::Or(items) => items.iter().any(|x| x.matches(text, line)),
            Self::Not(item) => !item.matches(text, line),
            Self::Lines(a, b) => *a <= line && line <= *b,
            Self::Pattern(re) => re.is_match(text),
            Self::Never => false,
        }
    }
}

pub(crate) fn pattern(name: &str, value: &str) -> Result<Regex, String> {
    let expr = match name {
        "co" | "CO" => regex::escape(value),
        "eq" | "EQ" => format!(r"\A{}\z", regex::escape(value)),
        "word" | "WORD" => format!(r"(?-u:\b){}(?-u:\b)", regex::escape(value)),
        "reg" | "REG" => value.to_owned(),
        _ => return Err(format!("Unknown predicate {name}")),
    };
    RegexBuilder::new(&expr)
        .case_insensitive(name.as_bytes()[0].is_ascii_lowercase())
        .size_limit(512 * 1024)
        .dfa_size_limit(256 * 1024)
        .build()
        .map_err(|e| e.to_string())
}

struct Parser<'a> {
    query: &'a str,
    levels: &'a Vocabulary,
    offset: usize,
    remaining: usize,
}

impl<'a> Parser<'a> {
    fn error(&self, s: impl Into<String>) -> Diagnostic {
        Diagnostic {
            position: self.query[..self.offset].encode_utf16().count() as u32,
            detail: s.into(),
        }
    }
    fn done(&self) -> bool {
        self.offset == self.query.len()
    }
    fn skip(&mut self) {
        while self
            .query
            .as_bytes()
            .get(self.offset)
            .is_some_and(u8::is_ascii_whitespace)
        {
            self.offset += 1
        }
    }
    fn eat(&mut self, c: u8) -> bool {
        self.skip();
        if self.query.as_bytes().get(self.offset) == Some(&c) {
            self.offset += 1;
            true
        } else {
            false
        }
    }
    fn identifier(&mut self) -> &'a str {
        self.skip();
        let start = self.offset;
        while self
            .query
            .as_bytes()
            .get(self.offset)
            .is_some_and(u8::is_ascii_alphabetic)
        {
            self.offset += 1
        }
        &self.query[start..self.offset]
    }
    fn operator(&mut self, name: &str) -> bool {
        let save = self.offset;
        if self.identifier().eq_ignore_ascii_case(name) {
            true
        } else {
            self.offset = save;
            false
        }
    }
    fn disjunction(&mut self, depth: usize) -> Result<Expression, Diagnostic> {
        let first = self.conjunction(depth)?;
        if !self.operator("or") {
            return Ok(first);
        }
        let mut list = vec![first];
        loop {
            list.push(self.conjunction(depth)?);
            if !self.operator("or") {
                break;
            }
        }
        Ok(Expression::Or(list))
    }
    fn conjunction(&mut self, depth: usize) -> Result<Expression, Diagnostic> {
        let first = self.factor(depth)?;
        if !self.operator("and") {
            return Ok(first);
        }
        let mut list = vec![first];
        loop {
            list.push(self.factor(depth)?);
            if !self.operator("and") {
                break;
            }
        }
        Ok(Expression::And(list))
    }
    fn factor(&mut self, depth: usize) -> Result<Expression, Diagnostic> {
        if depth > 32 || self.remaining == 0 {
            return Err(self.error("Expression too complex"));
        }
        self.remaining -= 1;
        if self.operator("not") {
            return self.factor(depth + 1).map(|x| Expression::Not(Box::new(x)));
        }
        if self.eat(b'(') {
            let sub = self.disjunction(depth + 1)?;
            if !self.eat(b')') {
                return Err(self.error("Expected ')'"));
            }
            return Ok(sub);
        }
        let name = self.identifier();
        if name.is_empty() {
            return Err(self.error("Expected predicate"));
        }
        if !self.eat(b'(') {
            return Err(self.error("Expected '('"));
        }
        let start = self.offset;
        let mut level = 1;
        for (i, b) in self.query[start..].bytes().enumerate() {
            match b {
                b'(' => level += 1,
                b')' => level -= 1,
                _ => continue,
            }
            if level == 0 {
                let value = &self.query[start..start + i];
                if value.is_empty() {
                    return Err(self.error("Empty argument"));
                }
                let term = self.term(name, value)?;
                self.offset = start + i + 1;
                return Ok(term);
            }
        }
        Err(self.error("Unclosed argument"))
    }

    fn term(&self, name: &str, value: &str) -> Result<Expression, Diagnostic> {
        if name == "lines" {
            let (a, b) = value.split_once('-').unwrap_or((value, value));
            let parse = |n: &str| {
                n.bytes()
                    .all(|v| v.is_ascii_digit())
                    .then(|| n.parse::<u32>().ok())
                    .flatten()
            };
            if let (Some(x), Some(y)) = (parse(a), parse(b)) {
                if x > 0 && x <= y {
                    return Ok(Expression::Lines(x, y));
                }
            }
            return Err(self.error("Expected positive lines(n) or lines(n-m), n ≤ m"));
        }
        if name == "level" {
            let mut group = String::new();
            for token in value.split(',').map(str::trim).filter(|v| !v.is_empty()) {
                let key = token.to_lowercase();
                let mut add = |word: &str| -> Result<(), Diagnostic> {
                    if word.is_empty() {
                        return Ok(());
                    }
                    if group.len() + word.len() > 16384 {
                        return Err(self.error("Level vocabulary too large"));
                    }
                    if !group.is_empty() {
                        group.push('|')
                    }
                    group.push_str(&regex::escape(word));
                    Ok(())
                };
                if let Some(words) = self.levels.get(&key) {
                    for word in words {
                        add(word)?
                    }
                } else if default_words(&key).is_empty() {
                    add(token)?
                } else {
                    for word in default_words(&key) {
                        add(word)?
                    }
                }
            }
            if group.is_empty() {
                return Ok(Expression::Never);
            }
            return pattern("reg", &format!(r"(?-u:\b)(?:{group})(?-u:\b)"))
                .map(Expression::Pattern)
                .map_err(|s| self.error(s));
        }
        pattern(name, value)
            .map(Expression::Pattern)
            .map_err(|s| self.error(s))
    }
}

#[derive(Debug, Default, Clone, Copy)]
pub struct Context {
    pub invert: bool,
    pub before: u32,
    pub after: u32,
}

#[derive(Debug)]
pub enum Selection {
    All,
    /// Positive entries are hits, negative entries are context. Values are
    /// 1-based source line numbers. One merged vector, no cloned text.
    Filtered {
        rows: Vec<i32>,
        hits: u32,
    },
}

use std::{
    fs::File,
    io::{self, Read, Write},
    os::unix::fs::FileExt,
};

enum Storage {
    Memory(String),
    Snapshot(File),
}

pub struct LogDocument {
    storage: Storage,
    size: usize,
    offsets: Vec<u32>,
}

/// Each operation uses its own sliding read window. Sharing a seek position
/// would corrupt reads when scrolling during a concurrent export or filter.
pub struct LogReader<'a> {
    document: &'a LogDocument,
    start: usize,
    window: Vec<u8>,
}

const WINDOW: usize = 256 * 1024;

impl LogReader<'_> {
    pub fn line(&mut self, n: u32) -> io::Result<&str> {
        let doc = self.document;
        let bad = || io::Error::other("Invalid line");
        let start = *doc
            .offsets
            .get(n.checked_sub(1).ok_or_else(bad)? as usize)
            .ok_or_else(bad)? as usize;
        let end = doc
            .offsets
            .get(n as usize)
            .map_or(doc.size, |&e| e as usize - 1);
        let text = match &doc.storage {
            Storage::Memory(s) => &s[start..end],
            Storage::Snapshot(file) => {
                if start < self.start || end > self.start + self.window.len() {
                    let lo = if start < self.start {
                        end.saturating_sub(WINDOW).min(start)
                    } else {
                        start
                    };
                    let hi = (lo + WINDOW).max(end).min(doc.size);
                    self.window.resize(hi - lo, 0);
                    file.read_exact_at(&mut self.window, lo as u64)?;
                    self.start = lo;
                }
                std::str::from_utf8(&self.window[start - self.start..end - self.start])
                    .map_err(io::Error::other)?
            }
        };
        Ok(text.strip_suffix('\r').unwrap_or(text))
    }
}

impl LogDocument {
    pub fn new(text: String) -> io::Result<Self> {
        let mut doc = Self {
            storage: Storage::Memory(String::new()),
            size: 0,
            offsets: vec![0],
        };
        doc.index(&text)?;
        doc.storage = Storage::Memory(text);
        Ok(doc)
    }

    fn index(&mut self, text: &str) -> io::Result<()> {
        if self.size + text.len() > 128 * 1024 * 1024 {
            return Err(io::Error::other("Log exceeds 128 MiB"));
        }
        if text.contains('\0') {
            return Err(io::Error::other("Binary file"));
        }
        for (i, _) in text.match_indices('\n') {
            if self.offsets.len() >= 4_000_000 {
                return Err(io::Error::other("Log exceeds 4 million lines"));
            }
            self.offsets.push((self.size + i + 1) as u32);
        }
        self.size += text.len();
        Ok(())
    }

    /// Decode complete scalar values at each boundary. Large files use an
    /// anonymous temporary file, never an mmap of a mutable external source.
    pub fn read(
        mut input: impl Read,
        size: usize,
        mut cancelled: impl FnMut() -> bool,
    ) -> io::Result<Self> {
        if size > 128 * 1024 * 1024 {
            return Err(io::Error::other("Log exceeds 128 MiB"));
        }
        let storage = if size <= 4 * 1024 * 1024 {
            Storage::Memory(String::with_capacity(size))
        } else {
            Storage::Snapshot(tempfile::tempfile()?)
        };
        let mut doc = Self {
            storage,
            size: 0,
            offsets: vec![0],
        };
        let mut buf = vec![0; WINDOW + 4];
        let mut remaining = size;
        let mut carry = 0;
        let mut little = None;
        while remaining > 0 {
            if cancelled() {
                return Err(io::ErrorKind::Interrupted.into());
            }
            let count = remaining.min(WINDOW);
            input.read_exact(&mut buf[carry..carry + count])?;
            let end = carry + count;
            let mut data = &buf[..end];
            if remaining == size {
                if data.starts_with(&[255, 254]) || data.starts_with(&[254, 255]) {
                    little = Some(data[0] == 255);
                    data = &data[2..];
                } else if data.starts_with(&[239, 187, 191]) {
                    data = &data[3..];
                }
            }
            remaining -= count;
            let decoded;
            let text = if let Some(le) = little {
                if !data.len().is_multiple_of(2) {
                    return Err(io::Error::other("Invalid UTF-16"));
                }
                let unit = |p: &[u8]| {
                    if le {
                        u16::from_le_bytes([p[0], p[1]])
                    } else {
                        u16::from_be_bytes([p[0], p[1]])
                    }
                };
                carry = if remaining > 0
                    && (0xd800..=0xdbff).contains(&unit(&data[data.len() - 2..]))
                {
                    2
                } else {
                    0
                };
                decoded = char::decode_utf16(data[..data.len() - carry].chunks_exact(2).map(unit))
                    .collect::<Result<String, _>>()
                    .map_err(io::Error::other)?;
                decoded.as_str()
            } else {
                match std::str::from_utf8(data) {
                    Ok(text) => {
                        carry = 0;
                        text
                    }
                    Err(e) if e.error_len().is_none() && remaining > 0 => {
                        carry = data.len() - e.valid_up_to();
                        std::str::from_utf8(&data[..e.valid_up_to()]).map_err(io::Error::other)?
                    }
                    Err(_) => return Err(io::Error::other("Expected UTF-8 or UTF-16 with BOM")),
                }
            };
            doc.index(text)?;
            match &mut doc.storage {
                Storage::Memory(s) => s.push_str(text),
                Storage::Snapshot(file) => file.write_all(text.as_bytes())?,
            }
            if carry > 0 {
                buf.copy_within(end - carry..end, 0);
            }
        }
        Ok(doc)
    }

    pub fn reader(&self) -> LogReader<'_> {
        LogReader {
            document: self,
            start: 0,
            window: Vec::new(),
        }
    }
    pub fn count(&self) -> u32 {
        self.offsets.len() as u32
    }

    pub fn filter(
        &self,
        query: &Expression,
        options: Context,
        mut cancelled: impl FnMut() -> bool,
    ) -> io::Result<Selection> {
        let mut reader = self.reader();
        if cancelled() {
            return Err(io::ErrorKind::Interrupted.into());
        }
        if matches!(query, Expression::All) {
            return Ok(Selection::All);
        }
        let mut rows = Vec::new();
        let mut hits = 0;
        let mut last = 0;
        for n in 1..=self.count() {
            if n % 1024 == 0 && cancelled() {
                return Err(io::ErrorKind::Interrupted.into());
            }
            if query.matches(reader.line(n)?, n) == options.invert {
                continue;
            }
            hits += 1;
            let left = n.saturating_sub(options.before).max(last + 1);
            let right = n.saturating_add(options.after).min(self.count());
            if left <= right {
                for k in left..=right {
                    if (k & 16383) == 0 && cancelled() {
                        return Err(io::ErrorKind::Interrupted.into());
                    }
                    rows.push(-(k as i32));
                }
                last = right;
            }
            let i = rows.len() - 1 - (last - n) as usize;
            rows[i] = n as i32;
        }
        if cancelled() {
            return Err(io::ErrorKind::Interrupted.into());
        }
        Ok(Selection::Filtered { rows, hits })
    }
}
