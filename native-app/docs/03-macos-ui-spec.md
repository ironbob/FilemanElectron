# 03 — Apple 原生 UI/UX 重构设计规范（macOS 26 Tahoe）

> 返回总导航：[README.md](./README.md) ｜ 架构规范：[01-architecture.md](./01-architecture.md) ｜ 接口契约：[02-ffi-contract.md](./02-ffi-contract.md)  
> **最高指令**：本规范的目标是交付**一眼即知为 Apple 第一方水准的 macOS 原生文件管理器**。**严禁像素级照搬现有 Electron 版 DOM/CSS 布局或视觉风格。**

---

## 一、现状诊断：为什么旧 Electron UI 不够原生？

基于现仓库 `src/styles/finder-ui.css` 与 `src/App.vue` 排查，存在 5 大非原生痛点，重写时必须逐项根除：

1. **假毛玻璃与假透明**：CSS `rgba(...)` + `backdrop-filter: blur()` 无法实时折射桌面壁纸与窗口后方内容，浅色发灰、暗色显脏。
2. **顶部多层条纹堆叠**：侧边栏右侧嵌 38px 假标题栏（放 Tab），每个 Pane 顶部再叠工具栏/面包屑/搜索栏，双栏时垂直空间被严重切碎。
3. **非标图标割裂**：混用手写 SVG、`fileman-iconfont.woff2` 与 `glyphs.ts`，笔画粗细与光学尺寸无法与 macOS 系统图标对齐。
4. **侧边栏语义污染**：侧边栏底部塞入 4 个全局圆形按钮（主题/任务/双栏/设置），打破 macOS 侧边栏纯粹的“位置导航”心智模型。
5. **缺失系统微交互**：缺少窗口失焦自动降饱和度、弹性滚动边缘柔化、触控板双指轻扫后退、网格双指捏合缩放、原生 `NSPathControl` 与真实 `NSMenu` 动效。

---

## 二、macOS 26 Tahoe 全新原生窗口信息架构

对齐 macOS 26 Finder + 专业双栏工具（ForkLift / Transmit）的黄金布局：

```text
┌───────────────────────────────────────────────────────────────────────────────────┐
│ ● ● ●  [◧] │  ‹ ›   当前目录标题       [≡|⊞] [⇅] [◫]   [🔍 搜索] [任务环形胶囊] │  ← 原生 NSToolbar (.unified, Liquid Glass)
├────────────┼──────────────────────────────────────────────────────┬───────────────┤
│ ╔════════╗ │  [Tab 1]   [Tab 2 ×]   [+]                           │               │  ← 仅 ≥2 个 Tab 或显式开启时显示 (28pt)
│ ║ 收藏   ║ ├──────────────────────────┬───────────────────────────┤   Inspector   │
│ ║  个人  ║ │  Left Pane (Active)      │  Right Pane               │  (原生滑出)   │
│ ║  桌面  ║ │  ┌────────────────────┐  │  ┌─────────────────────┐  │  • 任务队列   │
│ ║  下载  ║ │  │ 列表 / 网格 内容区  │  │  │ 列表 / 网格 内容区  │  │  • 速率曲线   │
│ ║ 位置   ║ │  │ NSTableView /      │  │  │ NSTableView /       │  │  • 或快捷文件 │
│ ║  Mac   ║ │  │ NSCollectionView   │  │  │ NSCollectionView    │  │    检查器     │
│ ║  外置卷║ │  │                    │  │  │                     │  │               │
│ ║ 设备   ║ │  │                    │  │  │                     │  │               │
│ ║  NAS   ║ │  │                    │  │  │                     │  │               │
│ ║  SSH   ║ │  │                    │  │  │                     │  │               │
│ ║  Pixel ║ │  │                    │  │  │                     │  │               │
│ ║  iPhone║ │  │                    │  │  │                     │  │               │
│ ║ 标签   ║ │  │                    │  │  │                     │  │               │
│ ║ ●红 ●蓝║ │  └────────────────────┘  │  └─────────────────────┘  │               │
│ ╚════════╝ │  ~/Work › src › app      │  smb://nas/media   12 项  │               │  ← 合并底栏: NSPathControl + 精简状态
│ (全高浮动 Liquid Glass 侧边栏，底部无全局设置/主题/双栏/任务圆钮)                   │
└────────────┴──────────────────────────┴───────────────────────────┴───────────────┘
```

### 窗口骨架 4 条结构铁律
1. **标准三段式 `NSSplitViewController`**：
   - **左列 Sidebar**：`NSSplitViewItem(sidebarWithViewController:)`，全高浮动 Liquid Glass 材质，`⌥⌘S` 折叠/展开。**彻底移除旧版底部 4 个全局圆钮**。设置进入标准应用菜单 `Fileman → 设置… (⌘,)`，外观默认跟随系统（可在设置切换浅/深/跟随系统），双栏开关与任务入口上移至 `NSToolbar`。
   - **中列 Workspace**：承载当前 Tab（双栏文件窗格 / 预览 / 目录对比 / Diff / Grep / 重复文件 / Treemap）。双栏使用嵌套 `NSSplitViewController`；焦点 Pane 仅通过**极克制的 2pt 强调色顶部微指示线 + 清晰路径栏文字对比度**区分，严禁粗彩色描边。
   - **右列 Inspector**：`NSSplitViewItem(inspectorWithViewController:)`，承接任务抽屉（`TaskDrawer`）与可选快捷文件检查器，获得系统原生推拉动画、玻璃分隔与宽窄记忆。
2. **统一玻璃工具栏（`NSToolbar`，`toolbarStyle = .unified`）**：
   - 全部使用系统标准 `NSToolbarItem`、`NSToolbarItemGroup`（列表/网格切换、排序）、`NSSearchToolbarItem`（平滑展开搜索当前目录或切换 Spotlight）与自定义玻璃胶囊 `NSToolbarItem`（展示运行中任务环形进度，点击展开/收起右侧 Inspector）。
   - 自动融入 macOS 26 浮动工具栏胶囊集群，不手画背景边框与阴影。
3. **标签栏零冗余策略**：
   - **仅 1 个标签时隐藏标签条**，最大化文件展示面积；≥2 个标签或用户显式勾选“始终显示标签栏”时，在工具栏下方呈现 **28pt 轻量化原生风格标签条**（支持拖拽重排、拖出新建窗口、右键历史/关闭其他）。
4. **单 Pane 去重与底栏合并**：
   - 每个 Pane 顶部**不再重复堆叠第二行工具按钮**；仅在必要上下文（如远程设备断连、筛选过滤生效中）显示可一键关闭的极轻上下文横幅。
   - 面包屑路径与选中/总数统计合并至 Pane 底部（仿 Finder 路径栏 + 状态栏合一），采用 **`NSPathControl`** 样式（支持点击跳转、拖入文件直投祖先目录、对 `zip::inner` 显示压缩包图标节点）。

---

## 三、Apple 原生视觉 Design System（零硬编码原则）

| 维度 | 强制规范 |
|---|---|
| **色彩体系** | **严禁硬编码 Hex / RGB 颜色**。一律使用系统动态语义色：`windowBackgroundColor` / `controlBackgroundColor` / `textBackgroundColor` / `labelColor` / `secondaryLabelColor` / `tertiaryLabelColor` / `separatorColor` / `controlAccentColor`（完全跟随用户在系统设置里选的强调色：蓝/紫/粉/红/橙/黄/绿/石墨）。颜色标签仅用 macOS 系统 7 色枚举。 |
| **材质与光影** | 侧边栏、浮动工具栏、QuickJump（`NSPanel`）、悬浮播控条与浮层卡片全面采用 **macOS 26 Liquid Glass（`NSGlassEffectView` / SwiftUI `.glassEffect()`）** 与滚动边缘柔化（Scroll Edge Effect）。窗口失焦（`!isKeyWindow`）必须呈现系统原生去饱和态。 |
| **字体与数字** | 正文与控件一律使用 **SF Pro**（遵循 macOS 字阶：侧边栏 13pt、分组标题 11pt semibold、列表项 13pt、状态栏 11pt）。代码 / Hex / 哈希 / 权限位一律使用 **SF Mono**。**文件大小、日期、进度百分比、传输速率必须开启等宽数字（`monospacedDigitSystemFont` / `.monospacedDigit()`）**，严禁数字刷新时水平抖动。 |
| **图标体系** | 1. **功能操作图标 100% 使用 SF Symbols**（光学尺寸匹配控件，支持 Symbol Effects 微动效：如设备连接脉冲、下载完成弹跳）。<br>2. **文件与文件夹图标 100% 调用系统图标**（本地用 `NSWorkspace.shared.icon(forFile:)`，远程按扩展名/`UTType` 用 `NSWorkspace.shared.icon(for:)`），缩略图通过 `QLThumbnailGenerator` 生成真实圆角带描边图标。 |
| **间距与圆角** | 严格遵循 4pt/8pt 网格与系统 Continuous Corner Radius（Squircle）。列表行高支持紧凑（24pt）/ 标准（28pt）/ 宽松（34pt）。斑马纹仅用系统 `usesAlternatingRowBackgroundColors = true`。 |
| **动效与反馈** | 使用系统标准弹簧/过渡曲线，尊重「减弱动态效果」（`accessibilityDisplayShouldReduceMotion`）；进度条、Toast 与弹窗遵循原生节奏，无夸张弹跳。 |

---

## 四、组件级选型矩阵（AppKit vs SwiftUI 完整分工）

| 界面 / 子系统 | 技术选型 | 设计与实现要点 |
|---|---|---|
| 主窗口、`NSToolbar`、`NSSplitViewController` | **AppKit** | 多窗口级联、窗口状态持久化、Unified Titlebar、Liquid Glass 侧边栏与 Inspector |
| 文件列表视图 | **AppKit (`NSTableView`)** | 万级文件流畅滚动、原生列头排序与列宽拖拽、自定义 Overlay 橡皮筋框选、行内重命名、Git 状态与颜色标签轻量 Badge |
| 文件网格视图 | **AppKit (`NSCollectionView`)** | 橡皮筋框选、`NSFilePromiseProvider` 拖拽、触控板捏合动态调整缩略图尺寸 |
| 侧边栏导航 | **AppKit (`NSOutlineView` `.sourceList`)** | 支持直接拖拽文件投递到收藏目录/外置卷/远程设备；显示未配对/连接中状态徽标 |
| 右键菜单 & 应用菜单栏 | **AppKit (`NSMenu`)** | 原生高亮动效、快捷键提示、「打开方式」带真实 App 图标、按 `DeviceCapabilities` 门控显隐 |
| 代码 / 文本 / 日志分析 | **AppKit (`CodeEditTextView` + `SwiftTreeSitter`)** | CoreText 虚拟渲染，由 Rust `mmap` 按视口供行；顶部轻量 Liquid Glass 工具条（筛选表达式、着色方案、编辑/保存与关闭守卫） |
| 文件 Diff 视图 | **AppKit（同步双栏 `NSScrollView`）** | 渲染 Rust `similar` 输出的结构化 Hunk + 行内差异高亮，支持上下差异跳转、并排/行内切换 |
| JSON 预览 | **AppKit (`NSOutlineView`)** | 虚拟树展开/折叠、路径复制，远快于 Web DOM JSON 查看器 |
| Markdown 预览 | **SwiftUI / `swift-markdown`（或按需轻量 `WKWebView`）** | 优先原生排版；复杂表格/代码高亮可评估局部无边框 `WKWebView` 并随系统深浅色切换 |
| Hex 字节编辑器 | **AppKit（自定义 `NSView` + `CoreText`）+ SwiftUI Inspector** | 120Hz 绘制；Offset ↔ Hex ↔ ASCII ↔ Data Inspector 字节级联动；64KB 窗口来自 `fm-hex` |
| PDF 预览 | **AppKit (`PDFKit` / `PDFView`)** | 原生缩略图侧栏、搜索、缩放、文字选择 |
| **视频播放器（内置 MPVKit）** | **AppKit (`CAMetalLayer` + `MPVKit`) + SwiftUI Glass 播控层** | 详见第五节专章 |
| 图片预览 / 裁剪 / 矢量标注 | **AppKit (`NSImageView`/`CALayer`) + `CoreImage` + SwiftUI 浮动玻璃工具栏** | 硬件缩放平移、无锯齿矢量标注、裁剪框比例锁、保存时 `CoreImage` 实时估算体积 |
| QuickLook 悬浮预览 | **AppKit (`QLPreviewPanel` + 自研增强路由)** | 空格瞬时唤起；文本/Hex/MKV/ZIP 等由增强预览承载，支持方向键上下切换 |
| QuickJump 命令面板（⌘K / ⌘P） | **AppKit (`NSPanel` `.nonactivatingPanel` + Glass) + SwiftUI** | 仿 Spotlight 居中悬浮玻璃窗，搜索目录/历史/收藏/命令 |
| 独立「显示简介」窗口 | **AppKit (`NSWindow` 非模态) + SwiftUI 内容** | 支持多开/单文件/多选汇总、递归目录统计、媒体信息、APK 包信息、权限与扩展属性（隔离标记移除） |
| 业务弹窗（15 个业务 + 基础 Sheet） | **SwiftUI `.sheet`（`Form(.grouped)`）** | 对应现 `src/components/dialogs/` 全量：`ApkInstall`、`Archive7z`、`BatchCompress`、`BatchRename`、`Checksum`、`Confirm`、`CreateItem`、`DeleteConfirm`、`Device`、`FileInfo`、`ImageConvert`、`Rename`、`Settings`、`Symlink`、`VideoConvert`（弃用自定义 CSS `BaseSheet.vue`，改用系统原生 `.sheet`） |
| 任务抽屉（Inspector）、Grep 结果页、重复文件页、目录对比、Treemap | **SwiftUI + 局部 AppKit 桥接** | 大结果表用 `NSTableView` 桥接保障滚动帧率；Treemap 使用 SwiftUI `Canvas`（必要时 Metal）+ 悬停详情气泡 |

---

## 五、内置 MPVKit 原生视频播放器 UI 规范

1. **画布与贴合比例**：
   - 使用无边框 `CAMetalLayer` 嵌入 `MPVKit`（`libmpv` 启用 `hwdec=auto-safe` VideoToolbox 硬件解码），默认背景遵循原生窗口内容色或全黑影院模式，自动保持视频原始纵横比贴合预览框（参考 `疑难问题解决记录/视频播放页QuickLook化-贴合框contain计算与e2e素材时长坑.md`）。
   - QuickLook 模式下，窗口尺寸按视频宽高比智能适配屏幕可视区。
2. **Liquid Glass 悬浮播控胶囊**：
   - 仅在鼠标移入画布或暂停时平滑淡入，静止 2.5 秒自动淡出；**绝不在视频底部永久占用一条黑条**。
   - 播控胶囊包含：播放/暂停、±5s/逐帧步进、等宽数字当前/总时长、可拖拽进度条（含时间气泡预览）、音量滑块、静音、倍速（0.5x–2.0x）、**音轨与字幕切换菜单**、循环播放、画中画（PiP）/全屏、截图导出当前帧。
3. **兼容性底线**：
   - 必须实测 MP4（H.264/HEVC）、MOV（ProRes）、MKV（含内嵌多音轨/ASS·SRT 字幕）、WebM（VP9/AV1）、FLV 的流畅播放与拖动 Seek 响应。
4. **生命周期管理**：
   - 关闭标签页或切换 QuickLook 文件时必须立即销毁/重置 `mpv` 渲染句柄并释放音频设备与 Rust `release_preview_file` 临时缓存。

---

## 六、原生微交互与快捷键矩阵

| 交互 / 快捷键 | 行为 |
|---|---|
| 触控板双指左右轻扫 | 历史后退 / 前进 |
| 网格视图双指捏合 | 丝滑连续缩放图标/缩略图尺寸 |
| `Space` | 呼出 / 关闭 QuickLook 悬浮预览；预览态 `↑` / `↓` 连续切换文件 |
| `Return` | 对选中项启动行内重命名（**自动仅高亮主文件名，排除扩展名**，复刻 Finder） |
| `⌘⌫` | 移至废纸篓（走 `HostBridge.move_to_os_trash`，保留「放回原处」）；`⌥⌘⌫` 永久删除二次确认 |
| `⌘C` / `⌘V` / `⌥⌘V` | 复制 / 粘贴 / **移动粘贴**（与 Finder `NSPasteboard` 100% 互通） |
| `Tab` | 双栏模式下左右窗格焦点切换 |
| `⌘T` / `⌘W` / `⌃Tab` | 新建 / 关闭 / 切换标签页 |
| `⌘D` / `⇧⌘D` | 切换双栏 / 水平分栏 |
| `⌥⌘S` / `⌥⌘I` | 切换左侧边栏 / 右侧 Inspector（任务抽屉/检查器） |
| `⌘K` / `⌘P` | 呼出 QuickJump 命令面板 |
| `⌘F` / `⇧⌘F` | 当前目录筛选 / 呼出 Grep 内容搜索页 |
| `⌘I` | 打开独立非模态「显示简介」窗口 |
| `⌘,` | 打开原生设置窗口 |
| `ESC` | 分层消费拦截栈（Popover → 行内重命名 → QuickJump → 筛选/搜索 → QuickLook），逐层退出 |

---

## 七、8 项 Apple 原生度 Visual QA 硬验收清单

每个阶段合入主干前，UI 必须逐项通过，**任一项不达标直接打回**：

1. **真材质无假透明**：侧边栏、工具栏、QuickJump、播控胶囊均采用 macOS 26 Liquid Glass；窗口跨壁纸移动时后方色彩实时折射透出。
2. **强调色全局跟随**：在系统设置将强调色改为紫/绿/橙/石墨后，选中态、焦点指示、主要按钮立即同步更新，无残留硬编码蓝。
3. **失焦降饱和度规范**：点击其他 App 后，侧边栏选中底色与列表高亮条自动转为系统失焦中性灰，无刺眼高亮。
4. **图标零割裂**：功能图标 100% SF Symbols，文件图标 100% 系统生成，无模糊位图或风格不一致的拼凑 SVG。
5. **等宽数字零抖动**：大小、日期、传输速率、进度百分比全部等宽数字对齐，实时刷新时字符绝不左右晃动。
6. **120Hz 丝滑流畅**：10 万级目录滚动、橡皮筋框选、Hex 拖拽、MPVKit 4K 播放与播控条显隐均无主线程掉帧。
7. **纯键盘闭环**：脱离鼠标可完成双栏切换、导航、多选、重命名、废纸篓、复制/移动粘贴、QuickLook、QuickJump 与分层 ESC 退出。
8. **双语零溢出**：切换 `zh-CN` 与 `en-US` 后，所有弹窗、侧边栏、工具栏与底栏状态文本均无截断或布局挤压。
