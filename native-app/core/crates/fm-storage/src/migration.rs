use super::{db_error, Storage};
use fm_model::{CoreError, DeviceConfig, DeviceType, FileColorTag};
use rusqlite::{params, OptionalExtension};
use std::path::Path;

#[derive(Default)]
pub struct Import {
    pub devices: Vec<(String, DeviceConfig)>,
    pub bookmarks: Vec<(String, String, String)>,
    pub tags: Vec<(String, String, FileColorTag)>,
}

impl Storage {
    pub fn edit_bookmark(
        &self,
        device: &str,
        path: &str,
        name: Option<String>,
        up: bool,
    ) -> Result<(), CoreError> {
        let mut db = self.0.lock().unwrap();
        let tx = db.transaction().map_err(db_error)?;
        let id: i64 = tx
            .query_row(
                "SELECT id FROM favorites WHERE device=? AND path=?",
                params![device, path],
                |row| row.get(0),
            )
            .map_err(db_error)?;
        if let Some(name) = name {
            let name = name.trim();
            if name.is_empty() {
                tx.execute(
                    "DELETE FROM legacy_names WHERE device=? AND path=?",
                    params![device, path],
                )
                .map_err(db_error)?;
            } else {
                tx.execute(
                    "INSERT OR REPLACE INTO legacy_names VALUES(?,?,?)",
                    params![device, path, name],
                )
                .map_err(db_error)?;
            }
        } else {
            let query = if up {
                "SELECT max(id) FROM favorites WHERE device=? AND id<?"
            } else {
                "SELECT min(id) FROM favorites WHERE device=? AND id>?"
            };
            let other: Option<i64> = tx
                .query_row(query, params![device, id], |row| row.get(0))
                .map_err(db_error)?;
            if let Some(other) = other {
                tx.execute("UPDATE favorites SET id=-1 WHERE id=?", [id])
                    .map_err(db_error)?;
                tx.execute("UPDATE favorites SET id=? WHERE id=?", [id, other])
                    .map_err(db_error)?;
                tx.execute("UPDATE favorites SET id=? WHERE id=-1", [other])
                    .map_err(db_error)?;
            }
        }
        tx.commit().map_err(db_error)
    }

    pub fn needs_setup(&self, id: &str) -> Result<bool, CoreError> {
        self.0
            .lock()
            .unwrap()
            .query_row(
                "SELECT EXISTS (SELECT 1 FROM legacy_devices WHERE id=? AND needs_setup=1)",
                [id],
                |row| row.get(0),
            )
            .map_err(db_error)
    }

    pub fn empty(&self) -> Result<bool, CoreError> {
        self.0.lock().unwrap().query_row(
            "SELECT NOT EXISTS (SELECT 1 FROM connections UNION ALL SELECT 1 FROM favorites UNION ALL SELECT 1 FROM tags)",
            [], |row| row.get(0),
        ).map_err(db_error)
    }

    pub fn original_id(&self, legacy: &str) -> Result<Option<String>, CoreError> {
        self.0
            .lock()
            .unwrap()
            .query_row(
                "SELECT id FROM legacy_devices WHERE original=?",
                [legacy],
                |row| row.get(0),
            )
            .optional()
            .map_err(db_error)
    }

    pub fn bookmark_names(
        &self,
        device: &str,
    ) -> Result<std::collections::HashMap<String, String>, CoreError> {
        let conn = self.0.lock().unwrap();
        let mut stmt = conn
            .prepare("SELECT path,name FROM legacy_names WHERE device=?")
            .map_err(db_error)?;
        let rows = stmt
            .query_map([device], |row| Ok((row.get(0)?, row.get(1)?)))
            .map_err(db_error)?;
        rows.collect::<Result<_, _>>().map_err(db_error)
    }

    pub fn import_legacy(&self, data: &Import) -> Result<(usize, usize, usize), CoreError> {
        let mut db = self.0.lock().unwrap();
        let tx = db.transaction().map_err(db_error)?;
        let (mut devices, mut bookmarks, mut tags) = (0, 0, 0);
        for (original, config) in &data.devices {
            let setup = matches!(
                config.device_type,
                DeviceType::Ssh | DeviceType::Smb | DeviceType::Webdav
            );
            tx.execute(
                "INSERT INTO legacy_devices VALUES(?,?,?)",
                params![original, config.id, setup],
            )
            .map_err(db_error)?;
            devices += tx
                .execute(
                    "INSERT INTO connections (id,config) VALUES(?,?)",
                    params![config.id, serde_json::to_string(config).map_err(db_error)?],
                )
                .map_err(db_error)?;
        }
        for (id, path, name) in &data.bookmarks {
            let inserted = tx
                .execute(
                    "INSERT OR IGNORE INTO favorites(device,path) VALUES(?,?)",
                    params![id, path],
                )
                .map_err(db_error)?;
            bookmarks += inserted;
            if inserted != 0 && !name.is_empty() {
                tx.execute(
                    "INSERT INTO legacy_names VALUES(?,?,?)",
                    params![id, path, name],
                )
                .map_err(db_error)?;
            }
        }
        for (id, path, color) in &data.tags {
            let parent = Path::new(path)
                .parent()
                .and_then(Path::to_str)
                .unwrap_or("/");
            tags += tx
                .execute(
                    "INSERT OR IGNORE INTO tags(device,path,parent,color) VALUES(?,?,?,?)",
                    params![
                        id,
                        path,
                        parent,
                        serde_json::to_string(color).map_err(db_error)?
                    ],
                )
                .map_err(db_error)?;
        }
        tx.commit().map_err(db_error)?;
        Ok((devices, bookmarks, tags))
    }
}
