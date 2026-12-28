# macOS 原生开发预览验收记录

本次验收覆盖本地文件管理、图片编辑与转换、视频转换、APK 简介、APK 和 HAP 隔离安装、文件和目录对比、日志分析、文件校验和、重复文件查找、内容搜索、空间分析、Hex、CSV、JSON、ZIP、7z、RAR 和六种设备协议的隔离测试。目标清单见[完整路线图](04-roadmap.md)。历史 Phase 0 截图使用模拟目录，不能用来证明当前的真实文件操作。

## 当前能否替换 Electron

**仍是开发预览。** 本地文件操作、图片编辑与转换、视频转换、APK 简介、APK 和 HAP 隔离安装、文件和目录对比、日志分析、校验和、查重、内容搜索、空间分析和部分高级预览已有可运行的原生入口。完整替换仍缺高级工具、真实设备和分发验收。以下按用户能实际执行的操作统计，原型截图和依赖库本身不计入完成项。

| 范围 | 已运行的路径 | 还缺什么 |
| --- | --- | --- |
| 本地文件管理 | 双栏、标签、列表、网格及分栏、监听、批量改名、复制移动、部分撤销、压缩与解压 | Finder 实际跨应用拖放、跨卷移动回归、120 Hz 和辅助功能 |
| 设备 | WebDAV、SSH/SFTP、Samba 本机服务，ADB、hdc 与 AFC 测试替身 | 真机配对、长时间实网传输、断线恢复和 Intel 兼容性 |
| 校验、查重、内容搜索 | 菜单、工具标签、队列清理、搜索高亮和远端文本预览 | SSH 和 Android 的设备端搜索，更多编码与超长行验收 |
| 空间与预览 | 目录面积图和下钻、[只读 Hex](../core/crates/fm-hex/src/lib.rs)、[CSV 与 JSON](../core/crates/fm-text/src/lib.rs)、Quick Look、本地媒体和命中行上下文 | 大文件与特殊编码、长时间滚动、更多格式和实机验证 |
| 对比 | [目录配对](../core/crates/fm-compare/src/lib.rs)、按内容验证、队列复制、[文本 Diff 与差异块编辑](../core/crates/fm-compare/src/text.rs) 和四种图片视图 | 实网与真机、远端替换、超大目录和更多交互回归 |
| 开发工具 | 日志过滤、着色、结果导出、内容搜索、JSON 路径查询与类型生成、Git 状态与命令面板 | 更多开发者工具和实际仓库回归 |
| [图片编辑与转换](#图片编辑与转换) | 图片集合、裁剪、旋转、矢量标注、估算、保存与批量转换 | 更多 RAW、超大图片、实际触控板手势及非 APFS 卷 |
| [视频转换](#视频转换) | 本机批量转 MP4、预设、冲突处理、进度、取消和结果定位 | 微信和 Windows 实际播放、更多来源的拍摄样本 |
| 手机工具 | 手机文件的浏览、图片和视频缩略图及传输、[本机 APK 简介](#安装包简介)与只读浏览、[Android 安装队列](#android-安装队列)与[鸿蒙安装队列](#鸿蒙安装队列) | APK 和 HAP 真机验收，截图与设备日志未接入 |
| 发布 | 本地临时签名、可只读挂载的双架构 DMG | Electron 配置迁移、Developer ID 签名、公证、正式分发前验收 |

### 10 份需求的覆盖范围

10 份需求均已有可运行的主流程。Android 安装只在隔离测试服务中执行过。按 9 份文档的 P0/P1 表格行、对比文档第 15 节的 P0/P1 列表项统计，共 114 条。**至少 4 条 P0 还缺外部环境验收。** 这个数字只统计表中已明确列出的缺口。之前列出的 3 条 P1 已有实现和隔离测试，其余项目仍需逐条核对。不同条目范围差别很大，数量不能换算工时或整体进度。

| 需求 | P0 总数 | P1 总数 | 明确未闭环的下限 | 依据 |
| --- | ---: | ---: | ---: | --- |
| [手机文件管理](../../prd/2026-08-07-mobile-file-management-requirements.md) | 9 | 4 | — | [手机缩略图](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/MediaThumbnails.swift)已接入列表、网格和分栏。普通手机传输的[同名询问](#手机传输同名处理)已通过隔离测试。真机部分另计。 |
| [内置对比](../../prd/2026-08-14-built-in-compare-requirements.md) | 18 | 7 | — | [对比窗口](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/ComparisonView.swift)支持本机拖放换源、组合筛选及预设、全部已扫描文件验证、差异上下文和查找、手动编码、最近对比与恢复、差异块编辑和备份、图片校准及 EXIF。 |
| [目录监听与快捷操作](../../prd/2026-08-15-dir-watch-quickwin-requirements.md) | 5 | 4 | — | 已有合并刷新、选区保护、路径复制和打开方式。仍需外部应用与实网测试。 |
| [文件语义](../../prd/2026-08-15-file-semantics-requirements.md) | 3 | 3 | — | 列表、网格和分栏均验证符号链接标记、目标提示与 Git 状态同时显示。 |
| [Git 与命令面板](../../prd/2026-08-15-git-palette-requirements.md) | 6 | 3 | — | [三视图测试](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/GitVerification.swift)覆盖已修改、未跟踪和干净文件，命令面板可切换分栏。 |
| [搜索与校验](../../prd/2026-08-15-search-hash-requirements.md) | 6 | 2 | — | 已有校验、查重和内容搜索。设备端快速搜索与实网验证另计。 |
| [空间与预览](../../prd/2026-08-15-space-preview-requirements.md) | 5 | 4 | — | 已有目录面积图、只读 Hex、CSV 和 JSON。大文件限制见下文。 |
| [日志分析](../../prd/2026-08-15-text-preview-log-analysis-requirements.md) | 7 | 7 | — | 已有过滤、着色、方案、词表、收藏、导航与导出。特殊正则及编码有限制。 |
| [视频转换](../../prd/2026-11-23-video-convert-requirements.md) | 8 | 0 | 1 | 本机批量转换、进度、取消、刷新、命名和元数据已验证。「兼容与元数据」仍需微信和 Windows 播放验证。 |
| [APK 安装](../../prd/2026-11-24-apk-install-requirements.md) | 13 | 0 | 3 | [安装任务](../core/crates/fm-ffi/src/install.rs)已接入。已对照实际发布的 APK 与 SDK 输出。两台真实 Android 手机的目标匹配、本机推送安装、手机端安装仍待验证。 |
| **合计** | **80** | **34** | **≥4** | 破折号表示本次未计入下限。 |

图片编辑、转换、标注和 HAP 安装是路线图中的附加功能，不计入上述 114 条。路线图还列出手机截屏与日志、旧版配置迁移等工作。真机、Intel、Finder、性能、辅助功能和发布签名公证还需要单独验收。

## 复现

在仓库根目录执行以下命令。两类构建会切换同一份 XCFramework，不能并行运行。

```bash
cd native-app
# 构建会从 Homebrew 的 libimobiledevice 1.3 自动整理 iOS 依赖。
# 需已安装 Homebrew Samba。省略此变量会跳过 SMB 回环验证。
# --test 自动校验并合并双架构 ripgrep。设备回归另测无 rg 回退。
export FILEMAN_TEST_SMBD="$(brew --prefix samba)/sbin/samba-dot-org-smbd"
./scripts/build-macos.sh --test
./scripts/verify-macos-devices.sh --debug
cargo clippy --locked --manifest-path core/Cargo.toml --workspace --all-targets -- -D warnings
./scripts/package-macos.sh
FILEMAN_LARGE_TRANSFER=1 ./scripts/verify-macos-devices.sh --release
FILEMAN_LARGE_TRANSFER=1 FILEMAN_BENCH_WINDOW=1 FILEMAN_FRESH_TRANSFER=1 ./scripts/verify-macos-devices.sh --dmg
./scripts/benchmark-local.sh
```

- Rust 测试包含文件排序、路径、目录属性、权限、监听、收藏与标签、取消队列、批量命名规则、ZIP 防越界与预览资源回收。适配器的模拟测试不代表真机连接已通过。
- Swift Testing 调用实际 UniFFI，检查同名冲突、复制内容、取消后台排队项、排队后文件被替换、重试未完成项、部分撤销、ZIP 解压及异常二进制记录。废纸篓回调使用临时目录。未调用系统废纸篓处理用户文件。
- 窗口验证在独立进程内以禁止激活模式构造真实控制器。入口为 `Fileman.app/Contents/MacOS/Fileman --verify-local`。它调用与窗口共用的命令处理程序，不模拟操作系统键盘输入，不接管 Finder 或系统剪贴板。
- 镜像构建会检查主程序及内嵌框架的 arm64 和 x86_64 架构，启用 Hardened Runtime，验证 ad-hoc 签名，然后只读挂载 DMG 并运行包内测试。实际运行环境为 Apple Silicon、macOS 26.6.2、Xcode 26.2。本轮通过 Rosetta 运行 x86_64 Release 主程序，分别验证图片编辑、对比、视频、APK、Git 与分栏、安装与手机传输。差异块写回、图片校准、模拟设备缩略图和同名询问均通过。此前另用 x86_64 版 FFmpeg 转换带音轨的竖拍样片。尚未在 Intel 机器上启动验证。包内 iOS 库和 hdc 仅有 arm64 版本。

列表框选测试向离屏表格直接传入 AppKit 事件，覆盖拖拽起点、反向拖动、收缩、取消、追加、切换和清空。标签测试检查溢出滚动、重排、前进后退、窗口间传递、选择与分栏保留、拆到独立窗口及禁止移走最后一个标签。测试调用窗口控制器，未驱动系统级拖拽会话。

## 本轮结果

当前将大目录和 1 GiB 传输的内存目标统一为 ≤500 MB（500,000,000 字节，约 476.84 MiB）。日志中的 `peakBytes` 取物理占用和峰值 RSS 的较大值，`memory500MB` 按未取整字节报告是否达标。当前优先完善功能，目录打开耗时仅记录，后续再优化性能。下文的目录、日志、编码和 1 GiB 传输测量沿用接入视频和安装包简介时的镜像 `b8ac1dbd`，保留原始数据并按 500 MB 重新判定。接入 APK 和 HAP 安装队列、手机缩略图、传输冲突询问、分栏视图、对比增强和图片编辑后只复测功能。

当前 Rust 工作区 118 项测试通过。另有 1 项手动性能测试曾在 Release 下单独通过，1 项真实 APK 对照测试在本轮单独通过。Swift Testing 6 项通过，包括真实文件操作、只读保护与对比。Clippy 以拒绝警告的配置通过。窗口测试在 Debug、Release 和只读挂载的 DMG 中通过。当前回归覆盖以下操作。

```text
FILEMAN_CHECKSUM_PASS vectors empty progress cancel replace changed symlink directory
FILEMAN_DUPLICATE_PASS prefix full links cancel select recycle undo queued-change keeper
FILEMAN_DUPLICATE_UI_PASS menu transient collapse keep-newest reveal cancel rescan close
FILEMAN_REMOTE_DUPLICATE_PASS WebDAV scan reconnect stale-selection delete iOS-gate
FILEMAN_DUPLICATE_REMOTE_UI_PASS DAV queue rescan
FILEMAN_GREP_CORE_PASS ordered batches restart truncate rg=true
FILEMAN_GREP_CORE_PASS ordered batches restart truncate rg=false
FILEMAN_GREP_UI_PASS menu invalid truncation QuickJump restart grouping TS UTF16 stale
FILEMAN_GREP_REMOTE_UI_PASS DAV stream context
FILEMAN_INSPECT_PASS totals hidden links cancel layout window EOF stale
FILEMAN_STRUCTURED_PASS csv tree query types numbers format save stale invalid
FILEMAN_SPACE_UI_PASS menu sidebar cancel totals area drill reveal
FILEMAN_HEX_UI_PASS open preview offset ASCII prefetch LRU EOF changed empty close
FILEMAN_STRUCTURED_UI_PASS delimiter numeric tri-state tree wildcard error TS invalid
FILEMAN_INSPECT_REMOTE_UI_PASS DAV space hex JSON readonly
FILEMAN_COMPARE_PASS lazy missing symlink changed cancelled same-size-different queued-overwrite
FILEMAN_COMPARE_DEVICE_PASS iPhone
FILEMAN_COMPARE_DEVICE_PASS WebDAV
FILEMAN_COMPARE_DEVICE_PASS SSH
FILEMAN_COMPARE_DEVICE_PASS Android
FILEMAN_COMPARE_DEVICE_PASS HarmonyOS
FILEMAN_COMPARE_DEVICE_PASS SMB
FILEMAN_COMPARE_UI_PASS selection lazy filter cancel verify text F7 inline images tolerance copy stale close
FILEMAN_COMPARE_FILTER_PASS scanned collapsed hidden size dates name extension preset safe-copy
FILEMAN_COMPARE_DROP_PASS folder picture parent retained mismatch multiple
FILEMAN_COMPARE_TEXT_PASS folded query navigation context encoding swap
FILEMAN_COMPARE_HISTORY_PASS menu recent restore refresh dedup disable
FILEMAN_COMPARE_IMAGE_PASS offset union rotation flips reset EXIF
FILEMAN_COMPARE_PATCH_PASS hunk undo redo edit UTF16 BOM CRLF backup stale cancel
FILEMAN_COMPARE_REMOTE_UI_PASS DAV text panes equal
FILEMAN_LOG_PASS context colors selection exclusive utf16 clipped
FILEMAN_LOG_UI_PASS preview context history presets colors selection export readonly
FILEMAN_LOG_REMOTE_UI_PASS DAV filter original-line
FILEMAN_GIT_PALETTE_UI_PASS local grid list untracked branch watch ignored fuzzy path command keys
FILEMAN_GIT_VIEWS_PASS clean modified untracked list grid columns
FILEMAN_COLUMNS_PASS palette link target Git parent child promote arrows reset
FILEMAN_THUMB_DEVICE_PASS iPhone image movie release
FILEMAN_THUMB_DEVICE_PASS HarmonyOS image movie release
FILEMAN_MOBILE_THUMB_PASS Android image movie list grid cache stale corrupt reuse
FILEMAN_TRANSFER_CONFLICT_PASS Android iPhone HarmonyOS skip move rename overwrite stale rollback
FILEMAN_TRANSFER_CONFLICT_UI_PASS cancel skip rename replace
FILEMAN_APK_RELEASE_PASS en org.fdroid.fdroid
FILEMAN_APK_RELEASE_PASS zh-CN org.fdroid.fdroid
FILEMAN_IMAGE_QUEUE_PASS name conflict unsafe stale backup partial pause cancel running-cancel cleanup
FILEMAN_PICTURE_RENDER_PASS JPEG PNG HEIC WebP alpha crop rotate EXIF
FILEMAN_PICTURE_REPLACE_PASS confirm cancel original backup rotation
FILEMAN_PICTURE_UI_PASS gallery edit select move resize undo redo guard text estimate save batch WebP
FILEMAN_VIDEO_CORE_PASS 20 corrupt collision source preserved progress
FILEMAN_VIDEO_PROBE_PASS 20 HEVC→H.264 AAC rotation creation_time faststart resolution silent
FILEMAN_VIDEO_UI_PASS selection sheet silent H.264 faststart refresh
FILEMAN_APK_INFO_PASS bytes=104859658
FILEMAN_INSTALL_PASS exact-target unauthorized local phone failure retry progress cancel pm-completion cleanup
FILEMAN_HAP_PASS local phone target offline quoting symlink failure retry cancel
FILEMAN_HAP_UI_PASS mixed menu offline sheet cancel browse
FILEMAN_INSTALL_UI_PASS menu mixed target unauthorized fixed confirm toast failure-mapping
FILEMAN_INSTALL_REMOTE_UI_PASS WebDAV readonly parent
FILEMAN_INSTALL_REMOTE_UI_PASS SFTP readonly parent
FILEMAN_INSTALL_REMOTE_UI_PASS SMB readonly parent
FILEMAN_REMOTE_CHECKSUM_PASS cross-device iOS-gate truncation cancel restart
FILEMAN_CHECKSUM_UI_PASS selection layout copy match mismatch retry cancel failure
FILEMAN_REMOTE_CHECKSUM_UI_PASS DAV local
FILEMAN_SMB_LIBRARY_PASS
FILEMAN_IOS_LIBRARY_PASS
FILEMAN_MOBILE_FORM_PASS Android HarmonyOS iOS
FILEMAN_IOS_PASS discovery pair revoke read-only partial-IO cancel unplug move preview reconnect
FILEMAN_TABS_PASS reorder history transfer selection detach
FILEMAN_MARQUEE_PASS hotspots reverse cancel toggle additive clear
FILEMAN_PROMISE_PASS list grid private-board metadata delegate collision ZIP drop
FILEMAN_7ZZ_UI_PASS create encrypted-headers browse export extract
FILEMAN_CLIPBOARD_PASS private-board copy paste move sidebar ancestor
FILEMAN_LOCAL_PASS list grid copy duplicate filter watch navigation tabs tasks split restore rename undo ZIP
```

较早的带设备只读镜像测试在 ZIP 导出后的解压菜单检查处中止，同一镜像复跑通过。离屏测试已在检查解压菜单前等待后台任务和目录刷新结束，仍要求解压命令可用，并核对解压后的文件内容。

图片命名和矢量标注的 Electron 专项测试分别通过 9 项和 6 项。此前视频、安装失败信息与资源解析的专项测试分别通过 14、13、20 项。

本轮 cargo fmt --all --check 通过，2,028 条本地化文本和文件类型注册表均通过同步检查。

原 Electron 工程未改动。根目录类型检查通过。本轮完整 Playwright 回归 236/237 通过，唯一失败项是校验窗口图标的 28 像素宽度断言。早期构建曾 237/237 通过。此前单独重跑 `e2e/checksum-dialog.spec.ts:157` 与之前三次复测均在第 190 行得到 27 像素，期望值为 28 像素。在构建目录的独立测试副本中记录动画前后的几何尺寸，三次均观察到 CSS 宽度始终为 28px，弹窗起始缩放 0.98 时实际宽度约 27.44px，动画结束后为 28px。等弹窗动画结束再断言时，副本三次均通过。既有测试仍存在时序问题。

## 文件和目录对比

对应[内置对比需求](../../prd/2026-08-14-built-in-compare-requirements.md)。⇧⌘D、主工具栏、文件和右键菜单、快速命令都调用同一选区逻辑。水平分栏改为 ⌥⇧⌘D。普通文件和目录分开比较，不跟随符号链接，归档内条目没有此入口。重复打开同一对来源会定位已打开的标签并询问是否重载。对比标签不随重启自动恢复。通过「文件 → 最近对比」或命令面板重新打开。默认在本机保留最近 12 组左右路径、设备 ID 和类型，不保存内容、凭据或校验结论。可清空或关闭。重新打开时复核连接、路径与类型，重新读取文件。

- 目录初始只读取第一层，可双击展开或扫描全部。扫描按层串行访问各自的设备。Rust 先按 NFC 归一化文件名，再按设备大小写规则配对。若同侧有多个候选，列为名称冲突并禁止自动复制。本机查询卷的大小写标记，SMB 与 WebDAV 暂按不区分大小写处理，其他设备默认区分。大小相同且修改时间相差不超过两秒时显示内容未验证。递归扫描上限 256 层。
- 将单个本机文件或文件夹拖到左侧或右侧路径区来替换来源。类型不兼容时保留原对象。在目录内打开的子对比中换源，不改变上级配对。窗口回归通过 NSItemProvider 验证数据交付，未使用系统级 Finder 拖拽。
- [组合筛选](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/ComparisonFilters.swift)包含状态、名称子串、扩展名集合、字节数及修改日期区间。左右任一侧同时满足全部条件才匹配。日期按本机日历包含首尾两天。显示命中项的祖先，清除隐藏项的选择，支持保存、更新和删除本机预设。只对已读取层级生效。
- 验证范围有选中文件、可见文件、全部已扫描文件。最后一种包含折叠和筛选隐藏的成对文件。若需验证完整目录，先执行「扫描全部」。读取失败的目录不会使用上一次残留的列表参与全量校验。验证文件时按顺序读取两侧，使用 SHA-256 和有界管道。记录大小和修改时间，在读取前后复核条目与连接。鸿蒙暂存读取限 32 MiB。取消、断连和失败均不能产生新的相同结论。失败时保留上次列表并提示重新加载。文件对比视图可见时每四秒检查来源元数据，文件时间精度受设备限制。
- 复制确认框列出方向、顶层项目数、同名冲突数和前五个路径。要求目标父目录存在，禁止选中父子两项重复复制，筛选期间禁用整目录复制。通过任务队列执行，结束后重新读取受影响的目录及其中已扫描的层级。远端和文件夹冲突仅提供跳过及保留两份。本机同名普通文件允许确认替换，不可撤销。Swift 测试暂停队列并原子替换目标，Rust 测试在暂存过程中替换，二者都验证拒绝覆盖新文件。身份检查与最终重命名之间仍有很短的并发窗口。
- 文本默认在原生视图中只读显示，默认解码 UTF-8 或带 BOM 的 Unicode。左右可分别指定 UTF-8、UTF-16 LE/BE、GB18030、Big5、Shift JIS、Windows-1252、ISO-8859-1。交换时编码跟随来源。差异上下文保留两端各三行，查找以当前显示的行计数并循环定位。忽略大小写使用 Unicode 折叠，保留原文并关闭字符级着色，避免字符长度变化导致错位。归一换行，保留末尾空行。并排、内联、自动换行、显示空白、忽略尾随空白、差异概览和 F7 / ⇧F7 定位由同一组差异块驱动。单侧限制 10 MiB，解码后按 UTF-8 再检查，最多 25 万行，每行最多 128 KiB。行内高亮有时间和数量上限，超长行可能只有整行标记。无法解码或超过限制时展示元数据和原因。
- [差异块编辑](../apps/macos/Packages/FilemanCoreFFI/Sources/FilemanCoreFFI/ComparisonPatch.swift)支持选定方向后将一个差异块应用到草稿。保存前可以继续编辑、撤销、重做或取消。仅允许写入本机可写、无其他硬链接的普通文件。保留原始编码、BOM 和单一换行格式。无法无损写回、混合换行或文件内容已变动时拒绝提交。保存后同目录保留唯一的 `Fileman-UUID.bak` 备份。测试覆盖中文、表情、UTF-16、CRLF、备份及外部修改。
- 右图支持 X/Y 像素偏移、90° 旋转、水平与垂直翻转和重置。校准只影响比较视图，差异计算覆盖两幅图像的并集。可展开 EXIF 对照拍摄日期、方向、相机和色彩空间等字段。元数据差异不计入像素差异。
- 图片使用 ImageIO 解码，并排和滑动共用缩放及平移参数。叠加可调透明度，像素差异基于 sRGB 和透明度，额外区域计为差异。单侧文件上限 64 MiB，每张图片与差异画布最多 1,200 万像素。测试构造 96×64 和 100×64 两张图片，容差 15 时差异 1,025 像素，其中包括一处透明度变化。容差 20 时仅剩尺寸差异的 256 像素。
- 本地窗口测试使用临时偏好设置隔离最近对比。覆盖来源替换、组合筛选与预设序列化、折叠和隐藏文件验证、查找和编码交换、关闭后重新读取新增文件、先选顺序、目录展开与折叠、取消及重扫、过滤清除选中项、同大小同时间但内容不同的文本、行内位置、交换、返回父目录、图片容差和复制到右侧。WebDAV 窗口回归通过双栏直接比较文本并校验内容。另以六类设备逐一核对目录配对和内容校验，移动设备使用测试替身。文件类型和语言规则从 [共享注册表](../../shared/fileKinds.ts) 生成，由 `node scripts/migrate-file-kinds.mjs --check` 检查。
- 尚未验收真实远端服务器大小写配置、十万条对比树方向切换与筛选耗时、系统键盘和鼠标手势、所有冲突确认弹窗、辅助功能。直接在只读对比行上编辑、报告导出和三方合并未接入。

## 安装包简介

- 对本机单个普通 APK 使用「显示简介」。[简介窗口](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/FileInfoWindow.swift)异步加载名称、包名、版本、最低与目标 Android 版本、PNG 或 WebP 图标。损坏包在窗口内提示。选择「浏览安装包」可进入本机 ZIP 只读浏览，也可选择解压到新目录。简介窗口不要求手机连接。
- [解析器](../core/crates/fm-mobile/src/resources.rs)按需读取二进制 AndroidManifest.xml、resources.arsc 和选中的图标。三个成员的限额分别为 4 MiB、32 MiB、256 KiB。支持 UTF-8 和 UTF-16、稀疏表、16 位偏移与紧凑条目。应用名按区域、语言和默认配置回退。仅有自适应 XML 图标时显示系统文件图标。
- 安装 Android SDK 的开发机可运行 `export FILEMAN_APK_FIXTURE="$(python3 scripts/setup-apk-fixture.py)"` 后执行上述构建和镜像验证。脚本使用 `aapt package` 创建不含可执行代码的本机样本，附加 100 MiB 未压缩数据，以 `aapt dump badging` 检查两种语言、图标密度和版本。窗口测试核对相同字段，另测损坏文件和只读浏览。本次也用 `aapt2 optimize` 压缩资源名、缩短图标路径并启用稀疏编码后重新验证。该样本的速度不代表超多 ZIP 成员的情况。
- [已发布 APK 对照测试](../core/crates/fm-mobile/tests/published_apk.rs)使用来自 [F-Droid](https://f-droid.org/F-Droid.apk) 的 2.0.3 发行包，SHA-256 为 `dac55a0d17b1edf7e7286b48cfbd70c7c52fbb32a00af062c68830a437c47959`。只读解析，未安装，也未打入镜像。Android SDK 36.0.0 的 `aapt dump badging` 与核心在中英文下均得到 `org.fdroid.fdroid`、F-Droid、2.0.3 (2000053)、API 24 / 37。自适应图标是 XML，另用 `aapt2 dump resources` 核实 xxxhdpi 对应的 `res/o-.png`，与返回的 192×192 图标逐字节一致。可在 `native-app/core` 目录将 `FILEMAN_REAL_APK` 设为原包路径，`FILEMAN_AAPT` 设为 SDK 中的 aapt 路径，设置 `FILEMAN_APK_PNG=res/o-.png` 后执行 `cargo test -p fm-mobile --test published_apk -- --ignored --nocapture`。其他包的位图路径需按实际资源表指定。

## Android 安装队列

- 本机 APK 可在「文件」或右键菜单里安装，也可双击。没有已授权的在线 Android 设备时，双击进入 ZIP 浏览。手机共享存储内的 APK 只能装到来源手机。文件来源、确认流程和远端预览规则见 [APK 双击决策表](01-architecture.md#apk-双击决策表)。
- [确认窗口](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/PackageInstall.swift)按序列号列出 ADB 在线和待授权设备，待授权项不可选。支持重新检测、记住上次设备、本地包信息和解析失败时回退到文件名。确认后串行安装，保留原包。设备端请求采用 `pm install -r -t`，会替换同包名应用并保留数据，允许 testOnly 包。不会强制降级、卸载旧包或提前授予权限。
- [任务执行器](../core/crates/fm-ffi/src/install.rs)每项复核设备序列号、授权和包的文件属性。本机来源按上传字节更新进度。手机来源只在设备内复制。两者写入随机命名的 `/data/local/tmp/fileman-*.apk` 后核对大小，等待设备安装时保持满格。取消会停止推送或后续项目。已经发给系统包管理器的请求需等待结果。重试只处理失败与尚未完成的条目。
- [回环服务](../scripts/verify-devices.py)模拟两台可用设备、未授权和离线设备，不调用真实手机的安装命令。[Swift 测试](../apps/macos/Packages/FilemanCoreFFI/Tests/FilemanCoreFFITests/InstallTests.swift)检查只投递到选中的第二台手机、跨设备拒绝、特殊字符路径、批量失败后继续、只重试失败项、上传取消和临时文件清理。窗口验证包含混选、设备锁定、选取、结果提示、错误码翻译，以及 WebDAV、SFTP 和 SMB 远端 APK 的只读浏览和返回。
- 暂未在真实手机上验证厂商二次确认、安装耗时、覆盖安装后的数据保留或中途拔线。设备离线可能导致临时文件清理失败，执行器会记录路径。当前仅支持单体 APK，未提供拆分包安装。

## 鸿蒙安装队列

- 在本机选中一个或多个普通 HAP，使用「文件」或右键菜单「安装到鸿蒙设备…」。双击时若未检测到设备，会打开只读归档。也可直接选择「浏览安装包」或解压。已连接的鸿蒙设备上的包只允许装到来源设备。
- [确认窗口](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/PackageInstall.swift)显示安装包、大小和目标连接键。Android 与鸿蒙分别记住上次选择。批次开始和每项执行前重新核对目标及文件属性，不会改选其他设备。安装使用覆盖模式，保留原包。已提交的系统请求最长等候 120 秒。取消会停止后续项，重试跳过已成功项。若设备响应超时，先在手机上核对安装结果。
- [hdc 适配器](../core/crates/fm-adapter-ohos/src/session.rs)用本机参数数组执行 `hdc -t <目标> install -r <路径>`。设备端使用带路径引用和链接检查的 `bm install -p <路径> -r`，同时检查命令退出状态和安装结果。无法阻止外部进程在检查后改写文件。
- [隔离安装测试](../apps/macos/Packages/FilemanCoreFFI/Tests/FilemanCoreFFITests/InstallTests.swift)使用 [hdc 替身](../scripts/fixture-hdc.py)，验证离线、跨设备拒绝、特殊字符路径、符号链接、部分失败、重试和取消。窗口测试用无签名 ZIP 样本验证混选、离线提示、取消和只读浏览。不向真实手机发送安装命令。真实签名、系统权限、厂商工具输出和拔线恢复仍待真机验证。

## 图片编辑与转换

- [浏览与编辑](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/PictureModel.swift)使用临时工具标签。双击本地普通图片时，从当前列表的图片组成集合。多选时仅使用选中的图片。左右键翻页。空格仍使用原来的快速查看。SVG、ICO、符号链接、归档与远端不提供编辑入口。
- [画布](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/PictureCanvas.swift)在同一套坐标中执行平移、缩放、90° 旋转、自由或固定比例裁剪、箭头、矩形、椭圆、自由绘制和文字。通过 V、A、R、O、P、T 切换工具。支持填充、描边、颜色、粗细、透明度、框选、移动、缩放、复制和删除。保留最近 80 步操作，切换标签页不丢失草稿。切换图片和关闭时检查未保存的改动。
- [导出](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/PictureExport.swift)默认保存副本。单图命名默认为 `_edited`，批量后缀默认为 `_converted`，可指定目录。冲突依次尝试 `-1` 至 `-100`，仍冲突则报错。单图预计大小来自实际编码。仅缩小到指定最长边，不放大。输出为 sRGB 单帧，移除原始元数据和矢量编辑信息，JPEG 用白色填充透明区域。系统 ImageIO 负责输入解码与 EXIF 方向校正，限制 8,000 万像素。WebP 使用静态链接的 libwebp，许可证和专利声明位于 `Contents/Resources/libwebp`。RAW、HEIC、AVIF 等能否正常解码取决于系统支持和样本。WebP 输出宽高各不超过 16,383 像素。
- 仅允许同格式可写普通单帧图片替换。二次确认后先在目标目录暂存，复核源文件变化，创建唯一 `Fileman-UUID.bak` 硬链接备份并重命名发布。若卷不支持硬链接，替换会失败，仍可尝试导出副本。备份保留旧内容，需要时可手动恢复原扩展名。此操作没有接入全局撤销。外部应用同时写入时，最后一次检查与文件系统操作之间仍有短暂竞态。批量任务按文件更新进度，失败后继续，取消会等待正在执行的编码函数返回，保留先前已完成的文件。
- [图片队列测试](../apps/macos/Packages/FilemanCoreFFI/Tests/FilemanCoreFFITests/ImageQueueTests.swift)覆盖重名、路径越界、链接、外部替换、备份内容、部分失败、排队和执行中取消。[窗口回归](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/PictureVerification.swift)用像素样本核对 PNG 和 WebP 透明度、JPEG 白底、HEIC 读回、旋转和 EXIF 校正。通过真实画布和保存窗口验证五类标注、中文文本位置、撤销与重做、取消替换、保存备份和批量结果。
- 调试版可用 `FILEMAN_VERIFY_PICTURES_ONLY=1 apps/macos/DerivedData/Build/Products/Debug/Fileman.app/Contents/MacOS/Fileman --verify-local --appearance dark --language en` 单独复测。语言和外观参数仅作用于验证进程。浅色中文和深色英文在只读挂载镜像中的离屏测试均通过。otool 另核对两个架构均不依赖外部 WebP 动态库。尚未验证系统级拖放、Apple Pencil、实机触控板手势和完整辅助功能。

## 视频转换

- 在本机目录选择一个或多个普通视频，右键选择「视频转换…」。混选、符号链接、远端和压缩包内文件不提供该命令。Swift 与 Rust 共用从文件类型注册表生成的扩展名，排除 `.ts` 和 `.mts`。
- [参数窗口](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/VideoConversion.swift)提供高、标准和小体积三档质量，分别采用 CRF 20、23 和 28。默认保留尺寸，奇数边补齐到偶数。1080p、720p 限制最长边为 1920、1280 像素，只缩小。默认同目录另存，可选文件夹和后缀。文件重名时从 `-1` 起递增，源文件和已有副本保持不变。
- [转换任务](../core/crates/fm-transfer/src/video.rs)使用第一条非封面视频和可选的第一条音轨，输出 H.264、yuv420p、AAC 和 faststart。未提供字幕、多音轨保留、HDR 色调映射或硬件加速选项。输入容器与编码受内置解码器限制。探测不到时长时，文件百分比会等到落盘才跳至完成。
- [构建脚本](../scripts/setup-video-tools.sh)需要 nasm 和 pkg-config，首次运行下载并校验 FFmpeg 9.0.2 和指定修订的 x264 源码。应用只启动 `Contents/Helpers/ffmpeg`，不依赖系统安装的 FFmpeg。`Contents/Resources/VideoTools` 随附两个源码归档、构建脚本和许可文本。
- [Swift 集成测试](../apps/macos/Packages/FilemanCoreFFI/Tests/FilemanCoreFFITests/VideoTests.swift)通过实际任务队列串行转换 20 个带 AAC 音轨的 HEVC 合成样本。[测试脚本](../scripts/verify-video.py)用系统 ffmpeg 制作样本，逐个用 ffprobe 检查编码、90° 旋转、创建时间、尺寸和 faststart。额外检查无音轨、三档尺寸、损坏后继续、重名、进度、取消与临时文件清理。开发机缺少系统 ffmpeg 或 ffprobe 时会跳过扩展样片测试。包内窗口验证使用独立的单帧无声 MOV。
- 单独测量 Release 包中的编码进程。用 `testsrc2` 生成 2 秒、24 fps、无声 H.264 样片，保持尺寸、标准质量、双线程编解码，用 `/usr/bin/time -l` 取峰值 RSS 和物理占用较大值。720p 为 90,243,072 字节，1080p 为 178,044,928 字节，3840×2160 为 637,861,888 字节。把 x264 的预读限制为 3 帧前，1080p 和 4K 分别约 250 MB 和 907 MB。4K 原尺寸编码仍超过 500 MB。这些数值不包含主程序，主程序的测试也不包含编码进程。实际素材、音轨与帧率都会影响峰值。
- 尚未验证微信或 Windows 的实际播放。

## 手机传输同名处理

普通文件栏复制、移动时，如任一端为手机，先检查本次传输的顶层目标。[询问窗口](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/TransferConflict.swift)显示冲突总数和前五个路径。默认取消，支持整批跳过同名项、自动改名保留两份。仅在冲突双方均为普通文件且路径没有重叠时允许明确替换。对比页和 Finder 文件承诺各自使用原有流程。

[核心层](../core/crates/fm-ffi/src/operations/review.rs)限制确认仅使用一次，提交时复核连接。写入前比对已确认目标的元数据，拒绝覆盖新增冲突。替换时先保留原文件，发布成功再清理，失败则尝试恢复。设备断线或第三方同时写入可能使恢复失败，错误中会给出恢复路径。同尺寸、同时间戳的外部修改仍可能无法识别。

[隔离测试](../apps/macos/Packages/FilemanCoreFFI/Tests/FilemanCoreFFITests/TransferReviewTests.swift)在 Android、iOS 和鸿蒙替身上覆盖双向替换、重复提交、同一文件保护、跳过移动、自动改名、目标变化。另在模拟 ADB 上令发布步骤失败一次，确认旧内容恢复且无暂存文件残留。窗口测试检查取消、跳过、保留两份和替换的结果。真机断线和厂商文件系统差异仍需验证。

## 手机缩略图

本机、手机、网络设备和压缩包共用缩略图加载器。列表、网格和分栏会异步解码可见的图片与视频。网格给视频帧加播放标记。图片使用 ImageIO 校正方向和缩放，视频优先用 AVFoundation，MKV、WebM 等容器可使用播放器自带的 FFmpeg 解码库。无法直接解码时再尝试 Quick Look。加载期间或失败时保留类型图标。缩略图按设备、路径、大小和修改时间缓存在内存中，切换主题无需重新解码。大小和时间均不变的替换可能显示旧图。

本地文件直接读取。需要临时副本的文件按工作区串行读取，遵循现有 256 MiB 预览上限并在使用后释放。SMB、SSH 和 WebDAV 上超过 16 MiB 的视频，以及 Android 和 iOS 上超过 256 MiB 的视频，只尝试解码开头的 256 KiB。首帧或索引不在此范围时保留图标。鸿蒙和压缩包使用完整临时副本。

[本机窗口测试](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/MediaThumbnailVerification.swift)在列表、网格和相邻分栏检查实际缩略图，包含 4K HEVC MKV 样本。单独验证可设置 `FILEMAN_VERIFY_THUMBNAILS_ONLY=1` 再运行 `--verify-local`。可选 `FILEMAN_MEDIA_FIXTURES` 指向包含 320×240 的 `movie.mp4`、`movie.webm` 和 `movie.avi` 的目录，测试完整文件及文件头解码。

[隔离 Android 窗口测试](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/MobileThumbnailVerification.swift)核对真实单元格、图像尺寸、缓存复用、过期、损坏和复用行切换。[iOS 与鸿蒙协议测试](../apps/macos/Packages/FilemanCoreFFI/Tests/FilemanCoreFFITests/MobileThumbnailTests.swift)读取同一组 PNG 和 MOV 样本，检查解码尺寸及临时文件回收。真实手机、相册视频、慢速连接及更大文件仍需另测。

## Git 和命令面板

对应[Git 与命令面板需求](../../prd/2026-08-15-git-palette-requirements.md)。[本地状态读取](../core/crates/fm-adapter-local/src/git.rs)仅对本机普通目录运行。目录绑定后延迟 160 毫秒查询，快速导航取消等待。非仓库缓存 30 秒。系统提供的 sandbox-exec 限制 Git 写入、联网和派生进程，应用使用 rev-parse 和 status，关闭可选索引锁。Git 将整个未跟踪目录折叠为一项时，补用 ls-files 查询当前层未忽略的文件。缺工具或超时则不显示状态，状态读取失败时不显示徽标，目录仍可浏览。每次最多读取 8 MiB 输出，共用 5 秒超时。用户级 Git 配置、外部过滤器、子模块、工作树特殊布局和网络挂载未完整覆盖。

- 列表、网格和分栏使用当前目录的文件名标注，路径栏显示分支、领先和落后数量，悬停显示仓库根。监听可见目录、仓库根及 .git 目录，不递归监听整棵目录树。
- ⌘3 或输入「分栏」进入[分栏视图](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/ColumnBrowser.swift)。当前目录沿用文件表格和选择操作。选中单个文件夹时右侧显示其内容，左侧显示上层目录，宽度不足 540 点时优先保留子目录。点击相邻列条目切换工作目录并选中条目。左右方向键可返回上层或进入所选目录。相邻列用于导航，不独立监听或维护多选。
- 命令面板支持 ⌘⇧P、⌘K 和 ⌘P。按前缀、连续匹配和词首为子序列打分，命令按 ID 去重。包含标签、显示方式、外观、刷新与选区工具。路径和收藏在命令之前显示。搜索工具可用重新执行命令。尚未实测前台聚焦、系统快捷键冲突和输入法组合键。
- 测试使用临时仓库检查状态、索引修改时间和负缓存失效。离屏窗口覆盖三种视图的 Git 和符号链接徽标、相邻列点击与键盘导航、切换分支、文件忽略与导航清理，以及命令排序、上下键、回车、Esc 和路径跳转。只运行此组测试可用 `FILEMAN_VERIFY_GIT_ONLY=1` 启动应用的 `--verify-local`。

## 日志分析

对应[文本预览日志分析需求](../../prd/2026-08-15-text-preview-log-analysis-requirements.md)。双击 .log 或 .logcat 会打开只读分析，其他文本可按空格。普通文本的本机双击行为保持不变，CSV 和 JSON 默认仍走结构化预览。文件菜单和右键菜单中的「文本分析」可直接打开原始行。设备和归档先走现有的预览缓存。

- 支持 UTF-8、带 BOM 的 UTF-16、LF 和 CRLF。原文件和解码后的 UTF-8 均限 128 MiB，最多 400 万行，超过 100 MB 显示提示。大于 4 MiB 的文件使用匿名临时快照，要求本地有足够空间。每次读操作有独立的 256 KiB 缓冲区，单行超过窗口时可扩展。表格每页请求 32 行，缓存 8 页。每行预览至多 16 KiB，复制和导出保留全文。
- 输入防抖 240 毫秒，回车立即执行。显示命中、可见和总行数。非法表达式保留上次结果。过滤跳转跳过上下文，着色跳转可定位可见行中的着色命中。最近 30 条有效表达式、收藏、级别补充词和自定义方案写入本机偏好设置。每次打开文件从全文和无着色开始。
- 预设只可复制，新方案支持增删、重排和编辑规则。编辑器预览时标出并跳过错误规则，保存和导入要求整份方案有效。自定义方案使用 Fileman v1 JSON，重名自动追加序号。剪贴板限制 16 MiB。结果输出格式为原始行号、制表符、行文本、换行。导出使用独占新文件，测试拒绝覆盖原件、符号链接、硬链接及已有目标。

- 从 Electron 真实表达式引擎和着色器生成[对照数据](../core/crates/fm-text/tests/fixtures/log-analysis.json)，含 20 条表达式、7 条解析错误、3 组反向与上下文条件、两套内置方案和一套重叠规则。再次运行生成器的 `--check` 验证样本可复现。
- [表达式与行索引](../core/crates/fm-text/src/filter.rs)保留源行号，对合并后的上下文去重，支持取消。错误位置和[着色范围](../core/crates/fm-text/src/color.rs)使用 UTF-16 单位。着色方案按顺序选取首个整行色，片段按优先级排除重叠。正则使用 Rust regex，未支持 JavaScript 的反向引用和前后查找。
- 6 项独立 Release 测试通过，其中 1 项为手动开启的性能测试。用约 50 MiB、873,815 行固定格式的内存样本建索引耗时 12.94 毫秒，`co(error)` 用时 12.22 毫秒，`level(error) and not co(debug)` 用时 60.21 毫秒，`lines(100-1200)` 用时 3.27 毫秒。三次命中数分别为 8,739、8,739、1,101。这是一次核心计算测量，未计入读取、表达式编译和窗口布局。
- 从上版只读 DMG 启动新进程，以每行 100 字节的 100 MB 日志验证 100 万行命中。打开并绑定表格 125.6 毫秒，带级别着色的组合过滤 102.4 毫秒，跳到中段、开头附近和末行共 77.9 毫秒。过滤测试直接提交，不含输入防抖。进程峰值 RSS 144 MiB，结束时物理占用 181 MiB，二者取大为 190,153,760 字节，满足 500 MB 目标。该测试验证离屏表格和绘制结果，不反映屏幕刷新率或特殊超长行。
- 六种设备连接测试通过预览接口验证释放句柄后仍可按行过滤，其中手机使用模拟协议。另有 WebDAV 窗口回归。本地离屏测试检查真实表格颜色、行号、反选、上下文、清空、收藏重载、无效表达式与方案、循环跳转、独立剪贴板、导出和切换文件。仍需实测不同编码、超长单行、连续滚动帧率、真实设备、VoiceOver 和系统面板交互。

```bash
cd native-app
node scripts/log-analysis-fixtures.mjs --check
cargo test --manifest-path core/Cargo.toml --locked --release -p fm-text --test log_analysis -- --include-ignored --nocapture
```

## 文件校验和

- 选一个普通文件可计算 SHA-256、SHA-1、MD5，选择两个普通文件或左右各选一项可比较。支持本机、WebDAV、SMB、SFTP、Android、鸿蒙。iOS、符号链接、目录及归档内文件不提供该命令。双栏比较不要求任一目录可写。
- Rust 通过文件适配器读取，校验管道容量 256 KiB，单次计算块 128 KiB。检查实际字节数和读取前后属性，读取完第二项后再次核对第一项。校验和只代表该次读取的内容。文件在原位置被同大小数据覆盖、且时间戳和其他可见属性都未变化时，属性核对可能无法识别并发修改。
- Swift 测试核对三个算法的标准结果、空文件进度、无效选择、符号链接、计算中取消、同会话替换、第一项在比对期间变化。回环验证用带引号和中文的文件名，逐台与本机比对，另测 SFTP 与 Android 互比、iOS 核心拦截、WebDAV 截断响应及慢速流中途重算。
- 窗口验证检查文件菜单状态、同栏多选、左右栏选择及 WebDAV 与本机比对。用 NSHostingView 离屏布局 SwiftUI 表单，检查匹配、同长度不同内容、丢失文件、切换算法、取消和复制到独立粘贴板。未手动点击弹窗或检查 VoiceOver。初次验证在跨窗口标签切换后无法取得原来的文件对，调整为在两栏准备好时验证比较，再独立验证标签传递。
## 重复文件查找

- Rust 单元测试验证按大小分组、首 4096 字节筛选、整文件校验、跳过链接与读取失败项、各阶段取消，以及超过 5000 组时的全局冗余量统计。小文件首块即可获得完整摘要。遍历单个设备，以普通文件为对象，跳过空文件和符号链接。目录连续读取失败 20 次或根目录不可读时停止。跳过项提供总数与最多 10 个示例。
- Swift 通过实际 UniFFI 验证同尺寸、相同首块但末尾不同的文件不成组，循环链接不进入，默认保留最新文件，拒绝勾选全组和伪造编号。本地测试使用临时废纸篓验证两项清理及一次撤销。暂停队列后分别改写待删项和保留项，恢复相同时间戳与大小，两次均拒绝删除。
- 设备测试在临时的 SFTP、WebDAV、SMB、Android 和鸿蒙目录中生成两份内容相同的文件，在扫描、选择和排队删除后核对剩余条目。另测 WebDAV 重连后旧报告失效、永久删除模式校验与 iOS 禁用。未接触真实手机或外部服务器。
- AppKit 离屏测试从菜单打开查重标签，核对分组行数、折叠、保留最新、选择保护、跨标签保留、定位副本、取消与重扫、关闭标签及不恢复临时结果。测试调用原生分组按钮和复选框，检查最后一项禁选与取消勾选后恢复。WebDAV 临时目录另测从查重页提交清理、等待队列结束和自动重扫，核对最后只剩一份。未自动点击破坏性确认弹窗。
- 预计可回收量按文件逻辑大小统计，硬链接及 APFS 共享块未扣除。验证和最终移除并非文件系统原子操作，其他程序同时改写时仍有竞态。远端清理不可撤销，请避免对持续写入的目录清理。鸿蒙由 hdc 暂存完整文件，首块筛选也可能发生完整传输。

## 内容搜索

- 根据搜索 PRD，本机使用独立的 ripgrep 15.2.0。与原生架构草案的内嵌库方案有差异。构建脚本校验官方 arm64、x86_64 压缩包的 SHA-256，合并架构后签名，并把许可证复制到应用资源。查询参数独立传递给进程，禁用用户配置和跟随链接。当前本地 rg 沿用默认忽略规则，远端逐文件读取不解释 .gitignore。
- Rust 测试覆盖大小写、固定文本、正则、包含和排除路径、首 8192 字节二进制探测、跨块长行、UTF-16 高亮区间、400 字符摘要、每批 200 条和结果截断，另以模拟适配器验证读取失败后继续、跳过超过 5 MiB 的文件和最后一批命中完整交付。在临时目录启动了本机已有的 ripgrep 15.2.0，检查含冒号和换行的文件名、含短横线的查询、过滤、行列号、零命中、上限与预取消。
- Swift 测试用同一组含中文及表情的 406 行文本，分别验证内置 rg 和不提供 rg 路径时的流式分支。检查会话替换、分批顺序、末批送达、截断和只读。WebDAV、SFTP、SMB、Android、鸿蒙的隔离测试均上传含中文和单引号名称的 .ts 文件，核对真实路径和命中行列后清理。iOS 在核心层拒绝。
- 离屏窗口验证菜单打开、无效正则、包含与排除、取消、QuickJump 重新执行命令随标签注册和移除。通过结果表格 action 打开 .ts，直接检查 NSTextView 第 52 行第 7 列的匹配选区及改写后提示，另测 WebDAV 搜索与临时预览。上下文显示前后最多各 30 行，按 LF 或 CRLF 换行并按 UTF-8 解码，长行只显示局部。重复查看命中会重新读取文件，远端先下载预览副本。命中片段校验无法发现所有并发修改。
- SSH 和 Android 当前同其他远端走流式回退，尚未接入设备端 grep 加速。单个文件超过 5 MiB 时流式扫描会跳过，结束时显示计数。

## 空间分析和增强预览

- 依据[空间分析与预览增强需求](../../prd/2026-08-15-space-preview-requirements.md)，只读 Hex 按 256 KiB 窗口、4 块缓存实现。架构草案中另列的 Hex 编辑、插入、字节搜索与撤销不在该 PRD 的范围内。
- 目录分析使用同一设备上的广度优先遍历，跳过链接，按第一层名称累积逻辑大小、文件数及含自身的目录数。结果包含前 200 项和可选汇总项，零字节项仅出现在列表。Rust 测试覆盖面积守恒、无重叠、顺序、空项、大小悬殊、溢出汇总。Swift 测试另查隐藏项、空目录、循环链接和取消。窗口从菜单打开、取消后重跑、检查主块超过半幅、按矩形中心坐标下钻并定位原文件。右键侧栏测的是可用性，未用鼠标操作系统菜单。
- Hex 核心以 16 GiB 稀疏文件验证尾部读取、超界钳制和拒绝链接。远端流式读取丢弃偏移前的内容，到达目标范围就停止。鸿蒙由适配器暂存，读取前检查 32 MiB 上限。AppKit 视图按 16 字节一行绘制可见范围。通过打开和预览命令验证大小写扩展名、偏移、十六进制、ASCII、边界预读、滚动覆盖六个窗口后淘汰最旧页、尾部不足一行、源文件长度改变、关闭释放和空文件。缓存命中期间不会主动检查外部替换。
- 针对 6 个设备协议，Swift 通过实际 UniFFI 读取测试文件偏移 65,533 开始的 256 KiB 及最后 9 字节，并核对顶层统计中的原路径和长度。WebDAV 窗口另测远端 Hex、空间分析和 JSON 只读。手机使用模拟服务或替代库。
- CSV 解析支持 UTF-8、BOM、引号内分隔符、双引号转义及跨行字段。窗口测试调用 AppKit 表头委托，核对首行数值依次为 2、25、10。表格上限为 2,000 行、256 列、100,000 个单元格及 8 MiB 字段内容，达到限制会提示。排序只作用于当前表格中的行。
- JSON 树每次取最多 200 个子节点。测试覆盖带引号的键、数组下标、通配符、非法路径、缺失键、可选和联合类型、嵌套数组、特殊字段名。窗口展开两层树，查询 $.items[*].name，复制到独立粘贴板。非法 JSON 保留源码。格式化保留重复键、数字原文和转义，树与查询按解析后的对象展示。仅完整的可写本地单链接普通文件可以确认保存。Swift 测试在临时目录核对真实替换、拒绝外部修改和只读保护。未操作系统保存弹窗，未验证所有 ACL、扩展属性和并发写入情形。
- 结构化预览读取 UTF-8。JSON 超过 16 MiB、CSV 超过 64 MiB 时只提供前 2 MiB 的有限预览。JSON 结构标记超过 30 万个时不构建树，计数保守地包含字符串中的部分标点。大文件或未完整加载的内容不支持格式化保存。调试时可将环境变量 FILEMAN_INSPECTION_SHOTS 指向空目录，再运行应用的 --verify-local，生成空间、Hex、表格、JSON、日志及方案编辑器和四张对比视图截图。截图检查曾发现窄矩形的文字被截，现按实测宽度选择完整说明或百分比。

## 剪贴板和拖放

- AppKit 测试在独立命名的粘贴板中执行文件名复制、多文件 URL 粘贴、同名移动，并在临时目录检查目标字节和原件状态。通过侧栏和路径栏的接收逻辑向收藏目录、上级目录和已连接的 WebDAV 投递，检查不会导航离开原目录。只读卷及嵌套可写卷使用合成的挂载记录。
- 列表和网格为 ZIP、7z、远端文件生成 `NSFilePromiseProvider`。测试在私有粘贴板上使用 `NSFilePromiseReceiver` 核对类型，再直接调用系统委托的写入回调。离开 ZIP 后仍可交付原项目，重复写入同一目标会报错并保留已有内容。私有粘贴板没有系统拖拽会话，不会自动触发写入回调。真实 Finder 及外部应用间的完整交接仍须验证。
- Rust 测试覆盖仅解压所选子树、空目录、同前缀兄弟目录隔离、取消和拒绝符号链接。Swift 经 UniFFI 测试 ZIP 排队期间源文件被替换，以及六类测试设备导出到指定路径、WebDAV 传输截断和中途取消后的清理。

## 设备回环测试

`scripts/verify-devices.py` 在本机随机端口启动三个默认隔离服务，并可额外启动 Samba，退出后清理临时文件。SFTP 使用 AsyncSSH、临时主机密钥、密码与用户密钥，WebDAV 通过 HTTP 请求访问测试目录。ADB 由独立 Python 服务按 v1 报文应答，解析受支持的文件命令，不调用系统 shell。测试依赖由 uv 安装，应用本身不依赖 Python。

- Swift 测试通过 UniFFI 校验主机指纹拒绝、匿名与带凭据 WebDAV、ADB 已授权及未授权状态、共享存储边界、目录浏览、重连和删除配置。测试宿主以进程内字典代替系统钥匙串，检查数据库及 WAL 未出现测试密码，并验证移除连接后凭据清空。
- 目录移动覆盖本机 → WebDAV → SFTP → Android 测试端 → 鸿蒙测试端 → iOS 测试端 → 本机，文件复制另测 Android 到本机与鸿蒙，核对中文、空格、引号、特殊字符、空文件及二进制内容。另测设备内创建、改名、删除、同名副本、临时预览释放、中途取消和截断响应。服务端对移动文件注入同长度内容损坏时，客户端应拒绝删除源并清理临时目标。
- AppKit 测试从断开状态的侧栏条目重连，在窗口内上传、下载、刷新目录，检查远端命令可用性和移除设备后的状态。该测试不驱动键盘鼠标，也不操作系统钥匙串。管理窗口的手工录入、外部网络、HTTPS 证书链、真机授权、拔插及 ADB 工具版本兼容性尚待验证。

### 手机端工具与鸿蒙文件操作

- 从只读 DMG 启动包内 ADB 35.0.2 与 hdc 3.1.0e 的版本查询成功，且逐字节核对了两个工具和 libusb。ADB 为双架构。hdc 和 libusb 为 arm64。构建脚本在副本上改写 hdc 的依赖为包内 Frameworks 相对路径。临时签名的 hdc 也使用本地库校验例外。Intel 上的 hdc 依赖本地安装的兼容 DevEco Studio，没有实测。
- AppKit 离屏检查 Android、HarmonyOS、iOS 表单默认根目录、缺失目标、配置回填和工具路径。真实 ADB 守护进程未启动，未调用真实 hdc 扫描或更改设备。显式启动 ADB 的参数和时机由 Swift 测试宿主单独验证。
- Swift 测试使用独立临时目录下的 hdc 替身，经真实子进程、Rust 适配器、UniFFI 与任务队列执行。替身仅解释预期命令，不调用系统 shell。验证了 USB 与网络目标、离线拒绝、81 个特殊名称的分批 stat、目录边界、中文与单引号、空文件、跨端移动、预览与导出、同名保护、断开与重连。模拟传输失败但进程返回成功、截断下载以及等待 hdc 收文件时取消，检查原件保留和临时文件清理。真机的路径可见性、USB 授权、工具版本与大文件行为待测。
- 鸿蒙文件收发使用本机临时文件，进度条反映任务管道通过的字节数，不能精确表示设备端进度。写入限于 /storage 和 /data/local/tmp 下可访问的子项。目录项包含换行、未知类型、无法读取属性时可能无法打开整个目录。

### iOS 与 USB 发现

- 构建脚本调用 `scripts/setup-ios.py`，从 Homebrew 复制 libimobiledevice、libusbmuxd 等 6 个库及许可文件，改写为相对依赖并签名。在 Apple Silicon 上检查了 22 个符号，含验证配对状态的 lockdownd_validate_pair。包内验证使用 `--verify-local` 加载实际动态库并解析关键符号。当前镜像只含 arm64 的 iOS 库。
- 正常启动后约每 4 秒刷新一次 iOS 和 ADB 发现的 USB 设备。自动发现不配对、不保存连接、不启动 ADB。Android 自动发现依赖已运行的 ADB 服务，也可手动选择启动并扫描。隔离测试检查了 Android 授权状态切换和未保存设备的移除。
- 测试脚本使用已安装的 C 头文件编译 `scripts/fixture-afc.c`，只向 Swift 测试宿主注入临时库。该库不进安装包。覆盖显式配对、拒绝、等待确认、撤销信任、拔插重连、相机目录只读、父目录符号链接拦截、目录操作、预览和 SMB 与 iOS 双向传输。分块读写检查部分写入、空间不足、取消上传和读取中断，核对源文件保留。
- 首次测试发现取消等待中的 Swift 任务后，Rust 移动任务仍可能完成并将测试原件移入隔离的废纸篓。已在共用等待逻辑中增加取消处理，将取消请求转发给底层任务，复测通过。真实手机的配对、权限差异、上传中拔线后的临时文件清理仍待验证。

### SMB 共享

`scripts/setup-libsmb2.sh --universal` 将 libsmb2 7.0.0 构建到 `apps/macos/DerivedData/smb-deps/universal`，与原有单架构探针分开。校验了源码包摘要、已安装头文件的一致性、动态库双架构和 `@rpath`，并用临时 C 程序在 arm64 上初始化和释放了客户端上下文。构建脚本将动态库签名后放入应用的 Frameworks 目录，将 COPYING 和 LGPL 2.1 文本放入 Resources/libsmb2。宿主仅从包内加载该库。

首次 Release 测试出现动态库已签名但运行时拒绝加载的问题。主程序和库均为临时签名，没有 Team ID。当前本机预览仅在 Release 为 ad-hoc 签名时使用 `scripts/local-preview.entitlements`，保留 Hardened Runtime，并通过 `com.apple.security.cs.disable-library-validation` 允许加载本地库。此项放宽了整个预览进程的库校验，不适用于公开发行。Developer ID 构建应使用相同 Team ID 签署全部嵌套代码，并在无此例外的条件下重新验收。现在 `--verify-local` 会执行实际加载和符号解析检查，即使未启动测试服务器也能发现此类错误。签名脚本先读取完整的 `codesign` 结果，避免 `grep -q` 提前关闭管道导致跳过签名。

设置 `FILEMAN_TEST_SMBD` 后，脚本会用独立的临时配置和账号库启动用户态 Samba，端口随机，仅监听 127.0.0.1。测试结束时关闭该进程并回收目录。未连接实际 NAS 或修改系统共享。

- Swift 测试使用带密码的测试账户，覆盖域和共享名保存、拒绝错误密码、重启后重连、SFTP 到 SMB 的目录复制、共享内同名复制、SMB 到 WebDAV 的校验移动、子目录根限制、主动取消上传、隐藏临时文件清理、预览、导出和增删改。
- 应用测试从连接表单生成访客设置，验证侧栏断开后重连，使用双栏命令上传中文文件，并通过文件承诺委托回读比对。未在此流程中使用系统钥匙串。
- 每次操作建立独立连接。小文件批量操作会重复协商，网络较慢时可能耗时较长。当前不支持断点续传、共享枚举或 Kerberos。

### 压缩包和 7-Zip 工具

`scripts/setup-7zz.sh` 将 7-Zip 26.02 的 macOS 双架构工具和许可文件准备到构建缓存，校验原压缩包和二进制的 SHA-256。它和已有 Electron 工具逐字节一致。`python3 scripts/verify-7zz.py` 在独立目录中验证普通包、加密文件名、中文路径、空目录、空文件与单项输出逐字节一致。测试使用随机临时口令，仅通过标准输入传递。构建会把工具签名并嵌入 `Contents/Helpers/7zz`，许可文本随包放入 `Resources/7zip`。应用不使用 PATH 中的同名命令。

- Swift 通过 Rust 核心创建普通 7z、加密文件名的 7z 和 AES-256 ZIP，验证拒绝错误口令、口令不出现在测试数据库、归档被替换后重新询问密码，以及多选、中文、空文件、空目录、带 @ 前缀和方括号的文件名、只读列表、预览缓存回收、文件与子树导出、解压和重名保护。
- 取消测试使用 256 MiB 稀疏文件。确认 7zz 已打开暂存文件后取消，检查不发布目标，原件大小不变且临时目录已清理。Rust 测试覆盖静默子进程终止、非法路径、链接、重复记录和文件与父目录冲突。
- RAR 使用自行构造的单个 RAR 4 Store 样本，核对隐式子目录、预览、解压和文件内容。没有验证 RAR 5、加密 RAR、损坏分卷恢复或复杂的固实包。
- 离屏窗口检查压缩表单的选项与口令校验，创建加密 7z，调用核心解锁后从文件栏打开、离开、通过承诺委托导出，再用解压命令还原并比对内容。未通过键鼠手动输入密码或逐项检查弹窗布局。

### 1 GiB 双向传输

早期接入查重表格时，SwiftUI 每行使用独立的 NSHostingView。Release 的 WebDAV、SMB 进程峰值分别为 201,392,128、205,012,992 字节，挂载 DMG 的峰值分别为 199,884,800、203,587,584 字节。已将表格行改成可复用的 AppKit 单元格。复测 Release 峰值为 196,722,688 字节，挂载 DMG 峰值为 203,440,128 字节。新测试还会直接点击离屏复选框和分组箭头。该测量包含前序窗口操作，单轮差异不能单独归因于单元格实现。

早期传输期间系统盘可用空间一度不足 1 GiB，已清理本项目可再生成的 Rust 增量构建缓存。该轮传输耗时可能受机器负载和磁盘压力影响，不用于推断协议本身的性能。复测大文件前应留足构建缓存和临时文件空间。

使用独立进程的 WebDAV 和 Samba 回环服务。两者读取同一个 1 GiB 测试文件，每 1 MiB 写入块序号和随机数据。窗口流程完成后，在同一进程中下载再上传，服务端对原件和回传文件做逐字节比较。计时含两次文件传输，不含准备数据和最后的服务端比对。下表的 `phys_footprint` 每 25 毫秒取样，RSS 是操作系统记录的整个进程生存期峰值。两者均包含先前窗口测试的开销。

| 运行位置 | 双向耗时 | 传输前占用 | 取样峰值 | 峰值 RSS | 回传比对 |
|---|---:|---:|---:|---:|---|
| 上版只读 DMG · WebDAV | 2.94 秒 | 242 MiB | 245 MiB | 281 MiB | 一致 |
| 上版只读 DMG · SMB | 2.93 秒 | 147 MiB | 148 MiB | 283 MiB | 一致 |
| Release · WebDAV | 3.24 秒 | 244 MiB | 247 MiB | 283 MiB | 一致 |
| Release · SMB | 3.29 秒 | 144 MiB | 144 MiB | 283 MiB | 一致 |
| 只读 DMG · WebDAV | 3.15 秒 | 260 MiB | 263 MiB | 294 MiB | 一致 |
| 只读 DMG · SMB | 3.10 秒 | 153 MiB | 153 MiB | 294 MiB | 一致 |

上版回环测试中，取样物理占用峰值 263 MiB，进程峰值 RSS 最高 294 MiB。按字节统计的最高值为 309,264,384，满足 500 MB 目标。SMB 在 WebDAV 之后测量，两者共用一个进程。首次传输前，Release 和只读镜像的进程峰值 RSS 已分别达到 296,730,624 和 308,117,504 字节。前序测试包括搜索、空间分析、Hex、CSV、JSON、目录对比、文本 Diff、图片差异、日志、Git、视频转换和 APK 简介等窗口操作。整轮峰值无法说明传输独占的内存或是否存在泄漏。

另从同一只读镜像启动新进程，保留主窗口，跳过前序工具窗口测试，依次传输相同大小的文件。WebDAV 双向用时 3.17 秒，取样物理占用峰值 160 MiB，进程峰值 RSS 120 MiB，二者较大值为 168,231,944 字节。SMB 双向用时 3.63 秒，取样物理占用峰值 53 MiB，进程峰值 RSS 120 MiB，二者较大值为 126,828,544 字节。两次回传均与原件逐字节一致，均满足 500 MB 目标。仍需真机与实网长时间传输测试。以上数据来自单台 Mac，不能推断家庭网络、手机或远程服务器的速度。

本次验收的 `Fileman-Native-0.1.0-local-universal.dmg` 的 SHA-256 为 `1599e9cd7414e9aebea5835bf6c0a20f5bb2f77321177e5047a015ef4d99d60e`。镜像内主程序、FFmpeg、rg、7zz、ADB、hdc、libusb、iOS 和 SMB 动态库均与 Release 目录中的文件逐字节相同。

## 10 万文件实测

每组在自己的临时目录创建 100,000 个空文件，使用默认自然文件名排序，核对总数和最后一项，再清理目录。文件创建时间不计入打开耗时。下表为同一环境中的 Release 构建。每一列是一次实际调用，未经平均。

| 测量范围 | 第一次 | 第二次 | 第三次 | 进程峰值 RSS |
|---|---:|---:|---:|---:|
| 逐项读取属性、完整 UniFFI 记录转 Swift | 707 ms | 676 ms | 691 ms | 155 MiB |
| Darwin 批量属性、排序、紧凑记录转 Swift | 130 ms | 131 ms | 126 ms | 66 MiB |
| 包含离屏窗口布局，保留逐行高度回调 | 180 ms | 174 ms | 173 ms | 206 MiB |
| 包含离屏窗口布局，固定行高 | 180 ms | 178 ms | 173 ms | 208 MiB |
| 接入设备前，仅扫描、排序、解码 | 130 ms | 127 ms | 123 ms | 69 MiB |
| 接入设备前，包含离屏窗口布局 | 168 ms | 171 ms | 169 ms | 209 MiB |
| 首版设备镜像，仅扫描、排序、解码 | 131 ms | 132 ms | 131 ms | 同下 |
| 首版设备镜像，包含离屏窗口布局 | 177 ms | 159 ms | 170 ms | 202 MiB |
| 引入偏移索引与自然排序前缀后，单独测量扫描、排序和索引构建 | 97 ms | 95 ms | 94 ms | 46 MiB |
| 同一优化版本，含离屏窗口布局，加入框选前 | 133 ms | 128 ms | 131 ms | 160 MiB |
| 上版 DMG，含离屏布局、框选和标签变更 | 142 ms | 138 ms | 142 ms | 167 MiB |
| 上版 DMG，再次挂载并用 `--dmg` 脚本复测 | 125 ms | 135 ms | 131 ms | 162 MiB |
| 上版 DMG，含离屏布局、拖放和侧栏变更 | 146 ms | 141 ms | 136 ms | 165 MiB |
| 上版 DMG，接入 SMB 后的离屏布局 | 151 ms | 135 ms | 134 ms | 171 MiB |
| 上版 DMG，接入 7z 后的离屏布局 | 132 ms | 133 ms | 132 ms | 167 MiB |
| 上版 DMG，接入鸿蒙和 ADB 工具后的离屏布局 | 125 ms | 125 ms | 129 ms | 168 MiB |
| 上版 DMG，接入 iOS 和 USB 发现后的离屏布局 | 129 ms | 129 ms | 129 ms | 173 MiB |
| 上版 DMG，接入文件校验和后的离屏布局 | 123 ms | 110 ms | 121 ms | 167 MiB |
| 上版 DMG，接入查重与工具标签后的离屏布局 | 119 ms | 126 ms | 119 ms | 168 MiB |
| 上版 DMG，接入内容搜索后的离屏布局 | 128 ms | 134 ms | 118 ms | 170 MiB |
| 上版 DMG，接入空间分析、Hex 和结构化预览后的离屏布局 | 130 ms | 121 ms | 120 ms | 173 MiB |
| 上版 DMG，接入文件和目录对比后的离屏布局 | 134 ms | 136 ms | 123 ms | 171 MiB |
| 上版 DMG，接入日志分析、Git 与命令面板后的离屏布局 | 141 ms | 119 ms | 126 ms | 170 MiB |
| 上版 DMG，接入视频转换和安装包简介后的离屏布局 | 124 ms | 118 ms | 117 ms | 168 MiB |

窗口测试从导航调用计时，到列表绑定、AppKit 完成当前内容布局为止。每次打开后还检查了全选 10 万行和最后一行的主选项，选择验证不计入打开时间。峰值 RSS 来自 getrusage，包含加载的框架及之前测试使用过的内存。上版在打开大目录之前占用 79 MiB 的 `phys_footprint`，三次布局结束时分别为 96、98、99 MiB。扫描、排序、验证及索引构建耗时分别为 98、96、95 毫秒。

**结论**　上版镜像在三次离屏测量中有 3 次低于 150 毫秒。物理占用最高 99 MiB，峰值 RSS 168 MiB。按字节统计的最高值为 177,160,192，满足 500 MB 目标。尚未测量实际屏幕合成、120 Hz 滚动、冷启动和其他文件名分布。

## 尚不能判定为完成的项目

- 本地窗口仍需测试真实 Finder 剪贴板与拖放、真实标签拖放手势、框选边缘滚动、VoiceOver、120 Hz、高负载内存与泄漏。本机文件栏之间复制遇到冲突默认保留两份。跨卷移动涉及复制和系统废纸篓，尚未完成真卷回归。
- 还需验证大型压缩包、特殊编码、嵌套归档、分卷和面向 Finder 的实际拖放。7zz 在解压时按成员单独启动，带有大量文件的固实包可能很慢。对敏感文件，建议保留原件，当前压缩和解压不保证完整还原扩展属性及权限。
- SMB、SFTP、WebDAV、Android、鸿蒙、iOS 已接入设备管理和传输队列。断线自动恢复与真机验证尚未完成。Android 使用同步协议 v1，超出 32 位文件大小范围的元数据不可靠。
- 路线图仍缺手机截图与设备日志。日志编码和滚动、对比的扩展功能仍需验证。高级预览还需补齐更多格式和大文件场景。
- 正式替代旧版还需要配置迁移、Developer ID 签名与 Apple 公证。当前包仅供本地开发验证。
