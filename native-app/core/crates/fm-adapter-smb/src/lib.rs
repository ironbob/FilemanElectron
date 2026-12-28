//! SMB2/3 share adapter. The standalone streaming probe uses the optional
//! link-time bindings, the application loads its signed dylib on demand.
mod session;
pub use session::{server, SmbSession};

use fm_model::{CoreError, DeviceCapabilities};

#[derive(Clone, PartialEq, Eq)]
pub struct SmbEndpoint {
    pub server: String,
    pub share: String,
    pub user: String,
    pub password: String,
    pub domain: String,
}

impl SmbEndpoint {
    pub fn new(
        server: impl Into<String>,
        share: impl Into<String>,
        user: impl Into<String>,
        password: impl Into<String>,
    ) -> Self {
        Self {
            server: server.into(),
            share: share.into(),
            user: user.into(),
            password: password.into(),
            domain: String::new(),
        }
    }

    pub fn with_domain(mut self, domain: impl Into<String>) -> Self {
        self.domain = domain.into();
        self
    }
}

pub fn capabilities() -> DeviceCapabilities {
    DeviceCapabilities::smb()
}

#[cfg(feature = "libsmb2")]
pub mod ffi;

#[cfg(feature = "libsmb2")]
pub use ffi::{Smb2Client, SMB2_SIGNING_ENABLED};

/// Parse `smb://[domain;][user@]host[:port]/share[/path]` into endpoint components.
pub fn parse_smb_url(url: &str) -> Result<(SmbEndpoint, String), CoreError> {
    let rest = url
        .strip_prefix("smb://")
        .ok_or_else(|| CoreError::Protocol {
            detail: format!("smb url must start with smb://: {url}"),
        })?;
    let (authority, path) = rest.split_once('/').unwrap_or((rest, ""));
    let mut parts = path.splitn(2, '/');
    let share = parts.next().unwrap_or("").to_string();
    let inner = parts
        .next()
        .unwrap_or("")
        .trim_start_matches('/')
        .to_string();
    if share.is_empty() {
        return Err(CoreError::Protocol {
            detail: format!("smb url missing share: {url}"),
        });
    }
    let (domain, user_part) = authority
        .split_once(';')
        .map(|(d, u)| (d.to_string(), u))
        .unwrap_or((String::new(), authority));
    let (user, host) = user_part
        .split_once('@')
        .map(|(u, h)| (u.to_string(), h))
        .unwrap_or((String::new(), user_part));
    if host.is_empty() {
        return Err(CoreError::Protocol {
            detail: format!("smb url missing host: {url}"),
        });
    }
    let endpoint = SmbEndpoint {
        server: host.to_string(),
        share,
        user,
        password: String::new(),
        domain,
    };
    Ok((endpoint, inner))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn smb_capabilities_match_truth_source() {
        let caps = capabilities();
        assert!(caps.can_stream && caps.can_grep_content && caps.can_recycle);
        assert!(!caps.can_symlink && !caps.can_chmod && !caps.can_chown);
        assert!(!caps.can_capture_screenshot);
    }

    #[test]
    fn endpoint_and_url_parsing() {
        let endpoint = SmbEndpoint::new("127.0.0.1:1445", "share", "", "").with_domain("WORKGROUP");
        assert_eq!(endpoint.server, "127.0.0.1:1445");
        assert_eq!(endpoint.domain, "WORKGROUP");

        let (ep, inner) =
            parse_smb_url("smb://WORKGROUP;alice@nas.local:445/media/2026/clip.mkv").unwrap();
        assert_eq!(ep.domain, "WORKGROUP");
        assert_eq!(ep.user, "alice");
        assert_eq!(ep.server, "nas.local:445");
        assert_eq!(ep.share, "media");
        assert_eq!(inner, "2026/clip.mkv");

        let (ep, inner) = parse_smb_url("smb://127.0.0.1:1445/share").unwrap();
        assert_eq!(ep.server, "127.0.0.1:1445");
        assert_eq!(inner, "");
        assert!(parse_smb_url("http://x/share").is_err());
        assert!(parse_smb_url("smb://host").is_err());
    }
}
