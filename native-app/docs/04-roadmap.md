# 04 — 20 周双轨并行实施路线图与验收基线

> 返回总导航：[README.md](./README.md) ｜ 架构规范：[01-architecture.md](./01-architecture.md) ｜ 接口契约：[02-ffi-contract.md](./02-ffi-contract.md) ｜ UI 规范：[03-macos-ui-spec.md](./03-macos-ui-spec.md)

---

## 一、双轨并行总览

按最新要求，本地大目录和 GB 级传输的内存目标均放宽至 500 MB（500,000,000 字节）。同时报告物理占用和峰值 RSS，保留各轮原始 MiB 数据。当前优先完善功能，后续再优化性能。目录打开时间保留 150 毫秒的参考值。

采用 **Rust Core 轨** 与 **macOS Native UI 轨** 双轨并行推进，每阶段设置 **Gate 交接验收点**（未达标不进入下一阶段）。假设投入 1–2 名熟悉 Rust 与 macOS/Swift 的工程师（或 AI 协作代理），**前 6 周即可交付日常可用的本地双栏 MVP，20 周完成全功能对标与签名发布**。

| 阶段 | 周期 | 阶段目标 | Core 轨重点 | UI 轨重点 | Gate 验收标准 |
|---|---|---|---|---|---|
| **Phase 0** | W1–W2 | 契约冻结、高风险 POC、原生视觉原型 | Cargo Workspace、`fm-ffi` 骨架、4 项 POC 验证、词条迁移脚本 | Xcode 26 骨架、`MockFilemanCore`、**macOS 26 原生主窗视觉原型**、MPVKit 嵌入验证、CodeEditTextView 压测 | **Gate 0**：契约 v1 冻结 + 4 项 POC 全绿 + 原生 UI 原型评审通过 |
| **Phase 1** | W3–W6 | 本地双栏文件管理器 MVP | `fm-model`/`local`/`transfer`/`watch`/`storage`、迁入核心单测 | 接入真实 `fm-ffi`；多窗口、标签、双栏列表/网格、框选、行内重命名、`NSMenu`、`NSPasteboard`、`NSPathControl`、QuickJump、`FileInfoWindow`、Inspector、基础弹窗 | **Gate 1**：10 万文件打开 <150ms、120Hz 无掉帧、内存 ≤500 MB、与 Finder 剪贴板/拖拽 100% 互通 |
| **Phase 2** | W7–W10 | 全量跨设备互联 + 压缩包引擎 | 6 个远程/移动适配器（SMB/SSH/WebDAV/Android/OHOS/iOS）、背压 `StreamTransfer`、USB 发现、`fm-archive` | 设备管理弹窗、Keychain `HostBridge`、配对引导、`NSFilePromiseProvider`、ZIP `::` 导航、压缩/7z 弹窗 | **Gate 2**：6 类设备真机/实网联通、GB 级拷贝内存稳定 ≤500 MB、暂停/取消无句柄泄漏 |
| **Phase 3** | W11–W14 | 原生预览矩阵、MPVKit、日志分析与对比/Diff | `fm-text`（DSL/日志/mmap/Diff）、`fm-compare`、`fm-hex`、远程 LRU 缓存 | QuickLook 路由、`PDFKit`、`ImageIO`、**MPVKit 全格式播控**、代码/日志/Diff、JSON 树、Markdown、Hex `CoreText`、`DirCompareView` | **Gate 3**：50MB 日志过滤 <100ms、MKV/HEVC/ProRes/HEIC/RAW/PDF 秒开、关闭守卫与对比达标 |
| **Phase 4** | W15–W18 | 效率工具套件、媒体处理与移动端工具 | `fm-search`（内嵌 `grep-searcher`/重复/空间/校验）、Git 状态、`fm-mobile`（ARSC/APK·HAP/截屏/日志）、`ffmpeg` 转码 | `GrepSearchView`、`DuplicateFinderView`、`TreemapView`、Git 徽标、`ChecksumDialog`、`CoreImage` 编辑/转换/矢量标注、`VideoConvertDialog`、移动端安装/截屏/日志面板 | **Gate 4**：10 份 PRD 逐条清零，零 P0/P1 缺失 |
| **Phase 5** | W19–W20 | 压测、迁移、公证与灰度发布 | 内存/并发 Profiling、休眠唤醒重连、Electron 旧版配置迁移器 | Visual QA 全项走查（浅/深/强调色/DPI/VoiceOver/双语）、Universal DMG 递归签名与公证 | **Gate 5**：零 Leaks、Notarization 通过、可平滑替代旧 Electron 版 |

---

## 二、Phase 0 必过 4 项 Core POC + 2 项 UI POC

### Core 轨 POC
1. **UniFFI 异步与节流回调**：验证 Swift `async throws` 调用 Rust Tokio 任务、80–100ms 批回调不阻塞 `@MainActor`、以及 `CancellationToken` 瞬时取消。
2. **SMB + SSH 大文件流式传输**：`libsmb2`（动态库）+ `russh-sftp` 执行 1GB 读写与中途取消，确认内存平稳且无僵尸连接。
3. **Android & iOS 真机直连**：纯 Rust ADB TCP:5037 `sync` 协议读取真实 Android 手机；`libimobiledevice` C-FFI（对比评估 `idevice` crate）完成 iOS 配对状态探测与 AFC 列表读写。
4. **Hardened Runtime 签名验证**：提前在最小测试 `.app` 包中验证 `adb`、`hdc`+`libusb_shared.dylib`、`7zz`、`ffmpeg`、`libimobiledevice` 与 `libsmb2.dylib` 的 `@rpath`、递归签名与启动执行。

### UI 轨 POC
1. **Liquid Glass 主窗口原型**：基于 `MockFilemanCore` 呈现完整 macOS 26 窗口骨架（Sidebar + Unified Toolbar + 双栏 `NSTableView` + Inspector），通过浅/深色、更换强调色、失焦态验收。
2. **MPVKit + CodeEditTextView 验证**：`CAMetalLayer` 内嵌 `MPVKit` 硬解 4K MKV/HEVC + Glass 悬浮播控；`CodeEditTextView` 配合 mock 分块供行渲染 50MB 日志，验证滚动帧率。

---

## 三、现仓库 10 份 PRD 映射表

| PRD 文件（位于 `../../prd/`） | 目标阶段 | 归属要点 |
|---|---|---|
| `2026-08-07-mobile-file-management-requirements.md` | Phase 2 | Android/OHOS/iOS 发现、配对、浏览、读写与能力矩阵 |
| `2026-08-14-built-in-compare-requirements.md` | Phase 3 | 目录对比（≤2s 容差）、异步内容校验、双栏文件 Diff |
| `2026-08-15-dir-watch-quickwin-requirements.md` | Phase 1 | `notify` 自动刷新、复制路径变体、LaunchServices 打开方式 |
| `2026-08-15-file-semantics-requirements.md` | Phase 1 | 符号链接创建/查看、`chmod`/`chown`（含递归） |
| `2026-08-15-git-palette-requirements.md` | Phase 1（面板）/ Phase 4（Git） | ⌘K QuickJump 命令面板；列表、网格及分栏 Git 只读徽标 |
| `2026-08-15-search-hash-requirements.md` | Phase 4 | 校验和（MD5/SHA1/SHA256 跨设备对比）、重复文件、Grep 内容搜索 |
| `2026-08-15-space-preview-requirements.md` | Phase 3（预览）/ Phase 4（空间） | 空间分析 Treemap；图片/PDF/ZIP/视频预览增强 |
| `2026-08-15-text-preview-log-analysis-requirements.md` | Phase 3 | TextFilter 表达式过滤、日志着色方案持久化与导入导出 |
| `2026-11-23-video-convert-requirements.md` | Phase 4 | `ffmpeg` 视频转换（MOV→MP4 H.264/AAC/faststart） |
| `2026-11-24-apk-install-requirements.md` | Phase 4 | APK/HAP 安装目标选择、包信息/图标/ARSC 解析 |

---

## 四、测试迁移清单（对齐现仓库 33 个单测 + 关键 E2E）

### 4.1 迁入 Rust `cargo test`（核心算法 1:1 语义验收）
- **Phase 1（`fm-model` / `fm-transfer` / `fm-watch`）**：
  `fileSorting`、`relativePath`、`batchRenamePattern`、`permissionsRoundtrip`、`tabTitles`、`taskDisplay`、`taskMetrics`、`undoStack`、`spotlightQuery`（保留跨端谓词构造语义）、`i18nCatalog`（改为 `.xcstrings` 双语键对齐校验脚本）。
- **Phase 2（`fm-adapter-*`）**：
  `androidSymlink`、`androidTarget`、`ohosParsing`。
- **Phase 3（`fm-text` / `fm-hex`）**：
  `logAnalysis`、`filterGaps`、`jsonUtils`、`hexCursor`、`hexEditJournal`、`hexFormat`、`hexSearch`、`hexViewport`、`hexWindowCache`。
- **Phase 4（`fm-search` / `fm-mobile`）**：
  `grepParsing`、`gitStatusParse`、`squarify`、`arscResources`（直接复用 `tests/fixtures/apk-resources/`）、`apkInstall`、`hapInstall`、`mobileLog`、`videoConvert`、`imageEditNaming`。
- **留在 Swift `XCTest`（UI 几何与标注）**：
  `cropGeometry`、`annotationShapes`（配合 `CoreImage` / `CALayer` 验证）。

### 4.2 macOS `XCUITest` 核心回归路径（参照现 `e2e/`）
每阶段合入主干需覆盖 P0 用户流程：双栏焦点切换、多选与橡皮筋框选、行内重命名（仅选中主文件名）、Finder 剪贴板复制/移动粘贴、跨窗口/标签拖拽重排、空格 QuickLook 上下切换、ESC 分层退出、远程设备能力置灰门控、未保存关闭守卫。

---

## 五、关键技术风险登记表与缓解对策

| 风险 | 等级 | 影响 | 缓解对策 |
|---|---|---|---|
| **MPVKit Universal 体积与 LGPL/签名** | 高 | 包体膨胀、公证失败或合规问题 | Phase 0 确认 LGPL 动态库构建配置；仅保留常用解码器并实测 Universal 签名/公证流程 |
| **`libsmb2` 跨平台动态库构建与弱网断流** | 高 | SMB 大文件超时或崩溃 | Phase 0 用 1GB + 断网重连压测；Rust 侧统一封装重连与超时保护 |
| **iOS 真机 AFC 与 `libimobiledevice` dylib 链** | 高 | 打包后找不到 `@rpath` 动态库或配对异常 | Phase 0 真机验证并复用根 `scripts/bundle-ios-dylibs.sh`；同步保留纯 Rust `idevice` crate 作备选评估 |
| **UniFFI 高频回调卡顿** | 中 | 传输/Grep 时 UI 掉帧 | 严守 `02-ffi-contract.md` 铁律：80–100ms 节流合并、批量快照、大文件仅传路径 |
| **Electron 旧版 `safeStorage` 密码不可直接解密** | 中 | 老用户升级后需重输远程密码 | 迁移向导清晰说明，保留全部设备参数，仅在首次连接时引导重输并存入原生 Keychain |
| **UI 惯性退回“仿 Web 样式”** | 中 | 失去重写的视觉价值 | 执行 `03-macos-ui-spec.md` 8 项 Visual QA 硬门槛，每阶段独立走查验收 |
