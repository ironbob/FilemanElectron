//! HarmonyOS remote filesystem over a host-provided hdc executable.
mod session;
pub use session::OhosSession;

pub mod output;

use fm_model::{CoreError, DeviceCapabilities};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone)]
pub struct HdcTool {
    path: PathBuf,
}

impl HdcTool {
    pub fn new(path: impl Into<PathBuf>) -> Result<Self, CoreError> {
        let path = path.into();
        if !path.is_file() {
            return Err(CoreError::ToolMissing {
                tool_name: format!("hdc ({})", path.display()),
            });
        }
        Ok(Self { path })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

/// Parse the version line from `hdc -v` output (e.g. `Ver: 3.1.0e`).
pub fn parse_hdc_version(output: &str) -> Option<String> {
    output.lines().find_map(|line| {
        let trimmed = line.trim();
        trimmed
            .strip_prefix("Ver:")
            .or_else(|| trimmed.strip_prefix("ver:"))
            .map(|v| v.trim().to_string())
    })
}

/// hdc has no streaming channel; capabilities reflect buffer fallback semantics.
pub fn capabilities() -> DeviceCapabilities {
    DeviceCapabilities::ohos()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_hdc_version_and_capabilities() {
        assert_eq!(parse_hdc_version("Ver: 3.1.0e\n"), Some("3.1.0e".into()));
        assert_eq!(parse_hdc_version("hdc version 2\n"), None);
        let caps = capabilities();
        assert!(!caps.can_stream);
        assert!(caps.can_capture_screenshot && caps.can_chmod && caps.can_grep_content);
        assert!(!caps.can_symlink && !caps.can_chown);
        assert_eq!(
            caps.readonly_paths.as_deref(),
            Some(["/system".to_string(), "/vendor".to_string()].as_slice())
        );
        assert!(matches!(
            HdcTool::new("/definitely/missing/hdc"),
            Err(CoreError::ToolMissing { .. })
        ));
    }
}
