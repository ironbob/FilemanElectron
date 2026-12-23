# 02 — UniFFI 接口契约（`fm-ffi` Contract v1 草案）

> 返回总导航：[README.md](./README.md) ｜ 架构规范：[01-architecture.md](./01-architecture.md) ｜ UI 规范：[03-macos-ui-spec.md](./03-macos-ui-spec.md)  
> 本契约是 **Rust Core 与 macOS Native UI 双轨并行开发的唯一协议**。任何字段或语义变更必须先更新本文件并同步通知双方。

---

## 一、领域模型（严格对齐 `../../shared/types.ts`）

### 1.1 标识与枚举
- `DeviceId(String)`、`TaskId(String)`、`SessionId(String)`
- `DeviceType`: `Local | Smb | Ssh | WebDav | Android | Ohos | Ios`
- `DeviceStatus`: `Connected | Disconnected | Connecting`
- `PairingStatus`: `Unpaired | Pairing | Paired`
- `FileKind`: `File | Dir | Symlink`
- `ConflictStrategy`: `Skip | Overwrite | Rename`
- `FileOperationType`（全 13 种）:
  `Copy | Move | Delete | Rename | Mkdir | Touch | BatchRename | Recycle | Restore | Archive | ImageConvert | VideoConvert | AppInstall`
- `FileOperationStatus`: `Pending | Running | Completed | Failed | Cancelled`
- `ChecksumAlgo`: `Md5 | Sha1 | Sha256`

### 1.2 核心结构体

```text
DeviceConfig {
  id, device_type, name,
  host?, port?, username?, root_path?,
  share?, domain?,          // SMB
  url?                      // WebDAV
}

Device {
  id, device_type, name, status, root_path,
  config?: DeviceConfig,
  pairing_status?: PairingStatus,
  model?: String,
  capabilities: DeviceCapabilities
}

// 完整对齐 shared/types.ts DeviceCapabilities（22 布尔字段 + 3 约束字段）
DeviceCapabilities {
  can_read, can_write, can_delete, can_rename, can_mkdir,
  can_list, can_stat, can_copy, can_move, can_search,
  can_copy_from, can_copy_to, can_move_from, can_move_to,
  can_stream, can_capture_screenshot, can_archive, can_recycle,
  can_grep_content, can_symlink, can_chmod, can_chown,
  max_file_size?: u64,
  readonly_paths?: [String],
  hidden_paths?: [String]
}

FileInfo {
  name, path, kind: FileKind, size: u64,
  modified_time: String, created_time?: String,
  mode?: u32, extension?: String,
  symlink_target?: String,
  // Core 聚合附加（避免 UI 逐行再查）
  git_status?: GitStatusBadge,
  color_tags: [String]
}

FileStats { size, kind, modified_time, created_time, mode }

SearchQuery {
  pattern, file_types?: [String],
  min_size?: u64, max_size?: u64,
  modified_after?: String, modified_before?: String
}

PathSegment {
  label: String,
  full_path: String,
  is_archive_root: bool,    // ZIP 等虚拟容器入口
  is_inside_archive: bool
}
```

### 1.3 任务与工具结果模型（对齐 `shared/types.ts`）

| 域 | 结构体 / 关键字段 |
|---|---|
| **文件操作任务** | `FileOperationTask`: `id, op_type, source_device_id, source_paths, target_device_id?, target_path?, new_name?, conflict_strategy?, rename_items?, restore_items?, convert?: ImageConvertSpec, video_convert?: VideoConvertSpec, app_install?: AppInstallSpec, archive_format?: (Zip\|SevenZ), password_ref?, status, progress: FileOperationProgress, created_at, started_at?, completed_at?, error?` |
| **任务进度** | `FileOperationProgress`: `current_file, current_file_index, total_files, bytes_transferred, total_bytes, speed, item_results: [FileOperationItemResult]` |
| **目录对比校验** | `ContentVerificationPair` / `ContentVerificationProgress`（`verifying \| content-equal \| content-different \| failed \| cancelled`） |
| **目录递归统计** | `DirectoryStatsRequest`（`session_id, device_id, paths` 支持 `::`）/ `DirectoryStatsProgress`（`file_count, directory_count, total_bytes, current_path?`） |
| **媒体元数据** | `MediaInfoSummary`: `format?, duration_seconds?, overall_bitrate?, video?: { codec, width, height, frame_rate, bitrate, bit_depth }, audio?: { codec, sample_rate, channels, bitrate }` |
| **Git 状态** | `GitDirectoryStatus`: `is_repo, repo_root?, branch?, ahead?, behind?, entries: [{ path, x, y, renamed_from? }]` |
| **哈希校验** | `ChecksumRequest`（1 项单文件，2 项跨设备对比）/ `ChecksumProgress`（`results: [{ hex?, error? }], match?`） |
| **重复文件** | `DuplicateScanRequest`（`min_size?`）/ `DuplicateScanProgress`（`scanning \| partial-hashing \| full-hashing \| completed \| cancelled \| failed`，终态带 `groups` ≤5000 + `truncated`） |
| **内容搜索 (Grep)** | `GrepRequest`（`pattern, is_regex?, case_sensitive?, include_glob?, exclude_glob?, max_results?`）/ `GrepProgress`（增量 `matches: [{ path, line, column?, line_text, match_start?, match_end? }]` + `truncated?`） |
| **空间分析** | `SpaceAnalysisRequest` / `SpaceAnalysisProgress`（终态带 `entries: [{ name, path, size, file_count, directory_count }]` + Squarify 归一化布局矩形） |
| **Hex 分块与保存** | `ReadChunkResult`（窗口字节 + `bytes_read` + `file_size`）；`HexSavePiece`（`Base { start, length } \| Edit { bytes }`）；`SaveHexFileResult { bytes_written }` |
| **图片编辑/转换** | `EditCrop { x, y, width, height, reference_width }`、`EditCompressParams { quality, max_edge?, format }`、`EditAnnotate { overlay_png_path_or_bytes, reference_width }`、`EditSaveSpec { mode, suffix?, name?, dir?, format? }`、`EditOps`、`EditEstimateResult`、`ImageConvertSpec` |
| **视频转换** | `VideoConvertSpec { format: Mp4, quality: High\|Standard\|Small, resolution: Keep\|P1080\|P720, dir?, suffix? }` |
| **APK / HAP** | `AppInstallSpec { kind: Apk\|Hap }`、`AndroidInstallTarget { device_id, serial, name, authorized }`、`ApkInfo { package_name, app_name?, version_name?, version_code?, min_sdk?, target_sdk?, icon_bytes?, icon_mime? }` |
| **扩展属性** | `XattrEntry { name, size_bytes, text_preview?, is_quarantine }` |
| **移动设备与卷** | `DetectedDevice { id, device_type, name, model?, pairing_status? }`、`WatchChangeEvent { device_id, dir_path }` |

---

## 二、ZIP 虚拟路径约定（`::`）

- 严格沿用现有 `shared/zipPath.ts` 约定：压缩包内部路径编码为 **`<zipFilePath>::<innerPath>`**（分隔符字面量为 `"::"`）。
- 支持的惰性浏览操作（不触发全量解压）：`list_dir`、`stat`、`resolve_preview_file`、`dir_stats`。
- **禁止 UI 自行对路径做 `split("::")`**：面包屑渲染与返回上级必须统一调用 Core 的 `path_segments(device_id, path)` 与 `parent_path(device_id, path)`。

---

## 三、9 大异步命令命名空间（UniFFI `async throws`）

| # | 命名空间 | 核心命令 | 性能 / 传输铁律 |
|---|---|---|---|
| 1 | **Lifecycle & Host** | `init_core(data_dir, cache_dir, host_bridge, event_listener)`、`shutdown()`、`get_config()`、`save_config(patch)`、`detect_electron_config(old_dir)`、`migrate_electron_config(old_dir)` | `shutdown()` 必须取消全部 Tokio 任务并回收 `adb`/`hdc`/`7zz`/`ffmpeg` 子进程 |
| 2 | **Devices** | `list_devices()`、`add_device(cfg, secret_ref?)`、`update_device(cfg, secret_ref?)`、`remove_device(id)`、`connect_device(id)`、`disconnect_device(id)`、`pair_ios(id)`、`get_capabilities(id)`、`can_transfer_between(src, dst)`、`start_mobile_scan()`、`stop_mobile_scan()`、`scan_mobile_now()`、`remember_mobile_device(id)`、`forget_mobile_device(id)` | 凭据密码仅传 Keychain 引用，**明文永不落 SQLite 或日志** |
| 3 | **Filesystem** | `list_dir(dev, path, sort, filter?)`、`stat(dev, path)`、`exists(dev, path)`、`mkdir(dev, path)`、`rename(dev, old, new)`、`delete(dev, path, to_trash)`、`copy_within(dev, src, dst)`、`symlink(dev, target, link)`、`readlink(dev, link)`、`chmod(dev, path, mode, recursive)`、`chown(dev, path, uid, gid, recursive)`、`xattr_list(path)`、`xattr_set(path, name, val)`、`xattr_remove(path, name)`、`search_files(dev, path, query)`、`path_segments(dev, path)`、`parent_path(dev, path)`、`sort_entries(entries, sort_spec)`、`match_pinyin(query, text)`、`preview_batch_rename(items, pattern)` | `list_dir` 一次性批量返回已排序切片；万级目录跨 FFI 耗时目标 <2ms |
| 4 | **Operations & Transfer** | `enqueue_task(params: CreateTaskParams) -> TaskId`、`cancel_task(task_id)`、`retry_task(task_id)`、`pause_queue(paused)`、`is_queue_paused()`、`get_queue()`、`get_history()`、`clear_history()`、`export_for_file_promise(dev, path, dest_local_path)`、`undo_last()`、`can_undo()` | 全异步背压流式引擎（支持远程 ↔ 远程）；`export_for_file_promise` 专供 macOS `NSFilePromiseProvider` 按需拉取 |
| 5 | **Preview & Cache** | `resolve_preview_file(dev, path) -> PreviewFileHandle { local_path, is_temp_cache, size }`、`release_preview_file(handle)`、`open_text_session(dev, path) -> SessionId`、`get_text_lines(sid, start_row, count)`、`apply_text_filter(sid, expr, scheme_json?)`、`get_text_filter_schemes()`、`save_text_filter_schemes(schemes)`、`save_text_session(sid, content_or_patch)`、`close_text_session(sid)` | **二进制媒体（图片/PDF/视频/MPVKit）只传本地路径或临时 LRU 缓存路径**，严禁跨 FFI 传递大 Byte 数组；大文本通过 `mmap` 分视口取行 |
| 6 | **Hex** | `open_hex_session(dev, path) -> SessionId`、`read_hex_window(sid, offset, length)`（默认 64KB）、`edit_hex_bytes(sid, edit_op)`、`undo_hex(sid)`、`redo_hex(sid)`、`search_hex_async(sid, query)`、`inspect_hex_bytes(sid, offset)`、`save_hex_session(sid)`、`close_hex_session(sid)` | 传输量与窗口/编辑量成正比，绝不把大文件全量读入 UI 内存 |
| 7 | **Compare & Diff** | `start_dir_compare(session_id, left, right, opts) -> TaskId`、`verify_compare_content(session_id, pairs) -> TaskId`、`cancel_task(task_id)`、`compute_file_diff(left, right) -> DiffResult` | 目录对比沿用 `≤2s` mtime 容差；`compute_file_diff` 用 `similar` 输出结构化 Hunk + 行内 Span |
| 8 | **Tools** | `start_grep(req) -> TaskId`、`start_dupes(req) -> TaskId`、`start_space_analysis(req) -> TaskId`、`start_checksum(req) -> TaskId`、`start_dir_stats(req) -> TaskId`、`get_git_status(local_dir)`、`get_media_info(local_path)`、`inspect_apk_info(path)`、`list_android_install_targets()`、`list_ohos_install_targets()`、`capture_mobile_screenshot(dev, save_path)`、`start_mobile_log(session_id, dev, opts) -> TaskId`、`cancel_session_tasks(session_id)` | 全部长任务返回 `TaskId`，支持按 `session_id` 一键取消（防弹窗快速重开泄漏） |
| 9 | **Watch & Metadata** | `watch_dir(dev, path)`、`unwatch_dir(dev, path)`、`get_file_tags(dev, path)`、`set_file_tags(dev, path, tags)`、`find_files_by_tags(tags)`、`get_favorites()`、`save_favorites(items)` | `notify` 驱动本地变更；远端目录由 `should_skip_remote_poll`（App 失焦节流）控制 |

---

## 四、Core → UI 统一事件总线（`CoreEventListener`）

Rust 侧强制执行 **80–100ms 节流与合并窗口**（对齐现项目 `PROGRESS_EMIT_INTERVAL_MS = 100`），避免高频进度阻塞 Swift `@MainActor`：

```text
CallbackInterface CoreEventListener {
  on_device_list_changed(devices: [Device])
  on_dir_changed(event: WatchChangeEvent)
  on_task_batch_updated(tasks: [TaskSnapshot])        // 含 added/updated 状态、速率、ETA、当前文件
  on_tool_progress(event: ToolProgressEvent)          // 联合体：DirStats | CompareVerify | Checksum | Dupes | Grep | Space | MobileLog
}
```

> UI 层在收到回调后，必须**单次派发至 `@MainActor`** 并做差异化状态更新，禁止直接触发全量表格 `reloadData()`（优先 diff / 局部行更新）。

---

## 五、UI → Core 宿主能力注入（`HostBridge` Trait）

由 Swift `FilemanHost` 实现并在 `init_core` 时注入 Rust：

```text
CallbackInterface HostBridge {
  // 敏感凭据：委托 macOS 原生 Keychain（Security.framework）
  keychain_get(key: String) -> String?
  keychain_set(key: String, value: String) -> Result<()>
  keychain_delete(key: String) -> Result<()>

  // 外部工具路径探测：Bundle.main.resourceURL -> $PATH -> brew -> SDK 目录
  resolve_bundled_tool(name: ToolName /* Adb | Hdc | SevenZ | Ffmpeg | Ffprobe */) -> String?

  // 原生废纸篓（保留「放回原处」元数据）
  move_to_os_trash(local_path: String) -> Result<String /* trash_path */>

  // 窗口焦点感知（用于远端目录轮询降频）
  is_app_active() -> bool
}
```

---

## 六、统一错误枚举（`CoreError`）

UI 据此统一映射国际化文案（`Localizable.xcstrings`）及推荐引导动作，禁止字符串匹配错误文本：

| 错误变体 | UI 建议呈现 / 引导动作 |
|---|---|
| `NotFound(path)` | 提示路径不存在，提供刷新目录 / 移除失效收藏 |
| `PermissionDenied(detail)` | 提示权限不足，若为 macOS 本地受保护目录可引导前往「系统设置 → 完全磁盘访问权限」 |
| `AuthRequired(device_id)` | 弹出凭据输入框并写入 Keychain，支持记住密码 |
| `DeviceOffline(device_id)` | 在 Pane 顶部展示非阻塞重连横幅（含重试按钮） |
| `PairingRequired(device_id)` | 引导用户在手机端点击「信任此电脑」或允许 USB 调试 |
| `ReadOnlyPath(path)` | 禁用写操作按钮并给出只读说明 |
| `FileTooLarge(max_bytes)` | 提示超出设备/预览上限 |
| `UnsupportedCapability(cap)` | 正常情况下 UI 应已按 `DeviceCapabilities` 隐藏或置灰，触发时作兜底提示 |
| `ToolMissing(tool_name)` | 提示对应工具（如 `hdc` / `7zz`）缺失及安装/配置指引 |
| `Cancelled` | 静默收起，不弹错误警告 |
| `Io(detail)` / `Protocol(detail)` | 显示可展开的错误详情与复制诊断信息按钮 |

---

## 七、UI 团队开发红线（5 条不可越界规则）

1. **零业务逻辑渗透**：排序、拼音匹配、文本过滤 DSL、日志过滤管线、目录对比判定、Squarify 矩形布局、批量重命名预览、ZIP 路径解析**一律调 Core**，Swift 侧严禁重复写第二套算法。
2. **零主线程阻塞**：禁止在 `@MainActor` 执行任何同步文件 I/O、缩略图解码或阻塞 FFI 调用；滚动中的图标与缩略图必须异步加载且支持滚动复用时取消。
3. **零高频小粒度 FFI**：禁止在 `tableView(_:viewFor:row:)` 渲染每行时逐行调 Rust；所有列表数据（含 `git_status`、`color_tags`）必须随 `list_dir` 批量返回。
4. **严格遵守能力门控**：所有菜单项、工具栏按钮、拖拽接收判断统一基于 `DeviceCapabilities` 驱动，禁止硬编码 `if device.type == .ios` 之类分支。
5. **媒体路径化**：图片、PDF、视频（MPVKit）和 QuickLook 必须通过 `resolve_preview_file` 获取本地路径并成对调用 `release_preview_file`，严禁把整个视频/大图读成 Swift `Data`。

---

## 八、`MockFilemanCore` 并行联调规范

为了保证 UI 团队在 Phase 0 / Phase 1 不阻塞等待 Rust 协议栈，Swift 端 `FilemanCoreFFI` 必须定义统一协议 `FilemanCoreClient` 并提供两套实现：
1. **`MockFilemanCore`**：内置逼真的本地文件树（含 10 万条目压测模式）、6 类假设备（含在线/未授权/断连态）、假传输任务速率波动、假 Grep/对比/空间分析结果、假 Hex 二进制数据与本地测试视频路径，用于 UI 开发、视觉走查、快照测试与 120Hz 滚动压测。
2. **`LiveFilemanCore`**：薄封装真实 UniFFI 生成的绑定，通过编译开关或启动参数切换。
