//! Each installation is pinned to one ADB serial or hdc connect key.
//! Never infer a replacement target after a device disconnects.
use super::*;
use fm_adapter_android::{unix_mtime_u32, AdbClient, SyncStat};
use fm_transfer::local;
use model::{CoreError, FileOperationItemResult, FileOperationType as Op, FileTaskSnapshot};
use std::{collections::HashMap, path::Path, time::Instant};

#[derive(Clone, PartialEq)]
enum Stamp {
    Local(local::SourceIdentity, u64),
    Phone(SyncStat),
    Harmony(u64, String),
}
impl Stamp {
    fn size(&self) -> u64 {
        match self {
            Self::Local(_, n) | Self::Harmony(n, _) => *n,
            Self::Phone(v) => v.size.into(),
        }
    }
}

#[derive(Clone)]
pub(super) struct Plan {
    pub source: String,
    serial: String,
    backend: Backend,
    stamps: HashMap<String, Stamp>,
}

#[derive(Clone)]
enum Backend {
    Android { client: AdbClient, port: u16 },
    Harmony(fm_adapter_ohos::HdcTool),
}

fn invalid() -> CoreError {
    CoreError::Protocol {
        detail: "Invalid package or target".into(),
    }
}
fn io(e: impl ToString) -> CoreError {
    CoreError::Io {
        detail: e.to_string(),
    }
}
fn serial_of(id: &str) -> Result<&str, CoreError> {
    let key = id.strip_prefix("android:").unwrap_or(id);
    if key.is_empty() || key.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err(invalid());
    }
    Ok(key)
}
fn authorized(devices: &[fm_adapter_android::AdbDevice], id: &str) -> Result<(), CoreError> {
    let serial = serial_of(id)?;
    match devices
        .iter()
        .find(|d| d.serial == serial)
        .map(|d| &d.state)
    {
        Some(fm_adapter_android::AdbDeviceState::Device) => Ok(()),
        Some(fm_adapter_android::AdbDeviceState::Unauthorized) => Err(CoreError::PairingRequired {
            device_id: serial.into(),
        }),
        _ => Err(CoreError::DeviceOffline {
            device_id: serial.into(),
        }),
    }
}
fn quote(name: &str) -> String {
    format!("'{}'", name.replace('\'', "'\\''"))
}
fn parse_pm(bytes: &[u8]) -> Result<(), CoreError> {
    let text = String::from_utf8_lossy(bytes);
    if text.lines().any(|s| s.trim() == "Success") {
        return Ok(());
    }
    let code = if let Some((_, reason)) = text.split_once("Failure [") {
        reason.split([':', ']', '\n']).next().unwrap_or("").trim()
    } else if text.contains("Failed to parse APK file") {
        "INSTALL_PARSE_FAILED_EXCEPTION"
    } else {
        text.lines()
            .map(str::trim)
            .find(|l| {
                !l.is_empty() && !l.starts_with("Exception occurred") && !l.starts_with("at ")
            })
            .unwrap_or("UNKNOWN")
    };
    Err(io(code.chars().take(160).collect::<String>()))
}

impl Plan {
    pub fn destination(&self) -> String {
        match self.backend {
            Backend::Android { .. } => format!("android:{}", self.serial),
            Backend::Harmony(_) => format!("ohos:{}", self.serial),
        }
    }

    async fn target(&self, state: &RuntimeState) -> Result<(), CoreError> {
        match &self.backend {
            Backend::Android { client, .. } => {
                let devices =
                    devices::timed_for(Duration::from_secs(5), client.host_devices()).await?;
                authorized(&devices, &self.serial)
            }
            Backend::Harmony(hdc) => {
                if hdc
                    .targets(&state.devices.shutdown)
                    .await?
                    .contains(&self.serial)
                {
                    Ok(())
                } else {
                    Err(CoreError::DeviceOffline {
                        device_id: self.serial.clone(),
                    })
                }
            }
        }
    }

    pub async fn prepare(
        state: &RuntimeState,
        source: String,
        id: String,
        port: Option<u16>,
        paths: &[String],
    ) -> Result<Self, CoreError> {
        Self::build(
            state,
            source,
            serial_of(&id)?.to_owned(),
            Backend::Android {
                client: devices::adb(port),
                port: port.unwrap_or(5037),
            },
            paths,
        )
        .await
    }

    pub async fn prepare_hap(
        state: &RuntimeState,
        source: String,
        id: String,
        paths: &[String],
    ) -> Result<Self, CoreError> {
        let key = id.strip_prefix("ohos:").unwrap_or(&id);
        if !fm_adapter_ohos::output::valid_target(key) {
            return Err(invalid());
        }
        Self::build(
            state,
            source,
            key.to_owned(),
            Backend::Harmony(devices::hdc(state)?),
            paths,
        )
        .await
    }

    async fn build(
        state: &RuntimeState,
        source: String,
        serial: String,
        backend: Backend,
        paths: &[String],
    ) -> Result<Self, CoreError> {
        let extension = match backend {
            Backend::Harmony(_) => "hap",
            Backend::Android { .. } => "apk",
        };
        if paths.is_empty()
            || paths.iter().any(|p| {
                !devices::valid_path(p)
                    || !Path::new(p)
                        .extension()
                        .and_then(|v| v.to_str())
                        .is_some_and(|v| v.eq_ignore_ascii_case(extension))
            })
        {
            return Err(invalid());
        }
        let mut plan = Self {
            source,
            serial,
            backend,
            stamps: HashMap::new(),
        };
        plan.target(state).await?;
        for path in paths {
            let stamp = plan.stamp(state, path).await?;
            if plan.stamps.insert(path.clone(), stamp).is_some() {
                return Err(invalid());
            }
        }
        Ok(plan)
    }

    async fn stamp(&self, state: &RuntimeState, path: &String) -> Result<Stamp, CoreError> {
        if self.source == LOCAL_DEVICE_ID {
            let meta = tokio::fs::symlink_metadata(path).await.map_err(io)?;
            if !meta.is_file()
                || (matches!(self.backend, Backend::Android { .. }) && meta.len() > u32::MAX.into())
            {
                return Err(invalid());
            }
            let id = local::identify_sources(Op::AppInstall, std::slice::from_ref(path))?.remove(0);
            return Ok(Stamp::Local(id, meta.len()));
        }
        let session = state.devices.access(&self.source, path)?;
        let device = devices::saved(state, &self.source)?.config;
        if device.host.as_deref() != Some(self.serial.as_str()) {
            return Err(invalid());
        }
        let Backend::Android { client, port } = &self.backend else {
            if session.kind != model::DeviceType::Ohos {
                return Err(invalid());
            }
            let f = session
                .io
                .stat(path)
                .await?
                .filter(|f| f.kind == model::FileKind::File)
                .ok_or_else(invalid)?;
            return Ok(Stamp::Harmony(f.size, f.modified_time));
        };
        if session.kind != model::DeviceType::Android || device.port.unwrap_or(5037) != *port {
            return Err(invalid());
        }
        let stat = devices::timed(client.sync_stat(&self.serial, path)).await?;
        if stat.mode & 0o170000 != 0o100000 {
            return Err(invalid());
        }
        Ok(Stamp::Phone(stat))
    }

    async fn one(
        &self,
        state: &RuntimeState,
        path: &String,
        token: &CancellationToken,
        mut report: impl FnMut(u64, u8),
    ) -> Result<(), CoreError> {
        self.target(state).await?;
        let expected = self.stamps.get(path).ok_or_else(invalid)?;
        if &self.stamp(state, path).await? != expected {
            return Err(io("PACKAGE_CHANGED"));
        }
        let client = match &self.backend {
            Backend::Harmony(hdc) => {
                if token.is_cancelled() {
                    return Err(CoreError::Cancelled);
                }
                // Once dispatched we must report the actual system result even
                // if the user cancels the remainder of the batch.
                report(0, 100);
                return hdc
                    .install_hap(
                        &self.serial,
                        path,
                        self.source != LOCAL_DEVICE_ID,
                        &state.devices.shutdown,
                    )
                    .await;
            }
            Backend::Android { client, .. } => client,
        };
        let temp = format!(
            "/data/local/tmp/fileman-{}.apk",
            uuid::Uuid::new_v4().simple()
        );
        let send = async {
            match expected {
                Stamp::Local(_, size) => {
                    let mut file = tokio::fs::OpenOptions::new()
                        .read(true)
                        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                        .open(path)
                        .await
                        .map_err(io)?;
                    let mut last = Instant::now();
                    let n = client
                        .sync_send_progress(
                            &self.serial,
                            &temp,
                            &mut file,
                            unix_mtime_u32(),
                            Some(token),
                            |sent| {
                                if last.elapsed() >= Duration::from_millis(90) {
                                    last = Instant::now();
                                    report(sent, (sent * 100 / (*size).max(1)).min(99) as u8);
                                }
                            },
                        )
                        .await?;
                    if n != *size {
                        return Err(io("PACKAGE_CHANGED"));
                    }
                }
                Stamp::Harmony(..) => return Err(invalid()),
                Stamp::Phone(_) => {
                    let command =
                        format!("cp {} {} && printf FILEMAN_OK", quote(path), quote(&temp));
                    let value = client.shell(&self.serial, &command).await?;
                    if value != b"FILEMAN_OK" {
                        return Err(io("PACKAGE_COPY_FAILED"));
                    }
                }
            }
            if &self.stamp(state, path).await? != expected {
                return Err(io("PACKAGE_CHANGED"));
            }
            let staged = client.sync_stat(&self.serial, &temp).await?;
            if staged.mode & 0o170000 != 0o100000 || u64::from(staged.size) != expected.size() {
                return Err(io("PACKAGE_COPY_FAILED"));
            }
            Ok(())
        };
        let uploaded = tokio::select! {
            biased;
            _ = token.cancelled() => Err(CoreError::Cancelled),
            result = devices::timed_for(Duration::from_secs(1800), send) => result,
        };
        // pm install may finish after cancellation. Await and record its actual
        // response before stopping the batch; never delete the source package.
        let result = async {
            uploaded?;
            if token.is_cancelled() {
                return Err(CoreError::Cancelled);
            }
            report(expected.size(), 100);
            let command = format!("pm install -r -t {}", quote(&temp));
            let output = devices::timed_for(
                Duration::from_secs(600),
                client.shell(&self.serial, &command),
            )
            .await?;
            parse_pm(&output)
        }
        .await;
        let cleanup = format!("rm -f {} && printf FILEMAN_OK", quote(&temp));
        let cleaned =
            devices::timed_for(Duration::from_secs(8), client.shell(&self.serial, &cleanup)).await;
        if !matches!(&cleaned, Ok(bytes) if bytes == b"FILEMAN_OK") {
            eprintln!("Fileman: could not remove temporary Android package {temp}");
        }
        result
    }

    pub async fn run(
        &self,
        state: &RuntimeState,
        task: &mut FileTaskSnapshot,
        token: &CancellationToken,
    ) -> Result<(), CoreError> {
        task.progress.total_bytes = task
            .source_paths
            .iter()
            .map(|path| self.stamps[path].size())
            .sum();
        let mut failed = false;
        for i in 0..task.source_paths.len() {
            if token.is_cancelled() {
                return Err(CoreError::Cancelled);
            }
            let path = task.source_paths[i].clone();
            let size = self.stamps[&path].size();
            let before = task.progress.bytes_transferred;
            task.progress.current_file = Path::new(&path)
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned();
            task.progress.current_file_index = i as u32 + 1;
            task.progress.current_percent = Some(0);
            operations::publish(state, task);
            let outcome = self
                .one(state, &path, token, |n, pct| {
                    task.progress.current_percent = Some(pct);
                    task.progress.bytes_transferred = before + n.min(size);
                    operations::publish(state, task);
                })
                .await;
            let mut item = FileOperationItemResult {
                source_path: path,
                target_path: None,
                status: "completed".into(),
                bytes_processed: Some(size),
                error: None,
            };
            match outcome {
                Ok(()) => {}
                Err(CoreError::Cancelled) => {
                    item.status = "cancelled".into();
                    item.bytes_processed = None;
                    task.progress.item_results.push(item);
                    return Err(CoreError::Cancelled);
                }
                Err(error) => {
                    item.status = "failed".into();
                    item.error = Some(match error {
                        CoreError::Io { detail } => detail,
                        CoreError::DeviceOffline { .. } => "DEVICE_OFFLINE".into(),
                        CoreError::PairingRequired { .. } => "DEVICE_UNAUTHORIZED".into(),
                        e => e.to_string(),
                    });
                    item.bytes_processed = None;
                    failed = true;
                }
            }
            task.progress.item_results.push(item);
            task.progress.bytes_transferred = before + size;
            operations::publish(state, task);
        }
        if failed {
            Err(io(match self.backend {
                Backend::Android { .. } => "APK_INSTALL_FAILED",
                Backend::Harmony(_) => "HAP_INSTALL_FAILED",
            }))
        } else {
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn never_fall_back() {
        let devices = fm_adapter_android::parse_devices(
            "one\tdevice\ntwo\tdevice\nlocked\tunauthorized\nlost\toffline\n",
        )
        .unwrap();
        for id in ["one", "android:two"] {
            authorized(&devices, id).unwrap();
        }
        for id in ["android:", "missing", "android:lost", "locked"] {
            assert!(authorized(&devices, id).is_err());
        }
    }
    #[test]
    fn package_output() {
        assert!(parse_pm(b"Streaming\nSuccess\r\n").is_ok());
        assert!(
            parse_pm(b"Failure [INSTALL_FAILED_VERSION_DOWNGRADE: reason]")
                .unwrap_err()
                .to_string()
                .contains("INSTALL_FAILED_VERSION_DOWNGRADE")
        );
        assert!(parse_pm(b"java.io.IOException: Failed to parse APK file")
            .unwrap_err()
            .to_string()
            .contains("INSTALL_PARSE_FAILED"));
        assert!(parse_pm(b"not Success").is_err());
        assert_eq!(
            quote("/sdcard/it's here.apk"),
            "'/sdcard/it'\\''s here.apk'"
        );
    }
}
