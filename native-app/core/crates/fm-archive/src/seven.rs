//! 7zz is never allowed to choose a destination on disk. Read the listing,
//! validate member names, then stream exactly one member to stdout at a time.
use super::*;
use fm_transfer::CancellationToken;
use std::io::Write;
use std::os::fd::AsRawFd;
use std::os::unix::fs::MetadataExt;
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

const MAX_LIST: usize = 32 * 1024 * 1024;

#[derive(PartialEq, Eq)]
struct Stamp(u64, u64, i64, i64, u64);

fn stamp(file: &str) -> Result<Stamp, CoreError> {
    let meta = fs::symlink_metadata(file).map_err(io_error)?;
    if !meta.is_file() || !Path::new(file).is_absolute() {
        return Err(invalid(file));
    }
    Ok(Stamp(
        meta.dev(),
        meta.ino(),
        meta.ctime(),
        meta.ctime_nsec(),
        meta.len(),
    ))
}

pub(super) struct Member {
    pub name: String,
    pub dir: bool,
    pub size: u64,
    modified: String,
    encrypted: bool,
}
pub(super) struct Index {
    pub members: Vec<Member>,
    pub password: Option<String>,
    stamp: Stamp,
}

impl Index {
    pub fn check(&self, file: &str) -> Result<(), CoreError> {
        if stamp(file)? != self.stamp {
            return Err(io_error("Archive changed"));
        }
        Ok(())
    }

    fn list(&self, path: &str, sort: &SortSpec) -> Result<Vec<FileEntry>, CoreError> {
        let (archive, parent) = parse_zip_virtual_path(path);
        let prefix = if parent.is_empty() {
            String::new()
        } else {
            format!("{}/", checked_name(&parent)?)
        };
        let mut found = parent.is_empty();
        let mut rows = HashMap::new();
        for item in &self.members {
            if item.dir && item.name == parent {
                found = true;
            }
            let Some(rest) = item.name.strip_prefix(&prefix) else {
                continue;
            };
            found = true;
            let (name, nested) = rest
                .split_once('/')
                .map_or((rest, false), |(name, _)| (name, true));
            if nested && rows.contains_key(name) {
                continue;
            }
            let dir = nested || item.dir;
            rows.insert(
                name,
                FileEntry {
                    name: name.to_owned(),
                    path: join_zip_path(&archive, &format!("{prefix}{name}")),
                    kind: if dir { FileKind::Dir } else { FileKind::File },
                    size: if dir { 0 } else { item.size },
                    modified_time: item.modified.clone(),
                    created_time: None,
                    mode: None,
                    file_extension: extension_of(name),
                    symlink_target: None,
                    git_status: None,
                    color_tags: vec![],
                },
            );
        }
        if !found {
            return Err(CoreError::NotFound { path: path.into() });
        }
        let mut result: Vec<_> = rows.into_values().collect();
        sort_entries(&mut result, sort);
        Ok(result)
    }
}

fn parse(bytes: &[u8]) -> Result<Vec<Member>, CoreError> {
    let text = std::str::from_utf8(bytes).map_err(io_error)?;
    let mut members = Vec::new();
    let mut names = HashMap::new();
    for record in text
        .trim_start_matches('\n')
        .strip_prefix("Enter password:\n")
        .unwrap_or(text)
        .split("\n\n")
        .filter(|r| !r.trim().is_empty())
    {
        let mut fields = HashMap::new();
        for line in record.lines() {
            let (k, v) = line
                .split_once(" = ")
                .ok_or_else(|| invalid("malformed 7zz listing"))?;
            if fields.insert(k, v).is_some() {
                return Err(invalid("ambiguous 7zz listing"));
            }
        }
        let field = |key: &str| fields.get(key).copied().unwrap_or("");
        let name = checked_name(field("Path"))?;
        let attrs = field("Attributes");
        let special = attrs
            .split_whitespace()
            .any(|mode| mode.len() >= 10 && mode.starts_with(['l', 'p', 'c', 'b', 's']));
        if name.contains(char::is_control)
            || special
            || !field("Symbolic Link").is_empty()
            || !field("Hard Link").is_empty()
            || field("Anti") == "+"
            || field("Alternate Stream") == "+"
        {
            return Err(invalid(name));
        }
        let dir = field("Folder") == "+"
            || attrs.starts_with('D')
            || attrs
                .split_whitespace()
                .any(|m| m.starts_with('d') && m.len() >= 10);
        let size = field("Size").parse::<u64>().map_err(|_| invalid(name))?;
        if (dir && size != 0) || names.insert(name.to_owned(), dir).is_some() {
            return Err(invalid(name));
        }
        let modified = field("Modified")
            .get(..19)
            .filter(|v| v.as_bytes()[10] == b' ')
            .map(|v| format!("{}Z", v.replace(' ', "T")))
            .unwrap_or_else(|| fm_model::format_unix_timestamp(0));
        members.push(Member {
            name: name.into(),
            dir,
            size,
            modified,
            encrypted: field("Encrypted") == "+",
        });
    }
    for item in &members {
        for (i, _) in item.name.match_indices('/') {
            if names.get(&item.name[..i]) == Some(&false) {
                return Err(invalid(&item.name));
            }
        }
    }
    Ok(members)
}

fn auth() -> CoreError {
    CoreError::AuthRequired {
        device_id: "archive".into(),
    }
}

struct Process(Child);
impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[derive(Default)]
pub struct ArchiveEngine {
    helper: Option<PathBuf>,
    // Keep a small number of unlocked indexes in this core instance only.
    indexes: Mutex<HashMap<String, Arc<Index>>>,
    // A ZIP capability scan visits every record. Reuse the decision for
    // navigation and previews until the file's metadata changes.
    native_zip: Mutex<HashMap<String, Stamp>>,
    stop: CancellationToken,
}
impl ArchiveEngine {
    pub fn new(helper: Option<String>) -> Self {
        Self {
            helper: helper.map(PathBuf::from),
            ..Default::default()
        }
    }
    pub fn shutdown(&self) {
        self.stop.cancel();
        self.indexes.lock().unwrap().clear();
        self.native_zip.lock().unwrap().clear();
    }
    pub(super) fn command(&self, verb: &str) -> Result<Command, CoreError> {
        let tool = self
            .helper
            .as_ref()
            .filter(|p| p.is_absolute() && p.is_file())
            .ok_or_else(|| CoreError::ToolMissing {
                tool_name: "7zz".into(),
            })?;
        let mut cmd = Command::new(tool);
        cmd.arg(verb)
            .arg("-sccUTF-8")
            .arg("-spd")
            .env("TZ", "UTC")
            .env("LANG", "en_US.UTF-8");
        Ok(cmd)
    }
    pub(super) fn run_command(
        &self,
        cmd: &mut Command,
        password: Option<&str>,
        creating: bool,
        token: &CancellationToken,
        mut consume: impl FnMut(&[u8]) -> Result<(), CoreError>,
    ) -> Result<(), CoreError> {
        if self.stop.is_cancelled() || token.is_cancelled() {
            return Err(CoreError::Cancelled);
        }
        if password
            .is_some_and(|p| p.is_empty() || p.len() > 1024 || p.contains(['\n', '\r', '\0']))
        {
            return Err(invalid("invalid archive password"));
        }
        let mut proc = Process(
            cmd.stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .map_err(io_error)?,
        );
        let mut err = proc.0.stderr.take().unwrap();
        let mut out = proc.0.stdout.take().unwrap();
        let mut input = proc.0.stdin.take().unwrap();
        if let Some(key) = password {
            writeln!(input, "{key}").map_err(io_error)?;
            if creating {
                writeln!(input, "{key}").map_err(io_error)?;
            }
        }
        drop(input);
        // Drain stderr concurrently, retaining only a bounded diagnostic prefix.
        let reader = std::thread::spawn(move || {
            let mut first = Vec::new();
            let _ = (&mut err).take(8192).read_to_end(&mut first);
            let _ = io::copy(&mut err, &mut io::sink());
            first
        });
        let started = Instant::now();
        let mut buf = vec![0; 128 * 1024];
        let mut fd = libc::pollfd {
            fd: out.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        let mut prompt = false;
        loop {
            if token.is_cancelled() || self.stop.is_cancelled() {
                return Err(CoreError::Cancelled);
            }
            if started.elapsed() > Duration::from_secs(3600) {
                return Err(io_error("7zz timed out"));
            }
            // SAFETY: out owns the fd and poll is passed a single valid pollfd.
            match unsafe { libc::poll(&mut fd, 1, 40) } {
                -1 => {
                    let e = io::Error::last_os_error();
                    if e.kind() == io::ErrorKind::Interrupted {
                        continue;
                    }
                    return Err(io_error(e));
                }
                0 => continue,
                _ => {}
            }
            let n = out.read(&mut buf).map_err(io_error)?;
            if n == 0 {
                break;
            }
            if !creating && buf[..n].starts_with(b"\nEnter password:") {
                prompt = true;
            }
            consume(&buf[..n])?;
        }
        let status = proc.0.wait().map_err(io_error)?;
        let diagnostics = reader.join().map_err(|_| io_error("7zz output error"))?;
        if !status.success() {
            let reason = String::from_utf8_lossy(&diagnostics).to_ascii_lowercase();
            if !creating
                && (reason.contains("wrong password")
                    || reason.contains("encrypted archive")
                    || (password.is_none() && (prompt || reason.contains("break signaled"))))
            {
                return Err(auth());
            }
            return Err(io_error(format!("7zz failed ({status})")));
        }
        Ok(())
    }

    pub(super) fn index(
        &self,
        file: &str,
        password: Option<&str>,
        token: &CancellationToken,
    ) -> Result<Option<Arc<Index>>, CoreError> {
        let before = stamp(file)?;
        if password.is_none() {
            let mut cache = self.indexes.lock().unwrap();
            if let Some(index) = cache.get(file) {
                if index.stamp == before {
                    return Ok(Some(index.clone()));
                }
                cache.remove(file);
            }
        }
        let ext = Path::new(file)
            .extension()
            .and_then(|x| x.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        if matches!(ext.as_str(), "zip" | "apk" | "hap") && password.is_none() {
            if self.native_zip.lock().unwrap().get(file) == Some(&before) {
                return Ok(None);
            }
            if let Ok(mut zip) = open(file) {
                let mut native = true;
                for n in 0..zip.len() {
                    if token.is_cancelled() || self.stop.is_cancelled() {
                        return Err(CoreError::Cancelled);
                    }
                    let item = zip.by_index_raw(n).map_err(io_error)?;
                    if item.encrypted()
                        || !matches!(
                            item.compression(),
                            zip::CompressionMethod::Stored | zip::CompressionMethod::Deflated
                        )
                    {
                        native = false;
                        break;
                    }
                }
                if native {
                    let mut cache = self.native_zip.lock().unwrap();
                    if cache.len() >= 32 {
                        cache.clear();
                    }
                    cache.insert(file.into(), before);
                    return Ok(None);
                }
            }
        }
        if !matches!(ext.as_str(), "zip" | "7z" | "rar" | "apk" | "hap") {
            return Err(invalid(file));
        }
        let mut cmd = self.command("l")?;
        cmd.args(["-slt", "-ba", "--", file]);
        let mut data = Vec::new();
        self.run_command(&mut cmd, password, false, token, |buf| {
            if data.len() + buf.len() > MAX_LIST {
                return Err(CoreError::FileTooLarge {
                    max_bytes: MAX_LIST as u64,
                });
            }
            data.extend_from_slice(buf);
            Ok(())
        })?;
        let members = parse(&data)?;
        if let Some(item) = members
            .iter()
            .filter(|m| m.encrypted && !m.dir)
            .min_by_key(|m| m.size)
        {
            if password.is_none() {
                return Err(auth());
            }
            // Plaintext headers alone cannot verify a supplied password.
            if !data.starts_with(b"\nEnter password:") {
                let mut test = self.command("t")?;
                test.args(["-bd", "--", file, &item.name]);
                self.run_command(&mut test, password, false, token, |_| Ok(()))?;
            }
        }
        let index = Arc::new(Index {
            members,
            password: password.map(String::from),
            stamp: before,
        });
        index.check(file)?;
        let mut cache = self.indexes.lock().unwrap();
        if cache.len() >= 8 && !cache.contains_key(file) {
            if let Some(evict) = cache.keys().next().cloned() {
                cache.remove(&evict);
            }
        }
        cache.insert(file.to_owned(), index.clone());
        Ok(Some(index))
    }
    pub fn prepare(&self, file: &str, password: Option<&str>) -> Result<(), CoreError> {
        self.index(file, password, &self.stop).map(|_| ())
    }
    pub fn list(&self, path: &str, sort: &SortSpec) -> Result<Vec<FileEntry>, CoreError> {
        let (file, _) = parse_zip_virtual_path(path);
        match self.index(&file, None, &self.stop)? {
            Some(index) => index.list(path, sort),
            None => list(path, sort),
        }
    }
    pub fn stat(&self, path: &str) -> Result<FileEntry, CoreError> {
        let (file, key) = parse_zip_virtual_path(path);
        if key.is_empty() {
            self.prepare(&file, None)?;
            return Ok(root_entry(path, &file));
        }
        self.list(&fm_model::zip_virtual_parent(path), &SortSpec::default())?
            .into_iter()
            .find(|e| e.path == path)
            .ok_or_else(|| CoreError::NotFound { path: path.into() })
    }
    pub(super) fn stream(
        &self,
        file: &str,
        index: &Index,
        item: &Member,
        token: &CancellationToken,
        mut write: impl FnMut(&[u8]) -> Result<(), CoreError>,
    ) -> Result<(), CoreError> {
        index.check(file)?;
        let mut cmd = self.command("x")?;
        cmd.args(["-so", "-bd", "--", file, &item.name]);
        let mut left = item.size;
        self.run_command(&mut cmd, index.password.as_deref(), false, token, |block| {
            left = left
                .checked_sub(block.len() as u64)
                .ok_or_else(|| invalid(&item.name))?;
            write(block)
        })?;
        if left != 0 {
            return Err(invalid(&item.name));
        }
        index.check(file)
    }
    pub fn preview(&self, previews: &Previews, path: &str) -> Result<PreviewFileHandle, CoreError> {
        let (file, key) = parse_zip_virtual_path(path);
        let Some(index) = self.index(&file, None, &self.stop)? else {
            return previews.resolve(path);
        };
        let item = index
            .members
            .iter()
            .find(|m| !m.dir && m.name == key)
            .ok_or_else(|| invalid(&key))?;
        if item.size > MAX_PREVIEW {
            return Err(CoreError::FileTooLarge {
                max_bytes: MAX_PREVIEW,
            });
        }
        let dir = previews.temporary_directory()?;
        let dst = dir
            .path()
            .join(Path::new(&key).file_name().ok_or_else(|| invalid(&key))?);
        let mut output = File::create_new(&dst).map_err(io_error)?;
        self.stream(&file, &index, item, &self.stop, |buf| {
            output.write_all(buf).map_err(io_error)
        })?;
        Ok(previews.retain(dir, &dst, item.size))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_unsafe_and_ambiguous_entries() {
        for name in [
            "../other",
            "/tmp/other",
            "a/b/../c",
            "dir\\file",
            "C:stream",
            "a//b",
            "a\rb",
        ] {
            assert!(parse(format!("Path = {name}\nSize = 1\n").as_bytes()).is_err());
        }
        for bad in [
            "Size = 1\n",
            "Path = a\nSize = 1\nSize = 0\n",
            "Path = a\nSize = -1\n",
            "Path = a\nSize = 2\nAttributes = A lrwxrwxrwx\n",
            "Path = a\nSize = 2\nHard Link = outside\n",
            "Path = a\nSize = 2\nFolder = +\n",
            "Path = a\nSize = 1\n\nPath = a/b\nSize = 0\n",
            "Path = a\nSize = 0\n\nPath = a\nSize = 0\n",
        ] {
            assert!(parse(bad.as_bytes()).is_err(), "{bad}");
        }
    }

    #[test]
    fn prompt_and_names_with_equals() {
        let parsed=parse(b"\nEnter password:\nPath = folder/a = b\nSize = 12\nEncrypted = +\n\nPath = empty\nSize = 0\nAttributes = D drwxr-xr-x\n").unwrap();
        assert_eq!(parsed.len(), 2);
        assert_eq!(parsed[0].name, "folder/a = b");
        assert_eq!(parsed[0].size, 12);
        assert!(parsed[0].encrypted && parsed[1].dir);
    }

    #[test]
    fn cancel_and_shutdown_stop_quiet_child() {
        let engine = ArchiveEngine::default();
        let token = CancellationToken::new();
        let signal = token.clone();
        let worker = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(75));
            signal.cancel();
        });
        let start = Instant::now();
        let result = engine.run_command(
            Command::new("/bin/sleep").arg("10"),
            None,
            false,
            &token,
            |_| Ok(()),
        );
        worker.join().unwrap();
        assert!(matches!(result, Err(CoreError::Cancelled)));
        assert!(start.elapsed() < Duration::from_secs(3));
        engine.shutdown();
        assert!(matches!(
            engine.run_command(
                &mut Command::new("/bin/true"),
                None,
                false,
                &CancellationToken::new(),
                |_| Ok(())
            ),
            Err(CoreError::Cancelled)
        ));
    }
}
