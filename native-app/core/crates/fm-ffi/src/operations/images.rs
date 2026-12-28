//! Native ImageIO/Core Graphics renderer. The queue alone publishes output.
use super::*;
use fm_transfer::local::{exclusive_rename, valid_leaf};
use model::{ConflictStrategy, CoreError, FileOperationItemResult};
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

#[uniffi::export(callback_interface)]
pub trait ImageRenderer: Send + Sync {
    /// Return an error message, or None after writing the complete staged file.
    fn draw(&self, source: String, stage: String, format: String) -> Option<String>;
}

#[derive(Clone, uniffi::Record)]
pub struct ImageOutput {
    pub extension: String,
    pub suffix: String,
    pub name: Option<String>,
    pub directory: String,
    pub replace: bool,
}

#[derive(Clone)]
pub(super) struct Batch {
    output: ImageOutput,
    renderer: Arc<dyn ImageRenderer>,
    directory: (u64, u64),
}

fn failure(message: impl ToString) -> CoreError {
    CoreError::Io {
        detail: message.to_string(),
    }
}

fn directory_id(path: &Path) -> Result<(u64, u64), CoreError> {
    let meta = fs::symlink_metadata(path).map_err(failure)?;
    if !meta.is_dir() || !path.is_absolute() || model::is_zip_virtual_path(&path.to_string_lossy())
    {
        return Err(failure("Expected a local directory"));
    }
    Ok((meta.dev(), meta.ino()))
}

fn legal_name(name: &str) -> bool {
    valid_leaf(name) && !name.trim().is_empty() && !name.contains(['\\', ':', '\r', '\n'])
}

fn extension<'a>(path: &Path, format: &'a str) -> &'a str {
    if format != "keep" {
        return format;
    }
    match path
        .extension()
        .unwrap_or_default()
        .to_string_lossy()
        .to_ascii_lowercase()
        .as_str()
    {
        "webp" => "webp",
        "png" => "png",
        "heic" => "heic",
        _ => "jpg",
    }
}

fn matching_extension(path: &Path, extension: &str) -> bool {
    let current = path
        .extension()
        .unwrap_or_default()
        .to_string_lossy()
        .to_lowercase();
    current == extension || (current == "jpeg" && extension == "jpg")
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn enqueue_images(
    paths: Vec<String>,
    output: ImageOutput,
    renderer: Box<dyn ImageRenderer>,
) -> Result<String, ffi::CoreError> {
    if paths.is_empty()
        || !matches!(
            output.extension.as_str(),
            "jpg" | "webp" | "png" | "heic" | "keep"
        )
        || (!output.suffix.is_empty() && !legal_name(&output.suffix))
        || output
            .name
            .as_ref()
            .is_some_and(|v| !legal_name(v) || paths.len() != 1)
        || paths.iter().any(|p| {
            model::is_zip_virtual_path(p)
                || (output.replace
                    && (!matching_extension(
                        Path::new(p),
                        extension(Path::new(p), &output.extension),
                    ) || Path::new(p).parent() != Some(Path::new(&output.directory))))
        })
    {
        return Err(failure("Invalid image destination or format").into());
    }
    let state = runtime()?;
    let target = output.directory.clone();
    let (paths, identities, directory) = metadata::blocking(move || {
        let dir = directory_id(Path::new(&target))?;
        let identities = identify_sources(Op::ImageConvert, &paths)?;
        Ok((paths, identities, dir))
    })
    .await?;
    let strategy = if output.replace {
        ConflictStrategy::Overwrite
    } else {
        ConflictStrategy::Rename
    };
    submit(
        &state,
        Op::ImageConvert,
        Some(output.directory.clone()),
        strategy,
        PreparedPaths {
            paths,
            identities,
            images: Some(Batch {
                output,
                renderer: renderer.into(),
                directory,
            }),
            cleanup: None,
            remote: None,
            destinations: vec![],
            undo_id: None,
            install: None,
            video: None,
            archive_name: None,
            archive_password: None,
        },
    )
}

impl Batch {
    fn process(
        &self,
        source: &str,
        expected: &SourceIdentity,
        token: &CancellationToken,
    ) -> Result<PathBuf, CoreError> {
        let src = Path::new(source);
        let format = extension(src, &self.output.extension);
        let dir = Path::new(&self.output.directory);
        let validate = || {
            if token.is_cancelled() {
                return Err(CoreError::Cancelled);
            }
            let meta = fs::symlink_metadata(src).map_err(failure)?;
            if !meta.is_file()
                || (self.output.replace && (meta.nlink() != 1 || meta.permissions().readonly()))
                || directory_id(dir)? != self.directory
                || &identify_sources(Op::ImageConvert, &[source.to_owned()])?[0] != expected
            {
                return Err(failure(format!("Changed or unsafe file: {source}")));
            }
            Ok(meta)
        };
        validate()?;
        let tmp = tempfile::Builder::new()
            .prefix(".fileman-image-")
            .tempdir_in(dir)
            .map_err(failure)?;
        let stage = tmp.path().join("render");
        if let Some(message) = self.renderer.draw(
            source.into(),
            stage.to_string_lossy().into_owned(),
            format.into(),
        ) {
            return Err(failure(message));
        }
        let staged = fs::symlink_metadata(&stage).map_err(failure)?;
        if !staged.is_file() || staged.len() == 0 || staged.nlink() != 1 {
            return Err(failure("Invalid image output"));
        }
        if self.output.replace {
            let original = validate()?;
            fs::set_permissions(&stage, original.permissions()).map_err(failure)?;
            let backup = dir.join(format!("Fileman-{}.bak", uuid::Uuid::new_v4()));
            validate()?;
            fs::hard_link(src, &backup).map_err(failure)?;
            // Creating the recovery link changes ctime. Check identity, size
            // and mtime on both names before replacing the original.
            let publish = || {
                for path in [src, &backup] {
                    let m = fs::symlink_metadata(path).map_err(failure)?;
                    if m.ino() != original.ino()
                        || m.dev() != original.dev()
                        || m.len() != original.len()
                        || m.mtime() != original.mtime()
                        || m.mtime_nsec() != original.mtime_nsec()
                        || m.nlink() != 2
                    {
                        return Err(failure("Image changed while replacing"));
                    }
                }
                if token.is_cancelled() {
                    return Err(CoreError::Cancelled);
                }
                fs::rename(&stage, src).map_err(failure)
            };
            if let Err(e) = publish() {
                // Keep the recovery link if another writer removed the source.
                if fs::symlink_metadata(src)
                    .is_ok_and(|m| m.ino() == original.ino() && m.dev() == original.dev())
                    && fs::symlink_metadata(&backup)
                        .is_ok_and(|m| m.ino() == original.ino() && m.dev() == original.dev())
                {
                    let _ = fs::remove_file(backup);
                }
                return Err(e);
            }
            return Ok(src.into());
        }
        let stem = self.output.name.clone().unwrap_or_else(|| {
            format!(
                "{}{}",
                src.file_stem().unwrap_or_default().to_string_lossy(),
                self.output.suffix
            )
        });
        if !legal_name(&stem) {
            return Err(failure("Invalid output name"));
        }
        for i in 0..=100 {
            let suffix = if i == 0 {
                String::new()
            } else {
                format!("-{i}")
            };
            let path = dir.join(format!("{stem}{suffix}.{format}"));
            validate()?;
            match exclusive_rename(&stage, &path) {
                Ok(()) => return Ok(path),
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(failure(e)),
            }
        }
        Err(failure("No unique image filename"))
    }

    pub(super) fn run(
        &self,
        state: &RuntimeState,
        task: &mut FileTaskSnapshot,
        ids: &[SourceIdentity],
        token: &CancellationToken,
    ) -> Result<(), CoreError> {
        let mut first = None;
        let sizes: Vec<_> = task
            .source_paths
            .iter()
            .map(|p| fs::symlink_metadata(p).map_or(1, |m| m.len().max(1)))
            .collect();
        task.progress.total_bytes = sizes.iter().sum();
        for (i, (source, id)) in task.source_paths.iter().zip(ids).enumerate() {
            if token.is_cancelled() {
                return Err(CoreError::Cancelled);
            }
            task.progress.current_file = Path::new(source)
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned();
            task.progress.current_file_index = i as u32 + 1;
            task.progress.current_percent = Some(0);
            publish(state, task);
            let (status, target_path, error) = match self.process(source, id, token) {
                Ok(dst) => {
                    task.progress.current_percent = Some(100);
                    ("completed", Some(dst.to_string_lossy().into_owned()), None)
                }
                Err(CoreError::Cancelled) => return Err(CoreError::Cancelled),
                Err(e) => {
                    let message = e.to_string();
                    first.get_or_insert(e);
                    ("failed", None, Some(message))
                }
            };
            task.progress.bytes_transferred += sizes[i];
            task.progress.item_results.push(FileOperationItemResult {
                source_path: source.clone(),
                target_path,
                status: status.into(),
                error,
                bytes_processed: Some(sizes[i]),
            });
            publish(state, task);
        }
        first.map_or(Ok(()), Err)
    }
}

/// ImageIO has no WebP destination. Input here is straight-alpha RGBA8.
#[uniffi::export]
pub fn encode_webp(pixels: Vec<u8>, width: u32, height: u32, quality: u8) -> Option<Vec<u8>> {
    if !(1..=16383).contains(&width)
        || !(1..=16383).contains(&height)
        || !(1..=100).contains(&quality)
        || pixels.len() != (width * height * 4) as usize
    {
        return None;
    }
    let mut buffer = std::ptr::null_mut();
    // SAFETY: checked row length, dimensions and complete input above. libwebp
    // returns an owned contiguous allocation, released with its own allocator.
    unsafe {
        let count = libwebp_sys::WebPEncodeRGBA(
            pixels.as_ptr(),
            width as i32,
            height as i32,
            (width * 4) as i32,
            quality as f32,
            &mut buffer,
        );
        if buffer.is_null() {
            return None;
        }
        let bytes = std::slice::from_raw_parts(buffer, count).to_vec();
        libwebp_sys::WebPFree(buffer.cast());
        Some(bytes)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn validate_webp_dimensions() {
        assert!(encode_webp(vec![0; 4], 1, u32::MAX, 80).is_none());
        assert!(encode_webp(vec![0; 3], 1, 1, 80).is_none());
        assert!(encode_webp(vec![0; 4], 1, 1, 80)
            .unwrap()
            .starts_with(b"RIFF"));
    }
}
