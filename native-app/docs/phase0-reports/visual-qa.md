# Fileman Native — Phase 0 Visual QA 自检报告

- 验收对象：`native-app/apps/macos/` 可运行原型（Debug / ad-hoc 签名）
- 环境：macOS 26.6.2 (25G83) · Xcode 26.2 (17C52) · Swift 6.2.3 · 部署目标 macOS 26.0
- 显示环境：1920×1080 @ 60Hz（本机实测环境，非 120Hz 面板）
- 数据源：`MockFilemanCore`（`FilemanCoreClient` 协议），`LiveFilemanCore` 留待 Phase 1
- 截图：`native-app/docs/phase0-screenshots/`（全部来自真实运行窗口的 `screencapture -l` / 屏幕区域捕获）
- 原始指标：`native-app/docs/phase0-reports/metrics.txt`、`mpvkit-evidence.txt`

## 结论

**Phase 0：CONDITIONAL PASS**

- 主窗口原型、两套 SPM 分层、词条迁移、MPVKit 4K HEVC 播放 POC、CodeEditTextView 50MB 日志 POC、10 万条目录滚动压测均已完成并产出截图/实测数据。
- 8 项 Apple 原生度硬验收清单：**6 项 PASS，1 项 CONDITIONAL（性能，受 60Hz 显示 + Debug 构建限制），1 项 PARTIAL（纯键盘闭环，其余交互属 Phase 1 范围）**。

| # | 验收项 | 结果 |
|---|---|---|
| 1 | 真材质无假透明 | **PASS** |
| 2 | 强调色全局跟随 | **PASS**（紫 / 绿 / 橙三套实测） |
| 3 | 失焦降饱和度规范 | **PASS** |
| 4 | 图标零割裂 | **PASS** |
| 5 | 等宽数字零抖动 | **PASS**（代码约束 + 截图核对） |
| 6 | 120Hz 丝滑流畅 | **CONDITIONAL PASS**（60Hz Debug 实测见下；120Hz 待 Phase 1 Release 复测） |
| 7 | 纯键盘闭环 | **PARTIAL（Phase 1 完成）** |
| 8 | 双语零溢出 | **PASS**（已实现界面；业务弹窗为 Phase 1 范围） |

---

## 逐项自检

### 1. 真材质无假透明 — PASS

- 侧边栏：`NSSplitViewItem(sidebarWithViewController:)` + `NSOutlineView.style = .sourceList`，全高 Liquid Glass 由系统提供；底部无旧版 4 个全局圆钮，设置走应用菜单 `Fileman → 设置… (⌘,)`，外观默认跟随系统。
- 工具栏：系统 `.unified` `NSToolbar` + `.sidebarTrackingSeparator`，未手绘背景/边框/阴影。
- `NSGlassEffectView` 实际使用点：QuickJump 面板（560×372）、MPVKit 播控胶囊（660×82）、关闭/加载/Toast 浮层、50MB 日志顶部工具条与加载卡、Inspector 工具栏任务进度胶囊。
- 真实折射证据：`13-quickjump.png` 为屏幕区域实时捕获，面板后方文件行被实时模糊折射；`08-log-50mb.png` 中日志行从玻璃工具条后方透出并被模糊。
- 无 CSS / 手写 `rgba` / 手画 `backdrop-filter` 模拟；视频画布与画中画窗口的影院背景使用 `NSColor.black`（规范允许的「全黑影院模式」），其余全部系统动态语义色或 `controlAccentColor`。

### 2. 强调色全局跟随 — PASS

- 通过启动参数注入系统强调色：`-AppleAccentColor 5`（紫，`03-accent-purple.png`）、`3`（绿，`04-accent-green.png`）、`1`（橙，`05-accent-orange.png`），默认蓝见 `01-light.png`。
- 实测同步变化的元素：侧边栏/列表/网格选中态、活跃 Pane 2pt 顶部指示线、工具栏任务胶囊进度环、Inspector 进度条与速率 Sparkline、`NSWorkspace` 目录/文件图标着色、玩家播放按钮、日志工具条开关高亮。
- 源码扫描（`FilemanUI` / `FilemanHost` / `FilemanApp`）：无 `#RRGGBB`、`NSColor(red:green:blue:)`、`Color(red:...)`、`#colorLiteral`、`0x......` 颜色；唯一 `.black` 出现在视频画布与 PiP 影院背景。系统 7 色仅用于颜色标签圆点（`FileColorTag` → `.systemRed/.systemOrange/...`）。

### 3. 失焦降饱和度规范 — PASS

- `06-focus-lost.png`：激活 Finder 后捕获。窗口交通灯变灰，侧边栏选中底色、列表选中高亮 `Package.swift`、工具栏控件与任务胶囊进度环转为系统中性灰；活跃 Pane 指示线消失（`PaneIndicatorView` 非 key 时改用 `separatorColor`）；标题与副标题降为次级文本色。
- 网格选中态在 `FileGridItemView` 中按 `window.isKeyWindow` 切换 `selectedContentBackgroundColor` / `unemphasizedSelectedContentBackgroundColor`；`FileRowCellView` 依据 `backgroundStyle` 切换 `alternateSelectedControlTextColor`。
- Inspector 中的任务进度条/Sparkline 属于“正在进行的传输”状态而非选区，保持 `Color.accentColor`。

### 4. 图标零割裂 — PASS

- 功能图标全部为 SF Symbols（`Symbol.image` / SwiftUI `Image(systemName:)`）：工具栏、侧边栏、排序菜单、Inspector 操作类型、播放器播控、QuickJump、设置/空态/状态栏。
- 文件与文件夹图标全部由 `NSWorkspace` 生成（`icon(for: UTType)` / `icon(forFile:)`），并缓存 + 复用取消；网格/列表截图可见系统原生的文稿、表格、演示、图片、MKV、日志等图标，无手绘 SVG/字体图标/模糊位图。
- `SystemIconProvider.thumbnail(for:size:)` 已封装 `QLThumbnailGenerator`（按 URL 缓存）；Phase 0 列表/网格以系统文件图标展示，真实缩略图路由在 Phase 1 预览矩阵接入。
- 面包屑：本地卷/文件夹/压缩包节点使用 `NSWorkspace` 图标；远程设备根节点与设备状态用 SF Symbols 语义图标；颜色标签圆点为 SF Symbol `circle.fill` + 系统标签色。

### 5. 等宽数字零抖动 — PASS

- 统一字体辅助：`NSFont.digit(_:weight:)`（`monospacedDigitSystemFont`）与 SwiftUI `.monospacedDigit()`。
- 覆盖范围：列表大小/修改日期/种类列、底栏状态统计（`1 / 18`、`18 个项目`）、Inspector 任务进度百分比/速率/ETA/项数/完成用时、标题计数、工具栏胶囊百分比、日志 HUD（行数/块数/耗时/FPS/加载进度）、播放器当前/总时间/倍速/调节气泡、网格/列表标签。
- 截图：`01-light.png`（`1 / 18`、`42%`、`70.4 MB/s`、`8 分 58 秒` 等）、`07-mpvkit-playback.png`（`00:04 / 00:11`、`1.0×`）、`08-log-50mb.png`（`409,600 行`、`5,390 ms`、`60 FPS`）。
- 未做逐帧像素抖动测试；由字体 API 与所有数字标签统一走等宽字体保证。

### 6. 120Hz 丝滑流畅 — CONDITIONAL PASS

实测环境为 **1920×1080 @ 60Hz + Debug 构建**，无法验证 120Hz 锁帧；指标反映 Phase 0 原型基准（非 Gate 1 指标）。

| POC / 压测 | 最新实测（`metrics.txt`） | 观察 |
|---|---|---|
| 50MB 日志 · CodeEditTextView | 52,428,800 字节 / 409,600 行 / 50 块；载入 **5,390 ms**；自动滚动 **59.0 avg FPS**（多次运行 56.3–59.8），`max_frame_gap 34.9 ms`，`display_hz=60` | 基本贴合 60Hz，偶发 1–2 帧缺口；截图 `08-log-50mb.png` |
| 100k 目录 · NSTableView | 100,000 条；打开耗时 **746 ms**（Debug，Mock Core 在 actor 生成并排序）；smooth 滚动 **60.0 avg FPS**（max gap 22.5ms，1,320 行 / 2.44s）；fling 滚动 **54.6 avg FPS**（max gap 34.4ms，4,032 行 / 1.21s） | 截图 `11-stress-100k.png`；可见 100,000 条与 100k 文件夹内容 |
| MPVKit 4K HEVC | 3840×2160 30fps MKV，`vd: Using hardware decoding (videotoolbox)`，`VO: [gpu-next] 3840x2160 videotoolbox[nv12]`；暂停于 4.6s | 播放/暂停、seek、字幕渲染正常；截图 `07-mpvkit-playback.png` |
| 双栏 / Grid / QuickJump / 标签条 | 交互响应正常，无卡顿报告 | 未采集单帧计时 |

- 结论：在 60Hz Debug 环境下已接近 vsync；**120Hz、Release 优化、橡皮筋框选、MPVKit 4K 连续播放 FPS 统计需在 Phase 1 Gate 1 补齐**。首次压测暴露 Debug 下 100k 极端 fling（每帧替换整个视口）平均 52–59 FPS，未锁定 60，已如实保留为已知风险。
- 优化手段已落实：复用行/网格项视图、异步图标缓存取消、Core actor 一次性批量返回、MPV 命令与轮询隔离在串行队列、日志 5 块合并编辑减少重排次数。

### 7. 纯键盘闭环 — PARTIAL（Phase 1 补齐）

Phase 0 已实现并验证（菜单快捷键 / 窗口响应链 / 控件）：

- `Tab` 双栏焦点切换（列表与网格均接管）；原生方向键单选与 ⇧/⌘ 多选；`⌘↓` / 双击打开；`⌘1/⌘2` 列表/网格；`⌘D` 双栏；`⌥⌘S` 侧边栏；`⌥⌘I` 任务抽屉；`⌘T/⌘W/⌃Tab` 标签；`⌘F` 搜索、Esc 清空；`⌘K` QuickJump（↓/↑/⏎/Esc，Core 异步过滤）；`⌘[`/`⌘]`/`⌘↑` 导航；`⌘,` 设置；`Space/←/→` 播放器播放与 ±5s；Esc 分层（QuickJump → 媒体/日志覆盖层 → 搜索筛选 → Inspector）。
- 未实现（按路线图属 Phase 1）：`Return` 行内重命名（仅高亮主文件名）、`⌘⌫` 废纸篓 / `⌥⌘⌫` 永久删除、`⌘C/⌘V/⌥⌘V` 与 Finder 文件剪贴板互通、`Space` QuickLook 及 ↑↓ 切换文件、`⌘K/⌘P` 的命令执行全集（Phase 0 仅目录/视图/任务/POC 命令）。
- 结论：Esc/QuickJump/Tab/搜索等 Phase 0 范围内键盘路径可用；完整闭环在 Phase 1 验收。

### 8. 双语零溢出 — PASS（已实现界面）

- `01-light.png`（zh-Hans）与 `12-english.png`（en-US）：侧边栏分组（Favorites / Locations / Devices / Tags）、设备状态徽标（Unpaired / Unauthorized）、工具栏占位与胶囊、Pane 表头（Name / Size / Date Modified / Kind）、底栏（`1 / 18`、`12 items`）、Inspector（Tasks / Active / Recently Completed / Queued · Compressing “Work” / Waiting · #2 in queue）均完整显示，无截断或挤压。
- 英文日期使用 `Today 06:28` / `Yesterday` / `Dec 21` 紧凑格式，Kind 列英文使用扩展名短式（`MKV`、`SWIFT`、`Folder`、`Symlink`），避免在固定列宽中挤出；中文 Kind 对超长扩展名回退为「文档」。
- `14-settings.png`：设置窗口（外观/语言/标签栏/关于）在 zh-Hans 下渲染正常；语言切换即时更新设置界面并重建主窗口（`12-english.png` 经 `--language en` 冷启动验证；英文设置界面复用同一本地化视图，未单独截图）。
- 文件名单元格在窄列下按 Finder 习惯做中间截断（如带 Git/标签徽标的 `benchmark-results.csv`、`coastline-4k-hevc.mkv`）；这是原生列宽行为，不是语言布局溢出；表头、工具栏、底栏、侧边栏与 Inspector 文案均无截断。
- 业务弹窗（15 个 Sheet）属于 Phase 1+，Phase 0 仅实现设置窗口；所有文案均为 `Localizable.xcstrings` 查表，无硬编码中文界面文案（Mock 文件/设备名视为数据）。

---

## 两项关键 UI POC 详情

### MPVKit（`MPVEngine` + `CAMetalLayer`）

- 依赖：MPVKit 1.1.1 LGPL；`vo=gpu-next`、`gpu-api=vulkan`、`gpu-context=moltenvk`、`hwdec=auto-safe`、`keep-open=yes`、`sub-auto=no`、`slang=zho,chi,eng,und`。
- 引擎线程模型：主线程创建句柄并配置；所有命令与 100ms 状态轮询在专用串行队列；`MPVSnapshot` 为 `Sendable` 值，`MainActor` 仅更新 SwiftUI/AppKit 状态。
- 播控胶囊（`NSGlassEffectView`）：播放/暂停、−5s/+5s、上一帧/下一帧、等宽当前/总时长、可拖动进度条（拖动时显示材质时间气泡）、音量滑块、静音、倍速菜单（0.5×–2.0×）、音轨菜单、字幕菜单、循环、画中画、全屏、截图导出。
- 自动隐现：播放中静止 2.5s 淡出；鼠标移入/移动显示；悬停于胶囊/关闭钮不隐藏；暂停时保持显示；Reduce Motion 时无动画；`overlayWillClose()` 立即销毁 `mpv` 与释放预览句柄。
- 实测轨道（`mpvkit-evidence.txt`）：`video#1`、`audio#1 Main Audio · Stereo (selected)`、`audio#2 Director Commentary`、`sub#1 中文（简体）(selected)`；`vd: Using hardware decoding (videotoolbox)`；`AO: [coreaudio] 48000Hz stereo`；MoltenVK 1.4.2 交换链 1660×1616 @2x。
- 已知：MoltenVK 在真机日志中对 `VK_ERROR_FEATURE_NOT_PRESENT`（primitive restart）给出非致命警告，不影响播放；Phase 0 未统计 4K 连续播放 FPS / 功耗。

### CodeEditTextView 50MB 日志

- 分块：Core 侧 `MockLogGenerator` 固定 128 字节/行（时间戳/level/service/req/metrics），1MiB × 50 块；UI 合并 5 块/次提交给 `TextView.replaceCharacters`（避免 50 次重排），载入期间 `Task.yield()` 并更新玻璃加载卡的进度文案（`分块载入 n/50 · p%`）。
- 载入完成：`isEditable=false`、显示 409,600 行 / 50 块 / 载入耗时；`CodeEditTextView` 虚拟行布局仅排版视口行。
- 自动滚动压测：`NSView.displayLink` 统计帧数与帧间隔，滚动 35% 文档高度（约 2.4M px）后回到顶部，输出 `FILEMAN_LOG_METRICS`；顶部工具条提供换行切换与手动重跑按钮。
- 证据：`08-log-50mb.png`、`docs/phase0-reports/metrics.txt`、`log-poc.txt`。

---

## 红线审计

| 红线 | 自检 |
|---|---|
| 零业务逻辑渗透 | 排序（`sortEntries`）、过滤/搜索（`listDirectory(query:)` / `searchFiles`）、`pathSegments` / `parentPath`（含 `::` 解析）、QuickJump 位置过滤、日志生成、任务进度模拟全部位于 `MockFilemanCore` / `MockLogGenerator`；UI 仅调用 `FilemanCoreClient` 并做展示格式化。 |
| 零主线程阻塞 | Core 为 actor；列表 100k 生成/排序在 actor 执行；图标缓存未命中走 `Task.detached` 并缓存/合并；缩略图走 `QLThumbnailGenerator` 回调续体；MPV 命令/轮询在专用串行队列；日志块异步生成。主线程仅做 AppKit 渲染更新与 `libmpv` 主线程初始化（库要求）。 |
| 零逐行 FFI | 表格/网格数据源只读内存 `state.entries`；`listDirectory` 一次返回整批已排序切片；`viewFor`/`itemForRepresentedObjectAt` 不调用 Core。 |
| 严格能力门控 | `DeviceCapabilities` 随 `Device` / `PaneState` 带入 UI；Phase 0 仅导航/视图动作，无写操作入口；设备离线/未配对由 Core 抛结构化 `CoreError` 并映射为 Pane 上下文横幅。写操作菜单与拖拽门控在 Phase 1 实现。 |
| 媒体路径化 | 视频经 `resolvePreviewFile` 返回本地 `PreviewFileHandle`；关闭时 `releasePreviewFile`；无大 Byte 数组跨 Core 边界。 |

其他红线：

- 根目录 `src/`、`electron/`、`shared/`、`package.json` 未修改。
- 旧 Electron `finder-ui.css` 仅作行高/图标等设计参考，未复制 DOM 布局或假毛玻璃。
- 颜色：见第 2 项；图标：见第 4 项；等宽数字：见第 5 项。
- 依赖开关：`Package.resolved` 固定 MPVKit 1.1.1 与 CodeEditTextView 0.9.1。

---

## 截图索引

| 文件 | 内容 |
|---|---|
| `01-light.png` | 浅色主窗口（zh-Hans，左 Work / 右 Studio NAS，双栏，Inspector 打开，选中 Package.swift，单标签无标签条） |
| `02-dark.png` | 深色主窗口（同上） |
| `03-accent-purple.png` | 紫色强调色（`-AppleAccentColor 5`） |
| `04-accent-green.png` | 绿色强调色（`-AppleAccentColor 3`） |
| `05-accent-orange.png` | 橙色强调色（`-AppleAccentColor 1`） |
| `06-focus-lost.png` | 失焦态（Finder 激活） |
| `07-mpvkit-playback.png` | MPVKit 4K HEVC MKV 暂停在 4.6s + Liquid Glass 播控胶囊 + 内嵌中文字幕 |
| `08-log-50mb.png` | CodeEditTextView 50MB 日志 + 玻璃 HUD（409,600 行 / 50 块 / 载入 ms / 60 FPS） |
| `09-grid-view.png` | NSCollectionView 网格视图（系统图标与选中态） |
| `10-multi-tab.png` | 双标签：28pt 标签条显示，单标签时隐藏（见 `01-light.png`） |
| `11-stress-100k.png` | 100,000 文件压测目录（侧边栏压测收藏、底栏 100,000 个项目） |
| `12-english.png` | en-US 全界面 |
| `13-quickjump.png` | QuickJump 液态玻璃面板（实时折射后方窗口内容） |
| `14-settings.png` | 标准「设置…」窗口（`⌘,`，外观/语言/标签栏） |

## Phase 1 接续建议

1. 接入 `LiveFilemanCore`（UniFFI）替换 Mock，同时保留 Mock 开关用于快照/压测。
2. 完成纯键盘闭环（行内重命名、Finder 剪贴板、废纸篓、QuickLook）与 `NSFilePromiseProvider` / 侧边栏拖拽投放 / 标签拖出。
3. 在 120Hz 设备 + Release 构建复测 100k 列表、日志、4K 播放；为表格极端 fling 做单元格轻量化（frame-based 行视图 / 预取）。
4. 业务弹窗迁移至 SwiftUI `.sheet` `Form(.grouped)`，补齐双语 XCUITest 与 VoiceOver 标签。
