# Fileman Native — Phase 0（macOS 26 / Xcode 26 原生原型）

本目录是与根目录 Electron 版并存的 Native 重写工程；Phase 0 只改动 `native-app/`，未触碰根目录 `src/`、`electron/`、`shared/` 与 `package.json`。

当前交付：

- Xcode 26 工程 [`apps/macos/Fileman.xcodeproj`](apps/macos/Fileman.xcodeproj) + 4 层 SPM 模块
  - `FilemanApp`（[`FilemanApp/`](apps/macos/FilemanApp)）：AppKit 入口、标准菜单、设置窗口、`⌘,` 入口
  - `FilemanCoreFFI`（[`Packages/FilemanCoreFFI`](apps/macos/Packages/FilemanCoreFFI)）：`FilemanCoreClient` 协议、领域模型、`MockFilemanCore`、50MB 日志分块生成器
  - `FilemanHost`（[`Packages/FilemanHost`](apps/macos/Packages/FilemanHost)）：`HostBridge`（Keychain / 工具探测 / 废纸篓 / 焦点）、`NSWorkspace` / `QLThumbnailGenerator` 图标与缩略图、剪贴板
  - `FilemanUI`（[`Packages/FilemanUI`](apps/macos/Packages/FilemanUI)）：主窗口三段式 AppKit 界面、SwiftUI Inspector、QuickJump、MPVKit 播放 POC、CodeEditTextView 50MB 日志 POC
- 统一词条目录 [`Resources/Localizable.xcstrings`](apps/macos/Resources/Localizable.xcstrings)：由 [`scripts/migrate-locales.mjs`](scripts/migrate-locales.mjs) 从现有 `shared/locales/{zh-CN,en-US}.ts` 生成，共 **1,580** 条（1,444 条共享词条 + 136 条 native 补充词条；53 条英文单复数对）。
- Phase 0 截图矩阵：[`docs/phase0-screenshots/`](docs/phase0-screenshots)（14 张，真实运行窗口截屏）
- Phase 0 自检报告：[`docs/phase0-reports/visual-qa.md`](docs/phase0-reports/visual-qa.md)
- 性能与 POC 原始证据：[`docs/phase0-reports/metrics.txt`](docs/phase0-reports/metrics.txt)、[`mpvkit-evidence.txt`](docs/phase0-reports/mpvkit-evidence.txt)

## 环境与构建

已在 **macOS 26.6.2 (25G83) / Xcode 26.2 (17C52) / Swift 6.2.3** 验证（部署目标 macOS 26.0，Swift 6 语言模式）。

```bash
cd native-app/apps/macos
DISABLE_SWIFTLINT=1 xcodebuild \
  -project Fileman.xcodeproj -scheme Fileman -configuration Debug \
  -derivedDataPath DerivedData \
  -clonedSourcePackagesDirPath DerivedData/SourcePackages \
  -skipPackagePluginValidation -skipMacroValidation build
open DerivedData/Build/Products/Debug/Fileman.app
```

> `CodeEditTextView 0.9.1` 自带 SwiftLint prebuild 插件；在 Xcode 命令行/无交互环境下该插件会因 `Output` 目录校验返回失败。设置
> `DISABLE_SWIFTLINT=1`（插件内置开关）并跳过包插件校验即可；也可直接用 Xcode 打开 `Fileman.xcodeproj` 并选择信任插件。
>
> 工程由 `project.yml` 经 XcodeGen 2.49 生成并已提交 `Fileman.xcodeproj` 与 `Package.resolved`；仅在增删 App target 文件/资源时需重新运行 `xcodegen generate --spec project.yml`。SPM 包内新增源码无需重生成工程。

首次构建会解析：`MPVKit 1.1.1`（LGPL，`libmpv` + FFmpeg + MoltenVK）、`CodeEditTextView 0.9.1` 及其依赖。

## 运行与 QA 参数

原型的截图/压测由启动参数驱动（`LaunchConfiguration`，全部为 Phase 0 验证用途）：

| 参数 | 作用 |
|---|---|
| `--language zh-Hans\|en` | 语言（Live 切换亦可，见设置窗口） |
| `--appearance light\|dark\|system` | 外观（默认跟随系统） |
| `-AppleAccentColor 5\|3\|1\|-1` | 系统强调色参数（紫 / 绿 / 橙 / 石墨） |
| `--select-name <文件名>` | 打开后选中指定条目（用于强调色/选中态截图） |
| `--tabs 2` | 启动两个标签（展示 28pt 标签条） |
| `--grid` | 左侧以网格视图启动 |
| `--open-media --media-paused --media-time 4.6 [--media-muted]` | MPVKit POC（4K HEVC MKV 暂停在 4.6s） |
| `--open-log` | CodeEditTextView 50MB 日志 POC（截图模式下自动跑完整滚动压测） |
| `--open-stress` | 打开 100,000 文件 mock 目录，并运行 smooth / fling 两段滚动压测 |
| `--quickjump` | 启动后呼出 QuickJump 液态玻璃面板 |
| `--open-settings` | 启动后打开标准「设置…」窗口（等价 `⌘,`） |
| `--ready-file <path>`、`--metrics-file <path>` | QA harness：UI 就绪后写入窗口号 / 追加性能指标 |

```bash
# 重新生成 4K HEVC MKV 夹具（双 AAC 音轨 + 内嵌字幕，需 ffmpeg）
./native-app/scripts/make-poc-assets.sh

# 一键生成全部截图与 metrics（加 --build 可先构建）
./native-app/scripts/capture-phase0.sh
```

## 词条迁移脚本

```bash
node native-app/scripts/migrate-locales.mjs           # 生成 Resources/Localizable.xcstrings
node native-app/scripts/migrate-locales.mjs --check   # 校验目录与源词条同步（CI 可用）
```

- 通过 Node 24 `stripTypeScriptTypes` 读取 TS 词表，逐叶转成 String Catalog；执行双向 key 集合与占位符校验。
- `{'|'}` 等 vue-i18n 字面量转义会还原；英文 `singular | plural` 对保留为字面值，由 `L10n.t` 按 `count` 选择（String Catalog 的 plural variations 要求 printf 风格格式符，不适用于现有 `{count}` 占位符）。
- native 独有文案（如 QuickJump、播放器控制、日志 POC、菜单）放在 [`scripts/native-locale-supplement.json`](scripts/native-locale-supplement.json) 后一并合并，不改动 `shared/locales/`。
- 运行期 `L10n.t` 从编译后的 `zh-Hans.lproj` / `en.lproj` 的 `Localizable.strings` 查表，支持运行时切换语言（设置窗口切换后主窗口与设置界面即时重建/刷新）。

## 主窗口原型结构

- **三段式 `NSSplitViewController`**（`MainSplitViewController`）：
  - 左：`.sourceList` `NSOutlineView`（收藏 / 位置 / 设备 / 标签；macOS 26 全高 Liquid Glass 侧边栏，底部**无**任何全局圆钮；`⌥⌘S` 折叠）
  - 中：`WorkspaceViewController`（[`TabStripView`](apps/macos/Packages/FilemanUI/Sources/FilemanUI/TabStripView.swift) + 嵌套双栏 [`DualPaneViewController`](apps/macos/Packages/FilemanUI/Sources/FilemanUI/DualPaneViewController.swift) / 媒体与日志覆盖层）
  - 右：`NSSplitViewItem(inspectorWithViewController:)` 原生 Inspector 任务抽屉（SwiftUI，`⌥⌘I` 或点击工具栏胶囊切换）
- **统一玻璃 `NSToolbar`**（`.unified`，`MainWindowController`）：系统 `.toggleSidebar` + `.sidebarTrackingSeparator`、后退/前进 `NSToolbarItemGroup`、列表/网格 `NSToolbarItemGroup`、`NSMenuToolbarItem` 排序菜单、双栏开关、`NSSearchToolbarItem`、`NSGlassEffectView` 任务环形进度胶囊（点击开关 Inspector）。
- **标签栏零冗余**：单标签隐藏；≥2 个标签或设置勾选「始终显示标签栏」时显示 28pt 原生风格标签条（选择/关闭/右键关闭其他与右侧/新建；标题条与 Inspector 动效由 AppKit 原生提供）。
- **单 Pane**：顶部零冗余工具条（仅 2pt 活跃强调线，失焦转中性灰）；底栏合并 `NSPathControl` 面包屑（点击祖先跳转，路径段全部来自 Core `pathSegments`）与精简等宽数字统计。
- **列表**：`NSTableView` view-based，列头排序回调 Core `sortEntries`，复用行视图、异步图标缓存与取消；10 万行数据一次性来自 `listDirectory`（无逐行 FFI）。
- **网格**：`NSCollectionView` + 流式布局，支持多选、⌘↓/双击打开、触控板 `magnify` 连续缩放缩略图尺寸。
- **图标**：功能图标 100% SF Symbols；文件/文件夹图标 100% `NSWorkspace.icon(for:)` / `icon(forFile:)`；`SystemIconProvider.thumbnail` 已封装 `QLThumbnailGenerator`。
- **颜色**：无任何 Hex/RGB 字面量；全部系统动态语义色与 `NSColor.controlAccentColor` / SwiftUI `Color.accentColor`。视频画布/画中画圆角窗口的影院模式背景使用 `NSColor.black`（规范允许的「全黑影院模式」）。
- **字体**：SF Pro / SF Mono；文件大小、日期、进度百分比、传输速率、播放时间、日志 HUD 全部使用 `monospacedDigitSystemFont` / `.monospacedDigit()`。

## 两项关键 UI POC

### 1) MPVKit + `CAMetalLayer` 4K HEVC/MKV 播放

- `MPVEngine`（[`MPVEngine.swift`](apps/macos/Packages/FilemanUI/Sources/FilemanUI/MPVEngine.swift)）封装 `libmpv`：`vo=gpu-next`、`gpu-api=vulkan`、`gpu-context=moltenvk`、`hwdec=auto-safe`；handle 在主线程创建，此后所有命令/轮询都在串行队列上，10Hz 以不可变 `MPVSnapshot` 投递主线程，无主线程阻塞。
- 播放画布为 `CAMetalLayer` 子类 `MPVKitMetalLayer`（保留 MoltenVK drawableSize 1×1 规避逻辑）。
- 播控层为 `NSGlassEffectView` + SwiftUI `PlayerControlsView`：进度条（拖动时间气泡）、±5s、逐帧步进、当前/总时长、音量/静音、倍速 0.5×–2.0×、音轨/字幕菜单、循环、画中画、全屏、当前帧导出（`NSSavePanel`）。
- 自动隐现：鼠标移入/移动或暂停时显示，播放中静止 2.5s 淡出；鼠标悬停在胶囊上不隐藏；`accessibilityDisplayShouldReduceMotion` 时跳过动画。
- 画中画：`PictureInPictureController` 在独立浮动 `NSPanel` 内启动第二个 `MPVEngine` 从当前时间继续播放，主引擎暂停/静音；关闭 PiP 后回到主引擎并同步时间。
- 关闭/切换时 `overlayWillClose()` → `MPVEngine.shutdown()` 在串行队列上 `mpv_terminate_destroy` 并释放 `resolvePreviewFile` 句柄。
- 实测（`docs/phase0-reports/mpvkit-evidence.txt`）：3840×2160 HEVC 30fps 硬解 `videotoolbox[nv12]`、`VO: [gpu-next]`；音频 `coreaudio`；双音轨与内嵌中文字幕轨正确识别；截图见 `07-mpvkit-playback.png`。

### 2) CodeEditTextView 50MB 日志（mock 分块供行）

- `MockFilemanCore.makeLogPlan` / `logChunk` 按 1 MiB × 50 块异步生成 50 MiB（52,428,800 字节）、409,600 行、固定 128 字节/行的确定性日志（全部在 Core 侧生成，UI 不写日志解析）。
- `LogViewerViewController` 用 `code.logChunk` 逐块取回，合并每 5 块（5 MiB）喂给 `TextView.replaceCharacters(..., skipUpdateSelection: true)`，载入后 `isEditable = false`；顶部浮动 `NSGlassEffectView` 工具条显示行数 / 块数 / 载入耗时 / 实时 FPS，支持自动换行、滚动测试与关闭。
- 使用 `NSView.displayLink` 采集帧间隔，自动滚动后输出 `FILEMAN_LOG_METRICS`；结果见 `docs/phase0-reports/metrics.txt` 与 `visual-qa.md`。

## 当前明确边界（进入 Phase 1 前）

- `LiveFilemanCore`（真实 UniFFI 绑定）尚未接入；所有数据来自 `MockFilemanCore`。
- 纯键盘闭环中的行内重命名、Finder 剪贴板文件复制/移动粘贴、废纸篓操作、Space QuickLook 与 QuickLook 上下切换属于 Phase 1；Phase 0 实现了窗格切换、原生方向/多选、打开、QuickJump、搜索、Esc 分层、`⌘⌥I/⌘D/⌘T/⌘W`、播放器键盘控制等。
- 拖拽（`NSFilePromiseProvider`、侧边栏投放、标签拖出新建窗口）与橡皮筋框选留待 Phase 1；网格视图已支持触控板双指捏合缩放。
- 120Hz 设备与 Release 构建下的性能验证留待 Phase 1 Gate 1；Phase 0 指标为 Debug 构建、60Hz 显示环境实测。
