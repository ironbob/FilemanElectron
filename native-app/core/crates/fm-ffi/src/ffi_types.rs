//! UniFFI DTOs (records/enums/errors) mirroring `fm-model` for Swift consumption.
//! Keeping DTOs in `fm-ffi` preserves a pure-Rust domain crate and a stable FFI surface.

use fm_model as m;
use thiserror::Error;

#[derive(Debug, Clone, PartialEq, Eq, Error, uniffi::Error)]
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

impl From<m::CoreError> for CoreError {
    fn from(err: m::CoreError) -> Self {
        match err {
            m::CoreError::NotFound { path } => Self::NotFound { path },
            m::CoreError::PermissionDenied { detail } => Self::PermissionDenied { detail },
            m::CoreError::AuthRequired { device_id } => Self::AuthRequired { device_id },
            m::CoreError::DeviceOffline { device_id } => Self::DeviceOffline { device_id },
            m::CoreError::PairingRequired { device_id } => Self::PairingRequired { device_id },
            m::CoreError::ReadOnlyPath { path } => Self::ReadOnlyPath { path },
            m::CoreError::FileTooLarge { max_bytes } => Self::FileTooLarge { max_bytes },
            m::CoreError::UnsupportedCapability { cap } => Self::UnsupportedCapability { cap },
            m::CoreError::ToolMissing { tool_name } => Self::ToolMissing { tool_name },
            m::CoreError::Cancelled => Self::Cancelled,
            m::CoreError::Io { detail } => Self::Io { detail },
            m::CoreError::Protocol { detail } => Self::Protocol { detail },
        }
    }
}

macro_rules! ffi_enum {
    ($name:ident, $model:ty, { $($variant:ident),+ $(,)? }) => {
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
        pub enum $name {
            $($variant),+
        }
        impl From<$model> for $name {
            fn from(value: $model) -> Self {
                match value {
                    $(<$model>::$variant => Self::$variant),+
                }
            }
        }
        impl From<$name> for $model {
            fn from(value: $name) -> Self {
                match value {
                    $($name::$variant => <$model>::$variant),+
                }
            }
        }
    };
}

ffi_enum!(DeviceType, m::DeviceType, { Local, Android, Ohos, Smb, Ssh, Webdav, Ios });
ffi_enum!(DeviceStatus, m::DeviceStatus, { Connected, Disconnected, Connecting });
ffi_enum!(PairingStatus, m::PairingStatus, { Unpaired, Pairing, Paired });
ffi_enum!(FileKind, m::FileKind, { File, Dir, Symlink });
ffi_enum!(ConflictStrategy, m::ConflictStrategy, { Skip, Overwrite, Rename });
ffi_enum!(FileOperationType, m::FileOperationType, {
    Copy, Move, Delete, Rename, Mkdir, Touch, BatchRename, Recycle, Restore, Archive,
    ImageConvert, VideoConvert, AppInstall
});
ffi_enum!(FileOperationStatus, m::FileOperationStatus, {
    Pending, Running, Completed, Failed, Cancelled
});
ffi_enum!(ChecksumAlgo, m::ChecksumAlgo, { Md5, Sha1, Sha256 });
ffi_enum!(SortField, m::SortField, { Name, Modified, Size, Kind });
ffi_enum!(SortOrder, m::SortOrder, { Ascending, Descending });
ffi_enum!(FileColorTag, m::FileColorTag, { Red, Orange, Yellow, Green, Blue, Purple, Gray, Teal });
ffi_enum!(GitStatusBadge, m::GitStatusBadge, { Modified, Added, Untracked, Deleted, Renamed, Conflicted });
ffi_enum!(BundledTool, m::BundledTool, { Adb, Hdc, SevenZ, Ffmpeg, Ffprobe, SmbLibrary, IosLibrary, Ripgrep });

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeviceConfig {
    pub id: String,
    pub device_type: DeviceType,
    pub name: String,
    pub host: Option<String>,
    pub port: Option<u16>,
    pub username: Option<String>,
    pub root_path: Option<String>,
    pub share: Option<String>,
    pub domain: Option<String>,
    pub url: Option<String>,
}

impl From<&m::DeviceConfig> for DeviceConfig {
    fn from(value: &m::DeviceConfig) -> Self {
        Self {
            id: value.id.clone(),
            device_type: value.device_type.into(),
            name: value.name.clone(),
            host: value.host.clone(),
            port: value.port,
            username: value.username.clone(),
            root_path: value.root_path.clone(),
            share: value.share.clone(),
            domain: value.domain.clone(),
            url: value.url.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeviceCapabilities {
    pub can_read: bool,
    pub can_write: bool,
    pub can_delete: bool,
    pub can_rename: bool,
    pub can_mkdir: bool,
    pub can_list: bool,
    pub can_stat: bool,
    pub can_copy: bool,
    pub can_move: bool,
    pub can_search: bool,
    pub can_copy_from: bool,
    pub can_copy_to: bool,
    pub can_move_from: bool,
    pub can_move_to: bool,
    pub can_stream: bool,
    pub can_capture_screenshot: bool,
    pub can_archive: bool,
    pub can_recycle: bool,
    pub can_grep_content: bool,
    pub can_symlink: bool,
    pub can_chmod: bool,
    pub can_chown: bool,
    pub max_file_size: Option<u64>,
    pub readonly_paths: Option<Vec<String>>,
    pub hidden_paths: Option<Vec<String>>,
}

impl From<&m::DeviceCapabilities> for DeviceCapabilities {
    fn from(v: &m::DeviceCapabilities) -> Self {
        Self {
            can_read: v.can_read,
            can_write: v.can_write,
            can_delete: v.can_delete,
            can_rename: v.can_rename,
            can_mkdir: v.can_mkdir,
            can_list: v.can_list,
            can_stat: v.can_stat,
            can_copy: v.can_copy,
            can_move: v.can_move,
            can_search: v.can_search,
            can_copy_from: v.can_copy_from,
            can_copy_to: v.can_copy_to,
            can_move_from: v.can_move_from,
            can_move_to: v.can_move_to,
            can_stream: v.can_stream,
            can_capture_screenshot: v.can_capture_screenshot,
            can_archive: v.can_archive,
            can_recycle: v.can_recycle,
            can_grep_content: v.can_grep_content,
            can_symlink: v.can_symlink,
            can_chmod: v.can_chmod,
            can_chown: v.can_chown,
            max_file_size: v.max_file_size,
            readonly_paths: v.readonly_paths.clone(),
            hidden_paths: v.hidden_paths.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Device {
    pub id: String,
    pub device_type: DeviceType,
    pub name: String,
    pub status: DeviceStatus,
    pub root_path: String,
    pub config: Option<DeviceConfig>,
    pub pairing_status: Option<PairingStatus>,
    pub model: Option<String>,
    pub capabilities: DeviceCapabilities,
}

impl From<&m::Device> for Device {
    fn from(v: &m::Device) -> Self {
        Self {
            id: v.id.clone(),
            device_type: v.device_type.into(),
            name: v.name.clone(),
            status: v.status.into(),
            root_path: v.root_path.clone(),
            config: v.config.as_ref().map(DeviceConfig::from),
            pairing_status: v.pairing_status.map(Into::into),
            model: v.model.clone(),
            capabilities: DeviceCapabilities::from(&v.capabilities),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FileEntry {
    pub name: String,
    pub path: String,
    pub kind: FileKind,
    pub size: u64,
    pub modified_time: String,
    pub created_time: Option<String>,
    pub mode: Option<u32>,
    pub file_extension: Option<String>,
    pub symlink_target: Option<String>,
    pub git_status: Option<GitStatusBadge>,
    pub color_tags: Vec<FileColorTag>,
}

impl From<m::FileEntry> for FileEntry {
    fn from(v: m::FileEntry) -> Self {
        Self {
            name: v.name,
            path: v.path,
            kind: v.kind.into(),
            size: v.size,
            modified_time: v.modified_time,
            created_time: v.created_time,
            mode: v.mode,
            file_extension: v.file_extension,
            symlink_target: v.symlink_target,
            git_status: v.git_status.map(Into::into),
            color_tags: v.color_tags.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<FileEntry> for m::FileEntry {
    fn from(v: FileEntry) -> Self {
        Self {
            name: v.name,
            path: v.path,
            kind: v.kind.into(),
            size: v.size,
            modified_time: v.modified_time,
            created_time: v.created_time,
            mode: v.mode,
            file_extension: v.file_extension,
            symlink_target: v.symlink_target,
            git_status: v.git_status.map(Into::into),
            color_tags: v.color_tags.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PathSegment {
    pub label: String,
    pub full_path: String,
    pub is_archive_root: bool,
    pub is_inside_archive: bool,
}

impl From<m::PathSegment> for PathSegment {
    fn from(v: m::PathSegment) -> Self {
        Self {
            label: v.label,
            full_path: v.full_path,
            is_archive_root: v.is_archive_root,
            is_inside_archive: v.is_inside_archive,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct SortSpec {
    pub field: SortField,
    pub order: SortOrder,
    pub folders_first: bool,
}

impl From<SortSpec> for m::SortSpec {
    fn from(v: SortSpec) -> Self {
        Self {
            field: v.field.into(),
            order: v.order.into(),
            folders_first: v.folders_first,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DirectoryListing {
    pub directory_path: String,
    pub entries: Vec<FileEntry>,
    pub total_count: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PreviewFileHandle {
    pub id: String,
    pub local_path: String,
    pub is_temp_cache: bool,
    pub size: u64,
}

impl From<m::PreviewFileHandle> for PreviewFileHandle {
    fn from(v: m::PreviewFileHandle) -> Self {
        Self {
            id: v.id,
            local_path: v.local_path,
            is_temp_cache: v.is_temp_cache,
            size: v.size,
        }
    }
}

impl From<PreviewFileHandle> for m::PreviewFileHandle {
    fn from(v: PreviewFileHandle) -> Self {
        Self {
            id: v.id,
            local_path: v.local_path,
            is_temp_cache: v.is_temp_cache,
            size: v.size,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FileOperationItemResult {
    pub source_path: String,
    pub target_path: Option<String>,
    pub status: String,
    pub error: Option<String>,
    pub bytes_processed: Option<u64>,
}

impl From<&m::FileOperationItemResult> for FileOperationItemResult {
    fn from(v: &m::FileOperationItemResult) -> Self {
        Self {
            source_path: v.source_path.clone(),
            target_path: v.target_path.clone(),
            status: v.status.clone(),
            error: v.error.clone(),
            bytes_processed: v.bytes_processed,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FileOperationProgress {
    pub current_percent: Option<u8>,
    pub current_file: String,
    pub current_file_index: u32,
    pub total_files: u32,
    pub bytes_transferred: u64,
    pub total_bytes: u64,
    pub speed: f64,
    pub item_results: Vec<FileOperationItemResult>,
}

impl From<&m::FileOperationProgress> for FileOperationProgress {
    fn from(v: &m::FileOperationProgress) -> Self {
        Self {
            current_file: v.current_file.clone(),
            current_percent: v.current_percent,
            current_file_index: v.current_file_index,
            total_files: v.total_files,
            bytes_transferred: v.bytes_transferred,
            total_bytes: v.total_bytes,
            speed: v.speed,
            item_results: v.item_results.iter().map(Into::into).collect(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FileTaskSnapshot {
    pub id: String,
    pub op_type: FileOperationType,
    pub status: FileOperationStatus,
    pub progress: FileOperationProgress,
    pub source_device_id: Option<String>,
    pub target_device_id: Option<String>,
    pub target_path: Option<String>,
    pub source_paths: Vec<String>,
    pub created_at: i64,
    pub started_at: Option<i64>,
    pub completed_at: Option<i64>,
    pub error: Option<String>,
}

impl From<&m::FileTaskSnapshot> for FileTaskSnapshot {
    fn from(v: &m::FileTaskSnapshot) -> Self {
        Self {
            id: v.id.clone(),
            op_type: v.op_type.into(),
            status: v.status.into(),
            progress: FileOperationProgress::from(&v.progress),
            source_device_id: v.source_device_id.clone(),
            target_device_id: v.target_device_id.clone(),
            target_path: v.target_path.clone(),
            source_paths: v.source_paths.clone(),
            created_at: v.created_at,
            started_at: v.started_at,
            completed_at: v.completed_at,
            error: v.error.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProbeTaskStatus {
    pub task_id: String,
    pub status: FileOperationStatus,
    pub total_steps: u32,
    pub completed_steps: u32,
    pub emitted_batches: u32,
}

impl From<m::ProbeTaskStatus> for ProbeTaskStatus {
    fn from(v: m::ProbeTaskStatus) -> Self {
        Self {
            task_id: v.task_id,
            status: v.status.into(),
            total_steps: v.total_steps,
            completed_steps: v.completed_steps,
            emitted_batches: v.emitted_batches,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WatchChangeEvent {
    pub device_id: String,
    pub dir_path: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ToolProgressEvent {
    pub kind: String,
    pub session_id: Option<String>,
    pub task_id: Option<String>,
    pub message: Option<String>,
    pub progress: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HostBridgeProbe {
    pub app_active: bool,
    pub keychain_roundtrip: bool,
    pub ffmpeg_path: Option<String>,
}
