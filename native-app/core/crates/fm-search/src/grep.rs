//! Streaming content search for adapters without an executable search tool.
mod ripgrep;
use crate::{DirectoryWalker, Skipped};
use fm_adapter::Remote;
use fm_model::{CoreError, FileEntry, FileKind};
use fm_transfer::CancellationToken;
use glob::{MatchOptions, Pattern};
use regex::{Regex, RegexBuilder};
pub use ripgrep::grep_local;
use std::time::Duration;
use tokio::{
    io::{AsyncRead, AsyncReadExt},
    sync::mpsc,
};

const SNIFF: usize = 8192;
const MAX_FILE: u64 = 5 * 1024 * 1024;
const MAX_RESULTS: usize = 10_000;
const MAX_SNIPPET: usize = 400;
const BATCH: usize = 200;

#[derive(Debug, Default)]
pub struct GrepQuery {
    pub pattern: String,
    pub is_regex: bool,
    pub case_sensitive: bool,
    pub include: String,
    pub exclude: String,
    pub limit: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GrepHit {
    pub path: String,
    pub line: u64,
    /// One-based position and length in the original line, in UTF-16 for AppKit.
    pub column: u64,
    pub length: u64,
    pub text: String,
    /// Zero-based range in the displayed excerpt, also in UTF-16.
    pub highlight_start: u32,
    pub highlight_length: u32,
}

#[derive(Debug, Default)]
pub struct GrepReport {
    pub matches: usize,
    pub files: u64,
    pub binary: u64,
    pub oversized: u64,
    pub truncated: bool,
    pub skipped: Skipped,
}

fn error(message: impl ToString) -> CoreError {
    CoreError::Io {
        detail: message.to_string(),
    }
}

struct Matcher {
    regex: Regex,
    probe: Option<(String, bool)>,
    include: Vec<Pattern>,
    exclude: Vec<Pattern>,
    limit: usize,
}

impl Matcher {
    fn compile(query: &GrepQuery) -> Result<Self, CoreError> {
        if query.pattern.is_empty()
            || query.pattern.len() > 8192
            || query.pattern.contains(['\0', '\n', '\r'])
        {
            return Err(error("Enter a single-line search pattern (1–8192 bytes)"));
        }
        let pattern = if query.is_regex {
            query.pattern.clone()
        } else {
            regex::escape(&query.pattern)
        };
        let regex = RegexBuilder::new(&pattern)
            .case_insensitive(!query.case_sensitive)
            .size_limit(4 * 1024 * 1024)
            .dfa_size_limit(2 * 1024 * 1024)
            .build()
            .map_err(error)?;
        fn patterns(list: &str) -> Result<Vec<Pattern>, CoreError> {
            if list.len() > 4096 {
                return Err(error("File filter is too long"));
            }
            list.split(|c: char| c.is_whitespace() || c == ',')
                .filter(|s| !s.is_empty())
                .map(|p| Pattern::new(p).map_err(error))
                .collect()
        }
        Ok(Self {
            regex,
            probe: (!query.is_regex && query.pattern.is_ascii()).then(|| (query.pattern.clone(), query.case_sensitive)),
            include: patterns(&query.include)?,
            exclude: patterns(&query.exclude)?,
            limit: query.limit.unwrap_or(MAX_RESULTS).clamp(1, MAX_RESULTS),
        })
    }

    fn accepts(&self, name: &str, relative: &str) -> bool {
        let test = |p: &Pattern| {
            p.matches_with(
                if p.as_str().contains('/') {
                    relative
                } else {
                    name
                },
                MatchOptions {
                    case_sensitive: true,
                    require_literal_separator: true,
                    require_literal_leading_dot: false,
                },
            )
        };
        (self.include.is_empty() || self.include.iter().any(test)) && !self.exclude.iter().any(test)
    }

    fn hit(&self, path: &str, line: u64, raw: &[u8]) -> Option<GrepHit> {
        let text = String::from_utf8_lossy(raw.strip_suffix(b"\r").unwrap_or(raw));
        let m = self.regex.find(&text)?;
        let prefix = &text[..m.start()];
        let length = m.as_str().encode_utf16().count();
        // Keep the actual match visible even if it occurs after column 400.
        let start = if text.chars().take(MAX_SNIPPET + 1).count() > MAX_SNIPPET {
            prefix.char_indices().rev().nth(100).map_or(0, |(i, _)| i)
        } else {
            0
        };
        let left = usize::from(start != 0);
        let remaining = &text[start..];
        let end = remaining
            .char_indices()
            .nth(MAX_SNIPPET - left)
            .map_or(text.len(), |_| {
                start
                    + remaining
                        .char_indices()
                        .nth(MAX_SNIPPET - left - 1)
                        .unwrap()
                        .0
            });
        let mut excerpt = String::new();
        if left != 0 {
            excerpt.push('…');
        }
        excerpt.push_str(&text[start..end]);
        if end < text.len() {
            excerpt.push('…');
        }
        Some(GrepHit {
            path: path.into(),
            line,
            column: prefix.encode_utf16().count() as u64 + 1,
            length: length as u64,
            highlight_start: (left + text[start..m.start()].encode_utf16().count()) as u32,
            highlight_length: text[m.start()..m.end().min(end)].encode_utf16().count() as u32,
            text: excerpt,
        })
    }
}

struct Results {
    sender: mpsc::Sender<GrepHit>,
    report: GrepReport,
    matcher: Matcher,
}

impl Results {
    async fn line(&mut self, path: &str, number: u64, bytes: &[u8]) -> Result<bool, CoreError> {
        if let Some(hit) = self.matcher.hit(path, number, bytes) {
            if self.report.matches >= self.matcher.limit {
                self.report.truncated = true;
                return Ok(false);
            }
            self.sender
                .send(hit)
                .await
                .map_err(|_| CoreError::Cancelled)?;
            self.report.matches += 1;
        }
        Ok(true)
    }

    async fn scan(
        &mut self,
        mut input: impl AsyncRead + Unpin,
        path: &str,
        size: u64,
    ) -> Result<(), CoreError> {
        let mut buf = vec![0u8; 32 * 1024];
        let mut line = Vec::new();
        let mut number = 1;
        let mut count = 0;
        let mut first = true;
        loop {
            let n = if first {
                first = false;
                let n = size.min(SNIFF as u64) as usize;
                input.read_exact(&mut buf[..n]).await.map_err(error)?;
                if buf[..n].contains(&0) {
                    self.report.binary += 1;
                    return Ok(());
                }
                n
            } else {
                input.read(&mut buf).await.map_err(error)?
            };
            if n == 0 {
                break;
            }
            count += n as u64;
            if count > size {
                return Err(error("File grew during search"));
            }
            for chunk in buf[..n].split_inclusive(|b| *b == b'\n') {
                if let Some(content) = chunk.strip_suffix(b"\n") {
                    line.extend_from_slice(content);
                    if !self.line(path, number, &line).await? {
                        return Ok(());
                    }
                    number += 1;
                    line.clear();
                } else {
                    line.extend_from_slice(chunk);
                }
            }
            tokio::task::yield_now().await;
        }
        if count != size {
            return Err(error("Incomplete search input"));
        }
        if !line.is_empty() {
            self.line(path, number, &line).await?;
        }
        Ok(())
    }

    async fn read(&mut self, io: &dyn Remote, file: &FileEntry) -> Result<(), CoreError> {
        let (input, output) = tokio::io::duplex(64 * 1024);
        let consume = self.scan(input, &file.path, file.size);
        let produce = io.read_into(&file.path, Box::new(output));
        tokio::pin!(consume, produce);
        // Early completion drops the producer on binary detection or truncation.
        tokio::select! {
            biased;
            result = &mut produce => {result?; consume.await}
            result = &mut consume => result,
        }
    }

    async fn walk(
        mut self,
        io: &dyn Remote,
        root: &str,
        cancel: &CancellationToken,
    ) -> Result<GrepReport, CoreError> {
        let mut walker = DirectoryWalker::new(io, root, cancel);
        while let Some(file) = walker.next_entry().await? {
            if file.kind != FileKind::File || file.size == 0 {
                continue;
            }
            let rel = file
                .path
                .strip_prefix(root)
                .unwrap_or(&file.path)
                .trim_start_matches('/');
            if !self.matcher.accepts(&file.name, rel) {
                continue;
            }
            if file.size > MAX_FILE {
                self.report.oversized += 1;
                continue;
            }
            self.report.files += 1;
            // The same host matcher still produces every displayed hit and
            // UTF-16 highlight. Avoid transferring large nonmatching files.
            if file.size >= 64 * 1024 {
                if let Some((literal, exact)) = &self.matcher.probe {
                    let probe = io.contains_literal(&file, literal, *exact);
                    if matches!(tokio::time::timeout(Duration::from_secs(3), probe).await, Ok(Some(false))) {
                        continue;
                    }
                }
            }
            let result = tokio::time::timeout(io.read_timeout(), self.read(io, &file))
                .await
                .unwrap_or_else(|_| Err(error("Search read timed out")));
            match result {
                Err(CoreError::Cancelled) => return Err(CoreError::Cancelled),
                Err(e) => walker.skipped.record(&file.path, e),
                Ok(()) => {}
            }
            if self.report.truncated {
                break;
            }
        }
        self.report.skipped = walker.skipped;
        Ok(self.report)
    }
}

async fn batches(mut rx: mpsc::Receiver<GrepHit>, mut emit: impl FnMut(Vec<GrepHit>)) {
    let mut batch = Vec::new();
    while let Some(first) = rx.recv().await {
        batch.push(first);
        let delay = tokio::time::sleep(Duration::from_millis(100));
        tokio::pin!(delay);
        while batch.len() < BATCH {
            tokio::select! {
                biased;
                _ = &mut delay => break,
                next = rx.recv() => match next {Some(hit)=>batch.push(hit),None=>break},
            }
        }
        emit(std::mem::take(&mut batch));
    }
}

pub async fn grep_stream(
    io: &dyn Remote,
    root: &str,
    query: &GrepQuery,
    cancel: &CancellationToken,
    emit: impl FnMut(Vec<GrepHit>),
) -> Result<GrepReport, CoreError> {
    let matcher = Matcher::compile(query)?;
    let (sender, rx) = mpsc::channel(BATCH);
    let results = Results {
        sender,
        matcher,
        report: GrepReport::default(),
    };
    tokio::select! {
        biased;
        _ = cancel.cancelled() => Err(CoreError::Cancelled),
        (report,()) = async { tokio::join!(results.walk(io,root,cancel), batches(rx,emit)) } => report,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn query() -> GrepQuery {
        GrepQuery {
            pattern: "测试😀.A".into(),
            ..Default::default()
        }
    }

    #[test]
    fn literal_case_regex_and_filters() {
        let mut q = query();
        q.include = "*.ts, src/**/*.rs".into();
        q.exclude = "*.spec.ts generated/**".into();
        let m = Matcher::compile(&q).unwrap();
        assert!(m.accepts("x.ts", "src/x.ts"));
        assert!(m.accepts("doc.rs", "src/sub/doc.rs"));
        assert!(!m.accepts("x.spec.ts", "test/x.spec.ts"));
        assert!(!m.accepts("x.ts", "generated/x.ts"));
        assert!(!m.accepts("log", "src/log"));
        assert!(m.hit("/x", 1, "测试😀.a".as_bytes()).is_some());
        assert!(m.hit("/x", 1, "测试😀xa".as_bytes()).is_none());
        q.is_regex = true;
        q.case_sensitive = true;
        let re = Matcher::compile(&q).unwrap();
        assert!(re.hit("/x", 1, "测试😀xA".as_bytes()).is_some());
        assert!(re.hit("/x", 1, "测试😀xa".as_bytes()).is_none());
        q.pattern = "(".into();
        assert!(Matcher::compile(&q).is_err());
        q.pattern = "".into();
        assert!(Matcher::compile(&q).is_err());
    }

    async fn scan(
        bytes: &[u8],
        size: u64,
        limit: usize,
    ) -> Result<(GrepReport, Vec<Vec<GrepHit>>), CoreError> {
        let (sender, rx) = mpsc::channel(BATCH);
        let mut chunks = Vec::new();
        let producer = async move {
            let matcher = Matcher::compile(&GrepQuery {
                limit: Some(limit),
                ..query()
            })?;
            let mut results = Results {
                sender,
                matcher,
                report: GrepReport::default(),
            };
            results.scan(bytes, "/file:2:3", size).await?;
            Ok::<_, CoreError>(results.report)
        };
        let (result, ()) = tokio::join!(producer, batches(rx, |part| chunks.push(part)));
        Ok((result?, chunks))
    }

    #[tokio::test]
    async fn lines_cross_reads_and_use_utf16_ranges() {
        // Split the first multibyte character across the initial sniff boundary.
        let s = format!(
            "a\r\n{}测试😀.a{}\r\n😀测试😀.A",
            "x".repeat(SNIFF - 4),
            "文".repeat(40960)
        );
        let (report, chunks) = scan(s.as_bytes(), s.len() as u64, 2).await.unwrap();
        assert_eq!(report.matches, 2);
        assert!(!report.truncated);
        let hits = chunks.concat();
        assert_eq!(hits[0].line, 2);
        assert_eq!(hits[0].column, SNIFF as u64 - 3);
        assert_eq!(hits[0].length, 6);
        assert_eq!(hits[0].text.chars().count(), MAX_SNIPPET);
        assert!(hits[0].text.starts_with('…') && hits[0].text.ends_with('…'));
        assert_eq!((hits[1].line, hits[1].column), (3, 3));
        for hit in hits {
            let utf16: Vec<_> = hit.text.encode_utf16().collect();
            let start = hit.highlight_start as usize;
            let content =
                String::from_utf16(&utf16[start..start + hit.highlight_length as usize]).unwrap();
            assert_eq!(content.to_lowercase(), "测试😀.a");
        }
    }

    #[tokio::test]
    async fn bounded_batches_and_binary_sniff() {
        let data = "测试😀.a\n".repeat(403);
        let (report, chunks) = scan(data.as_bytes(), data.len() as u64, 401).await.unwrap();
        assert!(report.truncated);
        assert_eq!(report.matches, 401);
        assert_eq!(
            chunks.iter().map(Vec::len).collect::<Vec<_>>(),
            [200, 200, 1]
        );
        let mut binary = data.into_bytes();
        binary.resize(9000, b'3');
        binary[SNIFF - 1] = 0;
        let (report, chunks) = scan(&binary, binary.len() as u64, 10).await.unwrap();
        assert_eq!(report.binary, 1);
        assert!(chunks.is_empty());
        assert!(scan(b"abc", 6, 10).await.is_err());
    }

    struct Fixture;

    #[async_trait::async_trait]
    impl Remote for Fixture {
        async fn stat(&self, path: &str) -> Result<Option<FileEntry>, CoreError> {
            assert_eq!(path, "/root");
            Ok(Some(FileEntry::dir("root", path, "0")))
        }
        async fn list(&self, path: &str) -> Result<Vec<FileEntry>, CoreError> {
            assert_eq!(path, "/root");
            Ok([
                ("test.ts", 9),
                ("skip.ts", MAX_FILE + 1),
                ("blob.ts", 200000),
                ("denied.ts", 100),
                ("other.dat", 5),
                ("last.ts", 3),
            ]
            .into_iter()
            .map(|(name, len)| FileEntry::file(name, format!("{path}/{name}"), len, "0"))
            .collect())
        }
        async fn read_into(
            &self,
            path: &str,
            mut out: fm_adapter::Output,
        ) -> Result<(), CoreError> {
            use tokio::io::AsyncWriteExt;
            let bytes: &[u8] = match path {
                "/root/test.ts" => b"ABC\nx\nabc",
                "/root/last.ts" => b"abc",
                "/root/blob.ts" => &[0; 200000],
                "/root/denied.ts" => {
                    return Err(CoreError::PermissionDenied {
                        detail: path.into(),
                    })
                }
                _ => panic!("unexpected file read {path}"),
            };
            out.write_all(bytes).await.map_err(error)?;
            Ok(())
        }
        async fn write_new(&self, _: &str, _: fm_adapter::Input, _: u64) -> Result<(), CoreError> {
            unreachable!()
        }
        async fn mkdir(&self, _: &str) -> Result<(), CoreError> {
            unreachable!()
        }
        async fn rename(&self, _: &str, _: &str) -> Result<(), CoreError> {
            unreachable!()
        }
        async fn remove(&self, _: &str, _: bool) -> Result<(), CoreError> {
            unreachable!()
        }
    }

    #[tokio::test]
    async fn stream_walk_filters_skips_and_preserves_terminal_batch() {
        let mut hits = Vec::new();
        let token = CancellationToken::new();
        let mut query = GrepQuery {
            pattern: "abc".into(),
            include: "*.ts".into(),
            ..Default::default()
        };
        let report = grep_stream(&Fixture, "/root", &query, &token, |batch| {
            hits.extend(batch)
        })
        .await
        .unwrap();
        assert_eq!(
            hits.iter().map(|hit| hit.line).collect::<Vec<_>>(),
            [1, 3, 1]
        );
        assert_eq!(hits[2].path, "/root/last.ts");
        assert_eq!(
            (
                report.matches,
                report.files,
                report.oversized,
                report.binary,
                report.skipped.count
            ),
            (3, 4, 1, 1, 1)
        );
        assert!(!report.truncated);
        query.limit = Some(1);
        let short = grep_stream(&Fixture, "/root", &query, &token, |part| {
            assert_eq!(part.len(), 1)
        })
        .await
        .unwrap();
        assert!(short.truncated && short.files == 1);
        token.cancel();
        assert!(matches!(
            grep_stream(&Fixture, "/root", &query, &token, |_| panic!()).await,
            Err(CoreError::Cancelled)
        ));
    }
}
