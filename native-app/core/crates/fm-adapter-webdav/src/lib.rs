//! WebDAV with a scoped URL, DAV properties and bounded streaming bodies.
mod session;
pub use session::DavSession;

use fm_model::{CoreError, DeviceCapabilities};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WebDavEndpoint {
    pub base_url: String,
    pub username: Option<String>,
}

impl WebDavEndpoint {
    pub fn new(base_url: impl Into<String>, username: Option<String>) -> Result<Self, CoreError> {
        let normalized = normalize_base_url(&base_url.into())?;
        Ok(Self {
            base_url: normalized,
            username,
        })
    }

    pub fn join(&self, path: &str) -> String {
        let base = self.base_url.trim_end_matches('/');
        if path.is_empty() || path == "/" {
            return format!("{base}/");
        }
        format!("{base}/{}", path.trim_start_matches('/'))
    }
}

pub fn normalize_base_url(raw: &str) -> Result<String, CoreError> {
    let trimmed = raw.trim().trim_end_matches('/');
    let rest = trimmed
        .strip_prefix("https://")
        .or_else(|| trimmed.strip_prefix("http://"))
        .ok_or_else(|| CoreError::Protocol {
            detail: format!("webdav url must be http(s)://: {raw}"),
        })?;
    if rest.is_empty() || rest.starts_with('/') {
        return Err(CoreError::Protocol {
            detail: format!("webdav url missing host: {raw}"),
        });
    }
    let scheme = if trimmed.starts_with("https://") {
        "https://"
    } else {
        "http://"
    };
    Ok(format!("{scheme}{rest}"))
}

pub fn capabilities() -> DeviceCapabilities {
    DeviceCapabilities::webdav()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn url_normalization_and_join() {
        let ep = WebDavEndpoint::new("https://dav.example.com/remote.php/webdav/", None).unwrap();
        assert_eq!(ep.base_url, "https://dav.example.com/remote.php/webdav");
        assert_eq!(
            ep.join("/media/clip.mkv"),
            "https://dav.example.com/remote.php/webdav/media/clip.mkv"
        );
        assert_eq!(ep.join("/"), "https://dav.example.com/remote.php/webdav/");
        assert!(normalize_base_url("ftp://example.com").is_err());
        assert!(normalize_base_url("https:///path").is_err());
        assert_eq!(
            normalize_base_url("http://dav.lan:8080/dav"),
            Ok("http://dav.lan:8080/dav".into())
        );
    }

    #[test]
    fn webdav_capabilities_match_truth_source() {
        let caps = capabilities();
        assert!(caps.can_stream && caps.can_grep_content);
        assert!(!caps.can_symlink && !caps.can_chmod && !caps.can_chown);
    }
}
