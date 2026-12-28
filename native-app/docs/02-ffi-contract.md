# 02 — UniFFI 接口契约（`fm-ffi` Contract v1 草案）

> 返回总导航：[README.md](./README.md) ｜ 架构规范：[01-architecture.md](./01-architecture.md) ｜ UI 规范：[03-macos-ui-spec.md](./03-macos-ui-spec.md)  
> 本契约是 **Rust Core 与 macOS Native UI 双轨并行开发的唯一协议**。任何字段或语义变更必须先更新本文件并同步通知双方。

---

## 已接入的接口与兼容说明

- 图片预览经 `resolve_preview_file` 和 `release_preview_file` 成对获取本机路径。Swift 端使用 [PictureDraft](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/PictureDrawing.swift) 保留 EXIF 校正后的像素坐标、裁剪区域、旋转和矢量标注。体积估算与正式导出使用相同的编码器。
- 图片编辑和批量转换共用 [enqueue_images(paths, output, renderer)](../core/crates/fm-ffi/src/operations/images.rs)，返回任务 ID。`ImageOutput` 含 `extension`（`jpg/png/webp/heic/keep`）、`suffix`、可选单图文件名 `name`、本机 `directory`、`replace`。`ImageRenderer.draw(source, stage, format)` 在队列的阻塞工作线程回调，成功返回空，失败返回错误摘要。Swift 只写暂存文件。Rust 检查源文件和输出目录身份，处理取消、冲突命名、备份、发布、清理和逐项结果。`current_percent` 为单项开始时 0、成功后 100。普通 `enqueue_task` 不接受 `ImageConvert`。
- `encode_webp(pixels, width, height, quality)` 同步调用包内静态链接的 libwebp。输入为紧密排列的非预乘 RGBA8，宽高各 1 至 16383，质量 1 至 100。返回 WebP 数据或空。该接口仅供后台编码，其他格式使用系统 Core Image。
- `android_targets(port?)` 仅返回在线和待授权设备。`enqueue_apk_install(source_device_id, serial, port?, paths)` 接受本机或同一 Android 会话内的普通 APK，返回任务 ID。目标可传裸序列号或 `android:` 前缀，实际 ADB 传输始终绑定裸序列号。普通 `enqueue_task` 不接受 `AppInstall`，调用方必须走专用接口。`current_percent` 取 0 到 99 时表示推送进度，100 表示等待设备返回。列表和结果沿用 `item_results`。错误码由 Swift 端本地化，未知错误保留设备返回的摘要。详见 [APK 双击决策表](01-architecture.md#apk-双击决策表)。


- `ohos_targets()` 返回 hdc 连接键。`enqueue_hap_install(source_device_id, target, paths)` 只接受本机或同一鸿蒙设备上的普通 HAP，目标为连接键或带 `ohos:` 前缀的键，任务目标统一保留前缀。复用 `AppInstall` 的逐项结果和失败重试。hdc 不提供逐字节推送进度，单项进度 100 表示等待系统安装结果，成功以条目状态为准。

- `inspect_apk(path, locale)` 在阻塞线程读取本机 APK，返回可选 `ApkSummary`。字段有 `package`、`label`、`version_name`、`version_code`、`min_sdk`、`target_sdk` 和 `icon`。只读取 ZIP 目录和指定成员，拒绝符号链接和归档虚拟路径。使用 `zh-CN` 或 `en-US` 选择应用名称。损坏包返回空，无法解析资源时保留清单中的字段。`archive_root` 和 `prepare_archive` 接受本机 APK 和 HAP 的只读浏览请求。

- `enqueue_task` 接受 `CreateTaskParams.video`。视频任务只允许本机普通文件、普通输出目录和 `rename` 冲突策略。`VideoConvertSpec` 传入 `quality`、`resolution`、`suffix`，输出目录沿用 `destination`。Swift 宿主仅返回包内 FFmpeg 的绝对路径。[执行器](../core/crates/fm-transfer/src/video.rs) 依次转码，按源字节数加权计算总进度。`current_percent` 表示当前视频的百分比，完成独占重命名后才到 100。`item_results` 提供每项路径、结果和错误。单项失败后继续，部分失败的批次结束时返回 `failed`，取消返回 `cancelled`。

- `FileToolRun.compare_stat(file)` 校验来源并取得条目。`compare_level(left?, right?, case_sensitive)` 只扫描直接子项，缺失侧由上级明确传入空值。只要实际读取的一侧报错，整个层级返回错误。名称归一、冲突分组和两秒时间容差在 Rust 的 [fm-compare](../core/crates/fm-compare/src/lib.rs) 实现。Swift 持有展开状态和显示过滤器。
- `FileToolRun.verify_pair(files, sizes, modified, observer)` 要求两个普通文件，复核目录快照、当前连接及读取后的状态。顺序流式计算 SHA-256，使用已有进度接口和会话取消。iOS 仅在此命令验证内容，原校验和命令的设备范围不变。
- `compute_file_diff(left, right, trim)` 在后台调用，使用 similar 计算行级变化和行内 UTF-16 范围。Swift 负责 BOM 解码、换行归一和可见行显示。比较结果只包含变化区间，不回传整份文本。本机差异块的草稿、文件校验、保存与备份由 Swift 的 `ComparisonPatch` 实现。ImageIO 解码、校准、EXIF 对照和像素计算由 macOS 端完成。
- 本地队列仅在明确请求 overwrite 时捕获已存在的普通目标文件身份。暂存写入完成、发布之前再次核对，拒绝覆盖排队期间出现的新文件。普通复制仍默认自动改名。

下方九类命令是目标清单。可调用接口以 `core/crates/fm-ffi/src` 的导出和同一次构建生成的 Swift 绑定为准。修改绑定后须重新执行 `scripts/build-macos.sh --test`。

- `init_core` 注册宿主和监听器，`list_filtered(device_id, path, sort, query, show_hidden)` 在排序后隐藏点文件、过滤名称、合并本地颜色标签。`total_count` 为隐藏文件策略生效后、名称过滤前的数量。`stat` 和 `is_directory` 分别读取入口属性和可进入目录状态。
- 文件工具用同步的 `begin_file_tool(session_id)` 取得一次运行的句柄 `FileToolRun`。同会话替换会取消旧任务，释放旧句柄不影响新任务。Swift 任务取消时调用句柄的 `cancel()`，应用退出取消全部会话。此处已用运行句柄替代下方草案中的字符串 TaskId。
- `FileToolRun.checksums(files, algorithm, observer)` 接收 1 或 2 个 `ToolFile(device_id, path)`，按传入顺序返回十六进制字符串。逐文件回调 `on_bytes(index, completed, total)`，索引从 0 起，每次开始、结束和间隔至少 90 毫秒时推送。异步返回或抛错是终态，不经过节流。任一文件失败或元数据发生变化，整次比较不发布结果。iOS、归档内路径及非普通文件不可用。
- `FileToolRun.analyze_space(root, observer)` 节流上报文件数、目录数、字节数和当前路径。终态按体积降序返回前 200 项和可选的其余项，聚合项路径为空，不可下钻。布局用 `layout_space(sizes, width, height)`，矩形携带原数组下标，坐标单位为视图点。
- `FileToolRun.read_chunk(file, expected_size, offset, length, modified)` 返回 ByteWindow，大小以 data.count 为准。遵照空间预览 PRD 的只读范围，单次不超过 256 KiB。下方草案的 64 KiB 编辑、插入和保存接口未实现。偏移钳制到文件末尾。每次读取核对长度、类型、修改时间和当前连接，切换文件取消未完成请求。
- `git_directory(device_id, path, refresh)` 仅对本地非归档目录执行。未命中返回空值，缓存 30 秒。成功时返回仓库根、可选分支、领先和落后提交数、当前层文件名到 GitStatusBadge 的映射。目录监听可要求跳过负缓存。
- `LogWork.open_log(path)` 从普通文件建立只读快照，超过 4 MiB 使用匿名临时文件，关闭最后一个引用后释放。每个调用单独创建可取消的 LogWork，在 Swift 非主线程执行。`filter_log` 产生共享快照的 LogResult。过滤异常包含从 1 开始的 UTF-16 位置，不替换上次结果。
- `compile_log_scheme(json)` 生成独立 LogPalette。`LogResult.page(start, limit, palette)` 按从 0 开始的可见行索引读取至多 64 行，返回从 1 开始的原始行号和 UTF-16 半开着色区间。`jump_log` 在过滤或着色命中间循环。`write_log` 接收排序的可见行半开区间，空数组表示全部。无路径时返回至多 16 MiB 的剪贴板文本，否则写入目标目录临时文件，完成后排他创建新文件。
- `load_structured_preview(path, is_json)` 在阻塞线程读取本地文件或已解析的设备和归档缓存。StructuredPreview 保存不可变快照，提供 info、csv_order、json_children、json_query、type_script、format_json、source。每次请求至多返回 200 个子节点。格式化只返回字符串。宿主用 NSFileCoordinator 协调显式保存，仅接受未修改的本地普通文件。
- `FileToolRun.search_content(root, query, observer)` 用 `ContentQuery` 接收单行文本、正则开关、大小写、包含与排除规则和可选上限。每 100 毫秒或 200 条推送一次 `on_matches`，至多 10,000 个命中行。行号和列号从 1 起，摘要高亮从 0 起，列与范围均以 UTF-16 计。Swift 的 AsyncThrowingStream 按序投递批次，最后返回 ContentReport 或错误。报告包括命中、截断、二进制、大文件和读取失败统计及是否使用 rg。设备搜索使用与校验和相同的访问路径和会话限制。
- FileToolRun.find_duplicates(root, min_size, observer) 复用文件工具会话和取消处理。回调只包含阶段、文件数、候选数、处理量与当前路径。阶段变化直接推送，阶段内按 90 毫秒节流。成功终态返回不可变的 DuplicateScan，summary() 含前 5000 组、未截断的总组数和冗余量、跳过项计数及最多 10 个错误示例。组内先按修改时间降序，再按路径升序排列。
- DuplicateScan.enqueue_cleanup(selected, permanent) 仅接收本次结果中的数字 ID 与用户确认的删除语义。核心拒绝空集合、重复或越界 ID、全组选中和不匹配的删除语义。远端必须是扫描时的连接，保留结果不会延长连接寿命。返回常规任务 ID，复用 wait_task、取消和历史。每次执行前再次检查目录、两份文件的属性与 SHA-256。本机通过 Recycle 操作加入撤销记录，远端只允许移除单个普通文件，不会递归删除。
- 设备管理通过 `saved_connections`、`save_connection`、`connect_device`、`disconnect_device(device_id, forget)` 和 `list_devices`。非敏感配置含根目录、主机指纹、私钥路径和凭据引用。Swift 为凭据生成新的 UUID 并写入钥匙串，Rust 经 HostBridge 取用。测试连接失败时 Swift 清理新凭据，既有连接保留。`ssh_host_key` 仅读取主机指纹，`android_targets` 从本机 ADB 服务发现设备。只有显式调用 `start_adb_server()` 才运行 ADB 启动命令。
- `ohos_targets()` 返回 hdc 连接标识列表，保存在配置的 host 字段。工具路径来自宿主，不能在连接设置中传入。验证可用目标后才进入指定根目录。鸿蒙传输能力 can_stream 为 false，通过本机私有临时目录中转，hdc 文件收发超时 300 秒。其他适配器保持 30 秒读等待。注销核心时取消未结束的移动设备客户端进程。
- `refresh_usb(adb_port)` 轮询 iOS 和本机 ADB 服务，返回侧栏是否需要刷新。未保存的连接仅驻留内存，按设备类型、序列号和 ADB 端口与已保存项合并。断开或失去授权后清除连接状态。`ios_targets()` 读取设备标识与配对记录，`pair_ios(udid)` 显式请求配对，等待手机确认时返回 Pairing。只有握手成功后才返回 Paired。
- iOS 宿主只从应用 Frameworks 目录解析 IosLibrary。每个 AFC 操作重新校验配对记录和握手，读写每块不超过 64 KiB。目录列表、属性、预览、传输与删除复用现有接口。保护相机和系统媒体目录，拒绝通过符号链接进入。iOS 传输未沿用原型的 2 GiB 整文件缓存限制。
- SMB 的 `host`、`port`、`share`、`domain` 和 `root_path` 独立传递。根路径 `/` 对应指定共享。宿主的 `resolve_bundled_tool(SmbLibrary)` 仅解析签名应用内部的 `Contents/Frameworks/libsmb2.7.dylib`。测试宿主单独注入临时库路径。每个同步 SMB 操作在 Rust 阻塞工作线程内创建并释放连接，流式复制的读写端可以并行执行。
- 设备目录复用 `list_dir`、`list_filtered`、`stat`、`is_directory`、`parent_path` 和 `path_segments`。路径为设备命名空间内的绝对路径。根目录之外、含上级路径段或使用 ZIP 虚拟分隔符的请求会被拒绝。远端普通文件通过 `resolve_preview_file` 写入单独的临时目录，通过 `release_preview_file` 回收。
- [review_transfer](../core/crates/fm-ffi/src/operations/review.rs) 接收 `source_device_id`、`target_device_id`、`paths`、`destination` 和 `moving`，仅允许有远端参与的复制和移动。返回的 `TransferReview` 持有本次会话和源、目标快照。`conflicts()` 给出冲突路径，`can_replace()` 标记能否选择替换。同一组冲突只能提交一次 `commit(choice)`，成功时返回任务 ID，取消直接释放句柄。提交时复核会话，替换仅限已确认的普通文件。目标变化、后来新增的同名文件和不安全的路径重叠不会继承替换授权。跨端替换先核对暂存副本内容，发布时先移走旧文件，失败时尝试恢复，恢复失败的错误包含备份路径。详见[手机传输同名处理](local-preview.md#手机传输同名处理)。
- 远端读写使用同一任务队列。跨设备复制以两个 256 KiB 有界管道连接读写端，目标先在同目录写临时文件。直接调用 `enqueue_task` 的远端传输默认自动加序号，无法直接授权替换。手机文件栏先走 `review_transfer`。跨设备移动在临时目录中逐文件回读并逐字节比较，发布后复核目标大小和源目录快照。源为本机时使用系统废纸篓，源为远端时逐项删除。删除阶段发生故障时，目标副本已发布，源端可能仍有部分文件。远端暂不支持本地专用的标签、批量改名、撤销和自动重试。
- macOS 本地优先调用 `list_local_packed(path, sort, query, show_hidden)`。文件系统不支持批量属性时返回空值，调用方回退到 `list_filtered`。载荷按小端编码，头部为 ASCII `FML1`、过滤前总数和返回条数（各 u32）。每项依次为大小 u64、修改和创建 Unix 秒数 i64、权限及两个 UTF-8 字节长度（名称、链接目标，各 u16）、类型和标签数（各 u8），随后为文件名、链接目标、按存储顺序排列的单字节标签。类型 0/1/2 依次为文件、目录和软链接，标签 0 至 6 依次为红橙黄绿蓝紫灰。路径由同一查询的目录和文件名拼合，前端验证边界。
- Swift 端使用不可变随机访问集合 `DirectoryRows`。接收 FML1 时校验每条记录的长度、名称、UTF-8、类型、标签及结尾，任何一条损坏都会使整批失败。校验通过后只保留原始数据和每行的 32 位偏移，读取时按需构造条目。普通列表仍可用数组初始化。面板用行号范围保存选择，排序或刷新后按完整路径恢复。大目录的名称排序在 Rust 端缓存自然顺序前缀，前缀相等时继续比较完整名称。
- `export_for_file_promise(device_id, path, destination)` 接收远端路径或本机 ZIP、7z、RAR 内部的非根路径，`destination` 是接收方指定的本机完整路径。返回任务 ID，经 `wait_task` 等待写入完成。任务使用同目录暂存和排他改名，不覆盖也不另起名字。目录导出包含子目录，拒绝符号链接。普通本机文件继续通过文件 URL 投递。选择多个项目会为每项创建独立的文件承诺。
- `watch_dir` 和 `unwatch_dir` 按路径计数。事件通知前端重读当前可见目录。收藏用 `get_favorites` 和 `set_favorite`，标签用 `set_file_tags` 和 `find_files_by_tags`。另有 `relative_paths`、`symlink`、`chmod`、`chown`。
- 本地写操作统一走 `enqueue_task` → `wait_task`。新建和单项重命名使用 `name`，批量重命名先调用 `preview_batch_rename(paths, rule)`，再提交与 `source_paths` 等长且同序的 `rename_names`。其余操作传空数组。普通复制和移动的 `destination` 是目标目录，单项放回时是完整路径。批量任务按顺序提交，遇到错误保留此前已成功的项，结果为 `completed` 或 `skipped`。
- `pause_queue` 控制后续任务启动。取消待执行项立即生效，正在执行的复制按块检查取消。`active_task_count`、`get_history`、`clear_history` 和任务事件用于任务中心。`retry_task` 仅重新提交上次未完成的部分。永久删除和移至废纸篓需要重新确认，不自动重试。
- `can_undo`、`undo_last` 按成功项逆序还原同卷移动、重命名、批量改名和移至废纸篓操作。目标被占用或文件被替换时失败并保留尚未还原的项。历史和撤销记录仅在本次进程内保留。清空历史同时清除撤销记录。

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
| **文件操作任务** | `FileOperationTask`: `id, op_type, source_device_id, source_paths, target_device_id?, target_path?, new_name?, conflict_strategy?, rename_items?, restore_items?, convert?: ImageConvertSpec, video?: VideoConvertSpec, app_install?: AppInstallSpec, archive_format?: (Zip\|SevenZ), password_ref?, status, progress: FileOperationProgress, created_at, started_at?, completed_at?, error?` |
| **任务进度** | `FileOperationProgress`: `current_percent?: u8, current_file, current_file_index, total_files, bytes_transferred, total_bytes, speed, item_results: [FileOperationItemResult]` |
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
| **视频转换** | `VideoConvertSpec { quality: high\|standard\|small, resolution: keep\|1080p\|720p, suffix: String }` |
| **APK / HAP** | `AppInstallSpec { kind: Apk\|Hap }`、`AndroidInstallTarget { device_id, serial, name, authorized }`、`ApkInfo { package_name, app_name?, version_name?, version_code?, min_sdk?, target_sdk?, icon_bytes?, icon_mime? }` |
| **扩展属性** | `XattrEntry { name, size_bytes, text_preview?, is_quarantine }` |
| **移动设备与卷** | `DetectedDevice { id, device_type, name, model?, pairing_status? }`、`WatchChangeEvent { device_id, dir_path }` |

---

## 二、压缩包虚拟路径约定（`::`）

- 严格沿用现有 `shared/zipPath.ts` 约定：压缩包内部路径编码为 **`<zipFilePath>::<innerPath>`**（分隔符字面量为 `"::"`）。
- 本地 ZIP、7z、RAR 入口由 `archive_root(path)` 构造。对包内文件，`resolve_preview_file` 只释放当前选中的普通文件，返回临时句柄。关闭预览时必须传回 `release_preview_file`，Core 只清理自己登记的缓存目录。
- 本地 `Archive` 任务的 `destination` 为输出目录。有 `name` 时按扩展名创建 ZIP 或 7z，无名称时将一个 ZIP、7z 或 RAR 解压到独立新目录。提交结果不覆盖同名文件或文件夹。通过文件承诺导出时只解压选中项，并按完整路径交付。
- 浏览和解压前调用 `prepare_archive(path, password?)`。遇到 `AuthRequired("archive")` 询问口令并重试。创建口令由 `enqueue_task` 的独立可选参数传入，不进入任务快照、重试记录和数据库。解锁后的索引与读取口令只随核心实例保存在内存中，最多保留 8 个外部工具索引，并按文件身份、大小及状态变更时间失效。
- 普通 Store / Deflate ZIP 使用 Rust 读取。7z、RAR 和加密 ZIP 使用签名包内的 `Contents/Helpers/7zz`。口令通过标准输入传递，列表数据上限 32 MiB。归档成员通过标准输出逐个写入 Rust 选定的临时路径，校验大小后发布。取消时终止并回收子进程。
- 支持的惰性浏览操作（不触发全量解压）：`list_dir`、`stat`、`resolve_preview_file`、`dir_stats`。
- **禁止 UI 自行对路径做 `split("::")`**：面包屑渲染与返回上级必须统一调用 Core 的 `path_segments(device_id, path)` 与 `parent_path(device_id, path)`。

---

## 三、9 大异步命令命名空间（UniFFI `async throws`）

| # | 命名空间 | 核心命令 | 性能 / 传输铁律 |
|---|---|---|---|
| 1 | **Lifecycle & Host** | `init_core(data_dir, cache_dir, host_bridge, event_listener)`、`shutdown()`、`get_config()`、`save_config(patch)`、`detect_electron_config(old_dir)`、`migrate_electron_config(old_dir)` | `shutdown()` 必须取消全部 Tokio 任务并回收 `adb`/`hdc`/`7zz`/`ffmpeg` 子进程 |
| 2 | **Devices** | `list_devices()`、`add_device(cfg, secret_ref?)`、`update_device(cfg, secret_ref?)`、`remove_device(id)`、`connect_device(id)`、`disconnect_device(id)`、`pair_ios(id)`、`get_capabilities(id)`、`can_transfer_between(src, dst)`、`start_mobile_scan()`、`stop_mobile_scan()`、`scan_mobile_now()`、`remember_mobile_device(id)`、`forget_mobile_device(id)` | 凭据密码仅传 Keychain 引用，**明文永不落 SQLite 或日志** |
| 3 | **Filesystem** | `list_dir(dev, path, sort, filter?)`、`stat(dev, path)`、`exists(dev, path)`、`mkdir(dev, path)`、`rename(dev, old, new)`、`delete(dev, path, to_trash)`、`copy_within(dev, src, dst)`、`symlink(dev, target, link)`、`readlink(dev, link)`、`chmod(dev, path, mode, recursive)`、`chown(dev, path, uid, gid, recursive)`、`xattr_list(path)`、`xattr_set(path, name, val)`、`xattr_remove(path, name)`、`search_files(dev, path, query)`、`path_segments(dev, path)`、`parent_path(dev, path)`、`sort_entries(entries, sort_spec)`、`match_pinyin(query, text)`、`preview_batch_rename(items, pattern)` | `list_dir` 一次性批量返回已排序切片；万级目录跨 FFI 耗时目标 <2ms |
| 4 | **Operations & Transfer** | `enqueue_task(params: CreateTaskParams, archive_password: String?) -> TaskId`、`cancel_task(task_id)`、`retry_task(task_id)`、`pause_queue(paused)`、`is_queue_paused()`、`get_queue()`、`get_history()`、`clear_history()`、`export_for_file_promise(dev, path, dest_local_path)`、`undo_last()`、`can_undo()` | 全异步背压流式引擎（支持远程 ↔ 远程）；`export_for_file_promise` 专供 macOS `NSFilePromiseProvider` 按需拉取 |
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
  resolve_bundled_tool(name: ToolName /* Adb | Hdc | SevenZ | Ffmpeg | Ffprobe | SmbLibrary */) -> String?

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
