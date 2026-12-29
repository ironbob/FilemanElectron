//! Import explicit, non-secret Electron metadata without opening connections.
use super::{devices, ffi, metadata, runtime};
use fm_model::{CoreError, DeviceConfig, DeviceType as Kind};
use fm_storage::{Import, Storage};
use serde_json::{json, Value};
use std::{collections::HashMap, path::Path};

mod local_store;

#[uniffi::export(async_runtime = "tokio")]
pub async fn can_offer_import() -> Result<bool, ffi::CoreError> {
    Ok(runtime()?.storage.empty()?)
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn favorite_names(device_id: String) -> Result<HashMap<String, String>, ffi::CoreError> {
    Ok(runtime()?.storage.bookmark_names(&device_id)?)
}

fn fail() -> CoreError {
    CoreError::Protocol {
        detail: "Invalid Fileman config.json".into(),
    }
}

fn text(v: &Value) -> Option<&str> {
    v.as_str()
        .filter(|s| !s.trim().is_empty() && s.len() <= 4096 && !s.chars().any(char::is_control))
}

fn endpoint(raw: &Value, original: &str) -> Option<DeviceConfig> {
    let kind: Kind = serde_json::from_value(raw["type"].clone()).ok()?;
    let mut c = DeviceConfig::new(
        uuid::Uuid::new_v4().to_string(),
        kind,
        text(&raw["name"]).unwrap_or("Fileman"),
    );
    let root = text(&raw["rootPath"]).unwrap_or(match kind {
        Kind::Android => "/sdcard",
        Kind::Ohos => "/storage/media/100/local/files",
        _ => "/",
    });
    if !devices::valid_path(root) {
        return None;
    }
    c.root_path = Some(root.into());
    if let Some(port) = raw["port"].as_u64() {
        c.port = Some(u16::try_from(port).ok().filter(|&p| p > 0)?);
    }
    let host = text(&raw["host"]);
    match kind {
        Kind::Local => return None,
        Kind::Android | Kind::Ios | Kind::Ohos => {
            let key = host.or_else(|| original.split_once(':').map(|v| v.1))?;
            if !fm_adapter_ohos::output::valid_target(key) {
                return None;
            }
            c.host = Some(key.into());
        }
        Kind::Webdav => {
            let url = text(&raw["url"]).or(host)?;
            if !url.starts_with("https://") && !url.starts_with("http://") {
                return None;
            }
            if url.contains(['@', '?', '#', '\\']) {
                return None;
            }
            c.url = Some(url.into());
            c.username = text(&raw["username"]).map(String::from);
        }
        Kind::Ssh | Kind::Smb => {
            let name = host?;
            if name.contains(['@', '/', '\\', '?', '#']) {
                return None;
            }
            c.host = Some(name.into());
            c.username = text(&raw["username"]).map(String::from);
            if kind == Kind::Smb {
                c.share = text(&raw["share"]).map(String::from);
                c.domain = text(&raw["domain"]).map(String::from);
            }
        }
    }
    Some(c)
}

fn rows<'a>(config: &'a Value, key: &str) -> impl Iterator<Item = &'a Value> {
    config
        .get(key)
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
}

fn migrate(db: &Storage, path: &Path) -> Result<String, CoreError> {
    use std::io::Read;
    use std::os::unix::fs::OpenOptionsExt;
    const MAX: usize = 32 * 1024 * 1024;
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .map_err(|_| fail())?;
    if !file.metadata().map_err(|_| fail())?.is_file() {
        return Err(fail());
    }
    let mut data = Vec::new();
    file.take((MAX + 1) as u64)
        .read_to_end(&mut data)
        .map_err(|_| fail())?;
    if data.len() > MAX {
        return Err(CoreError::FileTooLarge {
            max_bytes: MAX as u64,
        });
    }
    let cfg: Value = serde_json::from_slice(&data).map_err(|_| fail())?;
    if !cfg["devices"].is_array()
        && !cfg["favorites"].is_array()
        && !cfg["colorTags"].is_array()
        && !cfg["settings"].is_object()
    {
        return Err(fail());
    }
    let mut import = Import::default();
    let mut ids = HashMap::from([("local".to_string(), "local".to_string())]);
    let mut skipped = 0;
    for raw in rows(&cfg, "devices") {
        let Some(id) = text(&raw["id"]) else {
            skipped += 1;
            continue;
        };
        if ids.contains_key(id) {
            continue;
        }
        if let Some(existing) = db.original_id(id)? {
            ids.insert(id.into(), existing);
            continue;
        }
        if let Some(c) = endpoint(raw, id) {
            ids.insert(id.into(), c.id.clone());
            import.devices.push((id.to_string(), c));
        } else {
            skipped += 1;
        }
    }
    let location = |item: &Value| -> Option<(String, String)> {
        let id = ids.get(text(&item["deviceId"]).unwrap_or("local"))?;
        let path = text(&item["path"])?;
        devices::valid_path(path).then(|| (id.clone(), path.to_string()))
    };
    for row in rows(&cfg, "favorites") {
        if let Some((id, path)) = location(row) {
            import
                .bookmarks
                .push((id, path, text(&row["name"]).unwrap_or("").into()));
        } else {
            skipped += 1;
        }
    }
    for row in rows(&cfg, "colorTags") {
        if let (Some((id, path)), Ok(color)) =
            (location(row), serde_json::from_value(row["color"].clone()))
        {
            import.tags.push((id, path, color));
        } else {
            skipped += 1;
        }
    }
    let extra = local_store::read(
        &path
            .parent()
            .ok_or_else(fail)?
            .join("Local Storage/leveldb"),
    );
    let recent: Vec<_> = rows(&extra, "fileman-recent-locations")
        .chain(rows(&cfg, "recentLocations"))
        .filter_map(location)
        .take(50)
        .map(|(id, path)| json!({"deviceId":id, "path":path}))
        .collect();
    let state = &extra["fileman-tabs-state"];
    let tabs: Vec<_> = rows(state, "tabs").take(100).filter_map(|tab| {
        let panes: Vec<_> = rows(tab, "panes").take(2).filter_map(|pane| {
            let (device, path) = location(pane)?;
            let index = pane["historyIndex"].as_u64().unwrap_or(0) as usize;
            let mut back = Vec::new();
            let mut forward = Vec::new();
            for (i, item) in rows(pane, "history").enumerate() {
                if let Some(path) = text(item).filter(|s| devices::valid_path(s)) {
                    if i < index { back.push(path); }
                    if i > index { forward.push(path); }
                }
            }
            forward.reverse();
            Some(json!({"device":device, "path":path, "active":pane["id"] == tab["activePaneId"],
                "view":text(&pane["viewMode"]), "grid":text(&pane["gridSize"]), "back":back, "forward":forward}))
        }).collect();
        if panes.is_empty() { return None; }
        Some(json!({"panes":panes, "active":tab["id"] == state["activeTabId"],
                    "pinned":tab["pinned"].as_bool(), "alias":text(&tab["titleAlias"])}))
    }).collect();
    let settings = &cfg["settings"];
    let (devices, bookmarks, tags) = db.import_legacy(&import)?;
    let schemes = extra
        .get("fileman.logAnalysis.customSchemes")
        .or_else(|| cfg.get("logSchemes"));
    Ok(json!({
        "devices":devices, "favorites":bookmarks, "tags":tags, "skipped":skipped, "recent":recent,
        "hexPrefs":extra.get("fileman-hex-prefs"), "columnWidths":extra.get("fileman-list-col-widths"),
        "sidebarWidth":extra.get("fileman-finder-sidebar-width"),
        "inspectorWidth":extra.get("fileman-task-drawer-width"),
        "lastAndroid":text(&extra["fileman-apk-install-target"]),
        "lastHarmony":text(&extra["fileman-hap-install-target"]),
        "theme":extra.get("theme"), "searchHistory":extra.get("fileman-search-history"),
        "permissions":settings["showPermissions"].as_bool(),
        "hidden":settings["showHiddenFiles"].as_bool(), "refresh":settings["autoRefresh"].as_bool(),
        "language":text(&extra["locale"]).or_else(|| text(&settings["locale"])),
        "confirmDelete":settings["confirmDelete"].as_bool(), "tabs":tabs,
        "levels":extra.get("fileman.logAnalysis.customLevelWords"),
        "filterHistory":extra.get("fileman.logAnalysis.filterHistory"),
        "activeScheme":extra.get("fileman.logAnalysis.activeSchemeId"), "view":text(&settings["defaultView"]),
        "schemes":schemes, "filters":extra.get("fileman.logAnalysis.filterFavorites"),
        "storageSkipped": extra.is_null()
    })
    .to_string())
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn migrate_electron_config(path: String) -> Result<String, ffi::CoreError> {
    let state = runtime()?;
    let _guard = state.devices.edit.lock().await;
    let db = state.storage.clone();
    metadata::blocking(move || migrate(&db, Path::new(&path))).await
}
