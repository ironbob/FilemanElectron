//! Serial, copy-only MP4 conversion. Only the host can select the helper.
use crate::{local, CancellationToken};
use fm_model::{CoreError, FileOperationItemResult, FileOperationType, FileTaskSnapshot};
use std::{
    fs, io,
    os::unix::fs::MetadataExt,
    path::{Component, Path, PathBuf},
    process::Stdio,
};
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    process::Command,
};

#[derive(Clone)]
pub struct Plan {
    binary: PathBuf,
    directory: PathBuf,
    parent_id: (u64, u64),
    crf: &'static str,
    filter: String,
    suffix: String,
}

fn failure(detail: impl ToString) -> CoreError {
    CoreError::Io {
        detail: detail.to_string(),
    }
}

fn directory_id(path: &Path) -> Result<(u64, u64), CoreError> {
    let meta = fs::symlink_metadata(path).map_err(failure)?;
    if !meta.is_dir() {
        return Err(failure("Invalid output directory"));
    }
    Ok((meta.dev(), meta.ino()))
}

pub fn validate_sources(paths: &[String]) -> Result<(), CoreError> {
    for path in paths {
        let ext = Path::new(path)
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or_default();
        if !include_str!("video_extensions.txt")
            .lines()
            .any(|s| ext.eq_ignore_ascii_case(s))
            || !fs::symlink_metadata(path).map_err(failure)?.is_file()
        {
            return Err(failure(format!("Expected a local video file: {path}")));
        }
    }
    Ok(())
}

fn duration_us(line: &str) -> Option<u64> {
    let time = line
        .trim_start()
        .strip_prefix("Duration: ")?
        .split(',')
        .next()?;
    let mut parts = time.split(':');
    let hours = parts.next()?.parse::<u64>().ok()?;
    let minutes = parts.next()?.parse::<u64>().ok()?;
    let seconds = parts.next()?.parse::<f64>().ok()?;
    let us = ((hours as f64 * 3600. + minutes as f64 * 60. + seconds) * 1e6).round() as u64;
    (us > 0).then_some(us)
}

impl Plan {
    pub fn new(
        binary: String,
        directory: String,
        quality: &str,
        resolution: &str,
        suffix: String,
    ) -> Result<Self, CoreError> {
        let directory = PathBuf::from(directory);
        if !Path::new(&binary).is_absolute()
            || !directory.is_absolute()
            || directory.components().any(|v| v == Component::ParentDir)
            || suffix.contains(['/', ':', '\0', '\n', '\r'])
            || suffix.len() > 240
        {
            return Err(failure("Invalid conversion path or suffix"));
        }
        let crf = match quality {
            "high" => "20",
            "standard" => "23",
            "small" => "28",
            _ => return Err(failure("Invalid quality")),
        };
        let filter = match resolution {
            "keep" => "pad=ceil(iw/2)*2:ceil(ih/2)*2".into(),
            "1080p" | "720p" => {
                let edge = if resolution == "1080p" { 1920 } else { 1280 };
                format!("scale='min(iw,{edge})':'min(ih,{edge})':force_original_aspect_ratio=decrease:force_divisible_by=2")
            }
            _ => return Err(failure("Invalid resolution")),
        };
        Ok(Self {
            binary: binary.into(),
            parent_id: directory_id(&directory)?,
            directory,
            crf,
            filter,
            suffix,
        })
    }

    fn check(
        &self,
        src: &String,
        identity: &local::SourceIdentity,
        token: &CancellationToken,
    ) -> Result<(), CoreError> {
        if token.is_cancelled() {
            return Err(CoreError::Cancelled);
        }
        let current =
            local::identify_sources(FileOperationType::VideoConvert, std::slice::from_ref(src))?;
        if directory_id(&self.directory)? != self.parent_id || current.first() != Some(identity) {
            return Err(failure("Source or output directory changed"));
        }
        Ok(())
    }

    fn commit(
        &self,
        staged: &Path,
        input: &Path,
        token: &CancellationToken,
    ) -> Result<PathBuf, CoreError> {
        let stem = input
            .file_stem()
            .and_then(|s| s.to_str())
            .ok_or_else(|| failure("Invalid name"))?;
        for index in 0..=u32::MAX {
            if token.is_cancelled() {
                return Err(CoreError::Cancelled);
            }
            let extra = if index == 0 {
                String::new()
            } else {
                format!("-{index}")
            };
            let target = self
                .directory
                .join(format!("{stem}{}{extra}.mp4", self.suffix));
            match local::exclusive_rename(staged, &target) {
                Ok(()) => return Ok(target),
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(failure(e)),
            }
        }
        Err(failure("No free output name"))
    }

    async fn convert(
        &self,
        src: &String,
        identity: &local::SourceIdentity,
        token: &CancellationToken,
        mut report: impl FnMut(u8),
    ) -> Result<PathBuf, CoreError> {
        self.check(src, identity, token)?;
        let staging = tempfile::Builder::new()
            .prefix(".fileman-video-")
            .tempdir_in(&self.directory)
            .map_err(failure)?;
        let output = staging.path().join("output.tmp");
        let mut child = Command::new(&self.binary)
            .args([
                "-hide_banner",
                "-nostdin",
                "-nostats",
                "-n",
                "-xerror",
                "-abort_on",
                "empty_output_stream",
                "-stats_period",
                "0.15",
                "-progress",
                "pipe:1",
                "-protocol_whitelist",
                "file",
                "-threads",
                "2",
                "-filter_threads",
                "2",
                "-noautorotate",
                "-i",
                src,
                "-map",
                "0:V:0",
                "-map",
                "0:a:0?",
                "-vf",
                &self.filter,
                "-c:v",
                "libx264",
                "-preset",
                "veryfast",
                "-crf",
                self.crf,
                "-threads:v",
                "2",
                // Bound queued frames while retaining B-frames and CRF encoding.
                "-x264-params",
                "rc-lookahead=3:sync-lookahead=0",
                "-pix_fmt",
                "yuv420p",
                "-c:a",
                "aac",
                "-b:a",
                "192k",
                "-movflags",
                "+faststart",
                "-map_metadata",
                "0",
                "-f",
                "mp4",
            ])
            .arg(&output)
            .env_remove("FFREPORT")
            .env("AV_LOG_FORCE_NOCOLOR", "1")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .map_err(failure)?;
        let mut progress = BufReader::new(child.stdout.take().unwrap()).lines();
        let mut log = BufReader::new(child.stderr.take().unwrap()).split(b'\n');
        let (mut stdout, mut stderr) = (true, true);
        let (mut duration, mut last) = (None, 0);
        let mut diagnostic = String::new();
        while stdout || stderr {
            tokio::select! {
                biased;
                _ = token.cancelled() => {
                    let _ = child.kill().await;
                    return Err(CoreError::Cancelled);
                }
                line = log.next_segment(), if stderr => {
                    let Some(bytes) = line.map_err(failure)? else {
                        stderr = false;
                        continue;
                    };
                    let line = String::from_utf8_lossy(&bytes);
                    duration = duration.or_else(|| duration_us(&line));
                    if !line.is_empty() {
                        if diagnostic.len() > 1200 { diagnostic.clear(); }
                        diagnostic.extend(line.chars().take(320));
                        diagnostic.push('\n');
                    }
                }
                line = progress.next_line(), if stdout => {
                    let Some(line) = line.map_err(failure)? else {
                        stdout = false;
                        continue;
                    };
                    let time = line.strip_prefix("out_time_us=").and_then(|s| s.parse::<u64>().ok());
                    if let (Some(total), Some(us)) = (duration, time) {
                        // The last percent belongs to the exclusive rename.
                        let pct = (us.saturating_mul(100) / total).min(99) as u8;
                        if pct > last {
                            last = pct;
                            report(pct);
                        }
                    }
                }
            }
        }
        if !child.wait().await.map_err(failure)?.success() {
            return Err(failure(format!("FFmpeg: {}", diagnostic.trim())));
        }
        self.check(src, identity, token)?;
        self.commit(&output, Path::new(src), token)
    }

    pub async fn run(
        &self,
        task: &mut FileTaskSnapshot,
        identities: &[local::SourceIdentity],
        token: &CancellationToken,
        mut publish: impl FnMut(&FileTaskSnapshot),
    ) -> Result<(), CoreError> {
        let sizes: Vec<_> = task
            .source_paths
            .iter()
            .map(|p| fs::symlink_metadata(p).map_or(0, |m| m.len()))
            .collect();
        task.progress.total_bytes = sizes.iter().copied().fold(0, u64::saturating_add);
        let mut failed = 0;
        for (i, (&size, identity)) in sizes.iter().zip(identities).enumerate() {
            if token.is_cancelled() {
                return Err(CoreError::Cancelled);
            }
            let src = task.source_paths[i].clone();
            let before = task.progress.bytes_transferred;
            task.progress.current_file = Path::new(&src)
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned();
            task.progress.current_file_index = i as u32 + 1;
            task.progress.current_percent = Some(0);
            publish(task);
            let result = self
                .convert(&src, identity, token, |percent| {
                    task.progress.current_percent = Some(percent);
                    task.progress.bytes_transferred =
                        before.saturating_add(size.saturating_mul(u64::from(percent)) / 100);
                    publish(task);
                })
                .await;
            let mut item = FileOperationItemResult {
                source_path: src,
                target_path: None,
                status: String::new(),
                error: None,
                bytes_processed: None,
            };
            match result {
                Ok(path) => {
                    item.status = "completed".into();
                    item.target_path = Some(path.to_string_lossy().into_owned());
                    item.bytes_processed = Some(size);
                    task.progress.current_percent = Some(100);
                }
                Err(CoreError::Cancelled) => {
                    item.status = "cancelled".into();
                    task.progress.item_results.push(item);
                    return Err(CoreError::Cancelled);
                }
                Err(err) => {
                    failed += 1;
                    item.status = "failed".into();
                    item.error = Some(err.to_string());
                }
            }
            task.progress.item_results.push(item);
            task.progress.bytes_transferred = before.saturating_add(size);
            publish(task);
        }
        if failed > 0 {
            return Err(failure(format!("MP4: {failed}/{} failed", sizes.len())));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn times_and_registration() {
        assert_eq!(
            duration_us("  Duration: 01:02:03.45, start: 0"),
            Some(3723450000)
        );
        assert_eq!(duration_us("  Duration: N/A, start: 0"), None);
        assert_eq!(duration_us("Duration: 00:00:00.00"), None);
        let dir = tempfile::tempdir().unwrap();
        for (name, ok) in [
            ("a.MOV", true),
            ("b.ts", false),
            ("c.mts", false),
            ("d.png", false),
        ] {
            let path = dir.path().join(name);
            fs::write(&path, []).unwrap();
            assert_eq!(validate_sources(&[path.display().to_string()]).is_ok(), ok);
        }
    }
    #[test]
    fn presets_and_copy_only_names() {
        let dir = tempfile::tempdir().unwrap();
        let plan = |quality, res, suffix: &str| {
            Plan::new(
                "/ffmpeg".into(),
                dir.path().display().to_string(),
                quality,
                res,
                suffix.into(),
            )
        };
        assert!(plan("high", "720p", "../a").is_err());
        assert!(plan("low", "keep", "").is_err());
        assert_eq!(plan("small", "720p", "").unwrap().crf, "28");
        let converter = plan("standard", "1080p", "-test").unwrap();
        assert!(converter.filter.contains("1920"));
        let existing = dir.path().join("a-test.mp4");
        let temp = dir.path().join("tmp");
        fs::write(&existing, b"original").unwrap();
        fs::write(&temp, b"new").unwrap();
        let saved = converter
            .commit(&temp, Path::new("a.mov"), &CancellationToken::new())
            .unwrap();
        assert_eq!(saved, dir.path().join("a-test-1.mp4"));
        assert_eq!(fs::read(existing).unwrap(), b"original");
    }
}
