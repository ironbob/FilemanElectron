use thiserror::Error;

/// Unified Core error enum (02-ffi-contract §6). UI maps each variant to
/// localized copy and a suggested action; never parse error strings.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum CoreError {
    #[error("not found: {path}")]
    NotFound { path: String },
    #[error("permission denied: {detail}")]
    PermissionDenied { detail: String },
    #[error("auth required for device: {device_id}")]
    AuthRequired { device_id: String },
    #[error("device offline: {device_id}")]
    DeviceOffline { device_id: String },
    #[error("pairing required: {device_id}")]
    PairingRequired { device_id: String },
    #[error("read-only path: {path}")]
    ReadOnlyPath { path: String },
    #[error("file too large (max {max_bytes} bytes)")]
    FileTooLarge { max_bytes: u64 },
    #[error("unsupported capability: {cap}")]
    UnsupportedCapability { cap: String },
    #[error("tool missing: {tool_name}")]
    ToolMissing { tool_name: String },
    #[error("cancelled")]
    Cancelled,
    #[error("io error: {detail}")]
    Io { detail: String },
    #[error("protocol error: {detail}")]
    Protocol { detail: String },
}

impl CoreError {
    /// Stable machine code for diagnostics (never matched by UI copy).
    pub fn code(&self) -> &'static str {
        match self {
            Self::NotFound { .. } => "not_found",
            Self::PermissionDenied { .. } => "permission_denied",
            Self::AuthRequired { .. } => "auth_required",
            Self::DeviceOffline { .. } => "device_offline",
            Self::PairingRequired { .. } => "pairing_required",
            Self::ReadOnlyPath { .. } => "read_only_path",
            Self::FileTooLarge { .. } => "file_too_large",
            Self::UnsupportedCapability { .. } => "unsupported_capability",
            Self::ToolMissing { .. } => "tool_missing",
            Self::Cancelled => "cancelled",
            Self::Io { .. } => "io",
            Self::Protocol { .. } => "protocol",
        }
    }
}
