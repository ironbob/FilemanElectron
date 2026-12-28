# Fileman Native（方案 B）重写方案与交接文档

> **状态**：本地文件管理开发预览，已接入真实 Rust Core。构建与验收进度见 [工程说明](../README.md)
> **实现进度**：下表为初始方案。当前预览按搜索 PRD 捆绑双架构 rg，设备使用流式回退，具体差异及各模块的实际完成度见[本地验收记录](local-preview.md)。
> **目录策略**：当前仓库子目录 `native-app/` 独立演进，与现 Electron 版和平共存，不改动根目录 `package.json` 及既有构建/测试链路。  
> **产品目标**：以 **Rust Core + Swift 6.2 Native UI（首站 macOS 26 Tahoe）** 重写 Fileman，彻底消除 Electron/DOM/CSS 假材质局限，交付真正具备 **Apple 原生质感（Liquid Glass + macOS HIG）** 与跨平台核心复用能力的双栏跨设备文件管理器。

---

## 一、已锁定技术决策摘要

| 决策项 | 定稿结论 | 关键原因 |
|---|---|---|
| **总体架构** | **方案 B：Rust Core + Native UI（UniFFI）** | 兼顾 macOS 极致原生体验与未来 Windows/Linux 复用同一核心引擎 |
| **存放位置** | 当前仓库内子目录 `native-app/` | 避开现有 `native/iosafc/`（Node N-API），独立构建、互不干扰 |
| **目标平台基线** | **macOS 26（Tahoe）+ / Xcode 26+ / Swift 6.2** | 完整使用 Liquid Glass 材质、Scroll Edge Effect、最新 SF Symbols 与严格并发 |
| **UI 技术栈** | **AppKit（主框架/列表/菜单/画布）+ SwiftUI（表单/Sheet/面板）** | 万级文件流畅度、橡皮筋框选、`NSFilePromiseProvider` 拖拽必须由 AppKit 承接 |
| **视频播放引擎** | **内置 MPVKit（`libmpv` + `CAMetalLayer`）+ 保留 `ffmpeg` 转码** | 原生硬解 MP4/MOV/HEVC/ProRes/MKV/WebM/FLV/AV1，外层套 Liquid Glass 悬浮播控 |
| **内容搜索（Grep）** | **内嵌 `grep-searcher` + `ignore`（ripgrep 官方库）** | 免除捆绑独立 `rg` 二进制，进程内 SIMD 并行搜索 |
| **分发方式** | **官网直发 DMG（Universal: `arm64 + x86_64`）** | Developer ID 签名 + Hardened Runtime + Apple Notarization（非 App Sandbox） |
| **文档/实施边界** | 本套文档仅定方案与交接契约，**不含源码实现** | 便于 Rust Core 与 macOS UI 双轨并行或直接交接给其他团队/AI |

---

## 二、文档导航与角色必读矩阵

| 文档 | 内容定位 | Rust Core 工程师 | macOS UI 工程师 | 视觉/测试 QA |
|---|---|---|---|---|
| [01-architecture.md](./01-architecture.md) | Rust Core ↔ Native UI 边界、Cargo Workspace 划分、完整技术替换矩阵、签名与数据迁移 | **必读** | 必读 | 了解 |
| [02-ffi-contract.md](./02-ffi-contract.md) | UniFFI `fm-ffi` 领域模型、ZIP `::` 协议、9 大异步命令组、节流事件总线、`HostBridge` 与红线 | **必读** | **必读** | 了解 |
| [03-macos-ui-spec.md](./03-macos-ui-spec.md) | macOS 26 原生 UI/UX 重构规范、Liquid Glass 窗口骨架、Design System、AppKit/SwiftUI 分工、MPVKit UI、Visual QA | 了解 | **必读** | **必读** |
| [04-roadmap.md](./04-roadmap.md) | 20 周双轨并行实施计划、Gate 验收指标、10 份 PRD 与 33 个单测映射、风险登记表 | **必读** | **必读** | **必读** |
| [05-handoff-prompts.md](./05-handoff-prompts.md) | 4 套可直接复制使用的标准化交接提示词（UI 原型 / UI 联调 / Core / Visual QA） | 按角色取用 | 按角色取用 | 按角色取用 |

---

## 三、现仓库参考资产索引（单一行为事实源）

在 `native-app/` 开发期间，现有 Electron 仓库作为**行为基线、类型真源与测试夹具来源**，保持只读参考（仅做必要 Bug 维护）：

| 资产路径 | 用途 |
|---|---|
| `../../prd/*.md`（共 10 份） | 全部已确认产品需求文档，Native 版与 Electron 版共用同一需求基线（映射见 [04-roadmap.md](./04-roadmap.md)） |
| `../../shared/types.ts` | 跨进程领域类型真源，Rust `fm-model` 与 `fm-ffi` 的字段逐项对齐依据 |
| `../../electron/src/adapters/capabilities.ts` | 7 类设备（Local / SMB / SSH / WebDAV / Android / OHOS / iOS）完整能力矩阵真源 |
| `../../shared/zipPath.ts` | ZIP 虚拟路径分隔符（`::`）与路径解析约定 |
| `../../shared/fileKinds.ts` | 文件分类与扩展名映射 |
| `../../shared/locales/zh-CN.ts` / `en-US.ts` | 中英双语词条（合计约 3,387 行），Phase 0 脚本转换为 `Localizable.xcstrings` |
| `../../tests/*.test.ts`（共 33 个） | 纯算法单元测试基线（排序、过滤 DSL、日志分析、Hex、Squarify、ARSC、批量重命名等） |
| `../../tests/fixtures/` | 真实测试夹具（含 `apk-resources/*.arsc` 等），Rust `cargo test` 直接复用 |
| `../../e2e/*.spec.ts`（共 45 个） | 用户场景与交互边界回归参考（翻译为关键 `XCUITest` 用例） |
| `../../疑难问题解决记录/` | 历史踩坑记录（多选/拖拽/右键菜单/ESC 分层消费/视频贴合比例等交互细节真源） |
| `../../electron-builder.yml` & `../../scripts/` | 外部工具打包策略参考（`adb`、`hdc` + `libusb_shared.dylib`、`7zz`、`ffmpeg`、`libimobiledevice`） |

---

## 四、共存隔离约定

1. `native-app/` 内部维护独立的 `.gitignore`，忽略 `core/target/`、`apps/macos/DerivedData/`、`*.xcframework`、`build/` 等构建产物。
2. 严禁为 Native 重写改动仓库根目录的 `package.json`、`electron/`、`src/`、`shared/` 或 `e2e/`。
3. 所有交接文档与契约变更统一在 `native-app/docs/` 内维护并通过评审后同步给 Core / UI 双轨。
