use serde::{Deserialize, Serialize};

// ============ Device Types ============

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DeviceType {
    Local,
    Android,
    Ohos,
    Smb,
    Ssh,
    Webdav,
    Ios,
}

impl DeviceType {
    pub fn is_local(self) -> bool {
        matches!(self, Self::Local)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DeviceStatus {
    Connected,
    Disconnected,
    Connecting,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PairingStatus {
    Unpaired,
    Pairing,
    Paired,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceConfig {
    pub id: String,
    #[serde(rename = "type")]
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

impl DeviceConfig {
    pub fn new(id: impl Into<String>, device_type: DeviceType, name: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            device_type,
            name: name.into(),
            host: None,
            port: None,
            username: None,
            root_path: None,
            share: None,
            domain: None,
            url: None,
        }
    }
}

/// Exact mirror of `shared/types.ts::DeviceCapabilities`:
/// 22 boolean permissions + 3 constraint fields.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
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

impl DeviceCapabilities {
    #[allow(clippy::too_many_arguments)]
    fn from_flags(
        can_capture_screenshot: bool,
        can_symlink: bool,
        can_chmod: bool,
        can_chown: bool,
        can_stream: bool,
        can_copy: bool,
        can_move: bool,
        can_search: bool,
        max_file_size: Option<u64>,
        readonly_paths: Option<Vec<String>>,
    ) -> Self {
        Self {
            can_read: true,
            can_write: true,
            can_delete: true,
            can_rename: true,
            can_mkdir: true,
            can_list: true,
            can_stat: true,
            can_copy,
            can_move,
            can_search,
            can_copy_from: true,
            can_copy_to: true,
            can_move_from: true,
            can_move_to: true,
            can_stream,
            can_capture_screenshot,
            can_archive: true,
            can_recycle: true,
            can_grep_content: true,
            can_symlink,
            can_chmod,
            can_chown,
            max_file_size,
            readonly_paths,
            hidden_paths: None,
        }
    }

    /// `LOCAL_CAPABILITIES` — electron/src/adapters/capabilities.ts
    pub fn local() -> Self {
        Self::from_flags(false, true, true, true, true, true, true, true, None, None)
    }

    /// `SMB_CAPABILITIES`
    pub fn smb() -> Self {
        Self::from_flags(
            false, false, false, false, true, true, true, true, None, None,
        )
    }

    /// `SSH_CAPABILITIES`
    pub fn ssh() -> Self {
        Self::from_flags(false, true, true, true, true, true, true, true, None, None)
    }

    /// `WEBDAV_CAPABILITIES`
    pub fn webdav() -> Self {
        Self::from_flags(
            false, false, false, false, true, true, true, true, None, None,
        )
    }

    /// `ANDROID_CAPABILITIES`
    pub fn android() -> Self {
        Self::from_flags(
            true,
            false,
            true,
            false,
            true,
            true,
            true,
            true,
            None,
            Some(vec![
                "/system".into(),
                "/vendor".into(),
                "/product".into(),
                "/data/app".into(),
            ]),
        )
    }

    /// `OHOS_CAPABILITIES` (hdc has no streaming; buffer fallback).
    pub fn ohos() -> Self {
        Self::from_flags(
            true,
            false,
            true,
            false,
            false,
            true,
            true,
            true,
            None,
            Some(vec!["/system".into(), "/vendor".into()]),
        )
    }

    /// `IOS_CAPABILITIES` (AFC sandbox: no copy/move/search/stream/grep).
    pub fn ios() -> Self {
        let mut caps = Self::from_flags(
            true,
            false,
            false,
            false,
            false,
            false,
            false,
            false,
            Some(2 * 1024 * 1024 * 1024),
            None,
        );
        caps.can_grep_content = false;
        caps
    }

    /// `DEFAULT_REMOTE_CAPABILITIES(deviceType)` — capabilities before connecting.
    pub fn default_remote(device_type: DeviceType) -> Self {
        let mut caps = Self::from_flags(
            matches!(
                device_type,
                DeviceType::Android | DeviceType::Ohos | DeviceType::Ios
            ),
            matches!(device_type, DeviceType::Ssh),
            matches!(
                device_type,
                DeviceType::Ssh | DeviceType::Android | DeviceType::Ohos
            ),
            matches!(device_type, DeviceType::Ssh),
            false,
            true,
            true,
            true,
            None,
            None,
        );
        caps.can_grep_content = !matches!(device_type, DeviceType::Ios);
        if matches!(device_type, DeviceType::Ios) {
            caps.max_file_size = Some(2 * 1024 * 1024 * 1024);
        }
        caps
    }

    pub fn for_device_type(device_type: DeviceType) -> Self {
        match device_type {
            DeviceType::Local => Self::local(),
            DeviceType::Android => Self::android(),
            DeviceType::Ohos => Self::ohos(),
            DeviceType::Smb => Self::smb(),
            DeviceType::Ssh => Self::ssh(),
            DeviceType::Webdav => Self::webdav(),
            DeviceType::Ios => Self::ios(),
        }
    }

    /// The 22 boolean permission flags, in canonical order.
    pub fn boolean_flags(&self) -> [(&'static str, bool); 22] {
        [
            ("canRead", self.can_read),
            ("canWrite", self.can_write),
            ("canDelete", self.can_delete),
            ("canRename", self.can_rename),
            ("canMkdir", self.can_mkdir),
            ("canList", self.can_list),
            ("canStat", self.can_stat),
            ("canCopy", self.can_copy),
            ("canMove", self.can_move),
            ("canSearch", self.can_search),
            ("canCopyFrom", self.can_copy_from),
            ("canCopyTo", self.can_copy_to),
            ("canMoveFrom", self.can_move_from),
            ("canMoveTo", self.can_move_to),
            ("canStream", self.can_stream),
            ("canCaptureScreenshot", self.can_capture_screenshot),
            ("canArchive", self.can_archive),
            ("canRecycle", self.can_recycle),
            ("canGrepContent", self.can_grep_content),
            ("canSymlink", self.can_symlink),
            ("canChmod", self.can_chmod),
            ("canChown", self.can_chown),
        ]
    }

    /// `isPathReadOnly(capabilities, path)` — exact prefix boundary semantics.
    pub fn is_path_read_only(&self, path: &str) -> bool {
        let Some(readonly) = &self.readonly_paths else {
            return false;
        };
        readonly
            .iter()
            .any(|root| path == root || path.starts_with(&format!("{root}/")))
    }

    pub fn can_copy_between(source: &Self, target: &Self) -> bool {
        source.can_copy_from && target.can_copy_to
    }

    pub fn can_move_between(source: &Self, target: &Self) -> bool {
        source.can_move_from && target.can_move_to
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Device {
    pub id: String,
    #[serde(rename = "type")]
    pub device_type: DeviceType,
    pub name: String,
    pub status: DeviceStatus,
    pub root_path: String,
    pub config: Option<DeviceConfig>,
    pub pairing_status: Option<PairingStatus>,
    pub model: Option<String>,
    pub capabilities: DeviceCapabilities,
}

impl Device {
    pub fn local(name: impl Into<String>, root_path: impl Into<String>) -> Self {
        Self {
            id: "local".into(),
            device_type: DeviceType::Local,
            name: name.into(),
            status: DeviceStatus::Connected,
            root_path: root_path.into(),
            config: None,
            pairing_status: Some(PairingStatus::Paired),
            model: None,
            capabilities: DeviceCapabilities::local(),
        }
    }
}

// ============ File System Types ============

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum FileKind {
    File,
    Dir,
    Symlink,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum FileColorTag {
    Red,
    Orange,
    Yellow,
    Green,
    Blue,
    Purple,
    Gray,
    Teal,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum GitStatusBadge {
    Modified,
    Added,
    Untracked,
    Deleted,
    Renamed,
    Conflicted,
}

impl GitStatusBadge {
    pub fn letter(self) -> &'static str {
        match self {
            Self::Modified => "M",
            Self::Added => "A",
            Self::Untracked => "U",
            Self::Deleted => "D",
            Self::Renamed => "R",
            Self::Conflicted => "C",
        }
    }
}

/// File entry mirroring `native-app/.../Models.swift::FileEntry` while keeping
/// string RFC3339 timestamps compatible with `shared/types.ts::FileInfo`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileEntry {
    pub name: String,
    pub path: String,
    pub kind: FileKind,
    pub size: u64,
    pub modified_time: String,
    pub created_time: Option<String>,
    pub mode: Option<u32>,
    #[serde(rename = "extension")]
    pub file_extension: Option<String>,
    pub symlink_target: Option<String>,
    pub git_status: Option<GitStatusBadge>,
    pub color_tags: Vec<FileColorTag>,
}

impl FileEntry {
    pub fn file(
        name: impl Into<String>,
        path: impl Into<String>,
        size: u64,
        modified_time: impl Into<String>,
    ) -> Self {
        let name = name.into();
        let file_extension = extension_of(&name);
        Self {
            name,
            path: path.into(),
            kind: FileKind::File,
            size,
            modified_time: modified_time.into(),
            created_time: None,
            mode: None,
            file_extension,
            symlink_target: None,
            git_status: None,
            color_tags: Vec::new(),
        }
    }

    pub fn dir(
        name: impl Into<String>,
        path: impl Into<String>,
        modified_time: impl Into<String>,
    ) -> Self {
        Self {
            name: name.into(),
            path: path.into(),
            kind: FileKind::Dir,
            size: 0,
            modified_time: modified_time.into(),
            created_time: None,
            mode: None,
            file_extension: None,
            symlink_target: None,
            git_status: None,
            color_tags: Vec::new(),
        }
    }

    pub fn is_directory(&self) -> bool {
        self.kind == FileKind::Dir
    }
}

pub fn extension_of(name: &str) -> Option<String> {
    let (_, ext) = name.rsplit_once('.')?;
    if ext.is_empty() || name.starts_with('.') && name.matches('.').count() == 1 {
        return None;
    }
    Some(ext.to_ascii_lowercase())
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PathSegment {
    pub label: String,
    pub full_path: String,
    pub is_archive_root: bool,
    pub is_inside_archive: bool,
}

// ============ Sorting ============

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SortField {
    Name,
    Modified,
    Size,
    Kind,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SortOrder {
    Ascending,
    Descending,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SortSpec {
    pub field: SortField,
    pub order: SortOrder,
    pub folders_first: bool,
}

impl Default for SortSpec {
    fn default() -> Self {
        Self {
            field: SortField::Name,
            order: SortOrder::Ascending,
            folders_first: true,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DirectoryListing {
    pub directory_path: String,
    pub entries: Vec<FileEntry>,
    pub total_count: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PreviewFileHandle {
    pub id: String,
    pub local_path: String,
    pub is_temp_cache: bool,
    pub size: u64,
}

// ============ File Operations & Tasks ============

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ConflictStrategy {
    Skip,
    Overwrite,
    Rename,
}

/// All 13 operation types from `shared/types.ts::FileOperationType`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum FileOperationType {
    Copy,
    Move,
    Delete,
    Rename,
    Mkdir,
    Touch,
    BatchRename,
    Recycle,
    Restore,
    Archive,
    ImageConvert,
    VideoConvert,
    AppInstall,
}

impl FileOperationType {
    pub const ALL: [Self; 13] = [
        Self::Copy,
        Self::Move,
        Self::Delete,
        Self::Rename,
        Self::Mkdir,
        Self::Touch,
        Self::BatchRename,
        Self::Recycle,
        Self::Restore,
        Self::Archive,
        Self::ImageConvert,
        Self::VideoConvert,
        Self::AppInstall,
    ];

    /// Contract wire name (kebab-case).
    pub fn wire_name(self) -> &'static str {
        match self {
            Self::Copy => "copy",
            Self::Move => "move",
            Self::Delete => "delete",
            Self::Rename => "rename",
            Self::Mkdir => "mkdir",
            Self::Touch => "touch",
            Self::BatchRename => "batch-rename",
            Self::Recycle => "recycle",
            Self::Restore => "restore",
            Self::Archive => "archive",
            Self::ImageConvert => "image-convert",
            Self::VideoConvert => "video-convert",
            Self::AppInstall => "app-install",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum FileOperationStatus {
    Pending,
    Running,
    Completed,
    Failed,
    Cancelled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ChecksumAlgo {
    Md5,
    Sha1,
    Sha256,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileOperationItemResult {
    pub source_path: String,
    pub target_path: Option<String>,
    pub status: String,
    pub error: Option<String>,
    pub bytes_processed: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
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

impl FileOperationProgress {
    pub fn fraction(&self) -> f64 {
        if self.total_bytes == 0 {
            return 0.0;
        }
        (self.bytes_transferred as f64 / self.total_bytes as f64).clamp(0.0, 1.0)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileTaskSnapshot {
    pub id: String,
    #[serde(rename = "type")]
    pub op_type: FileOperationType,
    pub status: FileOperationStatus,
    pub progress: FileOperationProgress,
    pub source_device_id: Option<String>,
    pub target_device_id: Option<String>,
    pub target_path: Option<String>,
    pub source_paths: Vec<String>,
    /// Unix seconds (UI converts to Date).
    pub created_at: i64,
    pub started_at: Option<i64>,
    pub completed_at: Option<i64>,
    pub error: Option<String>,
}

impl FileTaskSnapshot {
    pub fn eta_seconds(&self) -> Option<f64> {
        if self.status != FileOperationStatus::Running || self.progress.speed <= 0.0 {
            return None;
        }
        let remaining = self
            .progress
            .total_bytes
            .saturating_sub(self.progress.bytes_transferred);
        Some(remaining as f64 / self.progress.speed)
    }
}

// ============ Mobile & Volumes & Watch ============

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DetectedDevice {
    pub id: String,
    #[serde(rename = "type")]
    pub device_type: DeviceType,
    pub name: String,
    pub model: Option<String>,
    pub pairing_status: Option<PairingStatus>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DetectedVolume {
    pub id: String,
    pub name: String,
    pub mount_path: String,
    pub is_removable: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WatchChangeEvent {
    pub device_id: String,
    pub dir_path: String,
}

// ============ UI-sidebar/session models (Phase 0 mock compatibility) ============

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum SidebarEntryKind {
    Favorite,
    Volume,
    Device { device_id: String },
    Tag { tag: FileColorTag },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SidebarEntry {
    pub id: String,
    pub kind: SidebarEntryKind,
    pub title: Option<String>,
    pub title_key: Option<String>,
    pub subtitle_key: Option<String>,
    pub device_id: String,
    pub path: String,
    pub device_type: Option<DeviceType>,
    pub device_status: Option<DeviceStatus>,
    pub pairing_status: Option<PairingStatus>,
    pub tag: Option<FileColorTag>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SidebarSectionModel {
    pub id: String,
    pub title_key: String,
    pub entries: Vec<SidebarEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PaneLocation {
    pub device_id: String,
    pub path: String,
    pub title: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuickJumpSuggestion {
    pub id: String,
    pub kind: String,
    pub title: Option<String>,
    pub title_key: Option<String>,
    pub subtitle: Option<String>,
    pub device_id: String,
    pub path: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceBootstrap {
    pub sections: Vec<SidebarSectionModel>,
    pub devices: Vec<Device>,
    pub default_left: PaneLocation,
    pub default_right: PaneLocation,
    pub recent_locations: Vec<QuickJumpSuggestion>,
}

// ============ Host Bridge / Bundled Tools ============

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum BundledTool {
    Adb,
    Hdc,
    SevenZ,
    Ffmpeg,
    Ffprobe,
    SmbLibrary,
    IosLibrary,
    Ripgrep,
}

// ============ Phase 0 progress probe ============

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProbeTaskStatus {
    pub task_id: String,
    pub status: FileOperationStatus,
    pub total_steps: u32,
    pub completed_steps: u32,
    pub emitted_batches: u32,
}
