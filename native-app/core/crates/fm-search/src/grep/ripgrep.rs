//! Local ripgrep engine. NUL-delimited names preserve colons and newlines.
//! The executable is supplied by the host, never inferred from the directory.
use super::*;
use std::{
    path::{Component, Path},
    process::Stdio,
};
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    process::Command,
};

const MAX_LINE: usize = 8 * 1024 * 1024;

fn command(tool: &Path, root: &str, query: &GrepQuery) -> Command {
    let mut cmd = Command::new(tool);
    cmd.kill_on_drop(true)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .args([
            "--no-config",
            "--null",
            "--no-follow",
            "--no-heading",
            "--no-mmap",
            "--color=never",
            "--line-number",
            "--with-filename",
            "--crlf",
            "--threads=2",
        ]);
    if !query.is_regex {
        cmd.arg("--fixed-strings");
    }
    cmd.arg(if query.case_sensitive {
        "--case-sensitive"
    } else {
        "--ignore-case"
    });
    for (patterns, prefix) in [(&query.include, ""), (&query.exclude, "!")] {
        for pattern in patterns
            .split(|c: char| c.is_whitespace() || c == ',')
            .filter(|s| !s.is_empty())
        {
            cmd.arg(format!("--glob={prefix}{pattern}"));
        }
    }
    cmd.arg("-e").arg(&query.pattern).arg("--").arg(root);
    cmd
}

async fn records(
    mut results: Results,
    input: impl AsyncRead + Unpin,
    root: &str,
) -> Result<GrepReport, CoreError> {
    let mut lines = BufReader::new(input);
    let mut path_buf = Vec::new();
    let mut record = Vec::new();
    let mut previous = String::new();
    loop {
        path_buf.clear();
        let n = (&mut lines)
            .take(65536)
            .read_until(0, &mut path_buf)
            .await
            .map_err(error)?;
        if n == 0 {
            break;
        }
        if path_buf.pop() != Some(0) {
            return Err(error("Missing search result filename boundary"));
        }
        record.clear();
        let n = (&mut lines)
            .take(MAX_LINE as u64 + 1)
            .read_until(b'\n', &mut record)
            .await
            .map_err(error)?;
        if n > MAX_LINE {
            return Err(error("Matching line exceeds 8 MiB"));
        }
        if record.pop() != Some(b'\n') {
            return Err(error("Incomplete search result"));
        }
        let Ok(path) = std::str::from_utf8(&path_buf) else {
            results.report.skipped.record(root, "Non-UTF-8 filename");
            continue;
        };
        if !Path::new(path).starts_with(root)
            || Path::new(path)
                .components()
                .any(|part| part == Component::ParentDir)
        {
            return Err(error("Result outside search directory"));
        }
        let colon = record
            .iter()
            .position(|b| *b == b':')
            .ok_or_else(|| error("Missing line number"))?;
        let number = std::str::from_utf8(&record[..colon])
            .ok()
            .and_then(|s| s.parse::<u64>().ok())
            .filter(|n| *n != 0)
            .ok_or_else(|| error("Invalid line number"))?;
        if previous != path {
            results.report.files += 1;
            previous = path.to_owned();
        }
        if !results.line(path, number, &record[colon + 1..]).await? {
            break;
        }
    }
    Ok(results.report)
}

async fn run(
    results: Results,
    tool: &Path,
    root: &str,
    query: &GrepQuery,
) -> Result<GrepReport, CoreError> {
    let metadata = tokio::fs::symlink_metadata(root).await.map_err(error)?;
    if !metadata.is_dir() || !tool.is_absolute() || !Path::new(root).is_absolute() {
        return Err(error("Search requires an absolute directory and tool path"));
    }
    let mut child = command(tool, root, query).spawn().map_err(error)?;
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| error("Missing search output"))?;
    let mut stderr = child
        .stderr
        .take()
        .ok_or_else(|| error("Missing search diagnostics"))?;
    let diagnostics = async {
        let mut text = vec![];
        (&mut stderr)
            .take(4096)
            .read_to_end(&mut text)
            .await
            .map_err(error)?;
        tokio::io::copy(&mut stderr, &mut tokio::io::sink())
            .await
            .map_err(error)?;
        Ok::<_, CoreError>(text)
    };
    let search = async {
        let report = records(results, stdout, root).await?;
        if report.truncated {
            let _ = child.kill().await;
        }
        let status = child.wait().await.map_err(error)?;
        Ok::<_, CoreError>((report, status))
    };
    let ((report, status), message) = tokio::try_join!(search, diagnostics)?;
    if !report.truncated && !matches!(status.code(), Some(0 | 1)) {
        let detail = String::from_utf8_lossy(&message);
        return Err(error(if detail.trim().is_empty() {
            "ripgrep failed"
        } else {
            detail.trim()
        }));
    }
    Ok(report)
}

pub async fn grep_local(
    tool: &Path,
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
        (report,()) = async { tokio::join!(run(results,tool,root,query),batches(rx,emit)) } => report,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn preserves_filename_boundaries_and_rejects_escapes() {
        let query = GrepQuery {
            pattern: "abc".into(),
            ..Default::default()
        };
        for (bytes, valid) in [
            (b"/root/a:10:\nb\0".as_slice(), true),
            (b"/root/../bad\0".as_slice(), false),
            (b"/root2/test\0".as_slice(), false),
        ] {
            let (sender, mut rx) = mpsc::channel(BATCH);
            let results = Results {
                sender,
                matcher: Matcher::compile(&query).unwrap(),
                report: GrepReport::default(),
            };
            let data = [bytes, b"23:xyz:abc\n"].concat();
            let result = records(results, data.as_slice(), "/root").await;
            assert_eq!(result.is_ok(), valid);
            if valid {
                let hit = rx.recv().await.unwrap();
                assert_eq!(hit.path, "/root/a:10:\nb");
                assert_eq!((hit.line, hit.column), (23, 5));
            }
        }
    }

    #[tokio::test]
    async fn installed_tool_matches_and_cancels() {
        let Some(binary) = std::env::var_os("FILEMAN_TEST_RG") else {
            return;
        };
        let tool = Path::new(&binary);
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().to_str().unwrap();
        let file = temp.path().join("a:2:\n文 件.ts");
        std::fs::write(&file, "hello\r\n😀 --text\r\n--text #2\n").unwrap();
        std::fs::write(temp.path().join("other.rs"), "--text\n").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(temp.path(), temp.path().join("loop")).unwrap();
        let mut query = GrepQuery {
            pattern: "--text".into(),
            include: "*.ts".into(),
            ..Default::default()
        };
        let token = CancellationToken::new();
        let mut hits = Vec::new();
        let report = grep_local(tool, root, &query, &token, |part| hits.extend(part))
            .await
            .unwrap();
        assert_eq!(report.matches, 2);
        assert_eq!(hits[0].path, file.to_str().unwrap());
        assert_eq!((hits[0].line, hits[0].column), (2, 4));
        query.limit = Some(1);
        let report = grep_local(tool, root, &query, &token, |_| {})
            .await
            .unwrap();
        assert!(report.truncated);
        query.pattern = "missing".into();
        assert_eq!(
            grep_local(tool, root, &query, &token, |_| {})
                .await
                .unwrap()
                .matches,
            0
        );
        token.cancel();
        assert!(matches!(
            grep_local(tool, root, &query, &token, |_| {}).await,
            Err(CoreError::Cancelled)
        ));
    }
}
