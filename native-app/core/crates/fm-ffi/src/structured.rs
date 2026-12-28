//! Immutable structured previews. Inputs are local paths, including read-only
//! temporary handles resolved by the existing remote/archive preview service.
use super::*;
use fm_text::{delimited, json};
use model::CoreError;
use serde_json::Value;
use std::{io::Read, os::unix::fs::OpenOptionsExt};

#[derive(uniffi::Object)]
pub struct StructuredPreview {
    source: String,
    table: Option<delimited::Table>,
    root: Option<Value>,
    invalid: Option<String>,
    partial: bool,
}

#[derive(uniffi::Record)]
pub struct StructuredInfo {
    pub headers: Vec<String>,
    pub rows: Vec<Vec<String>>,
    pub total: u64,
    pub delimiter: String,
    pub clipped: bool,
    pub invalid: Option<String>,
    pub partial: bool,
    pub is_json: bool,
    pub children: u64,
}

#[derive(uniffi::Record)]
pub struct JsonChild {
    pub key: String,
    pub summary: String,
    pub children: u64,
}

fn error(detail: impl ToString) -> CoreError {
    CoreError::Io {
        detail: detail.to_string(),
    }
}
fn count(value: &Value) -> u64 {
    match value {
        Value::Array(a) => a.len() as u64,
        Value::Object(o) => o.len() as u64,
        _ => 0,
    }
}
fn node(key: String, value: &Value) -> JsonChild {
    let children = count(value);
    let summary = match value {
        Value::Array(_) => format!("[{children}]"),
        Value::Object(_) => format!("{{{children}}}"),
        Value::String(s) if s.len() > 256 => {
            let mut p: String = s.chars().take(256).collect();
            if p.len() < s.len() {
                p.push('…');
            }
            Value::String(p).to_string()
        }
        _ => value.to_string(),
    };
    JsonChild {
        key,
        summary,
        children,
    }
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn load_structured_preview(
    path: String,
    is_json: bool,
) -> Result<Arc<StructuredPreview>, ffi::CoreError> {
    metadata::blocking(move || {
        let file = std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(&path)
            .map_err(error)?;
        let meta = file.metadata().map_err(error)?;
        if !meta.is_file() {
            return Err(error("Not a regular file"));
        }
        let limit = if is_json {
            16 * 1024 * 1024
        } else {
            64 * 1024 * 1024
        };
        let mut bytes = vec![];
        file.take(limit + 1)
            .read_to_end(&mut bytes)
            .map_err(error)?;
        let mut partial = bytes.len() as u64 > limit;
        if partial {
            bytes.truncate(2 * 1024 * 1024);
        }
        let source = match String::from_utf8(bytes) {
            Ok(s) => s,
            Err(e) if partial && e.utf8_error().error_len().is_none() => {
                String::from_utf8_lossy(&e.as_bytes()[..e.utf8_error().valid_up_to()]).into_owned()
            }
            Err(e) => return Err(error(e)),
        };
        let mut table = None;
        let mut root = None;
        let mut invalid = None;
        if is_json {
            // Bound DOM amplification for dense arrays or millions of small objects.
            let dense = source
                .bytes()
                .filter(|c| matches!(c, b'{' | b'[' | b','))
                .nth(300_000)
                .is_some();
            partial |= dense;
            if !partial {
                match serde_json::from_str(source.strip_prefix('\u{feff}').unwrap_or(&source)) {
                    Ok(v) => root = Some(v),
                    Err(e) => invalid = Some(e.to_string()),
                }
            }
        } else {
            table = Some(delimited::parse(&source));
        }
        Ok(Arc::new(StructuredPreview {
            source,
            table,
            root,
            invalid,
            partial,
        }))
    })
    .await
}

#[uniffi::export]
impl StructuredPreview {
    pub fn info(&self) -> StructuredInfo {
        let mut info = StructuredInfo {
            headers: vec![],
            rows: vec![],
            total: 0,
            delimiter: String::new(),
            clipped: false,
            is_json: self.root.is_some(),
            invalid: self.invalid.clone(),
            partial: self.partial,
            children: self.root.as_ref().map_or(0, count),
        };
        if let Some(table) = &self.table {
            info.headers = table.headers.clone();
            info.rows = table.rows.clone();
            info.total = table.total;
            info.clipped = table.clipped;
            info.delimiter = table.delimiter.to_string();
        }
        info
    }

    pub fn csv_order(&self, column: u32, descending: bool) -> Vec<u32> {
        self.table
            .as_ref()
            .map_or_else(Vec::new, |t| t.order(column as usize, descending))
    }
    pub fn source(&self) -> String {
        self.source.clone()
    }
    pub fn json_children(&self, keys: Vec<String>, offset: u64) -> Vec<JsonChild> {
        let Some(mut value) = self.root.as_ref() else {
            return vec![];
        };
        for key in &keys {
            let Some(v) = json::child(value, key) else {
                return vec![];
            };
            value = v;
        }
        match value {
            Value::Array(a) => a
                .iter()
                .enumerate()
                .skip(offset as usize)
                .take(200)
                .map(|(i, v)| node(i.to_string(), v))
                .collect(),
            Value::Object(o) => o
                .iter()
                .skip(offset as usize)
                .take(200)
                .map(|(key, v)| node(key.clone(), v))
                .collect(),
            _ => vec![],
        }
    }
    pub fn json_query(&self, path: String) -> Result<String, ffi::CoreError> {
        let root = self.root.as_ref().ok_or_else(|| error("Invalid JSON"))?;
        Ok(json::query(root, &path).map_err(error)?)
    }
    pub fn type_script(&self) -> Option<String> {
        self.root.as_ref().and_then(json::interfaces)
    }
    pub fn format_json(&self) -> Result<String, ffi::CoreError> {
        if self.root.is_none() || self.partial {
            return Err(error("Invalid or partial JSON").into());
        }
        Ok(json::pretty(&self.source).map_err(error)?)
    }
}
