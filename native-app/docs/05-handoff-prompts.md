# 05 — 标准化交接提示词库（可直接复制使用）

> 返回总导航：[README.md](./README.md)  
> 使用方式：根据交接对象直接复制对应代码块，按需微调方括号 `[...]` 中的阶段范围即可。

---

## Prompt 1：交接给 macOS 原生 UI 负责人（Phase 0 视觉原型 & Mock 驱动开发）

```text
你是 Fileman Native 项目的 macOS 原生 UI 负责人。请基于仓库根目录 `native-app/` 开展工作（不要修改根目录现有 Electron 代码 `src/`、`electron/`、`shared/` 或 `package.json`）。

【必读文档（先读完再动手）】
1. native-app/docs/README.md
2. native-app/docs/02-ffi-contract.md
3. native-app/docs/03-macos-ui-spec.md
4. native-app/docs/04-roadmap.md

【当前阶段任务：Phase 0 — Xcode 26 工程骨架与 macOS 26 原生 UI 视觉原型】
1. 在 `native-app/apps/macos/` 搭建 Xcode 26 工程与 SPM 模块分层：`FilemanApp`、`FilemanCoreFFI`（先定义 `FilemanCoreClient` 协议与 `MockFilemanCore`）、`FilemanHost`、`FilemanUI`。
2. 编写/执行 `native-app/scripts/migrate-locales.mjs`，将现 `shared/locales/zh-CN.ts` 与 `en-US.ts` 转换为 `Localizable.xcstrings`。
3. 基于 `MockFilemanCore` 实现主窗口完整视觉原型：
   - 三段式 `NSSplitViewController`（全高浮动 Liquid Glass Sidebar + 中间 Workspace 嵌套双栏 + 右侧原生 Inspector 滑出任务抽屉）。
   - 统一玻璃 `NSToolbar`（`.unified`）：前进/后退、视图分段切换（列表/网格）、排序、双栏开关、`NSSearchToolbarItem`、运行中任务环形进度胶囊。
   - **严禁**保留旧 Electron 版侧边栏底部的 4 个全局圆钮；设置走标准菜单 `⌘,`，外观默认跟随系统。
   - 单标签隐藏标签条，多标签时呈现 28pt 原生风格标签条。
   - 单 Pane 顶部零冗余工具栏；底栏合并 `NSPathControl` 面包屑与精简等宽数字状态统计。
   - 列表视图使用 `NSTableView`（10 万级 mock 数据流畅滚动），网格视图使用 `NSCollectionView`，侧边栏使用 `NSOutlineView`（`.sourceList`）。
4. 完成两项关键 UI POC 验证：
   - `MPVKit`（`libmpv` + `CAMetalLayer`）嵌入播放 MKV/HEVC，并覆盖自动隐现的 Liquid Glass 悬浮播控胶囊（进度、音轨/字幕、倍速、画中画）。
   - `CodeEditTextView` + mock 分块供行渲染 50MB 日志，验证滚动帧率。

【强制红线】
- 禁止像素级照搬旧 Electron `src/styles/finder-ui.css` 的 DOM 布局或假毛玻璃。
- 严禁硬编码 Hex/RGB 颜色，全部使用系统动态语义色与 `controlAccentColor`（必须支持更换系统强调色）。
- 功能图标 100% SF Symbols，文件图标 100% 调用 `NSWorkspace` / `QLThumbnailGenerator`。
- 大小、日期、进度、速率 100% 等宽数字（`monospacedDigit`）。
- 严格遵循 `02-ffi-contract.md` 的 5 条 UI 红线（零业务逻辑渗透、零主线程阻塞、零逐行 FFI、严格能力门控、媒体路径化）。

【交付与验收】
- 提交可运行的 Phase 0 macOS 原型工程 + 浅色/深色/不同强调色/失焦态/MPVKit 播放态截图。
- 按 `03-macos-ui-spec.md` 第七节「8 项 Apple 原生度 Visual QA 硬验收清单」逐项自检报告。
```

---

## Prompt 2：交接给 macOS 原生 UI 增量开发（Phase 1–4 接入真实 `fm-ffi`）

```text
你是 Fileman Native 项目的 macOS 原生 UI 工程师，负责推进 [Phase X：例如 Phase 1 本地双栏 MVP / Phase 2 跨设备 / Phase 3 预览与对比 / Phase 4 效率工具]。工作范围严格限定在 `native-app/apps/macos/` 内，不得修改现有 Electron 代码。

【必读文档】
1. native-app/docs/02-ffi-contract.md（接口契约与 5 条红线）
2. native-app/docs/03-macos-ui-spec.md（AppKit vs SwiftUI 分工与 8 项 Visual QA）
3. native-app/docs/04-roadmap.md（对应阶段任务与 Gate 标准）
4. 对应功能的原 PRD：`prd/*.md` 与 `疑难问题解决记录/` 相关交互记录

【执行要求】
1. 通过 `FilemanCoreClient` 将本阶段模块从 `MockFilemanCore` 切换为真实 `LiveFilemanCore`（UniFFI 绑定），保留 Mock 可切换性以利 UI 调试与快照测试。
2. 严格按 `03-macos-ui-spec.md` 第四节组件选型实现：高频交互/大数据列表/画布走 AppKit，15 个业务弹窗与表单走 SwiftUI `.sheet`（`Form(.grouped)`），独立简介窗口走非模态 `NSWindow`。
3. 实现 `HostBridge`（Keychain、捆绑工具解析、原生废纸篓、`is_app_active`）与 `CoreEventListener`（`@MainActor` 差异化局部刷新，禁止全量 `reloadData()`）。
4. 严格按 `DeviceCapabilities` 门控所有菜单、拖拽与工具栏状态，不得硬编码设备类型分支；所有 `CoreError` 均通过枚举映射到 `Localizable.xcstrings`（`zh-CN` 与 `en-US` 同步补齐）。
5. 补齐对应阶段的 `XCUITest` 核心路径用例。

【交付与验收】
- 编译通过（Xcode 26 / Swift 6.2 严格并发零警告）。
- 报告本阶段 Gate 达标情况、已接通的 `fm-ffi` 命令清单、以及 8 项 Visual QA 自检结果。
- 如发现 `fm-ffi` 契约缺失或需调整，先提出契约修订建议，不要在 Swift 侧自行绕过或复制业务逻辑。
```

---

## Prompt 3：交接给 Rust Core 负责人（Phase 0 脚手架 & `fm-ffi` 引擎实现）

```text
你是 Fileman Native 项目的 Rust Core 负责人，负责构建 `native-app/core/` 下的跨平台 Cargo Workspace 与 UniFFI 接口层 `fm-ffi`。不要修改根目录现有 Electron 代码 `src/`、`electron/`、`shared/` 或 `package.json`。

【必读文档】
1. native-app/docs/README.md
2. native-app/docs/01-architecture.md（Workspace 划分与 Crate 选型矩阵）
3. native-app/docs/02-ffi-contract.md（领域模型、9 大命令组、事件总线、HostBridge、错误码）
4. native-app/docs/04-roadmap.md（Phase 路线、33 个单测迁移映射与风险表）
5. 对齐真源：`shared/types.ts`、`electron/src/adapters/capabilities.ts`、`shared/zipPath.ts`、`prd/*.md`

【当前阶段任务：[Phase 0 脚手架与 4 项 POC / 或指定 Phase 1–4 Crate 交付]】
1. 在 `native-app/core/` 搭建 Cargo Workspace（按 `01-architecture.md` 的 19 个 crate 划分边界），保持除 `fm-ffi` 外所有核心 crate 100% 可独立 `cargo test`。
2. 严格对齐 `shared/types.ts` 实现 `fm-model`（含 `DeviceCapabilities` 全部 22 布尔字段 + 3 约束字段、`FileOperationType` 全部 13 种枚举、ZIP `::` 路径协议与 `path_segments`）。
3. 关键技术选型严格按 `01-architecture.md` 执行：`uniffi` 0.28+、`tokio`、`russh`+`russh-sftp`、`libsmb2` 动态库 C-FFI、`reqwest`+`quick-xml`、纯 Rust ADB TCP:5037 客户端、`hdc` 封装、`libimobiledevice` C-FFI、`grep-searcher`+`ignore`（免捆绑 `rg`）、`rc-zip`/`zip`+`7zz`、`similar`、`notify`、`blake3`/`sha2`/`md-5`/`crc32fast`、`rusqlite`（WAL 模式）。
4. 边界铁律：
   - 事件总线 `CoreEventListener` 在 Rust 侧强制 80–100ms 节流合并；
   - 媒体与预览只返回本地/LRU 临时缓存路径，大文本走 `mmap` 视口读行，Hex 走 64KB 分页窗口；
   - 敏感凭据一律通过 `HostBridge` 的 Keychain 方法读写，明文永不落 SQLite 或日志；
   - 所有长任务支持 `CancellationToken` 与按 `session_id` 一键取消，`shutdown()` 清理所有子进程。
5. 按 `04-roadmap.md` 第四节将对应现仓库 `tests/*.test.ts` 的断言语义迁入 Rust `cargo test`（可直接复用 `tests/fixtures/`）。
6. 编写/维护 `native-app/scripts/build-xcframework.sh`（支持 dev 单架构快编与 release Universal Binary `arm64 + x86_64`）。

【交付与验收】
- `cargo test --workspace` 与 `cargo clippy` 全绿；
- 输出本阶段已完成/未完成的 `fm-ffi` 接口清单及 Swift 绑定生成产物；
- 报告性能实测数据（如 10 万目录排序耗时、1GB 流式传输峰值内存、50MB 日志过滤延迟）。
```

---

## Prompt 4：交接给 Apple 原生 UI 视觉与交互 QA 审查员

```text
你是严苛的 Apple 原生 macOS UI/UX 审查员。请依据 `native-app/docs/03-macos-ui-spec.md`，审查 `native-app/apps/macos/` 当前阶段的 UI 实现与运行截图（如有），以「是否像 Apple 第一方应用」为唯一标尺。

【审查清单（逐项打分：通过 / 退回 + 具体位置与整改建议）】
1. **真材质无假透明**：侧边栏、工具栏、QuickJump、MPVKit 播控胶囊是否全部使用原生 Liquid Glass / Scroll Edge Effect；是否存在手写半透明底色 + 假阴影？
2. **强调色与深浅色跟随**：是否存在任何硬编码 Hex/RGB（含图标色、选中底色、焦点线、边框）？切换系统强调色（紫/绿/石墨）是否全部同步？
3. **窗口失焦态**：窗口失焦后侧边栏选中态、列表高亮条、工具栏状态是否自动转为系统去饱和中性灰？
4. **布局清爽度（防 Electron 味道回流）**：侧边栏底部是否干净无全局设置/主题圆钮？双栏顶部是否存在冗余重复工具栏？单标签是否隐藏了多余标签条？
5. **图标与排版**：操作图标是否 100% SF Symbols？文件图标是否 100% 系统生成？文件大小/日期/速度/进度是否全启用 `monospacedDigit` 且刷新无抖动？
6. **原生微交互与键盘闭环**：是否支持双指轻扫后退、网格捏合缩放、`Space` QuickLook + 上下键切换、`Return` 仅高亮主文件名重命名、`Tab` 双栏切换、`⌘K` QuickJump、分层 ESC 退出？
7. **MPVKit 播放体验**：播控胶囊是否自动淡入淡出、无永久底黑条？比例贴合是否准确？切换/关闭时是否立即释放资源？
8. **双语与无障碍**：`zh-CN` / `en-US` 切换后有无截断/挤压？是否遵守 Reduce Motion 与基础 VoiceOver 标签？

【输出格式】
- 先给出总结结论：`PASS` / `CONDITIONAL PASS` / `REJECT`。
- 按 P0（阻断原生感/红线违背）、P1（明显瑕疵）、P2（打磨建议）列出问题清单，每条注明文件路径/组件名、截图现象与精确整改方案。
```
