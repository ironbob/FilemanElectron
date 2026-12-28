//! The Swift UI owns cancellable requests and small pages. All results share
//! a read-only snapshot, even if the remote preview handle is released.
use super::ffi::CoreError;
use fm_text::{
    color::Scheme,
    filter::{Context, Expression, LogDocument, Selection, Vocabulary},
};
use std::{
    fs::OpenOptions,
    io::{BufWriter, Write},
    os::unix::fs::OpenOptionsExt,
    path::Path,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
};
use tempfile::NamedTempFile;

const LIMIT: u64 = 128 * 1024 * 1024;
const COPY: u64 = 16 * 1024 * 1024;

fn read_error(e: std::io::Error) -> CoreError {
    if e.kind() == std::io::ErrorKind::Interrupted {
        CoreError::Cancelled
    } else {
        error(e)
    }
}

fn error(e: impl ToString) -> CoreError {
    CoreError::Io {
        detail: e.to_string(),
    }
}

#[derive(uniffi::Object)]
pub struct LogWork(AtomicBool);
#[derive(uniffi::Object)]
pub struct LogPalette(Scheme);
#[derive(uniffi::Object)]
pub struct LogResult {
    doc: Arc<LogDocument>,
    rows: Selection,
}

#[derive(uniffi::Record)]
pub struct LogSpan {
    pub start: u32,
    pub end: u32,
    pub key: String,
}
#[derive(uniffi::Record)]
pub struct LogRow {
    pub number: u32,
    pub text: String,
    pub context: bool,
    pub clipped: bool,
    pub tint: Option<String>,
    pub spans: Vec<LogSpan>,
}

/// The log viewer retains the selected tail in memory. Never create a
/// persistent file containing the phone's diagnostic data on capture.
#[uniffi::export(async_runtime = "tokio")]
pub async fn capture_device_log(
    device_id: String,
    max_lines: u32,
) -> Result<Arc<LogResult>, CoreError> {
    let state = super::runtime()?;
    let limit = max_lines.clamp(50, 20_000);
    let text = super::devices::device_log(&state, &device_id, limit).await?;
    let text = text.trim_end_matches(['\r', '\n']);
    if text.is_empty() {
        return Err(error("LOG_CAPTURE_EMPTY"));
    }
    let start = text.rmatch_indices('\n').nth(limit as usize - 1)
        .map_or(0, |(offset, _)| offset + 1);
    let tail = text[start..].replace("\r\n", "\n").replace('\0', "\u{fffd}");
    let doc = Arc::new(LogDocument::new(tail).map_err(read_error)?);
    Ok(Arc::new(LogResult { doc, rows: Selection::All }))
}

#[uniffi::export]
pub fn compile_log_scheme(json: String) -> Result<Arc<LogPalette>, CoreError> {
    Ok(Arc::new(LogPalette(Scheme::parse(&json).map_err(error)?)))
}

impl LogWork {
    fn check(&self) -> Result<(), CoreError> {
        if self.0.load(Ordering::Relaxed) {
            Err(CoreError::Cancelled)
        } else {
            Ok(())
        }
    }
}

#[uniffi::export]
impl LogWork {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self(AtomicBool::new(false)))
    }

    pub fn cancel(&self) {
        self.0.store(true, Ordering::Relaxed);
    }

    pub fn open_log(&self, path: String) -> Result<Arc<LogResult>, CoreError> {
        self.check()?;
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path)
            .map_err(error)?;
        let meta = file.metadata().map_err(error)?;
        if !meta.is_file() {
            return Err(error("Expected regular file"));
        }
        if meta.len() > LIMIT {
            return Err(CoreError::FileTooLarge { max_bytes: LIMIT });
        }
        let doc = Arc::new(
            LogDocument::read(&file, meta.len() as usize, || {
                self.0.load(Ordering::Relaxed)
            })
            .map_err(read_error)?,
        );
        let after = file.metadata().map_err(error)?;
        if after.len() != meta.len() || meta.modified().ok() != after.modified().ok() {
            return Err(error("File changed"));
        }
        self.check()?;
        Ok(Arc::new(LogResult {
            doc,
            rows: Selection::All,
        }))
    }

    pub fn filter_log(
        &self,
        source: Arc<LogResult>,
        query: String,
        levels: Vocabulary,
        invert: bool,
        context: u32,
    ) -> Result<Arc<LogResult>, CoreError> {
        self.check()?;
        let expression = Expression::parse(&query, &levels)
            .map_err(|e| error(format!("@{} · {}", e.position + 1, e.detail)))?;
        let doc = source.doc.clone();
        let rows = doc
            .filter(
                &expression,
                Context {
                    invert,
                    before: context,
                    after: context,
                },
                || self.0.load(Ordering::Relaxed),
            )
            .map_err(read_error)?;
        Ok(Arc::new(LogResult { doc, rows }))
    }

    /// Search cyclically from the selected display row. No index array needs
    /// to cross the bridge. A negative start means no row has been selected.
    pub fn jump_log(
        &self,
        source: Arc<LogResult>,
        palette: Option<Arc<LogPalette>>,
        start: i32,
        backwards: bool,
    ) -> Result<Option<u32>, CoreError> {
        let mut reader = source.doc.reader();
        let count = source.count();
        let mut row = if start < 0 || start as u32 >= count {
            if backwards {
                0
            } else {
                count.saturating_sub(1)
            }
        } else {
            start as u32
        };
        for _ in 0..count {
            self.check()?;
            row = if backwards {
                (row + count - 1) % count
            } else {
                (row + 1) % count
            };
            let n = source.number(row);
            let hit = if let Some(s) = &palette {
                s.0.matches(reader.line(n.unsigned_abs()).map_err(error)?)
            } else {
                n > 0
            };
            if hit {
                return Ok(Some(row));
            }
        }
        Ok(None)
    }

    /// Ranges are sorted half-open display row pairs, empty means all rows.
    pub fn write_log(
        &self,
        source: Arc<LogResult>,
        ranges: Vec<u32>,
        path: Option<String>,
    ) -> Result<String, CoreError> {
        self.check()?;
        if !ranges.len().is_multiple_of(2) {
            return Err(error("Invalid selection"));
        }
        let ranges = if ranges.is_empty() {
            vec![0, source.count()]
        } else {
            ranges
        };
        let mut reader = source.doc.reader();
        let mut copy = Vec::new();
        let mut temp = if let Some(p) = &path {
            let parent = Path::new(p)
                .parent()
                .ok_or_else(|| error("Invalid destination"))?;
            Some(NamedTempFile::new_in(parent).map_err(error)?)
        } else {
            None
        };
        let out: &mut dyn Write = match &mut temp {
            Some(f) => f,
            None => &mut copy,
        };
        let mut writer = BufWriter::new(out);
        let mut prev = 0;
        let mut size = 0;
        for pair in ranges.chunks_exact(2) {
            if pair[0] < prev || pair[0] >= pair[1] || pair[1] > source.count() {
                return Err(error("Invalid selection"));
            }
            prev = pair[1];
            for i in pair[0]..pair[1] {
                self.check()?;
                let n = source.number(i);
                let text = reader.line(n.unsigned_abs()).map_err(error)?;
                size += text.len() as u64 + n.unsigned_abs().ilog10() as u64 + 3;
                if path.is_none() && size > COPY {
                    return Err(CoreError::FileTooLarge { max_bytes: COPY });
                }
                writeln!(writer, "{}\t{}", n.unsigned_abs(), text).map_err(error)?;
            }
        }
        writer.flush().map_err(error)?;
        drop(writer);
        self.check()?;
        if let (Some(file), Some(dest)) = (temp, path) {
            file.persist_noclobber(dest).map_err(error)?;
        }
        String::from_utf8(copy).map_err(error)
    }
}

impl LogResult {
    fn number(&self, i: u32) -> i32 {
        match &self.rows {
            Selection::All => (i + 1) as i32,
            Selection::Filtered { rows, .. } => rows[i as usize],
        }
    }
}
#[uniffi::export]
impl LogResult {
    pub fn total(&self) -> u32 {
        self.doc.count()
    }
    pub fn count(&self) -> u32 {
        match &self.rows {
            Selection::All => self.total(),
            Selection::Filtered { rows, .. } => rows.len() as u32,
        }
    }
    pub fn hits(&self) -> u32 {
        match &self.rows {
            Selection::All => self.total(),
            Selection::Filtered { hits, .. } => *hits,
        }
    }
    pub fn page(
        &self,
        start: u32,
        limit: u32,
        palette: Option<Arc<LogPalette>>,
    ) -> Result<Vec<LogRow>, CoreError> {
        let mut reader = self.doc.reader();
        let end = start.saturating_add(limit.min(64)).min(self.count());
        (start..end)
            .map(|i| {
                let n = self.number(i);
                let line = reader.line(n.unsigned_abs()).map_err(error)?;
                let mut len = line.len().min(16384);
                while !line.is_char_boundary(len) {
                    len -= 1;
                }
                let text = &line[..len];
                let highlights = palette.as_ref().map(|s| s.0.highlights(text));
                let (tint, spans) = match highlights {
                    None => (None, Vec::new()),
                    Some(h) => (
                        h.line,
                        h.fragments
                            .into_iter()
                            .map(|f| LogSpan {
                                start: f.start,
                                end: f.end,
                                key: f.key,
                            })
                            .collect(),
                    ),
                };
                Ok(LogRow {
                    number: n.unsigned_abs(),
                    text: text.into(),
                    context: n < 0,
                    clipped: len < line.len(),
                    tint,
                    spans,
                })
            })
            .collect()
    }
}
