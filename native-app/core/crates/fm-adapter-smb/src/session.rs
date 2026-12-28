//! Runtime-loaded libsmb2 7. Each blocking job owns its context and handles.
//! In particular a copy on one share must be able to read and write concurrently.
use crate::SmbEndpoint;
use async_trait::async_trait;
use fm_adapter::{remote_child, remote_entry, Input, Output, Remote};
use fm_model::{CoreError, FileEntry, FileKind};
use libloading::Library;
use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::path::Path;
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::runtime::Handle;

type Result<T> = std::result::Result<T, CoreError>;
type Ptr = *mut c_void;
type Str = *const c_char;
const CHUNK: u32 = 256 * 1024;

// libsmb2.h: smb2_stat_64, smb2dirent (64-bit macOS, libsmb2 7.0.0).
#[repr(C)]
#[derive(Default)]
struct Stat {
    kind: u32,
    nlink: u32,
    inode: u64,
    size: u64,
    atime: [u64; 2],
    mtime: [u64; 2],
    ctime: [u64; 2],
    btime: [u64; 2],
    attributes: u32,
    reparse_tag: u32,
}
#[repr(C)]
struct Dirent {
    name: Str,
    stat: Stat,
}
impl Stat {
    fn entry(&self, path: String) -> FileEntry {
        let kind = match self.kind {
            _ if self.attributes & 0x400 != 0 => FileKind::Symlink,
            0 => FileKind::File,
            1 => FileKind::Dir,
            _ => FileKind::Symlink,
        };
        remote_entry(path, kind, self.size, self.mtime[0] as i64, None)
    }
}

// Resolve the complete ABI before the first request. Function pointers never
// outlive their owning Library, even if the calling async task is cancelled.
macro_rules! bindings {
    ($($name:ident: fn($($arg:ty),*) $(-> $ret:ty)?;)+) => {
        struct Api {
            _library: Library,
            $($name: unsafe extern "C" fn($($arg),*) $(-> $ret)?,)+
        }
        impl Api {
            unsafe fn load(path: &Path) -> Result<Self> {
                let lib = Library::new(path).map_err(failure)?;
                Ok(Self {
                    $($name: *lib.get(concat!("smb2_",stringify!($name),"\0").as_bytes()).map_err(failure)?,)+
                    _library: lib,
                })
            }
        }
    };
}
bindings! {
    init_context: fn() -> Ptr;
    destroy_context: fn(Ptr);
    set_timeout: fn(Ptr,c_int);
    set_security_mode: fn(Ptr,u16);
    set_sign: fn(Ptr,c_int);
    set_user: fn(Ptr,Str);
    set_domain: fn(Ptr,Str);
    set_password: fn(Ptr,Str);
    connect_share: fn(Ptr,Str,Str,Str) -> c_int;
    disconnect_share: fn(Ptr) -> c_int;
    get_error: fn(Ptr) -> Str;
    stat: fn(Ptr,Str,*mut Stat) -> c_int;
    opendir: fn(Ptr,Str) -> Ptr;
    readdir: fn(Ptr,Ptr) -> *const Dirent;
    closedir: fn(Ptr,Ptr);
    open: fn(Ptr,Str,c_int) -> Ptr;
    close: fn(Ptr,Ptr) -> c_int;
    get_max_read_size: fn(Ptr) -> u32;
    get_max_write_size: fn(Ptr) -> u32;
    read: fn(Ptr,Ptr,*mut u8,u32) -> c_int;
    write: fn(Ptr,Ptr,*const u8,u32) -> c_int;
    fsync: fn(Ptr,Ptr) -> c_int;
    mkdir: fn(Ptr,Str) -> c_int;
    rename: fn(Ptr,Str,Str) -> c_int;
    unlink: fn(Ptr,Str) -> c_int;
    rmdir: fn(Ptr,Str) -> c_int;
}

fn failure(detail: impl std::fmt::Display) -> CoreError {
    CoreError::Protocol {
        detail: format!("SMB: {detail}"),
    }
}
fn string(s: &str) -> Result<CString> {
    CString::new(s).map_err(|_| failure("Invalid string"))
}
pub fn server(host: &str, port: u16) -> Result<String> {
    let host = host
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(host);
    if port == 0
        || host.is_empty()
        || host.contains(['/', '\\', '@', '[', ']', '\0'])
        || host.contains(char::is_whitespace)
    {
        return Err(failure("Invalid host or port"));
    }
    if host.contains(':') {
        let ip = host
            .parse::<std::net::Ipv6Addr>()
            .map_err(|_| failure("Invalid host"))?;
        return Ok(format!("[{ip}]:{port}"));
    }
    Ok(format!("{host}:{port}"))
}
fn valid_component(name: &str) -> bool {
    !name.is_empty()
        && !name.ends_with([' ', '.'])
        && !name.contains(['/', '\\', ':', '*', '?', '"', '<', '>', '|'])
        && !name.contains(char::is_control)
}
fn smb_path(path: &str) -> Result<CString> {
    let relative = path
        .strip_prefix('/')
        .ok_or_else(|| failure("Invalid path"))?;
    if !relative.is_empty() && !relative.split('/').all(valid_component) {
        return Err(failure("Invalid SMB path component"));
    }
    string(relative)
}

struct Connection<'a> {
    api: &'a Api,
    ctx: Ptr,
    connected: bool,
}
impl Drop for Connection<'_> {
    fn drop(&mut self) {
        unsafe {
            if self.connected {
                (self.api.disconnect_share)(self.ctx);
            }
            (self.api.destroy_context)(self.ctx);
        }
    }
}
impl<'a> Connection<'a> {
    fn connect(api: &'a Api, target: &SmbEndpoint) -> Result<Self> {
        let host = string(&target.server)?;
        let share = string(&target.share)?;
        let user = string(&target.user)?;
        let password = string(&target.password)?;
        let domain = string(&target.domain)?;
        unsafe {
            let ctx = (api.init_context)();
            if ctx.is_null() {
                return Err(failure("Cannot create client"));
            }
            let mut conn = Self {
                api,
                ctx,
                connected: false,
            };
            (api.set_timeout)(ctx, 12);
            (api.set_security_mode)(ctx, 1); // SMB2_NEGOTIATE_SIGNING_ENABLED
            (api.set_sign)(ctx, i32::from(!target.user.is_empty()));
            (api.set_user)(ctx, user.as_ptr());
            (api.set_domain)(ctx, domain.as_ptr());
            // libsmb2 encodes a null password as anonymous. An empty C string
            // instead requests authentication with a zero-length password.
            (api.set_password)(
                ctx,
                if target.user.is_empty() {
                    std::ptr::null()
                } else {
                    password.as_ptr()
                },
            );
            // Use the explicit user already set above. Supplying it again can
            // make libsmb2 reload an unrelated password from NTLM_USER_FILE.
            conn.check(
                (api.connect_share)(ctx, host.as_ptr(), share.as_ptr(), std::ptr::null()),
                "connect",
            )?;
            conn.connected = true;
            Ok(conn)
        }
    }
    fn error(&self, operation: &str) -> CoreError {
        let message = unsafe { (self.api.get_error)(self.ctx) };
        if message.is_null() {
            return failure(operation);
        }
        failure(format!(
            "{operation}: {}",
            unsafe { CStr::from_ptr(message) }.to_string_lossy()
        ))
    }
    fn check(&self, rc: c_int, operation: &str) -> Result<()> {
        if rc == 0 {
            Ok(())
        } else {
            Err(self.error(operation))
        }
    }
    fn file(&self, path: &CStr, flags: c_int, work: impl FnOnce(Ptr) -> Result<()>) -> Result<()> {
        let fh = unsafe { (self.api.open)(self.ctx, path.as_ptr(), flags) };
        if fh.is_null() {
            return Err(self.error("open"));
        }
        let result = work(fh);
        let close = unsafe { (self.api.close)(self.ctx, fh) };
        result.and_then(|_| self.check(close, "close"))
    }
    fn entries(&self, dir: Ptr, parent: &str) -> Result<Vec<FileEntry>> {
        let mut entries = Vec::new();
        while let Some(item) = unsafe { (self.api.readdir)(self.ctx, dir).as_ref() } {
            if item.name.is_null() {
                return Err(failure("Missing directory entry"));
            }
            let name = unsafe { CStr::from_ptr(item.name) }
                .to_str()
                .map_err(failure)?;
            if matches!(name, "." | "..") {
                continue;
            }
            if !valid_component(name) {
                return Err(failure("Invalid SMB filename"));
            }
            entries.push(item.stat.entry(remote_child(parent, name)?));
        }
        Ok(entries)
    }
}

pub struct SmbSession {
    api: Arc<Api>,
    endpoint: Arc<SmbEndpoint>,
}
impl SmbSession {
    /// The host supplies an absolute path inside the signed app bundle.
    pub fn new(library: &Path, endpoint: SmbEndpoint) -> Result<Self> {
        if !library.is_absolute()
            || !valid_component(&endpoint.share)
            || endpoint.user.is_empty() != endpoint.password.is_empty()
            || (endpoint.user.is_empty() && !endpoint.domain.is_empty())
        {
            return Err(failure("Invalid share or credentials"));
        }
        let api = unsafe { Api::load(library)? };
        Ok(Self {
            api: Arc::new(api),
            endpoint: Arc::new(endpoint),
        })
    }
    async fn run<T: Send + 'static>(
        &self,
        path: &str,
        work: impl FnOnce(&Connection<'_>, &CStr) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let name = smb_path(path)?;
        let api = self.api.clone();
        let endpoint = self.endpoint.clone();
        tokio::task::spawn_blocking(move || {
            let conn = Connection::connect(&api, &endpoint)?;
            work(&conn, &name)
        })
        .await
        .map_err(failure)?
    }
}

#[async_trait]
impl Remote for SmbSession {
    async fn list(&self, path: &str) -> Result<Vec<FileEntry>> {
        let parent = path.to_owned();
        self.run(path, move |c, p| unsafe {
            let dir = (c.api.opendir)(c.ctx, p.as_ptr());
            if dir.is_null() {
                return Err(c.error("list"));
            }
            let result = c.entries(dir, &parent);
            (c.api.closedir)(c.ctx, dir);
            result
        })
        .await
    }
    async fn stat(&self, path: &str) -> Result<Option<FileEntry>> {
        let full = path.to_owned();
        self.run(path, move |c, p| unsafe {
            let mut stat = Stat::default();
            let rc = (c.api.stat)(c.ctx, p.as_ptr(), &mut stat);
            if rc == -libc::ENOENT {
                return Ok(None);
            }
            c.check(rc, "stat")?;
            Ok(Some(stat.entry(full)))
        })
        .await
    }
    async fn read_into(&self, path: &str, mut sink: Output) -> Result<()> {
        self.run(path, move |c, p| {
            c.file(p, libc::O_RDONLY, |fh| {
                let size = unsafe { (c.api.get_max_read_size)(c.ctx) }.min(CHUNK);
                if size == 0 {
                    return Err(failure("Invalid read size"));
                }
                let mut buf = vec![0; size as usize];
                let rt = Handle::current();
                loop {
                    let n = unsafe { (c.api.read)(c.ctx, fh, buf.as_mut_ptr(), size) };
                    if n < 0 || n as u32 > size {
                        return Err(c.error("read"));
                    }
                    if n == 0 {
                        break;
                    }
                    rt.block_on(sink.write_all(&buf[..n as usize]))
                        .map_err(failure)?;
                }
                rt.block_on(sink.shutdown()).map_err(failure)
            })
        })
        .await
    }
    async fn write_new(&self, path: &str, mut data: Input, length: u64) -> Result<()> {
        self.run(path, move |c, p| {
            let mut created = false;
            let result = c.file(p, libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL, |fh| {
                created = true;
                let size = unsafe { (c.api.get_max_write_size)(c.ctx) }.min(CHUNK);
                if size == 0 {
                    return Err(failure("Invalid write size"));
                }
                let mut buf = vec![0; size as usize];
                let mut remaining = length;
                let rt = Handle::current();
                loop {
                    let n = rt.block_on(data.read(&mut buf)).map_err(failure)?;
                    if n == 0 {
                        break;
                    }
                    remaining = remaining
                        .checked_sub(n as u64)
                        .ok_or_else(|| failure("Input exceeds expected size"))?;
                    let mut block = &buf[..n];
                    while !block.is_empty() {
                        let written =
                            unsafe { (c.api.write)(c.ctx, fh, block.as_ptr(), block.len() as u32) };
                        if written <= 0 || written as usize > block.len() {
                            return Err(c.error("write"));
                        }
                        block = &block[written as usize..];
                    }
                }
                if remaining != 0 {
                    return Err(failure("Incomplete upload"));
                }
                c.check(unsafe { (c.api.fsync)(c.ctx, fh) }, "flush")
            });
            if created && result.is_err() {
                unsafe {
                    (c.api.unlink)(c.ctx, p.as_ptr());
                }
            }
            result
        })
        .await
    }
    async fn mkdir(&self, path: &str) -> Result<()> {
        self.run(path, |c, p| {
            c.check(unsafe { (c.api.mkdir)(c.ctx, p.as_ptr()) }, "mkdir")
        })
        .await
    }
    async fn rename(&self, path: &str, dest: &str) -> Result<()> {
        let dest = smb_path(dest)?;
        self.run(path, move |c, p| {
            c.check(
                unsafe { (c.api.rename)(c.ctx, p.as_ptr(), dest.as_ptr()) },
                "rename",
            )
        })
        .await
    }
    async fn remove(&self, path: &str, directory: bool) -> Result<()> {
        self.run(path, move |c, p| {
            let remove = if directory { c.api.rmdir } else { c.api.unlink };
            c.check(unsafe { remove(c.ctx, p.as_ptr()) }, "remove")
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn layout_and_metadata() {
        assert_eq!(std::mem::size_of::<Stat>(), 96);
        assert_eq!(std::mem::size_of::<Dirent>(), 104);
        assert_eq!(std::mem::offset_of!(Stat, mtime), 40);
        let stat = Stat {
            kind: 1,
            attributes: 0x400,
            ..Default::default()
        };
        assert_eq!(stat.entry("/link".into()).kind, FileKind::Symlink);
    }
    #[test]
    fn share_relative_paths() {
        assert_eq!(smb_path("/").unwrap().to_bytes(), b"");
        assert_eq!(smb_path("/照片/a b").unwrap().to_str().unwrap(), "照片/a b");
        for path in [
            "",
            "file",
            "//host",
            "/a/../b",
            "/a\\..\\b",
            "/x:stream",
            "/a/.",
            "/a ",
            "/x*",
        ] {
            assert!(smb_path(path).is_err());
        }
        assert_eq!(server("::1", 445).unwrap(), "[::1]:445");
        assert!(server("smb://server", 445).is_err());
        assert!(server("user@server", 445).is_err());
    }
}
