//! Local metadata only. Credentials are held by the host Keychain.
use fm_model::{CoreError, FileColorTag};
use rusqlite::{params, Connection};
use std::{collections::HashMap, path::Path, sync::Mutex};

fn db_error(e: impl ToString) -> CoreError {
    CoreError::Io {
        detail: e.to_string(),
    }
}

#[derive(Clone)]
pub struct StoredConnection {
    pub config: fm_model::DeviceConfig,
    pub fingerprint: Option<String>,
    pub private_key_path: Option<String>,
    pub credential_id: Option<String>,
}
pub struct Storage(Mutex<Connection>);
mod migration;
pub use migration::Import;

impl Storage {
    pub fn open(path: &Path) -> Result<Self, CoreError> {
        let conn = Connection::open(path).map_err(db_error)?;
        conn.busy_timeout(std::time::Duration::from_secs(3))
            .map_err(db_error)?;
        conn.execute_batch(
            "PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS legacy_devices(
                original TEXT PRIMARY KEY, id TEXT UNIQUE NOT NULL, needs_setup INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS legacy_names(
                device TEXT NOT NULL, path TEXT NOT NULL, name TEXT NOT NULL, PRIMARY KEY(device,path)
            );
            CREATE TABLE IF NOT EXISTS connections(
                id TEXT PRIMARY KEY, config TEXT NOT NULL, fingerprint TEXT, key_path TEXT, credential_id TEXT
            );
            CREATE TABLE IF NOT EXISTS favorites(
                id INTEGER PRIMARY KEY, device TEXT NOT NULL, path TEXT NOT NULL,
                UNIQUE(device, path)
            );
            CREATE TABLE IF NOT EXISTS tags(
                device TEXT NOT NULL, path TEXT NOT NULL, parent TEXT NOT NULL,
                color TEXT NOT NULL, PRIMARY KEY(device, path, color)
            );
            CREATE INDEX IF NOT EXISTS tags_in_folder ON tags(device, parent);
            CREATE INDEX IF NOT EXISTS tags_by_color ON tags(device, color);
            CREATE TRIGGER IF NOT EXISTS legacy_setup AFTER UPDATE ON connections BEGIN
                UPDATE legacy_devices SET needs_setup=0 WHERE id=NEW.id;
            END;
            CREATE TRIGGER IF NOT EXISTS legacy_forget AFTER DELETE ON connections BEGIN
                DELETE FROM legacy_devices WHERE id=OLD.id;
                DELETE FROM tags WHERE device=OLD.id;
                DELETE FROM favorites WHERE device=OLD.id;
            END;
            CREATE TRIGGER IF NOT EXISTS favorite_forget AFTER DELETE ON favorites BEGIN
                DELETE FROM legacy_names WHERE device=OLD.device AND path=OLD.path;
            END;
        ",
        )
        .map_err(db_error)?;
        Ok(Self(Mutex::new(conn)))
    }

    pub fn connections(&self) -> Result<Vec<StoredConnection>, CoreError> {
        let conn = self.0.lock().unwrap();
        let mut stmt = conn
            .prepare(
                "SELECT config,fingerprint,key_path,credential_id FROM connections ORDER BY rowid",
            )
            .map_err(db_error)?;
        let mut rows = stmt.query([]).map_err(db_error)?;
        let mut devices = Vec::new();
        while let Some(row) = rows.next().map_err(db_error)? {
            let json: String = row.get(0).map_err(db_error)?;
            devices.push(StoredConnection {
                config: serde_json::from_str(&json).map_err(db_error)?,
                fingerprint: row.get(1).map_err(db_error)?,
                private_key_path: row.get(2).map_err(db_error)?,
                credential_id: row.get(3).map_err(db_error)?,
            });
        }
        Ok(devices)
    }

    pub fn save_connection(&self, device: &StoredConnection) -> Result<(), CoreError> {
        let json = serde_json::to_string(&device.config).map_err(db_error)?;
        self.0.lock().unwrap().execute(
            "INSERT INTO connections VALUES(?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET config=excluded.config,
             fingerprint=excluded.fingerprint,key_path=excluded.key_path,credential_id=excluded.credential_id",
            params![device.config.id,json,device.fingerprint,device.private_key_path,device.credential_id]
        ).map_err(db_error)?;
        Ok(())
    }

    pub fn remove_connection(&self, id: &str) -> Result<(), CoreError> {
        self.0
            .lock()
            .unwrap()
            .execute("DELETE FROM connections WHERE id=?", [id])
            .map_err(db_error)?;
        Ok(())
    }

    pub fn favorites(&self, device: &str) -> Result<Vec<String>, CoreError> {
        let conn = self.0.lock().unwrap();
        let mut stmt = conn
            .prepare("SELECT path FROM favorites WHERE device=? ORDER BY id")
            .map_err(db_error)?;
        let rows = stmt
            .query_map([device], |row| row.get(0))
            .map_err(db_error)?;
        rows.collect::<Result<_, _>>().map_err(db_error)
    }

    pub fn set_favorite(&self, device: &str, path: &str, enabled: bool) -> Result<(), CoreError> {
        let conn = self.0.lock().unwrap();
        let sql = if enabled {
            "INSERT OR IGNORE INTO favorites(device,path) VALUES(?,?)"
        } else {
            "DELETE FROM favorites WHERE device=? AND path=?"
        };
        conn.execute(sql, params![device, path]).map_err(db_error)?;
        Ok(())
    }

    pub fn set_tags(
        &self,
        device: &str,
        paths: &[String],
        colors: &[FileColorTag],
    ) -> Result<(), CoreError> {
        let mut conn = self.0.lock().unwrap();
        let tx = conn.transaction().map_err(db_error)?;
        for path in paths {
            let parent = Path::new(path)
                .parent()
                .and_then(Path::to_str)
                .unwrap_or("/");
            tx.execute(
                "DELETE FROM tags WHERE device=? AND path=?",
                params![device, path],
            )
            .map_err(db_error)?;
            for color in colors {
                tx.execute(
                    "INSERT OR IGNORE INTO tags(device,path,parent,color) VALUES(?,?,?,?)",
                    params![
                        device,
                        path,
                        parent,
                        serde_json::to_string(color).map_err(db_error)?
                    ],
                )
                .map_err(db_error)?;
            }
        }
        tx.commit().map_err(db_error)
    }

    pub fn tags_in(
        &self,
        device: &str,
        parent: &str,
    ) -> Result<HashMap<String, Vec<FileColorTag>>, CoreError> {
        let conn = self.0.lock().unwrap();
        let mut stmt = conn
            .prepare("SELECT path,color FROM tags WHERE device=? AND parent=? ORDER BY rowid")
            .map_err(db_error)?;
        let mut rows = stmt.query(params![device, parent]).map_err(db_error)?;
        let mut map: HashMap<String, Vec<FileColorTag>> = HashMap::new();
        while let Some(row) = rows.next().map_err(db_error)? {
            let color: String = row.get(1).map_err(db_error)?;
            map.entry(row.get(0).map_err(db_error)?)
                .or_default()
                .push(serde_json::from_str(&color).map_err(db_error)?);
        }
        Ok(map)
    }

    pub fn find_by_tag(&self, device: &str, color: FileColorTag) -> Result<Vec<String>, CoreError> {
        let conn = self.0.lock().unwrap();
        let mut stmt = conn
            .prepare("SELECT path FROM tags WHERE device=? AND color=? ORDER BY path")
            .map_err(db_error)?;
        let rows = stmt
            .query_map(
                params![device, serde_json::to_string(&color).map_err(db_error)?],
                |row| row.get(0),
            )
            .map_err(db_error)?;
        rows.collect::<Result<_, _>>().map_err(db_error)
    }

    /// Keep descendants aligned when a folder is moved or removed. Avoid LIKE
    /// wildcards so filenames containing '%' and '_' never match another tree.
    pub fn relocate(&self, device: &str, old: &str, new: Option<&str>) -> Result<(), CoreError> {
        let mut conn = self.0.lock().unwrap();
        let tx = conn.transaction().map_err(db_error)?;
        for table in ["tags", "legacy_names", "favorites"] {
            let matches = "device=?1 AND (path=?2 OR substr(path,1,length(?2)+1)=?2||'/')";
            if let Some(new) = new {
                let parent = Path::new(new)
                    .parent()
                    .and_then(Path::to_str)
                    .unwrap_or("/");
                if table == "tags" {
                    tx.execute(&format!("UPDATE tags SET parent=CASE WHEN path=?2 THEN ?4 ELSE ?3||substr(parent,length(?2)+1) END WHERE {matches}"),
                        params![device,old,new,parent]).map_err(db_error)?;
                }
                tx.execute(&format!("UPDATE OR REPLACE {table} SET path=?3||substr(path,length(?2)+1) WHERE {matches}"),
                    params![device,old,new]).map_err(db_error)?;
            } else {
                tx.execute(
                    &format!("DELETE FROM {table} WHERE {matches}"),
                    params![device, old],
                )
                .map_err(db_error)?;
            }
        }
        tx.commit().map_err(db_error)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn persistent_favorites_and_tags_follow_subtrees() {
        let tmp = tempfile::tempdir().unwrap();
        let db = tmp.path().join("metadata.db");
        let storage = Storage::open(&db).unwrap();
        let paths = ["/foo%/中文".into(), "/foobar/a".into()];
        storage
            .set_tags("local", &paths, &[FileColorTag::Red, FileColorTag::Blue])
            .unwrap();
        storage.set_favorite("local", "/foo%", true).unwrap();
        storage.set_favorite("local", "/foo%", true).unwrap();
        storage.relocate("local", "/foo%", Some("/bar")).unwrap();
        drop(storage);
        let storage = Storage::open(&db).unwrap();
        assert_eq!(storage.favorites("local").unwrap(), ["/bar"]);
        assert_eq!(
            storage.tags_in("local", "/bar").unwrap()["/bar/中文"].len(),
            2
        );
        storage.relocate("local", "/bar", None).unwrap();
        assert_eq!(
            storage.find_by_tag("local", FileColorTag::Red).unwrap(),
            ["/foobar/a"]
        );
        assert!(storage.favorites("local").unwrap().is_empty());
    }
}
