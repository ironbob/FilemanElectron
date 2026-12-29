use super::*;
use fm_model::{FileOperationItemResult, FileTaskSnapshot};
use fm_transfer::{
    local::{exclusive_rename, valid_leaf},
    CancellationToken,
};
use std::collections::HashSet;
use std::io::Write;
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::time::Instant;
use zip::{write::SimpleFileOptions, ZipWriter};

struct Progress<'a> {
    task: &'a mut FileTaskSnapshot,
    token: &'a CancellationToken,
    emit: &'a mut dyn FnMut(&FileTaskSnapshot),
    started: Instant,
    last: Instant,
    buffer: Vec<u8>,
}

impl Progress<'_> {
    fn check(&self) -> Result<(), CoreError> {
        if self.token.is_cancelled() {
            Err(CoreError::Cancelled)
        } else {
            Ok(())
        }
    }

    fn stream(
        &mut self,
        mut input: impl Read,
        mut output: impl Write,
        size: u64,
    ) -> Result<(), CoreError> {
        let mut read = 0;
        loop {
            self.check()?;
            let n = input.read(&mut self.buffer).map_err(io_error)?;
            if n == 0 {
                break;
            }
            read += n as u64;
            if read > size {
                return Err(io_error("ZIP size mismatch"));
            }
            output.write_all(&self.buffer[..n]).map_err(io_error)?;
            let p = &mut self.task.progress;
            p.bytes_transferred += n as u64;
            if self.last.elapsed().as_millis() >= 90 {
                p.speed = p.bytes_transferred as f64 / self.started.elapsed().as_secs_f64();
                (self.emit)(self.task);
                self.last = Instant::now();
            }
        }
        if read != size {
            return Err(io_error("ZIP size mismatch"));
        }
        Ok(())
    }

    fn compress(
        &mut self,
        output: &Path,
        sources: &[String],
        engine: &ArchiveEngine,
        seven: bool,
        password: Option<&str>,
    ) -> Result<(), CoreError> {
        let mut paths = Vec::new();
        let mut pending = Vec::new();
        let mut names = HashSet::new();
        for path in sources.iter().rev() {
            let src = PathBuf::from(path);
            let name = src
                .file_name()
                .and_then(|name| name.to_str())
                .ok_or_else(|| invalid(path))?
                .to_owned();
            pending.push((src, name));
        }
        while let Some((path, name)) = pending.pop() {
            self.check()?;
            checked_name(&name)?;
            if (seven || password.is_some()) && name.contains(char::is_control) {
                return Err(invalid("7zz cannot safely list control characters"));
            }
            if !names.insert(name.to_lowercase()) {
                return Err(invalid(&name));
            }
            let meta = fs::symlink_metadata(&path).map_err(io_error)?;
            if meta.is_dir() {
                for item in fs::read_dir(&path).map_err(io_error)? {
                    let item = item.map_err(io_error)?;
                    let child = item.file_name().into_string().map_err(|_| invalid(&name))?;
                    pending.push((item.path(), format!("{name}/{child}")));
                }
            } else if meta.is_file() {
                self.task.progress.total_bytes =
                    self.task.progress.total_bytes.saturating_add(meta.len());
            } else {
                return Err(CoreError::UnsupportedCapability { cap: name });
            }
            paths.push((path, name, meta));
        }
        self.task.progress.total_files = paths.len() as u32;
        if !seven
            && password.is_some_and(|p| p.len() > 99 || !p.bytes().all(|c| (32..=126).contains(&c)))
        {
            return Err(io_error(
                "ZIP passwords require 1–99 printable ASCII characters",
            ));
        }
        if seven || password.is_some() {
            let base = Path::new(&sources[0])
                .parent()
                .ok_or_else(|| invalid("source"))?;
            let mut cmd = engine.command("a")?;
            cmd.current_dir(base).args([
                "-snl",
                "-sae",
                "-sse",
                "-bsp1",
                "-mmt=4",
                if seven { "-t7z" } else { "-tzip" },
            ]);
            if password.is_some() {
                cmd.args(["-p", if seven { "-mhe=on" } else { "-mem=AES256" }]);
            }
            // Prefix every argument so @list files and switches remain literal.
            cmd.arg("--").arg(output);
            for src in sources {
                let path = Path::new(src);
                if path.parent() != Some(base) {
                    return Err(invalid("Choose items from the same directory"));
                }
                let leaf = path.file_name().ok_or_else(|| invalid(src))?;
                cmd.arg(Path::new(".").join(leaf));
            }
            engine.run_command(&mut cmd, password, true, self.token, |buf| {
                for chunk in buf.split(|b| !b.is_ascii_digit() && *b != b'%') {
                    if let Some(pct) = chunk
                        .strip_suffix(b"%")
                        .and_then(|v| std::str::from_utf8(v).ok())
                        .and_then(|v| v.parse::<u64>().ok())
                        .filter(|v| *v < 100)
                    {
                        let p = &mut self.task.progress;
                        p.bytes_transferred = p
                            .bytes_transferred
                            .max(p.total_bytes.saturating_mul(pct) / 100);
                        if self.last.elapsed().as_millis() >= 90 {
                            (self.emit)(self.task);
                            self.last = Instant::now();
                        }
                    }
                }
                Ok(())
            })?;
            File::open(output)
                .map_err(io_error)?
                .sync_all()
                .map_err(io_error)?;
            self.task.progress.current_file_index = self.task.progress.total_files;
            self.task.progress.bytes_transferred = self.task.progress.total_bytes;
            return Ok(());
        }
        let mut writer = ZipWriter::new(File::create_new(output).map_err(io_error)?);
        for (index, (path, name, meta)) in paths.into_iter().enumerate() {
            self.check()?;
            self.task.progress.current_file_index = index as u32 + 1;
            self.task.progress.current_file.clone_from(&name);
            let options = SimpleFileOptions::default().large_file(meta.len() >= u32::MAX as u64);
            if meta.is_dir() {
                writer.add_directory(name, options).map_err(io_error)?;
            } else {
                let file = File::options()
                    .read(true)
                    .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                    .open(path)
                    .map_err(io_error)?;
                writer.start_file(name, options).map_err(io_error)?;
                self.stream(file, &mut writer, meta.len())?;
            }
        }
        writer
            .finish()
            .map_err(io_error)?
            .sync_all()
            .map_err(io_error)
    }

    fn extract_external(
        &mut self,
        engine: &ArchiveEngine,
        index: &seven::Index,
        output: &Path,
        source: &str,
    ) -> Result<(), CoreError> {
        let (file, key) = parse_zip_virtual_path(source);
        let prefix = if key.is_empty() {
            String::new()
        } else {
            format!("{}/", checked_name(&key)?)
        };
        let selected: Vec<_> = index
            .members
            .iter()
            .filter(|m| m.name == key || m.name.starts_with(&prefix))
            .collect();
        let single = selected.iter().any(|m| m.name == key && !m.dir);
        if (!key.is_empty() && selected.is_empty()) || (single && selected.len() != 1) {
            return Err(invalid(source));
        }
        let size = selected
            .iter()
            .try_fold(0u64, |total, m| total.checked_add(m.size))
            .ok_or_else(|| invalid(source))?;
        check_space(output, source, size)?;
        self.task.progress.total_bytes = size;
        self.task.progress.total_files = selected.len() as u32;
        if !single {
            fs::create_dir(output).map_err(io_error)?;
        }
        for (i, item) in selected.into_iter().enumerate() {
            self.check()?;
            self.task.progress.current_file_index = i as u32 + 1;
            self.task.progress.current_file.clone_from(&item.name);
            let dest = if item.name == key {
                output.to_owned()
            } else {
                output.join(
                    item.name
                        .strip_prefix(&prefix)
                        .ok_or_else(|| invalid(&item.name))?,
                )
            };
            if item.dir {
                fs::create_dir_all(dest).map_err(io_error)?;
                continue;
            }
            fs::create_dir_all(dest.parent().ok_or_else(|| invalid(source))?).map_err(io_error)?;
            let mut target = File::create_new(dest).map_err(io_error)?;
            engine.stream(&file, index, item, self.token, |block| {
                target.write_all(block).map_err(io_error)?;
                let progress = &mut self.task.progress;
                progress.bytes_transferred += block.len() as u64;
                if self.last.elapsed().as_millis() >= 90 {
                    progress.speed =
                        progress.bytes_transferred as f64 / self.started.elapsed().as_secs_f64();
                    (self.emit)(self.task);
                    self.last = Instant::now();
                }
                Ok(())
            })?;
            if single {
                target.sync_all().map_err(io_error)?;
            }
        }
        index.check(&file)
    }

    fn extract(&mut self, output: &Path, source: &str) -> Result<(), CoreError> {
        // For a Finder promise, extract exactly the selected member or subtree.
        // A directory need not have its own entry in the ZIP central directory.
        let (zip, key) = parse_zip_virtual_path(source);
        let mut archive = open(&zip)?;
        let prefix = if key.is_empty() {
            String::new()
        } else {
            format!("{}/", checked_name(&key)?)
        };
        let mut selected = Vec::new();
        let mut single_file = false;
        let mut size = 0u64;
        for index in 0..archive.len() {
            self.check()?;
            let member = archive.by_index_raw(index).map_err(io_error)?;
            let full = checked_name(member.name())?;
            if full != key && !full.starts_with(&prefix) {
                continue;
            }
            if member.is_symlink() {
                return Err(invalid(member.name()));
            }
            if full == key && !member.is_dir() {
                single_file = true;
            }
            selected.push(index);
            size = size
                .checked_add(member.size())
                .ok_or_else(|| invalid(source))?;
        }
        if !key.is_empty() && selected.is_empty() {
            return Err(CoreError::NotFound {
                path: source.into(),
            });
        }
        if single_file && selected.len() != 1 {
            return Err(invalid(source));
        }
        self.task.progress.total_bytes = size;
        self.task.progress.total_files = selected.len() as u32;
        if !single_file {
            fs::create_dir(output).map_err(io_error)?;
        }
        check_space(output, source, size)?;
        for (position, index) in selected.into_iter().enumerate() {
            self.check()?;
            let mut member = archive.by_index(index).map_err(io_error)?;
            let name = checked_name(member.name())?;
            let path = if name == key {
                output.to_owned()
            } else {
                output.join(name.strip_prefix(&prefix).ok_or_else(|| invalid(name))?)
            };
            self.task.progress.current_file_index = position as u32 + 1;
            self.task.progress.current_file = name.to_owned();
            if member.is_dir() {
                fs::create_dir_all(path).map_err(io_error)?;
            } else {
                fs::create_dir_all(path.parent().ok_or_else(|| invalid(name))?)
                    .map_err(io_error)?;
                let file = File::create_new(&path).map_err(io_error)?;
                let len = member.size();
                self.stream(&mut member, &file, len)?;
                if single_file {
                    file.sync_all().map_err(io_error)?;
                }
            }
        }
        Ok(())
    }
}

fn check_space(output: &Path, source: &str, size: u64) -> Result<(), CoreError> {
    let folder = File::open(output.parent().ok_or_else(|| invalid(source))?).map_err(io_error)?;
    let mut stats = std::mem::MaybeUninit::<libc::statvfs>::uninit();
    // SAFETY: the descriptor stays open and fstatvfs initializes stats
    // on success. Check before writing any potentially large members.
    if unsafe { libc::fstatvfs(folder.as_raw_fd(), stats.as_mut_ptr()) } == 0 {
        let stats = unsafe { stats.assume_init() };
        let available = u128::from(stats.f_bavail) * u128::from(stats.f_frsize);
        if u128::from(size) > available {
            return Err(CoreError::FileTooLarge {
                max_bytes: available as u64,
            });
        }
    }
    Ok(())
}

pub fn run(
    task: &mut FileTaskSnapshot,
    name: Option<&str>,
    token: &CancellationToken,
    emit: impl FnMut(&FileTaskSnapshot),
) -> Result<(), CoreError> {
    ArchiveEngine::default().run(task, name, None, token, emit)
}

impl ArchiveEngine {
    pub fn run(
        &self,
        task: &mut FileTaskSnapshot,
        name: Option<&str>,
        password: Option<&str>,
        token: &CancellationToken,
        mut emit: impl FnMut(&FileTaskSnapshot),
    ) -> Result<(), CoreError> {
        let sources = task.source_paths.clone();
        let parent = task
            .target_path
            .as_deref()
            .map(Path::new)
            .filter(|p| p.is_absolute() && p.is_dir())
            .ok_or_else(|| invalid("destination"))?
            .to_owned();
        let first = sources.first().ok_or_else(|| invalid("source"))?;
        let is_export = fm_model::is_zip_virtual_path(first);
        let output_name = if is_export {
            if sources.len() != 1 || parse_zip_virtual_path(first).1.is_empty() {
                return Err(invalid(first));
            }
            name.filter(|value| valid_leaf(value))
                .ok_or_else(|| invalid(first))?
                .to_owned()
        } else if let Some(name) = name {
            if !valid_leaf(name)
                || ![".zip", ".7z"]
                    .iter()
                    .any(|ext| name.to_ascii_lowercase().ends_with(ext))
            {
                return Err(invalid(name));
            }
            let dir = parent.canonicalize().map_err(io_error)?;
            for item in &sources {
                let src = Path::new(item);
                if src.is_dir() && dir.starts_with(src.canonicalize().map_err(io_error)?) {
                    return Err(io_error("Archive destination is inside a selected folder"));
                }
            }
            name.to_owned()
        } else {
            if sources.len() != 1 {
                return Err(invalid("expected one archive"));
            }
            Path::new(first)
                .file_stem()
                .and_then(|s| s.to_str())
                .filter(|s| valid_leaf(s))
                .ok_or_else(|| invalid(first))?
                .to_owned()
        };
        // Finder promises require the exact name. A new archive can take
        // a localized copy suffix, without ever overwriting a previous result.
        let occupied = parent.join(&output_name).symlink_metadata().is_ok();
        let output_name = if occupied && !is_export && name.is_some() {
            let word = fm_transfer::local::duplicate_word();
            let (stem, suffix) = output_name.split_at(output_name.rfind('.').unwrap());
            (1..=1000)
                .map(|n| fm_transfer::local::numbered_name(stem, suffix, Some(&word), n))
                .find(|leaf| {
                    let candidate = parent.join(leaf);
                    !candidate.try_exists().unwrap_or(true) && !candidate.is_symlink()
                })
                .ok_or_else(|| io_error("No free archive name"))?
        } else if name.is_none() && occupied {
            (2..=1000)
                .map(|i| format!("{output_name} {i}"))
                .find(|leaf| {
                    !parent.join(leaf).try_exists().unwrap_or(true)
                        && !parent.join(leaf).is_symlink()
                })
                .ok_or_else(|| io_error("No free extraction directory"))?
        } else {
            output_name
        };
        let target = parent.join(&output_name);
        if target.try_exists().map_err(io_error)? || target.is_symlink() {
            return Err(io_error(format!("Already exists: {}", target.display())));
        }
        let stage = tempfile::Builder::new()
            .prefix(".fileman-")
            .tempdir_in(&parent)
            .map_err(io_error)?;
        let pending = stage.path().join("payload");
        let now = Instant::now();
        let mut progress = Progress {
            task,
            token,
            emit: &mut emit,
            started: now,
            last: now,
            buffer: vec![0; 256 * 1024],
        };
        if name.is_some() && !is_export {
            progress.compress(
                &pending,
                &sources,
                self,
                output_name.to_ascii_lowercase().ends_with(".7z"),
                password,
            )?;
        } else if let Some(index) = self.index(&parse_zip_virtual_path(first).0, None, token)? {
            progress.extract_external(self, &index, &pending, first)?;
        } else {
            progress.extract(&pending, first)?;
        }
        progress.check()?;
        exclusive_rename(&pending, &target).map_err(io_error)?;
        task.progress.current_file = output_name;
        task.progress.item_results.push(FileOperationItemResult {
            source_path: first.clone(),
            target_path: Some(target.to_string_lossy().into_owned()),
            status: "completed".into(),
            error: None,
            bytes_processed: Some(task.progress.bytes_transferred),
        });
        Ok(())
    }
}
