use super::*;
use fm_adapter::Remote;
use fm_adapter_android::{AdbClient, AndroidSession};
use fm_adapter_ios::{IosLibrary, IosSession};
use fm_adapter_ohos::{HdcTool, OhosSession};
use fm_adapter_ssh::{SshSession, SshTarget};
use fm_storage::StoredConnection;
use model::{CoreError, DeviceType as Kind, FileKind};
use std::{collections::HashMap, path::Path};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

#[derive(uniffi::Record)]
pub struct ConnectionSettings {
    pub config: ffi::DeviceConfig,
    pub fingerprint: Option<String>,
    pub private_key_path: Option<String>,
    pub credential_id: Option<String>,
}

#[derive(uniffi::Record)]
pub struct AndroidTarget {
    pub serial: String,
    pub name: String,
    pub authorized: bool,
}

#[derive(Default)]
pub(super) struct Connections {
    pub(super) shutdown: fm_transfer::CancellationToken,
    ios: OnceLock<IosLibrary>,
    usb: RwLock<Vec<Phone>>,
    sessions: RwLock<HashMap<String, Arc<Session>>>,
    // Only explicit opens in this process opt into reconnection.
    wanted: RwLock<HashMap<String, Restore>>,
    recovery: tokio::sync::Mutex<()>,
    pub(super) edit: tokio::sync::Mutex<()>,
}

#[derive(Clone)]
struct Restore {
    record: Arc<StoredConnection>,
    after: Instant,
    failures: u8,
    lost: bool,
}

impl Restore {
    fn new(record: StoredConnection) -> Self {
        Self {
            record: Arc::new(record),
            after: Instant::now(),
            failures: 0,
            lost: false,
        }
    }
}

pub(super) struct Session {
    pub kind: Kind,
    pub root: String,
    pub name: String,
    pub io: Arc<dyn Remote>,
}

fn invalid(detail: &str) -> CoreError {
    CoreError::Protocol {
        detail: detail.into(),
    }
}
pub(super) fn valid_path(path: &str) -> bool {
    path == "/"
        || (path.starts_with('/')
            && !model::is_zip_virtual_path(path)
            && path[1..].split('/').all(fm_transfer::local::valid_leaf))
}

impl Connections {
    pub fn access(&self, id: &str, path: &str) -> Result<Arc<Session>, CoreError> {
        let session = self
            .sessions
            .read()
            .unwrap()
            .get(id)
            .cloned()
            .ok_or_else(|| CoreError::DeviceOffline {
                device_id: id.into(),
            })?;
        if let Some(error) = session.io.connection_error() {
            return Err(error);
        }
        if !valid_path(path) || !Path::new(path).starts_with(&session.root) {
            return Err(CoreError::PermissionDenied {
                detail: path.into(),
            });
        }
        Ok(session)
    }
}
pub(super) async fn timed<T>(
    future: impl std::future::Future<Output = Result<T, CoreError>>,
) -> Result<T, CoreError> {
    timed_for(Duration::from_secs(30), future).await
}

pub(super) async fn timed_for<T>(
    duration: Duration,
    future: impl std::future::Future<Output = Result<T, CoreError>>,
) -> Result<T, CoreError> {
    tokio::time::timeout(duration, future)
        .await
        .map_err(|_| CoreError::Io {
            detail: "Device request timed out".into(),
        })?
}
pub(super) fn snapshot(state: &RuntimeState) -> Result<Vec<ffi::Device>, CoreError> {
    let mut devices = vec![ffi::Device::from(state.local.device())];
    let phones = state.devices.usb.read().unwrap().clone();
    let mut configs: Vec<_> = state
        .storage
        .connections()?
        .into_iter()
        .map(|record| record.config)
        .collect();
    for phone in &phones {
        if !configs.iter().any(|c| phone.matches(c)) {
            configs.push(phone.config.clone());
        }
    }
    for c in configs {
        let session = state.devices.sessions.read().unwrap().get(&c.id).cloned();
        let error = session.as_ref().and_then(|s| s.io.connection_error());
        let active = session.is_some() && error.is_none();
        let pairing_status = if matches!(error, Some(CoreError::PairingRequired { .. })) {
            Some(model::PairingStatus::Unpaired)
        } else if active && matches!(c.device_type, Kind::Ios | Kind::Android) {
            Some(model::PairingStatus::Paired)
        } else {
            phones.iter().find(|p| p.matches(&c)).map(|p| p.pairing)
        };
        let mut caps = model::DeviceCapabilities::for_device_type(c.device_type);
        caps.can_move_from = true;
        caps.can_move_to = true;
        caps.can_move = true;
        caps.can_copy = true;
        caps.can_stream = c.device_type != Kind::Ohos;
        caps.can_archive = caps.can_read && caps.can_write;
        caps.can_recycle = caps.can_rename && caps.can_mkdir && caps.can_write;
        caps.can_capture_screenshot =
            matches!(c.device_type, Kind::Android | Kind::Ohos | Kind::Ios);
        caps.can_symlink = c.device_type == Kind::Ssh;
        caps.can_chown = c.device_type == Kind::Ssh;
        caps.can_chmod = matches!(c.device_type, Kind::Ssh | Kind::Android | Kind::Ohos);
        caps.can_search = caps.can_list;
        if c.device_type == Kind::Ios {
            caps.max_file_size = None;
            caps.readonly_paths = Some(
                fm_adapter_ios::READ_ONLY
                    .iter()
                    .map(|p| p.to_string())
                    .collect(),
            );
        }
        if c.device_type == Kind::Android {
            caps.max_file_size = Some(u32::MAX.into());
        }
        devices.push(ffi::Device::from(&model::Device {
            id: c.id.clone(),
            device_type: c.device_type,
            name: c.name.clone(),
            root_path: c.root_path.clone().unwrap_or_else(|| "/".into()),
            status: if active {
                model::DeviceStatus::Connected
            } else {
                model::DeviceStatus::Disconnected
            },
            config: Some(c),
            capabilities: caps,
            pairing_status,
            model: None,
        }));
    }
    Ok(devices)
}

fn notify(state: &RuntimeState) {
    if let Ok(all) = snapshot(state) {
        state.listener.on_device_list_changed(all);
    }
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn ssh_host_key(host: String, port: u16) -> Result<String, ffi::CoreError> {
    Ok(timed(SshSession::fingerprint(&host, port)).await?)
}

fn is_android_storage(path: &str) -> bool {
    if !valid_path(path) {
        return false;
    }
    if ["/sdcard", "/storage/emulated/0", "/storage/self/primary"]
        .iter()
        .any(|base| Path::new(path).starts_with(base))
    {
        return true;
    }
    path.strip_prefix("/storage/")
        .and_then(|p| p.split('/').next())
        .is_some_and(|volume| {
            volume.len() == 9
                && volume.bytes().enumerate().all(|(i, b)| {
                    if i == 4 {
                        b == b'-'
                    } else {
                        b.is_ascii_hexdigit()
                    }
                })
        })
}

#[test]
fn android_storage_boundaries() {
    for path in [
        "/sdcard",
        "/sdcard/DCIM",
        "/storage/emulated/0/Download",
        "/storage/ABCD-12f4",
    ] {
        assert!(is_android_storage(path));
    }
    for path in [
        "/",
        "/sdcard2",
        "/sdcard/../system",
        "/system",
        "/storage/emulated/1",
        "/storage/private",
    ] {
        assert!(!is_android_storage(path));
    }
}

pub(super) fn hdc(state: &RuntimeState) -> Result<HdcTool, CoreError> {
    let path = state
        .host_bridge
        .resolve_bundled_tool(ffi::BundledTool::Hdc)
        .ok_or_else(|| CoreError::ToolMissing {
            tool_name: "hdc".into(),
        })?;
    HdcTool::new(path)
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn ohos_targets() -> Result<Vec<String>, ffi::CoreError> {
    let state = runtime()?;
    Ok(hdc(&state)?.targets(&state.devices.shutdown).await?)
}

/// Read the existing connection only. Do not discover another device or
/// reconnect in the background when the user has asked for a log snapshot.
pub(super) async fn device_log(
    state: &RuntimeState,
    id: &str,
    lines: u32,
) -> Result<String, CoreError> {
    let offline = || CoreError::DeviceOffline {
        device_id: id.to_owned(),
    };
    let session = state
        .devices
        .sessions
        .read()
        .unwrap()
        .get(id)
        .cloned()
        .ok_or_else(offline)?;
    let config = saved(state, id)?.config;
    let target = required(&config.host)?;
    let current = || {
        let active = state.devices.access(id, &session.root)?;
        if active.kind != config.device_type || !Arc::ptr_eq(&session, &active) {
            return Err(offline());
        }
        Ok(())
    };
    current()?;
    let request = async {
        match config.device_type {
            Kind::Android => adb(config.port).log_snapshot(target, lines).await,
            Kind::Ohos => {
                hdc(state)?
                    .log_snapshot(target, &state.devices.shutdown)
                    .await
            }
            _ => Err(CoreError::UnsupportedCapability {
                cap: "Device logs".into(),
            }),
        }
    };
    let text = tokio::select! {
        biased;
        _ = state.devices.shutdown.cancelled() => return Err(CoreError::Cancelled),
        result = timed_for(Duration::from_secs(15), request) => result?,
    };
    current()?;
    Ok(text)
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn capture_device_screen(device_id: String) -> Result<Vec<u8>, ffi::CoreError> {
    let state = runtime()?;
    let offline = || CoreError::DeviceOffline {
        device_id: device_id.clone(),
    };
    let session = state
        .devices
        .sessions
        .read()
        .unwrap()
        .get(&device_id)
        .cloned()
        .ok_or_else(offline)?;
    let config = saved(&state, &device_id)?.config;
    let target = required(&config.host)?.to_owned();
    let current = || -> Result<(), CoreError> {
        let active = state.devices.access(&device_id, &session.root)?;
        if active.kind != config.device_type || !Arc::ptr_eq(&active, &session) {
            return Err(offline());
        }
        Ok(())
    };
    current()?;
    let bytes = match config.device_type {
        Kind::Android => timed(adb(config.port).screencap(&target)).await?,
        Kind::Ohos => {
            let tool = hdc(&state)?;
            let shutdown = state.devices.shutdown.clone();
            // Keep the cleanup owner alive if the preview is dismissed.
            tokio::spawn(async move {
                tool.screenshot(
                    &target,
                    &uuid::Uuid::new_v4().simple().to_string(),
                    &shutdown,
                )
                .await
            })
            .await
            .map_err(|e| invalid(&e.to_string()))??
        }
        Kind::Ios => {
            let library = ios(&state)?;
            timed(async move {
                tokio::task::spawn_blocking(move || {
                    if !library.is_paired(&target) {
                        return Err(CoreError::PairingRequired { device_id: target });
                    }
                    library.connect(&target)?.screenshot()
                })
                .await
                .map_err(|e| invalid(&e.to_string()))?
            })
            .await?
        }
        _ => {
            return Err(CoreError::UnsupportedCapability {
                cap: "Screenshot".into(),
            }
            .into())
        }
    };
    current()?;
    Ok(bytes)
}

/// Only the explicit Start ADB button starts a server. Discovery and reconnect
/// use the existing TCP service and never restart it or alter its keys.
#[uniffi::export(async_runtime = "tokio")]
pub async fn start_adb_server() -> Result<(), ffi::CoreError> {
    let state = runtime()?;
    let tool = state
        .host_bridge
        .resolve_bundled_tool(ffi::BundledTool::Adb)
        .ok_or_else(|| CoreError::ToolMissing {
            tool_name: "adb".into(),
        })?;
    fm_adapter::run_mobile_tool(
        Path::new(&tool),
        &["-P", "5037", "start-server"],
        &state.devices.shutdown,
        Duration::from_secs(20),
    )
    .await?;
    Ok(())
}

pub(super) fn adb(port: Option<u16>) -> AdbClient {
    AdbClient::new(format!("127.0.0.1:{}", port.unwrap_or(5037)))
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn android_targets(port: Option<u16>) -> Result<Vec<AndroidTarget>, ffi::CoreError> {
    let targets = timed(adb(port).host_devices()).await?;
    Ok(fm_adapter_android::install_targets(&targets)
        .into_iter()
        .map(|(serial, name, authorized)| AndroidTarget {
            serial,
            name,
            authorized,
        })
        .collect())
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn saved_connections() -> Result<Vec<ConnectionSettings>, ffi::CoreError> {
    Ok(runtime()?
        .storage
        .connections()?
        .into_iter()
        .map(|s| ConnectionSettings {
            config: (&s.config).into(),
            fingerprint: s.fingerprint,
            private_key_path: s.private_key_path,
            credential_id: s.credential_id,
        })
        .collect())
}

fn key(id: &str) -> String {
    format!("fileman.device.{id}")
}
fn required(value: &Option<String>) -> Result<&str, CoreError> {
    value
        .as_deref()
        .filter(|s| !s.trim().is_empty() && !s.contains('\0'))
        .ok_or_else(|| invalid("Missing device setting"))
}
async fn open(state: &RuntimeState, device: &StoredConnection) -> Result<Arc<Session>, CoreError> {
    let c = &device.config;
    let root = required(&c.root_path)?;
    if uuid::Uuid::parse_str(&c.id).is_err()
        || c.name.trim().is_empty()
        || !valid_path(root)
        || c.port == Some(0)
    {
        return Err(invalid("Invalid connection settings"));
    }
    let secret =
        if let Some(id) = &device.credential_id {
            if uuid::Uuid::parse_str(id).is_err() {
                return Err(invalid("Invalid credential reference"));
            }
            Some(state.host_bridge.keychain_get(key(id)).ok_or_else(|| {
                CoreError::AuthRequired {
                    device_id: c.id.clone(),
                }
            })?)
        } else {
            None
        };
    let io: Arc<dyn Remote> = match c.device_type {
        Kind::Smb => {
            let library = state
                .host_bridge
                .resolve_bundled_tool(ffi::BundledTool::SmbLibrary)
                .ok_or_else(|| invalid("Missing libsmb2"))?;
            let endpoint = fm_adapter_smb::SmbEndpoint::new(
                fm_adapter_smb::server(required(&c.host)?, c.port.unwrap_or(445))?,
                required(&c.share)?,
                c.username.clone().unwrap_or_default(),
                secret.unwrap_or_default(),
            )
            .with_domain(c.domain.clone().unwrap_or_default());
            Arc::new(fm_adapter_smb::SmbSession::new(
                Path::new(&library),
                endpoint,
            )?)
        }
        Kind::Ssh => {
            let mut target = SshTarget::new(
                required(&c.host)?,
                c.port.unwrap_or(22),
                required(&c.username)?,
            )
            .with_fingerprint(required(&device.fingerprint)?);
            if let Some(path) = &device.private_key_path {
                target = target.with_private_key(path);
            }
            if let Some(password) = secret {
                target = target.with_password(password);
            }
            Arc::new(SshSession::connect(&target).await?)
        }
        Kind::Webdav => Arc::new(fm_adapter_webdav::DavSession::new(
            required(&c.url)?,
            c.username.clone(),
            secret,
        )?),
        Kind::Ios => Arc::new(IosSession::new(ios(state)?, required(&c.host)?.to_owned())),
        Kind::Ohos => Arc::new(
            OhosSession::connect(
                hdc(state)?,
                required(&c.host)?,
                root,
                state.devices.shutdown.clone(),
            )
            .await?,
        ),
        Kind::Android => {
            if !is_android_storage(root) {
                return Err(CoreError::PermissionDenied {
                    detail: "Use Android shared storage (/sdcard)".into(),
                });
            }
            let serial = required(&c.host)?;
            let client = adb(c.port);
            let devices = client.host_devices().await?;
            let found = devices.iter().find(|d| d.serial == serial).ok_or_else(|| {
                CoreError::DeviceOffline {
                    device_id: c.id.clone(),
                }
            })?;
            if !found.is_authorized() {
                return Err(CoreError::PairingRequired {
                    device_id: c.id.clone(),
                });
            }
            Arc::new(AndroidSession::new(client, serial.into()))
        }
        _ => {
            return Err(CoreError::UnsupportedCapability {
                cap: "Device type".into(),
            })
        }
    };
    io.list(root).await?;
    Ok(Arc::new(Session {
        kind: c.device_type,
        root: root.into(),
        name: c.name.clone(),
        io,
    }))
}

pub(super) fn saved(state: &RuntimeState, id: &str) -> Result<StoredConnection, CoreError> {
    state
        .storage
        .connections()?
        .into_iter()
        .find(|v| v.config.id == id)
        .or_else(|| {
            state
                .devices
                .usb
                .read()
                .unwrap()
                .iter()
                .find(|p| p.config.id == id)
                .map(|p| StoredConnection {
                    config: p.config.clone(),
                    fingerprint: None,
                    private_key_path: None,
                    credential_id: None,
                })
        })
        .ok_or_else(|| CoreError::NotFound { path: id.into() })
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn save_connection(settings: ConnectionSettings) -> Result<(), ffi::CoreError> {
    let state = runtime()?;
    let _guard = state.devices.edit.lock().await;
    let c = settings.config;
    let old = state.storage.connections()?;
    if settings.credential_id.is_some()
        && old
            .iter()
            .any(|s| s.credential_id == settings.credential_id)
    {
        return Err(invalid("Enter the credential again when editing").into());
    }
    let record = StoredConnection {
        config: model::DeviceConfig {
            id: c.id.clone(),
            device_type: c.device_type.into(),
            name: c.name,
            host: c.host,
            port: c.port,
            username: c.username,
            root_path: c.root_path,
            share: c.share,
            domain: c.domain,
            url: c.url,
        },
        fingerprint: settings.fingerprint,
        private_key_path: settings.private_key_path,
        credential_id: settings.credential_id,
    };
    let session = timed(open(&state, &record)).await?;
    if state.registry.active_count() > 0 {
        return Err(invalid("Wait for active file operations").into());
    }
    state.storage.save_connection(&record)?;
    if let Some(previous) = old.iter().find(|s| s.config.id == c.id) {
        if let Some(id) = previous.credential_id.as_deref() {
            if let Err(error) = state.host_bridge.keychain_delete(key(id)) {
                state.storage.save_connection(previous)?;
                return Err(error);
            }
        }
    }
    // A user may save a phone already opened from the transient USB list.
    // Never resurrect a shadow session when the saved entry is forgotten.
    let ephemeral = state
        .devices
        .usb
        .read()
        .unwrap()
        .iter()
        .find(|phone| phone.matches(&record.config))
        .map(|phone| phone.config.id.clone());
    {
        let mut sessions = state.devices.sessions.write().unwrap();
        let mut wanted = state.devices.wanted.write().unwrap();
        if let Some(id) = ephemeral {
            if !old.iter().any(|s| s.config.id == id) {
                sessions.remove(&id);
                wanted.remove(&id);
            }
        }
        wanted.insert(c.id.clone(), Restore::new(record));
        sessions.insert(c.id, session);
    }
    notify(&state);
    Ok(())
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn connect_device(device_id: String) -> Result<(), ffi::CoreError> {
    let state = runtime()?;
    let _guard = state.devices.edit.lock().await;
    if state.storage.needs_setup(&device_id)? {
        return Err(CoreError::AuthRequired { device_id }.into());
    }
    let record = saved(&state, &device_id)?;
    let session = timed(open(&state, &record)).await?;
    state
        .devices
        .sessions
        .write()
        .unwrap()
        .insert(device_id.clone(), session);
    state
        .devices
        .wanted
        .write()
        .unwrap()
        .insert(device_id, Restore::new(record));
    notify(&state);
    Ok(())
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn disconnect_device(device_id: String, forget: bool) -> Result<(), ffi::CoreError> {
    let state = runtime()?;
    let _guard = state.devices.edit.lock().await;
    let record = saved(&state, &device_id)?;
    if state.registry.active_count() > 0 {
        return Err(invalid("Wait for active file operations").into());
    }
    if forget {
        if let Some(id) = record.credential_id {
            state.host_bridge.keychain_delete(key(&id))?;
        }
        state.storage.remove_connection(&device_id)?;
    }
    state.devices.wanted.write().unwrap().remove(&device_id);
    state.devices.sessions.write().unwrap().remove(&device_id);
    notify(&state);
    Ok(())
}

pub(super) fn mark_connection(
    state: &RuntimeState,
    id: &str,
    session: &Arc<Session>,
    failure: Option<&CoreError>,
) {
    let sessions = state.devices.sessions.read().unwrap();
    if !sessions.get(id).is_some_and(|s| Arc::ptr_eq(s, session)) {
        return;
    }
    if let Some(item) = state.devices.wanted.write().unwrap().get_mut(id) {
        match failure {
            None => {
                item.lost = false;
                item.failures = 0;
                item.after = Instant::now();
            }
            Some(
                CoreError::Io { .. } | CoreError::DeviceOffline { .. } | CoreError::Protocol { .. },
            ) => {
                item.lost = true;
            }
            _ => {}
        }
    }
}

/// Never replay a mutation. Only reopen the same endpoint and its read-only
/// directory listing. Do not hold the edit lock over a network request.
#[uniffi::export(async_runtime = "tokio")]
pub async fn recover_connections(wake: bool) -> Result<bool, ffi::CoreError> {
    let state = runtime()?;
    let Ok(_one) = state.devices.recovery.try_lock() else {
        return Ok(false);
    };
    if wake {
        for item in state.devices.wanted.write().unwrap().values_mut() {
            item.lost = true;
            item.after = Instant::now();
        }
    }
    let intents = state.devices.wanted.read().unwrap().clone();
    let mut changed = false;
    for (id, intent) in intents {
        if state.devices.shutdown.is_cancelled() || state.registry.active_count() > 0 {
            break;
        }
        if intent.after > Instant::now() {
            continue;
        }
        let previous = state.devices.sessions.read().unwrap().get(&id).cloned();
        if !intent.lost
            && previous
                .as_ref()
                .is_some_and(|s| s.io.connection_error().is_none())
        {
            continue;
        }
        let c = &intent.record.config;
        if c.device_type == Kind::Ios
            || (c.device_type == Kind::Android
                && !c.host.as_deref().is_some_and(|s| s.contains(':'))
                && c.port.unwrap_or(5037) == 5037)
        {
            let attached = state
                .devices
                .usb
                .read()
                .unwrap()
                .iter()
                .any(|p| p.matches(c) && p.pairing == model::PairingStatus::Paired);
            if !attached {
                continue;
            }
        }
        let result = tokio::select! {
            _ = state.devices.shutdown.cancelled() => break,
            ready = timed_for(Duration::from_secs(12), open(&state, &intent.record)) => ready,
        };
        let _edit = state.devices.edit.lock().await;
        if state.registry.active_count() > 0 {
            continue;
        }
        let mut sessions = state.devices.sessions.write().unwrap();
        let mut wanted = state.devices.wanted.write().unwrap();
        let Some(current) = wanted.get_mut(&id) else {
            continue;
        };
        // A disconnect, endpoint edit, successful read or manual reconnect
        // while the request was in flight takes precedence.
        if !Arc::ptr_eq(&current.record, &intent.record)
            || (intent.lost && !current.lost)
            || !matches!((previous.as_ref(), sessions.get(&id)), (None, None))
                && !previous
                    .as_ref()
                    .zip(sessions.get(&id))
                    .is_some_and(|(a, b)| Arc::ptr_eq(a, b))
        {
            continue;
        }
        match result {
            Ok(session) => {
                current.lost = false;
                current.failures = 0;
                sessions.insert(id, session);
                changed = true;
            }
            Err(err) => {
                changed |= sessions.remove(&id).is_some();
                if matches!(
                    err,
                    CoreError::AuthRequired { .. }
                        | CoreError::PairingRequired { .. }
                        | CoreError::PermissionDenied { .. }
                        | CoreError::ToolMissing { .. }
                ) {
                    wanted.remove(&id);
                } else {
                    current.failures = current.failures.saturating_add(1);
                    let delay = 4_u64 << current.failures.min(6);
                    current.after = Instant::now() + Duration::from_secs(delay);
                }
            }
        }
    }
    if changed {
        notify(&state);
    }
    Ok(changed)
}

pub(super) async fn preview(
    state: &RuntimeState,
    session: &Session,
    path: &str,
) -> Result<model::PreviewFileHandle, CoreError> {
    let meta = timed(session.io.stat(path))
        .await?
        .filter(|entry| entry.kind == FileKind::File)
        .ok_or_else(|| CoreError::NotFound { path: path.into() })?;
    let limit = fm_archive::MAX_PREVIEW;
    if meta.size > limit {
        return Err(CoreError::FileTooLarge { max_bytes: limit });
    }
    let dir = state.previews.temporary_directory()?;
    let dst = dir.path().join(
        Path::new(path)
            .file_name()
            .ok_or_else(|| invalid("Invalid preview name"))?,
    );
    let map_io = |e: std::io::Error| CoreError::Io {
        detail: e.to_string(),
    };
    let mut output = tokio::fs::File::create_new(&dst).await.map_err(map_io)?;
    let (read, write) = tokio::io::duplex(128 * 1024);
    let save = async move {
        let size = tokio::io::copy(&mut read.take(limit + 1), &mut output)
            .await
            .map_err(map_io)?;
        if size > limit {
            return Err(CoreError::FileTooLarge { max_bytes: limit });
        }
        if size != meta.size {
            return Err(invalid("Incomplete preview"));
        }
        output.flush().await.map_err(map_io)?;
        Ok::<_, CoreError>(size)
    };
    let (_, size) = timed_for(session.io.read_timeout(), async {
        tokio::try_join!(session.io.read_into(path, Box::new(write)), save)
    })
    .await?;
    Ok(state.previews.retain(dir, &dst, size))
}

#[derive(Clone, PartialEq, Eq)]
struct Phone {
    config: model::DeviceConfig,
    pairing: model::PairingStatus,
}

impl Phone {
    fn matches(&self, config: &model::DeviceConfig) -> bool {
        self.config.device_type == config.device_type
            && self.config.host == config.host
            && (config.device_type != Kind::Android
                || self.config.port.unwrap_or(5037) == config.port.unwrap_or(5037))
    }

    fn new(kind: Kind, serial: String, name: String, port: Option<u16>, authorized: bool) -> Self {
        Self {
            pairing: if authorized {
                model::PairingStatus::Paired
            } else {
                model::PairingStatus::Unpaired
            },
            config: model::DeviceConfig {
                id: uuid::Uuid::new_v4().to_string(),
                device_type: kind,
                name,
                host: Some(serial),
                port,
                root_path: Some(if kind == Kind::Ios { "/" } else { "/sdcard" }.into()),
                domain: None,
                username: None,
                share: None,
                url: None,
            },
        }
    }
}

fn ios(state: &RuntimeState) -> Result<IosLibrary, CoreError> {
    if let Some(lib) = state.devices.ios.get() {
        return Ok(lib.clone());
    }
    let path = state
        .host_bridge
        .resolve_bundled_tool(ffi::BundledTool::IosLibrary)
        .ok_or_else(|| CoreError::ToolMissing {
            tool_name: "libimobiledevice".into(),
        })?;
    // Only the trusted host supplies a path. Device settings contain just the UDID.
    let lib = unsafe { IosLibrary::load(Path::new(&path))? };
    Ok(state.devices.ios.get_or_init(|| lib).clone())
}

#[derive(uniffi::Record)]
pub struct IosTarget {
    pub udid: String,
    pub paired: bool,
}

async fn attached_ios(state: &RuntimeState) -> Result<Vec<IosTarget>, CoreError> {
    let library = ios(state)?;
    tokio::task::spawn_blocking(move || {
        let mut items = Vec::new();
        for udid in library.device_list()? {
            items.push(IosTarget {
                paired: library.is_paired(&udid),
                udid,
            });
        }
        Ok(items)
    })
    .await
    .map_err(|e| invalid(&e.to_string()))?
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn ios_targets() -> Result<Vec<IosTarget>, ffi::CoreError> {
    let state = runtime()?;
    Ok(timed(attached_ios(&state)).await?)
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn pair_ios(udid: String) -> Result<ffi::PairingStatus, ffi::CoreError> {
    let state = runtime()?;
    let lib = ios(&state)?;
    let key = udid.clone();
    let status = metadata::blocking(move || {
        let device = lib.connect(&key)?;
        let status = device.pair()?;
        if status == model::PairingStatus::Paired {
            device.lockdownd_handshake()?;
        }
        Ok(status)
    })
    .await?;
    if status == model::PairingStatus::Paired {
        let _guard = state.devices.edit.lock().await;
        let mut ids: Vec<_> = state
            .storage
            .connections()?
            .into_iter()
            .map(|s| s.config)
            .filter(|c| c.device_type == Kind::Ios && c.host.as_ref() == Some(&udid))
            .map(|c| c.id)
            .collect();
        for p in state.devices.usb.write().unwrap().iter_mut() {
            if p.config.device_type == Kind::Ios && p.config.host.as_ref() == Some(&udid) {
                p.pairing = status;
                ids.push(p.config.id.clone());
            }
        }
        state
            .devices
            .sessions
            .write()
            .unwrap()
            .retain(|id, s| !ids.contains(id) || s.io.connection_error().is_none());
        notify(&state);
    }
    Ok(status.into())
}

/// Discovery is ephemeral. It never writes SQLite, starts adb or initiates pairing.
/// Only an explicit connection opens the AFC sandbox or Android file service.
#[uniffi::export(async_runtime = "tokio")]
pub async fn refresh_usb(adb_port: Option<u16>) -> Result<bool, ffi::CoreError> {
    let state = runtime()?;
    let client = adb(adb_port);
    let (apple, android) = tokio::join!(
        timed_for(Duration::from_secs(5), attached_ios(&state)),
        timed_for(Duration::from_secs(3), client.host_devices())
    );
    let mut next = Vec::new();
    for target in apple.unwrap_or_default() {
        let suffix: String = target
            .udid
            .chars()
            .rev()
            .take(6)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect();
        next.push(Phone::new(
            Kind::Ios,
            target.udid,
            format!("iOS · {suffix}"),
            None,
            target.paired,
        ));
    }
    for target in android.unwrap_or_default() {
        if target.serial.contains(':') {
            continue;
        }
        let authorized = target.is_authorized();
        let name = target.model.unwrap_or_else(|| target.serial.clone());
        next.push(Phone::new(
            Kind::Android,
            target.serial,
            name,
            adb_port,
            authorized,
        ));
    }
    next.sort_by(|a, b| a.config.host.cmp(&b.config.host));
    let _guard = state.devices.edit.lock().await;
    let saved = state.storage.connections()?;
    let previous = state.devices.usb.read().unwrap().clone();
    let mut sessions = state.devices.sessions.write().unwrap();
    for p in &mut next {
        if let Some(old) = previous.iter().find(|o| o.matches(&p.config)) {
            p.config.id.clone_from(&old.config.id);
        } else if let Some(intent) = state
            .devices
            .wanted
            .read()
            .unwrap()
            .values()
            .find(|intent| p.matches(&intent.record.config))
        {
            p.config.id.clone_from(&intent.record.config.id);
        }
        let saved_id = saved
            .iter()
            .find(|s| p.matches(&s.config))
            .map(|s| &s.config.id);
        if sessions
            .get(saved_id.unwrap_or(&p.config.id))
            .is_some_and(|s| {
                matches!(
                    s.io.connection_error(),
                    Some(CoreError::PairingRequired { .. })
                )
            })
        {
            p.pairing = model::PairingStatus::Unpaired;
        }
    }
    let before = sessions.len();
    sessions.retain(|id, s| {
        let config = saved
            .iter()
            .map(|s| &s.config)
            .chain(previous.iter().map(|p| &p.config))
            .find(|c| c.id == *id);
        let Some(config) = config else {
            return true;
        };
        if !(config.device_type == Kind::Ios
            || (config.device_type == Kind::Android
                && config.port.unwrap_or(5037) == adb_port.unwrap_or(5037)
                && !config.host.as_deref().is_some_and(|v| v.contains(':'))))
        {
            return true;
        }
        next.iter().any(|p| {
            p.matches(config)
                && (p.pairing == model::PairingStatus::Paired
                    || matches!(
                        s.io.connection_error(),
                        Some(CoreError::PairingRequired { .. })
                    ))
        })
    });
    let changed = previous != next || before != sessions.len();
    drop(sessions);
    if changed {
        *state.devices.usb.write().unwrap() = next;
        notify(&state);
    }
    Ok(changed)
}
