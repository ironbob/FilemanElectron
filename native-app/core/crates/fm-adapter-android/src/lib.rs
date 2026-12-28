//! `fm-adapter-android` — pure Rust ADB client over TCP:5037 (host transport + sync v1 + shell).
//! No dependency on adbkit/Node. Real-device independent: unit tests run against an
//! in-process mock ADB server that implements the wire protocol byte-for-byte.

mod session;
use fm_model::CoreError;
use fm_transfer::CancellationToken;
pub use session::AndroidSession;
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;

pub const ADB_DEFAULT_ADDR: &str = "127.0.0.1:5037";
const SYNC_DATA_MAX: usize = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AdbDeviceState {
    Device,
    Unauthorized,
    Offline,
    Other(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdbDevice {
    pub serial: String,
    pub state: AdbDeviceState,
    pub model: Option<String>,
    pub product: Option<String>,
    pub transport_id: Option<String>,
}

impl AdbDevice {
    pub fn is_authorized(&self) -> bool {
        self.state == AdbDeviceState::Device
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SyncEntry {
    pub name: String,
    pub mode: u32,
    pub size: u32,
    pub mtime: u32,
}

impl SyncEntry {
    pub fn is_dir(&self) -> bool {
        self.mode & 0o170000 == 0o040000
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SyncStat {
    pub mode: u32,
    pub size: u32,
    pub mtime: u32,
}

#[derive(Debug, Clone)]
pub struct AdbClient {
    addr: String,
}

impl Default for AdbClient {
    fn default() -> Self {
        Self::new(ADB_DEFAULT_ADDR)
    }
}

impl AdbClient {
    pub fn new(addr: impl Into<String>) -> Self {
        Self { addr: addr.into() }
    }

    pub fn addr(&self) -> &str {
        &self.addr
    }

    async fn connect(&self) -> Result<TcpStream, CoreError> {
        TcpStream::connect(&self.addr)
            .await
            .map_err(|e| CoreError::Io {
                detail: format!("adb connect {}: {e}", self.addr),
            })
    }

    async fn request(stream: &mut TcpStream, payload: &str) -> Result<(), CoreError> {
        let bytes = payload.as_bytes();
        if bytes.len() > 0xFFFF {
            return Err(CoreError::Protocol {
                detail: "adb request payload exceeds 4-hex length".into(),
            });
        }
        let header = format!("{:04x}", bytes.len());
        stream.write_all(header.as_bytes()).await.map_err(io_err)?;
        stream.write_all(bytes).await.map_err(io_err)?;
        stream.flush().await.map_err(io_err)?;
        Ok(())
    }

    async fn read_status(stream: &mut TcpStream) -> Result<(), CoreError> {
        let mut status = [0u8; 4];
        stream.read_exact(&mut status).await.map_err(io_err)?;
        if &status == b"OKAY" {
            Ok(())
        } else if &status == b"FAIL" {
            let message = read_hex_payload(stream).await?;
            Err(CoreError::Protocol {
                detail: format!("adb FAIL: {message}"),
            })
        } else {
            Err(CoreError::Protocol {
                detail: format!(
                    "unexpected adb status {:?}",
                    String::from_utf8_lossy(&status)
                ),
            })
        }
    }

    async fn host_query(&self, payload: &str) -> Result<String, CoreError> {
        let mut stream = self.connect().await?;
        Self::request(&mut stream, payload).await?;
        Self::read_status(&mut stream).await?;
        read_hex_payload(&mut stream).await
    }

    /// `host:version` → integer ADB server version (e.g. 41).
    pub async fn host_version(&self) -> Result<u32, CoreError> {
        let raw = self.host_query("host:version").await?;
        u32::from_str_radix(raw.trim(), 16).map_err(|e| CoreError::Protocol {
            detail: format!("invalid host:version payload {raw:?}: {e}"),
        })
    }

    /// `host:devices-l` → discovered devices with model/product metadata.
    pub async fn host_devices(&self) -> Result<Vec<AdbDevice>, CoreError> {
        let raw = self.host_query("host:devices-l").await?;
        parse_devices(&raw)
    }

    async fn open_transport(&self, serial: &str) -> Result<TcpStream, CoreError> {
        let mut stream = self.connect().await?;
        Self::request(&mut stream, &format!("host:transport:{serial}")).await?;
        Self::read_status(&mut stream).await?;
        Ok(stream)
    }

    /// Run a shell command and collect stdout/stderr until the device closes the stream.
    pub async fn shell(&self, serial: &str, command: &str) -> Result<Vec<u8>, CoreError> {
        let mut stream = self.open_transport(serial).await?;
        Self::request(&mut stream, &format!("shell:{command}")).await?;
        Self::read_status(&mut stream).await?;
        let mut output = Vec::new();
        stream.read_to_end(&mut output).await.map_err(io_err)?;
        Ok(output)
    }

    /// ADB's exec service preserves binary data without a PTY.
    pub async fn screencap(&self, serial: &str) -> Result<Vec<u8>, CoreError> {
        let mut stream = self.open_transport(serial).await?;
        Self::request(&mut stream, "exec:screencap -p").await?;
        Self::read_status(&mut stream).await?;
        const MAX: u64 = 32 * 1024 * 1024;
        let mut bytes = Vec::new();
        stream
            .take(MAX + 1)
            .read_to_end(&mut bytes)
            .await
            .map_err(io_err)?;
        if bytes.len() as u64 > MAX {
            return Err(CoreError::FileTooLarge { max_bytes: MAX });
        }
        if !bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
            return Err(CoreError::Io {
                detail: "Android screencap failed".into(),
            });
        }
        Ok(bytes)
    }

    /// Only request a snapshot. A missing exit marker means the transport
    /// closed early and must not be mistaken for a complete log.
    pub async fn log_snapshot(&self, serial: &str, lines: u32) -> Result<String, CoreError> {
        let lines = lines.clamp(50, 20_000);
        let mut stream = self.open_transport(serial).await?;
        let command =
            format!(r#"shell:logcat -d -t {lines} -v time; printf '\n__FM_LOG_EXIT__%d' "$?""#);
        Self::request(&mut stream, &command).await?;
        Self::read_status(&mut stream).await?;
        const MAX: u64 = 16 * 1024 * 1024;
        let mut bytes = Vec::new();
        stream
            .take(MAX + 1)
            .read_to_end(&mut bytes)
            .await
            .map_err(io_err)?;
        if bytes.len() as u64 > MAX {
            return Err(CoreError::FileTooLarge { max_bytes: MAX });
        }
        let output = String::from_utf8_lossy(&bytes);
        let text = output
            .trim_end_matches(['\r', '\n'])
            .strip_suffix("\n__FM_LOG_EXIT__0")
            .ok_or_else(|| CoreError::Io {
                detail: "LOG_CAPTURE_FAILED".into(),
            })?;
        Ok(text.to_owned())
    }

    async fn open_sync(&self, serial: &str) -> Result<TcpStream, CoreError> {
        let mut stream = self.open_transport(serial).await?;
        Self::request(&mut stream, "sync:").await?;
        Self::read_status(&mut stream).await?;
        Ok(stream)
    }

    pub async fn sync_stat(&self, serial: &str, remote_path: &str) -> Result<SyncStat, CoreError> {
        let mut stream = self.open_sync(serial).await?;
        let stat = sync_stat_on(&mut stream, remote_path).await?;
        let _ = sync_quit(&mut stream).await;
        Ok(stat)
    }

    pub async fn sync_list(
        &self,
        serial: &str,
        remote_path: &str,
    ) -> Result<Vec<SyncEntry>, CoreError> {
        let mut stream = self.open_sync(serial).await?;
        write_sync_request(&mut stream, b"LIST", remote_path.as_bytes()).await?;
        let mut entries = Vec::new();
        loop {
            let (id, len) = read_sync_header(&mut stream).await?;
            match &id {
                b"DENT" => {
                    // Sync v1 follows DENT directly with mode, size, mtime and namelen.
                    let mode = len;
                    let size = stream.read_u32_le().await.map_err(io_err)?;
                    let mtime = stream.read_u32_le().await.map_err(io_err)?;
                    let name_len = stream.read_u32_le().await.map_err(io_err)? as usize;
                    if name_len > 4096 {
                        return Err(CoreError::Protocol {
                            detail: format!("invalid DENT name length {name_len}"),
                        });
                    }
                    let mut name = vec![0u8; name_len];
                    stream.read_exact(&mut name).await.map_err(io_err)?;
                    entries.push(SyncEntry {
                        name: String::from_utf8(name).map_err(|_| CoreError::Protocol {
                            detail: "Invalid Android filename".into(),
                        })?,
                        mode,
                        size,
                        mtime,
                    });
                }
                b"DONE" => break,
                b"FAIL" => {
                    let message = read_sync_fail(&mut stream, len).await?;
                    return Err(CoreError::Protocol {
                        detail: format!("sync LIST failed: {message}"),
                    });
                }
                other => {
                    return Err(CoreError::Protocol {
                        detail: format!(
                            "unexpected sync response {:?}",
                            String::from_utf8_lossy(other)
                        ),
                    });
                }
            }
        }
        let _ = sync_quit(&mut stream).await;
        Ok(entries)
    }

    /// Stream `RECV` chunks to an async writer. Cancellation stops promptly and closes the socket.
    pub async fn sync_recv<W: AsyncWrite + Unpin>(
        &self,
        serial: &str,
        remote_path: &str,
        writer: &mut W,
        cancel: Option<&CancellationToken>,
    ) -> Result<u64, CoreError> {
        let mut stream = self.open_sync(serial).await?;
        write_sync_request(&mut stream, b"RECV", remote_path.as_bytes()).await?;
        let mut total = 0u64;
        loop {
            if cancel.is_some_and(CancellationToken::is_cancelled) {
                let _ = sync_quit(&mut stream).await;
                return Err(CoreError::Cancelled);
            }
            let (id, len) = match cancel {
                Some(token) => tokio::select! {
                    _ = token.cancelled() => {
                        let _ = sync_quit(&mut stream).await;
                        return Err(CoreError::Cancelled);
                    }
                    header = read_sync_header(&mut stream) => header?,
                },
                None => read_sync_header(&mut stream).await?,
            };
            match &id {
                b"DATA" => {
                    let mut remaining = len as usize;
                    let mut buf = vec![0u8; remaining.min(SYNC_DATA_MAX)];
                    while remaining > 0 {
                        let chunk = remaining.min(buf.len());
                        match cancel {
                            Some(token) => tokio::select! {
                                _ = token.cancelled() => {
                                    drop(stream);
                                    return Err(CoreError::Cancelled);
                                }
                                read = stream.read_exact(&mut buf[..chunk]) => {
                                    read.map_err(io_err)?;
                                }
                            },
                            None => {
                                stream.read_exact(&mut buf[..chunk]).await.map_err(io_err)?;
                            }
                        }
                        writer.write_all(&buf[..chunk]).await.map_err(io_err)?;
                        remaining -= chunk;
                        total += chunk as u64;
                        if cancel.is_some_and(CancellationToken::is_cancelled) {
                            drop(stream);
                            return Err(CoreError::Cancelled);
                        }
                    }
                }
                b"DONE" => {
                    writer.flush().await.map_err(io_err)?;
                    break;
                }
                b"FAIL" => {
                    let message = read_sync_fail(&mut stream, len).await?;
                    return Err(CoreError::Protocol {
                        detail: format!("sync RECV failed: {message}"),
                    });
                }
                other => {
                    return Err(CoreError::Protocol {
                        detail: format!(
                            "unexpected sync response {:?}",
                            String::from_utf8_lossy(other)
                        ),
                    });
                }
            }
        }
        let _ = sync_quit(&mut stream).await;
        Ok(total)
    }

    /// Stream `SEND` chunks from an async reader. Cancellation aborts between chunks.
    pub async fn sync_send<R: AsyncRead + Unpin>(
        &self,
        serial: &str,
        remote_path: &str,
        reader: &mut R,
        mtime: u32,
        cancel: Option<&CancellationToken>,
    ) -> Result<u64, CoreError> {
        self.sync_send_progress(serial, remote_path, reader, mtime, cancel, |_| {})
            .await
    }

    pub async fn sync_send_progress<R: AsyncRead + Unpin>(
        &self,
        serial: &str,
        remote_path: &str,
        reader: &mut R,
        mtime: u32,
        cancel: Option<&CancellationToken>,
        mut progress: impl FnMut(u64),
    ) -> Result<u64, CoreError> {
        let mut stream = self.open_sync(serial).await?;
        let target = format!("{remote_path},{}", 0o100644);
        write_sync_request(&mut stream, b"SEND", target.as_bytes()).await?;
        let mut buf = vec![0u8; SYNC_DATA_MAX];
        let mut total = 0u64;
        loop {
            if cancel.is_some_and(CancellationToken::is_cancelled) {
                let _ = sync_quit(&mut stream).await;
                return Err(CoreError::Cancelled);
            }
            let read = reader.read(&mut buf).await.map_err(io_err)?;
            if read == 0 {
                break;
            }
            write_sync_frame(&mut stream, b"DATA", &buf[..read]).await?;
            total += read as u64;
            progress(total);
        }
        // Legacy sync DONE carries mtime (u32 LE).
        stream.write_all(b"DONE").await.map_err(io_err)?;
        stream
            .write_all(&mtime.to_le_bytes())
            .await
            .map_err(io_err)?;
        stream.flush().await.map_err(io_err)?;
        let (status, len) = read_sync_header(&mut stream).await?;
        if &status == b"FAIL" {
            let detail = read_sync_fail(&mut stream, len).await?;
            return Err(CoreError::Io { detail });
        }
        if &status != b"OKAY" || len != 0 {
            return Err(CoreError::Protocol {
                detail: "Invalid ADB SEND acknowledgement".into(),
            });
        }
        let _ = sync_quit(&mut stream).await;
        Ok(total)
    }
}

pub async fn sync_stat_on(
    stream: &mut TcpStream,
    remote_path: &str,
) -> Result<SyncStat, CoreError> {
    write_sync_request(stream, b"STAT", remote_path.as_bytes()).await?;
    let (id, len) = read_sync_header(stream).await?;
    match &id {
        b"STAT" => Ok(SyncStat {
            mode: len,
            size: stream.read_u32_le().await.map_err(io_err)?,
            mtime: stream.read_u32_le().await.map_err(io_err)?,
        }),
        b"FAIL" => {
            let message = read_sync_fail(stream, len).await?;
            Err(CoreError::Protocol {
                detail: format!("sync STAT failed: {message}"),
            })
        }
        other => Err(CoreError::Protocol {
            detail: format!(
                "unexpected sync response {:?}",
                String::from_utf8_lossy(other)
            ),
        }),
    }
}

async fn sync_quit(stream: &mut TcpStream) -> Result<(), CoreError> {
    stream.write_all(b"QUIT").await.map_err(io_err)?;
    stream
        .write_all(&0u32.to_le_bytes())
        .await
        .map_err(io_err)?;
    stream.flush().await.map_err(io_err)?;
    Ok(())
}

async fn write_sync_request(
    stream: &mut TcpStream,
    id: &[u8; 4],
    path: &[u8],
) -> Result<(), CoreError> {
    stream.write_all(id).await.map_err(io_err)?;
    stream
        .write_all(&(path.len() as u32).to_le_bytes())
        .await
        .map_err(io_err)?;
    stream.write_all(path).await.map_err(io_err)?;
    stream.flush().await.map_err(io_err)?;
    Ok(())
}

async fn write_sync_frame(
    stream: &mut TcpStream,
    id: &[u8; 4],
    data: &[u8],
) -> Result<(), CoreError> {
    stream.write_all(id).await.map_err(io_err)?;
    stream
        .write_all(&(data.len() as u32).to_le_bytes())
        .await
        .map_err(io_err)?;
    stream.write_all(data).await.map_err(io_err)?;
    Ok(())
}

async fn read_sync_header(stream: &mut TcpStream) -> Result<([u8; 4], u32), CoreError> {
    let mut header = [0u8; 8];
    stream.read_exact(&mut header).await.map_err(io_err)?;
    let id: [u8; 4] = header[0..4].try_into().unwrap();
    let len = u32::from_le_bytes(header[4..8].try_into().unwrap());
    Ok((id, len))
}

async fn read_sync_fail(stream: &mut TcpStream, len: u32) -> Result<String, CoreError> {
    if len > 4096 {
        return Ok(format!("<oversized error {len}>"));
    }
    let mut msg = vec![0u8; len as usize];
    stream.read_exact(&mut msg).await.map_err(io_err)?;
    Ok(String::from_utf8_lossy(&msg).into_owned())
}

async fn read_hex_payload(stream: &mut TcpStream) -> Result<String, CoreError> {
    let mut len_buf = [0u8; 4];
    stream.read_exact(&mut len_buf).await.map_err(io_err)?;
    let len_str = std::str::from_utf8(&len_buf).map_err(|e| CoreError::Protocol {
        detail: format!("invalid adb length header: {e}"),
    })?;
    let len = usize::from_str_radix(len_str, 16).map_err(|e| CoreError::Protocol {
        detail: format!("invalid adb length {len_str:?}: {e}"),
    })?;
    if len > 1_048_576 {
        return Err(CoreError::Protocol {
            detail: format!("adb payload too large: {len}"),
        });
    }
    let mut buf = vec![0u8; len];
    stream.read_exact(&mut buf).await.map_err(io_err)?;
    Ok(String::from_utf8_lossy(&buf).into_owned())
}

fn io_err(err: std::io::Error) -> CoreError {
    CoreError::Io {
        detail: format!("adb io: {err}"),
    }
}

/// Parse `host:devices-l` output. Lines look like:
/// `4a5390f9 device product:OnePlus7T model:ONEPLUS_A6010 device:OnePlus7T transport_id:3`
pub fn parse_devices(raw: &str) -> Result<Vec<AdbDevice>, CoreError> {
    let mut devices = Vec::new();
    for line in raw.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('*') || line.starts_with("List of devices") {
            continue;
        }
        let mut parts = line.split_whitespace();
        let Some(serial) = parts.next() else { continue };
        let Some(state) = parts.next() else {
            return Err(CoreError::Protocol {
                detail: format!("malformed devices line: {line}"),
            });
        };
        let state = match state {
            "device" => AdbDeviceState::Device,
            "unauthorized" => AdbDeviceState::Unauthorized,
            "offline" => AdbDeviceState::Offline,
            other => AdbDeviceState::Other(other.to_string()),
        };
        let mut model = None;
        let mut product = None;
        let mut transport_id = None;
        for field in parts {
            if let Some(value) = field.strip_prefix("model:") {
                model = Some(value.to_string());
            } else if let Some(value) = field.strip_prefix("product:") {
                product = Some(value.to_string());
            } else if let Some(value) = field.strip_prefix("transport_id:") {
                transport_id = Some(value.to_string());
            }
        }
        devices.push(AdbDevice {
            serial: serial.to_string(),
            state,
            model,
            product,
            transport_id,
        });
    }
    Ok(devices)
}

/// Build `AndroidInstallTarget`-friendly tuple (serial, name, authorized).
pub fn install_targets(devices: &[AdbDevice]) -> Vec<(String, String, bool)> {
    devices
        .iter()
        .filter(|d| {
            matches!(
                d.state,
                AdbDeviceState::Device | AdbDeviceState::Unauthorized
            )
        })
        .map(|d| {
            let name = d
                .model
                .clone()
                .or_else(|| d.product.clone())
                .unwrap_or_else(|| d.serial.clone());
            (d.serial.clone(), name, d.is_authorized())
        })
        .collect()
}

pub fn unix_mtime_u32() -> u32 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as u32)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;
    use tokio::sync::Mutex;

    #[derive(Default)]
    struct MockState {
        files: std::collections::HashMap<String, Vec<u8>>,
        received_chunks: Vec<Vec<u8>>,
        shell_commands: Vec<String>,
        cancelled_recv_after: Option<usize>,
        total_recv_bytes: usize,
    }

    async fn read_adb_request(stream: &mut TcpStream) -> std::io::Result<String> {
        let mut len_buf = [0u8; 4];
        stream.read_exact(&mut len_buf).await?;
        let len = usize::from_str_radix(std::str::from_utf8(&len_buf).unwrap(), 16).unwrap();
        let mut payload = vec![0u8; len];
        stream.read_exact(&mut payload).await?;
        Ok(String::from_utf8_lossy(&payload).into_owned())
    }

    async fn send_adb_okay(stream: &mut TcpStream) -> std::io::Result<()> {
        stream.write_all(b"OKAY").await
    }

    async fn send_adb_payload(stream: &mut TcpStream, payload: &[u8]) -> std::io::Result<()> {
        let header = format!("{:04x}", payload.len());
        stream.write_all(header.as_bytes()).await?;
        stream.write_all(payload).await
    }

    async fn handle_sync(
        mut stream: TcpStream,
        state: Arc<Mutex<MockState>>,
        hardware_tokens: Arc<tokio::sync::Semaphore>,
    ) -> std::io::Result<()> {
        loop {
            let mut id = [0u8; 4];
            if stream.read_exact(&mut id).await.is_err() {
                return Ok(());
            }
            let mut len_buf = [0u8; 4];
            stream.read_exact(&mut len_buf).await?;
            let len = u32::from_le_bytes(len_buf) as usize;
            match &id {
                b"QUIT" => {
                    return Ok(());
                }
                b"STAT" | b"LIST" | b"RECV" | b"SEND" => {
                    let mut path = vec![0u8; len];
                    stream.read_exact(&mut path).await?;
                    let path = String::from_utf8_lossy(&path).into_owned();
                    let st = state.lock().await;
                    match &id {
                        b"STAT" => {
                            let entry = st.files.get(&path).cloned();
                            match entry {
                                Some(data) => {
                                    stream.write_all(b"STAT").await?;
                                    stream.write_all(&0o100644u32.to_le_bytes()).await?;
                                    stream.write_all(&(data.len() as u32).to_le_bytes()).await?;
                                    stream.write_all(&1_797_990_000u32.to_le_bytes()).await?;
                                    stream.flush().await?;
                                }
                                None => {
                                    let msg = b"No such file or directory";
                                    stream.write_all(b"FAIL").await?;
                                    stream.write_all(&(msg.len() as u32).to_le_bytes()).await?;
                                    stream.write_all(msg).await?;
                                    stream.flush().await?;
                                }
                            }
                        }
                        b"LIST" => {
                            let mut names: Vec<String> = st
                                .files
                                .keys()
                                .filter(|key| key.starts_with(&format!("{path}/")))
                                .filter(|key| key[path.len() + 1..].find('/').is_none())
                                .cloned()
                                .collect();
                            names.sort();
                            for full in names {
                                let name = &full.as_bytes()[path.len() + 1..];
                                let data_len = st.files.get(&full).map(Vec::len).unwrap_or(0);
                                stream.write_all(b"DENT").await?;
                                stream.write_all(&0o100644u32.to_le_bytes()).await?;
                                stream.write_all(&(data_len as u32).to_le_bytes()).await?;
                                stream.write_all(&1_797_990_000u32.to_le_bytes()).await?;
                                stream.write_all(&(name.len() as u32).to_le_bytes()).await?;
                                stream.write_all(name).await?;
                            }
                            stream.write_all(b"DONE").await?;
                            stream.write_all(&[0; 16]).await?;
                            stream.flush().await?;
                        }
                        b"RECV" => {
                            let Some(data) = st.files.get(&path).cloned() else {
                                let msg = b"No such file";
                                stream.write_all(b"FAIL").await?;
                                stream.write_all(&(msg.len() as u32).to_le_bytes()).await?;
                                stream.write_all(msg).await?;
                                stream.flush().await?;
                                continue;
                            };
                            let cancel_after = st.cancelled_recv_after;
                            let already = st.total_recv_bytes;
                            drop(st);
                            for (idx, chunk) in data.chunks(SYNC_DATA_MAX).enumerate() {
                                if let Some(limit) = cancel_after {
                                    if already + idx * SYNC_DATA_MAX >= limit {
                                        break;
                                    }
                                }
                                stream.write_all(b"DATA").await?;
                                stream
                                    .write_all(&(chunk.len() as u32).to_le_bytes())
                                    .await?;
                                stream.write_all(chunk).await?;
                                stream.flush().await?;
                            }
                            if cancel_after.is_none() {
                                stream.write_all(b"DONE").await?;
                                stream.write_all(&0u32.to_le_bytes()).await?;
                                stream.flush().await?;
                            } else {
                                // Hold the stream open so the client's cancel path is exercised.
                                let _ = hardware_tokens.acquire().await;
                            }
                            let mut st = state.lock().await;
                            st.total_recv_bytes += data.len();
                        }
                        b"SEND" => {
                            drop(st);
                            let mut file = Vec::new();
                            loop {
                                let mut frame = [0u8; 8];
                                stream.read_exact(&mut frame).await?;
                                let fid: [u8; 4] = frame[0..4].try_into().unwrap();
                                let flen =
                                    u32::from_le_bytes(frame[4..8].try_into().unwrap()) as usize;
                                match &fid {
                                    b"DATA" => {
                                        let mut chunk = vec![0u8; flen];
                                        stream.read_exact(&mut chunk).await?;
                                        file.extend_from_slice(&chunk);
                                        let mut st = state.lock().await;
                                        st.received_chunks.push(chunk);
                                    }
                                    b"DONE" => {
                                        assert_eq!(flen, 1_797_990_000);
                                        let (name, mode) = path.rsplit_once(',').unwrap();
                                        assert_eq!(mode, "33188");
                                        if name.ends_with("denied") {
                                            stream.write_all(b"FAIL").await?;
                                            stream.write_all(&6u32.to_le_bytes()).await?;
                                            stream.write_all(b"denied").await?;
                                            return Ok(());
                                        }
                                        state.lock().await.files.insert(name.to_owned(), file);
                                        stream.write_all(b"OKAY").await?;
                                        stream.write_all(&0u32.to_le_bytes()).await?;
                                        break;
                                    }
                                    _ => return Ok(()),
                                }
                            }
                        }
                        _ => {}
                    }
                }
                _ => return Ok(()),
            }
        }
    }

    async fn start_mock_adb() -> (String, Arc<Mutex<MockState>>, Arc<tokio::sync::Semaphore>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        let state = Arc::new(Mutex::new(MockState::default()));
        let tokens = Arc::new(tokio::sync::Semaphore::new(0));
        let state_for_loop = state.clone();
        let tokens_for_loop = tokens.clone();
        tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    break;
                };
                let state = state_for_loop.clone();
                let tokens = tokens_for_loop.clone();
                tokio::spawn(async move {
                    let Ok(request) = read_adb_request(&mut stream).await else {
                        return;
                    };
                    if request == "host:version" {
                        let _ = send_adb_okay(&mut stream).await;
                        let _ = send_adb_payload(&mut stream, b"0029").await;
                    } else if request == "host:devices-l" {
                        let _ = send_adb_okay(&mut stream).await;
                        let body = "4a5390f9 device product:OnePlus7T model:ONEPLUS_A6010 device:OnePlus7T transport_id:3\n\
                                    emulator-5554 unauthorized transport_id:4\n";
                        let _ = send_adb_payload(&mut stream, body.as_bytes()).await;
                    } else if request.starts_with("host:transport:") {
                        let _ = send_adb_okay(&mut stream).await;
                        let Ok(second) = read_adb_request(&mut stream).await else {
                            return;
                        };
                        if let Some(cmd) = second.strip_prefix("shell:") {
                            let _ = send_adb_okay(&mut stream).await;
                            {
                                let mut st = state.lock().await;
                                st.shell_commands.push(cmd.to_string());
                            }
                            if cmd == "getprop ro.product.model" {
                                let _ = stream.write_all(b"ONEPLUS A6010\n").await;
                            } else if cmd == "ls /sdcard" {
                                let _ = stream.write_all(b"DCIM\nDownload\n").await;
                            }
                            let _ = stream.flush().await;
                        } else if second == "sync:" {
                            let _ = send_adb_okay(&mut stream).await;
                            let _ = handle_sync(stream, state, tokens).await;
                        }
                    }
                });
            }
        });
        (addr, state, tokens)
    }

    #[tokio::test]
    async fn host_version_and_devices_protocol() {
        let (addr, _, _) = start_mock_adb().await;
        let client = AdbClient::new(addr);
        assert_eq!(client.host_version().await.unwrap(), 0x29);
        let devices = client.host_devices().await.unwrap();
        assert_eq!(devices.len(), 2);
        assert_eq!(devices[0].serial, "4a5390f9");
        assert!(devices[0].is_authorized());
        assert_eq!(devices[0].model.as_deref(), Some("ONEPLUS_A6010"));
        assert_eq!(devices[0].transport_id.as_deref(), Some("3"));
        assert_eq!(devices[1].state, AdbDeviceState::Unauthorized);
        let targets = install_targets(&devices);
        assert_eq!(targets.len(), 2);
        assert!(targets[0].2);
        assert!(!targets[1].2);
    }

    #[tokio::test]
    async fn shell_and_sync_roundtrip_against_mock_server() {
        let (addr, state, _) = start_mock_adb().await;
        let client = AdbClient::new(addr);

        let out = client
            .shell("4a5390f9", "getprop ro.product.model")
            .await
            .unwrap();
        assert_eq!(String::from_utf8_lossy(&out), "ONEPLUS A6010\n");
        assert_eq!(
            state.lock().await.shell_commands,
            vec!["getprop ro.product.model"]
        );

        let payload: Vec<u8> = (0..300_000u32).map(|i| (i % 251) as u8).collect();
        let chunks = client
            .sync_send(
                "4a5390f9",
                "/sdcard/Download/big.bin",
                &mut payload.as_slice(),
                1_797_990_000,
                None,
            )
            .await
            .unwrap();
        assert_eq!(chunks, 300_000);
        assert!(client
            .sync_send(
                "4a5390f9",
                "/sdcard/denied",
                &mut &[][..],
                1_797_990_000,
                None
            )
            .await
            .is_err());
        tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        assert_eq!(
            state.lock().await.files["/sdcard/Download/big.bin"],
            payload
        );
        assert_eq!(state.lock().await.received_chunks.len(), 5);

        let stat = client
            .sync_stat("4a5390f9", "/sdcard/Download/big.bin")
            .await
            .unwrap();
        assert_eq!(stat.size, 300_000);
        assert_eq!(stat.mtime, 1_797_990_000);

        let entries = client
            .sync_list("4a5390f9", "/sdcard/Download")
            .await
            .unwrap();
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].name, "big.bin");

        let mut receiver = Vec::new();
        let got = client
            .sync_recv("4a5390f9", "/sdcard/Download/big.bin", &mut receiver, None)
            .await
            .unwrap();
        assert_eq!(got, 300_000);
        assert_eq!(receiver, payload);

        let missing = client
            .sync_stat("4a5390f9", "/sdcard/missing")
            .await
            .unwrap_err();
        assert!(matches!(missing, CoreError::Protocol { .. }));
    }

    #[tokio::test]
    async fn sync_recv_cancels_promptly() {
        let (addr, state, _tokens) = start_mock_adb().await;
        let client = AdbClient::new(addr);
        let data: Vec<u8> = vec![7u8; 300_000];
        {
            let mut st = state.lock().await;
            st.files.insert("/sdcard/Download/cancel.bin".into(), data);
            st.cancelled_recv_after = Some(70_000);
        }
        let token = CancellationToken::new();
        let cancel_token = token.clone();
        let canceller = tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(40)).await;
            cancel_token.cancel();
        });
        let started = std::time::Instant::now();
        let mut sink = Vec::new();
        let err = client
            .sync_recv(
                "4a5390f9",
                "/sdcard/Download/cancel.bin",
                &mut sink,
                Some(&token),
            )
            .await
            .unwrap_err();
        canceller.await.unwrap();
        assert!(matches!(err, CoreError::Cancelled));
        assert!(started.elapsed() < std::time::Duration::from_millis(400));
    }

    #[test]
    fn parse_devices_edge_cases() {
        let devices = parse_devices(
            "* daemon not running; starting now at tcp:5037\nList of devices attached\n\n\
             abc\tdevice product:p model:Pixel_9 transport_id:1\n\
             def\toffline transport_id:2\n",
        )
        .unwrap();
        assert_eq!(devices.len(), 2);
        assert_eq!(devices[0].model.as_deref(), Some("Pixel_9"));
        assert_eq!(devices[1].state, AdbDeviceState::Offline);
        assert!(parse_devices("onlyserial").is_err());
    }
}
