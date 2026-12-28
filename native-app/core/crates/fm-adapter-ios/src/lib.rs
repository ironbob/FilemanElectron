//! `fm-adapter-ios` — safe Rust wrapper around `libimobiledevice` C-FFI
//! (device discovery, pairing record probe, lockdownd/AFC list + read/write).
//!
//! Loads libimobiledevice and usbmuxd together from a trusted bundle directory.

mod session;
use fm_model::{CoreError, PairingStatus};
pub use session::{IosSession, READ_ONLY};
use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::ptr;

#[repr(C)]
struct IdevicePrivate {
    _private: [u8; 0],
}
#[repr(C)]
struct LockdowndClientPrivate {
    _private: [u8; 0],
}
#[repr(C)]
struct AfcClientPrivate {
    _private: [u8; 0],
}

type IdeviceT = *mut IdevicePrivate;
type LockdowndClientT = *mut LockdowndClientPrivate;
type AfcClientT = *mut AfcClientPrivate;

const AFC_FOPEN_RDONLY: c_int = 0x0000_0001;
const AFC_FOPEN_WRONLY: c_int = 0x0000_0003;
const AFC_READ_CHUNK: usize = 64 * 1024;

// The library handles are kept alive by every connected device and lockdown
// client. Resolve the full ABI before opening any USB session.
use libloading::Library;
use std::{path::Path, sync::Arc};

macro_rules! bindings {
    ($(fn $name:ident($($arg:ident: $ty:ty),* $(,)?) -> $ret:ty;)+) => {
        struct Api {
            _library: Library,
            _mux: Library,
            $($name: unsafe extern "C" fn($($ty),*) -> $ret,)+
            usbmuxd_read_pair_record: unsafe extern "C" fn(*const c_char, *mut *mut c_char, *mut u32) -> c_int,
        }
        impl Api {
            unsafe fn load(path: &Path) -> Result<Self, CoreError> {
                let failure = |error: libloading::Error| CoreError::Protocol {
                    detail: format!("iOS library: {error}"),
                };
                let library = Library::new(path).map_err(failure)?;
                let mux = Library::new(path.with_file_name("libusbmuxd-2.0.7.dylib")).map_err(failure)?;
                Ok(Self {
                    $($name: *library.get(concat!(stringify!($name), "\0").as_bytes()).map_err(failure)?,)+
                    usbmuxd_read_pair_record: *mux.get(b"usbmuxd_read_pair_record\0").map_err(failure)?,
                    _library: library,
                    _mux: mux,
                })
            }
        }
    };
}

bindings! {
    fn idevice_get_device_list(devices: *mut *mut *mut c_char, count: *mut c_int) -> c_int;
    fn idevice_device_list_free(devices: *mut *mut c_char) -> c_int;
    fn idevice_new(device: *mut IdeviceT, udid: *const c_char) -> c_int;
    fn idevice_free(device: IdeviceT) -> c_int;

    fn lockdownd_client_new_with_handshake(
        device: IdeviceT,
        client: *mut LockdowndClientT,
        label: *const c_char,
    ) -> c_int;
    fn lockdownd_client_free(client: LockdowndClientT) -> c_int;

    fn afc_client_start_service(
        device: IdeviceT,
        client: *mut AfcClientT,
        label: *const c_char,
    ) -> c_int;
    fn afc_client_free(client: AfcClientT) -> c_int;
    fn afc_read_directory(
        client: AfcClientT,
        path: *const c_char,
        info: *mut *mut *mut c_char,
    ) -> c_int;
    fn afc_get_file_info(
        client: AfcClientT,
        path: *const c_char,
        info: *mut *mut *mut c_char,
    ) -> c_int;
    fn afc_dictionary_free(info: *mut *mut c_char) -> c_int;
    fn afc_file_open(
        client: AfcClientT,
        filename: *const c_char,
        mode: c_int,
        handle: *mut u64,
    ) -> c_int;
    fn afc_file_close(client: AfcClientT, handle: u64) -> c_int;
    fn afc_file_read(
        client: AfcClientT,
        handle: u64,
        data: *mut c_char,
        length: u32,
        bytes_read: *mut u32,
    ) -> c_int;
    fn afc_file_write(
        client: AfcClientT,
        handle: u64,
        data: *const c_char,
        length: u32,
        bytes_written: *mut u32,
    ) -> c_int;

    fn lockdownd_client_new(device: IdeviceT, client: *mut LockdowndClientT, label: *const c_char) -> c_int;
    fn lockdownd_pair(client: LockdowndClientT, record: *mut c_void) -> c_int;
    fn afc_make_directory(client: AfcClientT, path: *const c_char) -> c_int;
    fn afc_rename_path(client: AfcClientT, from: *const c_char, to: *const c_char) -> c_int;
    fn afc_remove_path(client: AfcClientT, path: *const c_char) -> c_int;
}

#[derive(Clone)]
pub struct IosLibrary(Arc<Api>);

impl IosLibrary {
    /// # Safety
    /// Only load trusted libimobiledevice 1.3 and its adjacent dependencies.
    /// Production callers must use the app's signed Frameworks directory.
    pub unsafe fn load(path: &Path) -> Result<Self, CoreError> {
        if !path.is_absolute() || !path.is_file() {
            return Err(CoreError::ToolMissing {
                tool_name: "libimobiledevice".into(),
            });
        }
        Ok(Self(Arc::new(Api::load(path)?)))
    }
}

fn protocol_err(context: &str, code: c_int) -> CoreError {
    if context.starts_with("afc_") && matches!(code, 10 | 15) {
        return CoreError::PermissionDenied {
            detail: format!("iOS AFC: {context} denied ({code})"),
        };
    }
    CoreError::Protocol {
        detail: format!("{context} failed (code {code})"),
    }
}

fn to_cstring(value: &str) -> Result<CString, CoreError> {
    CString::new(value).map_err(|_| CoreError::Protocol {
        detail: format!("path contains interior NUL: {value:?}"),
    })
}

impl IosLibrary {
    /// Enumerate currently connected iOS device UDIDs via libimobiledevice.
    pub fn device_list(&self) -> Result<Vec<String>, CoreError> {
        let mut raw: *mut *mut c_char = ptr::null_mut();
        let mut count: c_int = 0;
        let rc = unsafe { (self.0.idevice_get_device_list)(&mut raw, &mut count) };
        if rc != 0 {
            return Err(protocol_err("idevice_get_device_list", rc));
        }
        let mut udids = Vec::new();
        if !raw.is_null() {
            for i in 0..count.max(0) as isize {
                let ptr = unsafe { *raw.offset(i) };
                if !ptr.is_null() {
                    let text = unsafe { CStr::from_ptr(ptr) }
                        .to_string_lossy()
                        .into_owned();
                    udids.push(text);
                }
            }
            unsafe {
                (self.0.idevice_device_list_free)(raw);
            }
        }
        Ok(udids)
    }

    /// True when a pairing record exists for `udid` (system usbmuxd store).
    pub fn is_paired(&self, udid: &str) -> bool {
        let Ok(record_id) = to_cstring(udid) else {
            return false;
        };
        let mut data: *mut c_char = ptr::null_mut();
        let mut size: u32 = 0;
        let rc =
            unsafe { (self.0.usbmuxd_read_pair_record)(record_id.as_ptr(), &mut data, &mut size) };
        if rc == 0 && !data.is_null() {
            unsafe { libc::free(data as *mut c_void) };
            true
        } else {
            false
        }
    }

    pub fn pairing_status(&self, udid: &str) -> PairingStatus {
        if self.is_paired(udid) {
            PairingStatus::Paired
        } else {
            PairingStatus::Unpaired
        }
    }
}
/// Owned `idevice_t` handle (freed on drop).
pub struct IosDevice {
    api: Arc<Api>,
    raw: IdeviceT,
    pub udid: String,
}

impl IosLibrary {
    pub fn connect(&self, udid: &str) -> Result<IosDevice, CoreError> {
        if !(16..=64).contains(&udid.len())
            || !udid.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
        {
            return Err(CoreError::Protocol {
                detail: "Invalid iOS device ID".into(),
            });
        }
        let c_udid = to_cstring(udid)?;
        let mut raw: IdeviceT = ptr::null_mut();
        let rc = unsafe { (self.0.idevice_new)(&mut raw, c_udid.as_ptr()) };
        if rc != 0 || raw.is_null() {
            return Err(CoreError::DeviceOffline {
                device_id: udid.to_string(),
            });
        }
        Ok(IosDevice {
            api: self.0.clone(),
            raw,
            udid: udid.to_string(),
        })
    }
}
impl IosDevice {
    /// screenshotr is optional. A missing developer service must not
    /// disable ordinary AFC access or initiate pairing.
    pub fn screenshot(&self) -> Result<Vec<u8>, CoreError> {
        type Start = unsafe extern "C" fn(IdeviceT, *mut *mut c_void, *const c_char) -> c_int;
        type Take = unsafe extern "C" fn(*mut c_void, *mut *mut c_char, *mut u64) -> c_int;
        type Free = unsafe extern "C" fn(*mut c_void) -> c_int;
        let missing = |_| CoreError::UnsupportedCapability {
            cap: "screenshotr".into(),
        };
        // SAFETY: libimobiledevice's screenshotr.h ABI. Resolve all three
        // functions before acquiring the client. The image is malloc-owned.
        unsafe {
            let lib = &self.api._library;
            let start = lib
                .get::<Start>(b"screenshotr_client_start_service\0")
                .map_err(missing)?;
            let take = lib
                .get::<Take>(b"screenshotr_take_screenshot\0")
                .map_err(missing)?;
            let free = lib
                .get::<Free>(b"screenshotr_client_free\0")
                .map_err(missing)?;
            let mut client = ptr::null_mut();
            let rc = start(self.raw, &mut client, c"Fileman".as_ptr());
            if rc != 0 || client.is_null() {
                return Err(protocol_err("screenshotr_client_start_service", rc));
            }
            let mut bytes = ptr::null_mut();
            let mut len = 0;
            let rc = take(client, &mut bytes, &mut len);
            free(client);
            let result = if rc != 0 || bytes.is_null() || len == 0 {
                Err(protocol_err("screenshotr_take_screenshot", rc))
            } else if len > 32 * 1024 * 1024 {
                Err(CoreError::FileTooLarge {
                    max_bytes: 32 * 1024 * 1024,
                })
            } else {
                Ok(std::slice::from_raw_parts(bytes.cast::<u8>(), len as usize).to_vec())
            };
            libc::free(bytes.cast());
            result
        }
    }

    /// Trigger the trust prompt only after an explicit Pair action.
    pub fn pair(&self) -> Result<PairingStatus, CoreError> {
        let mut client = ptr::null_mut();
        let rc =
            unsafe { (self.api.lockdownd_client_new)(self.raw, &mut client, c"Fileman".as_ptr()) };
        if rc != 0 || client.is_null() {
            return Err(protocol_err("lockdownd_client_new", rc));
        }
        let session = LockdowndSession {
            api: self.api.clone(),
            raw: client,
        };
        let rc = unsafe { (self.api.lockdownd_pair)(session.raw, ptr::null_mut()) };
        if rc == -19 {
            return Ok(PairingStatus::Pairing);
        }
        if rc != 0 {
            return Err(CoreError::PairingRequired {
                device_id: self.udid.clone(),
            });
        }
        Ok(PairingStatus::Paired)
    }

    /// Lockdown handshake verifies pairing (fails for unpaired / trust denied devices).
    pub fn lockdownd_handshake(&self) -> Result<LockdowndSession, CoreError> {
        if !IosLibrary(self.api.clone()).is_paired(&self.udid) {
            return Err(CoreError::PairingRequired {
                device_id: self.udid.clone(),
            });
        }
        let label = to_cstring("fileman-core")?;
        let mut client: LockdowndClientT = ptr::null_mut();
        let rc = unsafe {
            (self.api.lockdownd_client_new_with_handshake)(self.raw, &mut client, label.as_ptr())
        };
        if rc != 0 || client.is_null() {
            return Err(CoreError::PairingRequired {
                device_id: self.udid.clone(),
            });
        }
        Ok(LockdowndSession {
            api: self.api.clone(),
            raw: client,
        })
    }

    pub fn open_afc(&self) -> Result<AfcClient<'_>, CoreError> {
        if !IosLibrary(self.api.clone()).is_paired(&self.udid) {
            return Err(CoreError::PairingRequired {
                device_id: self.udid.clone(),
            });
        }
        let label = to_cstring("fileman-core")?;
        let mut client: AfcClientT = ptr::null_mut();
        let rc =
            unsafe { (self.api.afc_client_start_service)(self.raw, &mut client, label.as_ptr()) };
        if rc != 0 || client.is_null() {
            return Err(protocol_err("afc_client_start_service", rc));
        }
        Ok(AfcClient {
            raw: client,
            _device: self,
        })
    }
}

impl Drop for IosDevice {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe {
                (self.api.idevice_free)(self.raw);
            }
            self.raw = ptr::null_mut();
        }
    }
}

pub struct LockdowndSession {
    api: Arc<Api>,
    raw: LockdowndClientT,
}

impl Drop for LockdowndSession {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe {
                (self.api.lockdownd_client_free)(self.raw);
            }
            self.raw = ptr::null_mut();
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AfcFileInfo {
    pub name: String,
    pub is_directory: bool,
    pub is_symlink: bool,
    pub size: u64,
    pub mtime: Option<u64>,
}

pub struct AfcClient<'a> {
    raw: AfcClientT,
    _device: &'a IosDevice,
}

impl Drop for AfcClient<'_> {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe {
                (self._device.api.afc_client_free)(self.raw);
            }
            self.raw = ptr::null_mut();
        }
    }
}

impl AfcClient<'_> {
    pub fn list_directory(&self, path: &str) -> Result<Vec<String>, CoreError> {
        let c_path = to_cstring(path)?;
        let mut info: *mut *mut c_char = ptr::null_mut();
        let rc =
            unsafe { (self._device.api.afc_read_directory)(self.raw, c_path.as_ptr(), &mut info) };
        if rc != 0 {
            return Err(protocol_err("afc_read_directory", rc));
        }
        let names = unsafe { collect_c_string_list(info) };
        unsafe {
            (self._device.api.afc_dictionary_free)(info);
        }
        Ok(names
            .into_iter()
            .filter(|name| name != "." && name != "..")
            .collect())
    }

    pub fn stat(&self, path: &str) -> Result<AfcFileInfo, CoreError> {
        let c_path = to_cstring(path)?;
        let mut info: *mut *mut c_char = ptr::null_mut();
        let rc =
            unsafe { (self._device.api.afc_get_file_info)(self.raw, c_path.as_ptr(), &mut info) };
        if rc == 8 {
            return Err(CoreError::NotFound { path: path.into() });
        }
        if rc != 0 {
            return Err(protocol_err("afc_get_file_info", rc));
        }
        let pairs = unsafe { collect_c_string_list(info) };
        unsafe {
            (self._device.api.afc_dictionary_free)(info);
        }
        let info = parse_afc_file_info(&pairs, path)?;
        Ok(info)
    }

    pub fn mkdir(&self, path: &str) -> Result<(), CoreError> {
        let path = to_cstring(path)?;
        let rc = unsafe { (self._device.api.afc_make_directory)(self.raw, path.as_ptr()) };
        if rc != 0 {
            return Err(protocol_err("afc_make_directory", rc));
        }
        Ok(())
    }

    pub fn rename(&self, from: &str, to: &str) -> Result<(), CoreError> {
        let (from, to) = (to_cstring(from)?, to_cstring(to)?);
        let rc =
            unsafe { (self._device.api.afc_rename_path)(self.raw, from.as_ptr(), to.as_ptr()) };
        if rc != 0 {
            return Err(protocol_err("afc_rename_path", rc));
        }
        Ok(())
    }

    pub fn remove(&self, path: &str) -> Result<(), CoreError> {
        let path = to_cstring(path)?;
        let rc = unsafe { (self._device.api.afc_remove_path)(self.raw, path.as_ptr()) };
        if rc != 0 {
            return Err(protocol_err("afc_remove_path", rc));
        }
        Ok(())
    }

    fn with_file<T>(
        &self,
        path: &str,
        mode: c_int,
        use_file: impl FnOnce(u64) -> Result<T, CoreError>,
    ) -> Result<T, CoreError> {
        let path = to_cstring(path)?;
        let mut handle = 0;
        let rc =
            unsafe { (self._device.api.afc_file_open)(self.raw, path.as_ptr(), mode, &mut handle) };
        if rc != 0 {
            return Err(protocol_err("afc_file_open", rc));
        }
        let result = use_file(handle);
        let rc = unsafe { (self._device.api.afc_file_close)(self.raw, handle) };
        if rc != 0 && result.is_ok() {
            return Err(protocol_err("afc_file_close", rc));
        }
        result
    }

    pub fn read_chunks(
        &self,
        path: &str,
        mut sink: impl FnMut(&[u8]) -> Result<(), CoreError>,
    ) -> Result<(), CoreError> {
        self.with_file(path, AFC_FOPEN_RDONLY, |handle| {
            let mut buf = vec![0u8; AFC_READ_CHUNK];
            loop {
                let mut read = 0;
                let rc = unsafe {
                    (self._device.api.afc_file_read)(
                        self.raw,
                        handle,
                        buf.as_mut_ptr().cast(),
                        buf.len() as u32,
                        &mut read,
                    )
                };
                if rc != 0 && rc != 14 {
                    return Err(protocol_err("afc_file_read", rc));
                }
                if read == 0 {
                    return Ok(());
                }
                let chunk = buf
                    .get(..read as usize)
                    .ok_or_else(|| protocol_err("afc_file_read length", rc))?;
                sink(chunk)?;
                if rc == 14 {
                    return Ok(());
                }
            }
        })
    }

    pub fn write_chunks(
        &self,
        path: &str,
        mut source: impl FnMut(&mut [u8]) -> Result<usize, CoreError>,
    ) -> Result<(), CoreError> {
        self.with_file(path, AFC_FOPEN_WRONLY, |handle| {
            let mut buf = vec![0u8; AFC_READ_CHUNK];
            loop {
                let n = source(&mut buf)?;
                if n == 0 {
                    return Ok(());
                }
                let mut chunk = buf
                    .get(..n)
                    .ok_or_else(|| protocol_err("AFC input length", -1))?;
                while !chunk.is_empty() {
                    let mut written = 0;
                    let rc = unsafe {
                        (self._device.api.afc_file_write)(
                            self.raw,
                            handle,
                            chunk.as_ptr().cast(),
                            chunk.len() as u32,
                            &mut written,
                        )
                    };
                    if rc != 0 || written == 0 || written as usize > chunk.len() {
                        return Err(protocol_err("afc_file_write", rc));
                    }
                    chunk = &chunk[written as usize..];
                }
            }
        })
    }
}

/// Collect a NULL-terminated C string list (afc dictionary/list layout).
unsafe fn collect_c_string_list(mut ptr: *mut *mut c_char) -> Vec<String> {
    let mut items = Vec::new();
    if ptr.is_null() {
        return items;
    }
    while !(*ptr).is_null() {
        let text = CStr::from_ptr(*ptr).to_string_lossy().into_owned();
        items.push(text);
        ptr = ptr.add(1);
    }
    items
}

/// Parse AFC `afc_get_file_info` alternating key/value C strings.
pub fn parse_afc_file_info(
    pairs: &[String],
    fallback_name: &str,
) -> Result<AfcFileInfo, CoreError> {
    if !pairs.len().is_multiple_of(2) {
        return Err(CoreError::Protocol {
            detail: "afc file info dictionary has odd element count".into(),
        });
    }
    let mut name = fallback_name
        .rsplit('/')
        .find(|s| !s.is_empty())
        .unwrap_or(fallback_name)
        .to_string();
    let mut is_directory = false;
    let mut is_symlink = false;
    let mut size = None;
    let mut has_type = false;
    let invalid = || CoreError::Protocol {
        detail: "Invalid AFC metadata".into(),
    };
    let mut mtime = None;
    let mut index = 0;
    while index + 1 < pairs.len() {
        let key = pairs[index].as_str();
        let value = pairs[index + 1].as_str();
        match key {
            "st_size" => size = Some(value.parse::<u64>().map_err(|_| invalid())?),
            "st_mtime" => {
                let raw = value.parse::<u64>().map_err(|_| invalid())?;
                // AFC normally returns nanoseconds, older servers return seconds.
                mtime = Some(if raw >= 1_000_000_000_000 {
                    raw / 1_000_000_000
                } else {
                    raw
                });
            }
            "st_ifmt" => {
                if has_type || !matches!(value, "S_IFREG" | "S_IFDIR" | "S_IFLNK") {
                    return Err(invalid());
                }
                has_type = true;
                is_directory = value == "S_IFDIR";
                is_symlink = value == "S_IFLNK";
            }
            "st_nlink" => {}
            _ => {}
        }
        if key == "st_name" || key == "name" {
            name = value.to_string();
        }
        index += 2;
    }
    if !has_type || (size.is_none() && !is_directory && !is_symlink) {
        return Err(invalid());
    }
    let size = size.unwrap_or_default();
    Ok(AfcFileInfo {
        name,
        is_directory,
        is_symlink,
        size,
        mtime,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn afc_dictionary_parser() {
        let pairs: Vec<String> = [
            "st_ifmt",
            "S_IFREG",
            "st_size",
            "1048576",
            "st_mtime",
            "1797990000",
            "st_nlink",
            "1",
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        let info = parse_afc_file_info(&pairs, "/DCIM/photo.heic").unwrap();
        assert_eq!(info.name, "photo.heic");
        assert!(!info.is_directory);
        assert!(!info.is_symlink);
        assert_eq!(info.size, 1_048_576);
        assert_eq!(info.mtime, Some(1_797_990_000));

        let dir_pairs: Vec<String> = ["st_ifmt", "S_IFDIR", "st_size", "0"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        let dir = parse_afc_file_info(&dir_pairs, "/DCIM").unwrap();
        assert!(dir.is_directory);
        assert_eq!(dir.name, "DCIM");

        let link_pairs: Vec<String> = ["st_ifmt", "S_IFLNK"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        assert!(
            parse_afc_file_info(&link_pairs, "/x/link")
                .unwrap()
                .is_symlink
        );
        assert!(parse_afc_file_info(&pairs[..3], "/x").is_err());
    }

    #[test]
    fn rejects_invalid_size_and_converts_nanosecond_times() {
        let mut fields = [
            "st_ifmt",
            "S_IFREG",
            "st_size",
            "8053063680",
            "st_mtime",
            "1797990000099999999",
        ]
        .map(String::from);
        let item = parse_afc_file_info(&fields, "/video.mov").unwrap();
        assert_eq!(item.mtime, Some(1797990000));
        assert_eq!(item.size, 8053063680);
        fields[3] = "-1".into();
        assert!(parse_afc_file_info(&fields, "/video.mov").is_err());
        assert!(parse_afc_file_info(&fields[..2], "/video.mov").is_err());
        assert!(parse_afc_file_info(&[], "/video.mov").is_err());
    }

    #[test]
    fn c_string_list_parser_stops_at_null() {
        let owned: Vec<CString> = vec![
            CString::new(".").unwrap(),
            CString::new("DCIM").unwrap(),
            CString::new("Download").unwrap(),
        ];
        let mut ptrs: Vec<*mut c_char> = owned.iter().map(|s| s.as_ptr() as *mut c_char).collect();
        ptrs.push(ptr::null_mut());
        let items = unsafe { collect_c_string_list(ptrs.as_mut_ptr()) };
        assert_eq!(items, vec![".", "DCIM", "Download"]);
    }

    #[test]
    fn missing_library_is_explicit() {
        let result = unsafe { IosLibrary::load(Path::new("/nonexistent/libimobiledevice.dylib")) };
        assert!(matches!(result, Err(CoreError::ToolMissing { .. })));
    }

    #[test]
    fn staged_library_resolves_every_symbol_without_pairing() {
        let Some(path) = std::env::var_os("FILEMAN_TEST_IOS_LIB") else {
            return;
        };
        let lib = unsafe { IosLibrary::load(Path::new(&path)) }.unwrap();
        assert!(matches!(lib.connect(""), Err(CoreError::Protocol { .. })));
        assert!(matches!(
            lib.connect("../not-an-id"),
            Err(CoreError::Protocol { .. })
        ));
    }
}
