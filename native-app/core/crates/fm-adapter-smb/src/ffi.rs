//! Thin safe wrapper over the `libsmb2` dynamic C library (LGPL-2.1).
//! Built only with `--features libsmb2`; links `libsmb2.dylib` from `vendor/libsmb2`.

use crate::SmbEndpoint;
use fm_model::CoreError;
use fm_transfer::CancellationToken;
use std::ffi::{c_char, c_int, CStr, CString};
use std::ptr;

pub const SMB2_SIGNING_ENABLED: c_int = 0x0001;
const SMB2_VERSION_ANY3: c_int = 3;
const STREAM_CHUNK: usize = 256 * 1024;

#[repr(C)]
struct Smb2Context {
    _private: [u8; 0],
}
#[repr(C)]
struct Smb2Fh {
    _private: [u8; 0],
}

type ContextPtr = *mut Smb2Context;
type FhPtr = *mut Smb2Fh;

extern "C" {
    fn smb2_init_context() -> ContextPtr;
    fn smb2_destroy_context(ctx: ContextPtr);
    fn smb2_set_security_mode(ctx: ContextPtr, security_mode: u16);
    fn smb2_set_version(ctx: ContextPtr, version: c_int);
    fn smb2_set_user(ctx: ContextPtr, user: *const c_char);
    fn smb2_set_password(ctx: ContextPtr, password: *const c_char);
    fn smb2_set_domain(ctx: ContextPtr, domain: *const c_char);
    fn smb2_connect_share(
        ctx: ContextPtr,
        server: *const c_char,
        share: *const c_char,
        user: *const c_char,
    ) -> c_int;
    fn smb2_disconnect_share(ctx: ContextPtr) -> c_int;
    fn smb2_open(ctx: ContextPtr, path: *const c_char, flags: c_int) -> FhPtr;
    fn smb2_close(ctx: ContextPtr, fh: FhPtr) -> c_int;
    fn smb2_read(ctx: ContextPtr, fh: FhPtr, buf: *mut u8, count: u32) -> c_int;
    fn smb2_write(ctx: ContextPtr, fh: FhPtr, buf: *const u8, count: u32) -> c_int;
    fn smb2_unlink(ctx: ContextPtr, path: *const c_char) -> c_int;
    fn smb2_get_error(ctx: ContextPtr) -> *const c_char;
    fn smb2_get_dialect(ctx: ContextPtr) -> u16;
}

fn cstring(value: &str) -> Result<CString, CoreError> {
    CString::new(value).map_err(|_| CoreError::Protocol {
        detail: format!("smb string contains NUL: {value:?}"),
    })
}

fn last_error(ctx: ContextPtr, context: &str) -> CoreError {
    let message = if ctx.is_null() {
        "null smb2 context".to_string()
    } else {
        unsafe {
            let ptr = smb2_get_error(ctx);
            if ptr.is_null() {
                "unknown libsmb2 error".to_string()
            } else {
                CStr::from_ptr(ptr).to_string_lossy().into_owned()
            }
        }
    };
    CoreError::Protocol {
        detail: format!("{context}: {message}"),
    }
}

/// Synchronous libsmb2 session. Uses SMB2/3 negotiation and streams fixed-size chunks.
pub struct Smb2Client {
    ctx: ContextPtr,
    connected: bool,
}

impl Smb2Client {
    pub fn connect(endpoint: &SmbEndpoint) -> Result<Self, CoreError> {
        let ctx = unsafe { smb2_init_context() };
        if ctx.is_null() {
            return Err(CoreError::Protocol {
                detail: "smb2_init_context returned null".into(),
            });
        }
        unsafe {
            smb2_set_security_mode(ctx, SMB2_SIGNING_ENABLED as u16);
            smb2_set_version(ctx, SMB2_VERSION_ANY3);
        }
        let server = cstring(&endpoint.server)?;
        let share = cstring(&endpoint.share)?;
        let user = cstring(&endpoint.user)?;
        if !endpoint.user.is_empty() {
            unsafe {
                smb2_set_user(ctx, user.as_ptr());
            }
        }
        if !endpoint.password.is_empty() {
            let password = cstring(&endpoint.password)?;
            unsafe {
                smb2_set_password(ctx, password.as_ptr());
            }
        }
        if !endpoint.domain.is_empty() {
            let domain = cstring(&endpoint.domain)?;
            unsafe {
                smb2_set_domain(ctx, domain.as_ptr());
            }
        }
        let rc = unsafe { smb2_connect_share(ctx, server.as_ptr(), share.as_ptr(), user.as_ptr()) };
        if rc != 0 {
            let err = last_error(ctx, "smb2_connect_share");
            unsafe {
                smb2_destroy_context(ctx);
            }
            return Err(err);
        }
        Ok(Self {
            ctx,
            connected: true,
        })
    }

    /// Negotiated SMB protocol version reported by libsmb2 (e.g. 0x0311).
    pub fn protocol_version(&self) -> u16 {
        unsafe { smb2_get_dialect(self.ctx) }
    }

    fn open(&self, remote_path: &str, flags: c_int) -> Result<FhPtr, CoreError> {
        let path = cstring(remote_path)?;
        let fh = unsafe { smb2_open(self.ctx, path.as_ptr(), flags) };
        if fh.is_null() {
            return Err(last_error(self.ctx, "smb2_open"));
        }
        Ok(fh)
    }

    /// Stream a deterministic synthetic payload of `size` bytes (no whole-file buffer).
    /// On cancellation, closes the handle and unlinks the partial remote file.
    pub fn upload_synthetic(
        &mut self,
        remote_path: &str,
        size: u64,
        cancel: Option<&CancellationToken>,
        mut on_progress: impl FnMut(u64),
    ) -> Result<u64, CoreError> {
        let flags = libc::O_WRONLY | libc::O_CREAT;
        let fh = self.open(remote_path, flags)?;
        let mut buf = vec![0u8; STREAM_CHUNK];
        for (index, byte) in buf.iter_mut().enumerate() {
            *byte = ((index % 251) + 1) as u8;
        }
        let mut written_total = 0u64;
        while written_total < size {
            if cancel.is_some_and(CancellationToken::is_cancelled) {
                unsafe {
                    smb2_close(self.ctx, fh);
                }
                let _ = self.remove_file(remote_path);
                return Err(CoreError::Cancelled);
            }
            let remaining = (size - written_total) as usize;
            let chunk_len = remaining.min(STREAM_CHUNK);
            let mut offset = 0usize;
            while offset < chunk_len {
                let n = unsafe {
                    smb2_write(
                        self.ctx,
                        fh,
                        buf[offset..chunk_len].as_ptr(),
                        (chunk_len - offset) as u32,
                    )
                };
                if n <= 0 {
                    let err = last_error(self.ctx, "smb2_write");
                    unsafe {
                        smb2_close(self.ctx, fh);
                    }
                    return Err(err);
                }
                offset += n as usize;
                written_total += n as u64;
                on_progress(written_total);
            }
        }
        let rc = unsafe { smb2_close(self.ctx, fh) };
        if rc != 0 {
            return Err(last_error(self.ctx, "smb2_close(write)"));
        }
        Ok(written_total)
    }

    /// Stream a remote file to count (fixed chunk buffer). Honors cancellation between chunks.
    pub fn download_count(
        &mut self,
        remote_path: &str,
        cancel: Option<&CancellationToken>,
        mut on_progress: impl FnMut(u64),
    ) -> Result<u64, CoreError> {
        let fh = self.open(remote_path, libc::O_RDONLY)?;
        let mut buf = vec![0u8; STREAM_CHUNK];
        let mut total = 0u64;
        loop {
            if cancel.is_some_and(CancellationToken::is_cancelled) {
                unsafe {
                    smb2_close(self.ctx, fh);
                }
                return Err(CoreError::Cancelled);
            }
            let n = unsafe { smb2_read(self.ctx, fh, buf.as_mut_ptr(), buf.len() as u32) };
            if n < 0 {
                let err = last_error(self.ctx, "smb2_read");
                unsafe {
                    smb2_close(self.ctx, fh);
                }
                return Err(err);
            }
            if n == 0 {
                break;
            }
            total += n as u64;
            on_progress(total);
        }
        let rc = unsafe { smb2_close(self.ctx, fh) };
        if rc != 0 {
            return Err(last_error(self.ctx, "smb2_close(read)"));
        }
        Ok(total)
    }

    pub fn remove_file(&mut self, remote_path: &str) -> Result<(), CoreError> {
        let path = cstring(remote_path)?;
        let rc = unsafe { smb2_unlink(self.ctx, path.as_ptr()) };
        if rc != 0 {
            return Err(last_error(self.ctx, "smb2_unlink"));
        }
        Ok(())
    }
}

impl Drop for Smb2Client {
    fn drop(&mut self) {
        if !self.ctx.is_null() {
            unsafe {
                if self.connected {
                    smb2_disconnect_share(self.ctx);
                }
                smb2_destroy_context(self.ctx);
            }
            self.ctx = ptr::null_mut();
            self.connected = false;
        }
    }
}
