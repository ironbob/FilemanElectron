# 01 — 总体技术架构与工程选型规范

> 返回总导航：[README.md](./README.md) ｜ 关联契约：[02-ffi-contract.md](./02-ffi-contract.md) ｜ UI 规范：[03-macos-ui-spec.md](./03-macos-ui-spec.md)

---

## 一、核心架构原则：Rust Core 与 Native UI 的黄金边界

方案 B 成败的关键在于边界干净：**跨平台协议栈、并发 I/O、纯算法引擎与持久化全部沉入 Rust Core；所有窗口chrome、原生控件交互、OS 宿主协议与硬件加速渲染全部留在 Native UI 层（首站 macOS Swift 6.2）**。

```text
┌─────────────────────────────────────────────────────────────────────────────┐
│  Native UI 层（首站 macOS 26: Swift 6.2 + AppKit/SwiftUI；未来 Win: WinUI 3）│
│  • 主窗口 / 统一玻璃 NSToolbar / 三段式 NSSplitViewController / Inspector    │
│  • NSTableView / NSCollectionView 虚拟列表与网格 + 橡皮筋框选 + 行内重命名   │
│  • 原生交互：NSMenu / NSPathControl / NSDragging & NSFilePromiseProvider     │
│  • OS 宿主集成：NSPasteboard / NSWorkspace / Keychain / DiskArbitration /    │
│    NSMetadataQuery (Spotlight) / 原生废纸篓                                   │
│  • 硬件加速渲染与编辑：ImageIO / CoreImage / PDFKit / QLPreviewPanel /       │
│    MPVKit (CAMetalLayer) / CoreText (代码 & Hex) / CALayer (图片矢量标注)    │
└────────────────────────────────────▲────────────────────────────────────────┘
                                     │  UniFFI (`fm-ffi`)
                                     │  • async/await 命令（批量/分页）
                                     │  • 80–100ms 节流合并事件总线
                                     │  • 媒体走「本地/LRU 缓存路径」，禁传大 Buffer
┌────────────────────────────────────▼────────────────────────────────────────┐
│  Rust Core 层（Cargo Workspace，100% 跨平台，可独立 `cargo test`）            │
│  • 统一 FileSystemAdapter trait（7 类设备：Local / SMB / SSH / WebDAV /      │
│    Android / OHOS / iOS）与 DeviceCapabilities 能力矩阵                      │
│  • Tokio 异步引擎：背压流式传输、操作队列、目录对比、内容校验、Git 状态、     │
│    Grep(grep-searcher)、重复文件、空间分析(Squarify)、校验和、notify Watch   │
│  • 纯算法引擎：TextFilter DSL、LogAnalysis 管线、mmap 读行、similar Diff、   │
│    Hex 分页/Journal/搜索、ZIP(::) 懒浏览、APK ARSC 解析、批量重命名、拼音排序│
│  • 持久化：SQLite (WAL 模式) 存配置/设备/收藏/颜色标签/历史；                 │
│    敏感凭据通过 `HostBridge` 委托宿主 Keychain                                │
└─────────────────────────────────────────────────────────────────────────────┘
```

### 明确不进 Rust、留在 Swift/macOS 层的能力
- **视图与交互**：`NSTableView` / `NSCollectionView`、橡皮筋框选、列宽拖拽、行内重命名、键盘拦截分发、窗口焦点与多窗口级联。
- **OS 原生系统桥**：系统剪贴板（彻底替代 `SystemClipboardService.ts` 中的 JXA `osascript`）、启动终端与「打开方式」（替代 `HostShellService.ts`）、Spotlight 查询（`NSMetadataQuery`）、Keychain 凭据存取、外置卷挂载监听（`DiskArbitration`）、废纸篓（`FileManager.trashItem`，保留「放回原处」元数据）。
- **系统图标、媒体解码与渲染**：`NSWorkspace` 真实文件图标、`QLThumbnailGenerator` 缩略图、`ImageIO` / `CoreImage`（HEIC/RAW 解码、缩放裁剪压缩，替代 `sips` + `sharp` + `exifr`）、`PDFKit`、`QLPreviewPanel`、`MPVKit` 视频播放、`CoreText` 文本/Hex 画布、`CALayer` 矢量标注。

---

## 二、仓库子目录结构与 Cargo Workspace 划分

新建于当前仓库根目录 `native-app/` 下，与现 Electron 源码完全隔离：

```text
native-app/
├── .gitignore                        # 忽略 target/ DerivedData/ *.xcframework 等
├── docs/                             # 本套交接与规范文档（01–05 + README）
├── core/                             # Rust Cargo Workspace（19 个 Crate）
│   ├── Cargo.toml
│   ├── Cargo.lock
│   └── crates/
│       ├── fm-model/                 # 领域模型、DeviceCapabilities、ZipPath("::")、Error、排序/拼音/批量重命名
│       ├── fm-adapter/               # FileSystemAdapter trait、DeviceManager、连接池、能力门控工具
│       ├── fm-adapter-local/         # 本地 FS、symlink/chmod/chown、xattr（cfg macOS）
│       ├── fm-adapter-smb/           # SMB2/3（libsmb2 C-FFI 动态库封装）
│       ├── fm-adapter-ssh/           # SSH/SFTP（russh + russh-sftp，含 exec/symlink/chmod/chown）
│       ├── fm-adapter-webdav/        # WebDAV（reqwest + quick-xml，流式上传下载）
│       ├── fm-adapter-android/       # 纯 Rust ADB TCP:5037 sync/shell/track-devices + adb CLI 管理
│       ├── fm-adapter-ohos/          # hdc CLI + libusb_shared.dylib 解析与输出解析
│       ├── fm-adapter-ios/           # libimobiledevice AFC C-FFI（替代 native/iosafc N-API）
│       ├── fm-transfer/              # FileOperationManager 异步队列、背压 StreamTransfer、速率/ETA、撤销栈
│       ├── fm-archive/               # ZIP(::) 中央目录懒浏览、流式创建 + 7zz CLI 封装（7z/RAR）
│       ├── fm-search/                # grep-searcher/ignore 内嵌库 + 远端 grep 回退、重复文件、Squarify 空间分析、校验和
│       ├── fm-text/                  # TextFilter DSL、LogAnalysis 过滤与方案序列化、mmap 视口读行、similar Diff
│       ├── fm-hex/                   # Hex 分页窗口缓存、EditJournal（Undo/Redo）、字节搜索、Inspector 解码
│       ├── fm-compare/               # 目录对比状态机（≤2s mtime 容差）+ 跨设备流式内容校验
│       ├── fm-mobile/                # APK ARSC/Manifest 解析、APK/HAP 安装、移动设备截屏/实时日志采集
│       ├── fm-watch/                 # notify（FSEvents/Win/Linux）+ 焦点感知远程轮询 + Git 只读状态
│       ├── fm-storage/               # SQLite (rusqlite WAL) 配置/设备/收藏/颜色标签 + Electron 旧版配置迁移器
│       └── fm-ffi/                   # UniFFI 唯一导出门面 crate（生成 Swift / 未来 Kotlin / C# 绑定）
├── apps/
│   └── macos/                        # Xcode 26 工程 + SPM 本地模块
│       ├── Fileman.xcodeproj
│       ├── FilemanApp/               # App 入口、AppDelegate、菜单栏、多窗口与独立 FileInfoWindow 协调
│       ├── Packages/
│       │   ├── FilemanCoreFFI/       # UniFFI 生成的 Swift 绑定 + Rust XCFramework + MockFilemanCore 开关
│       │   ├── FilemanHost/          # HostBridge 实现：Keychain/Pasteboard/Workspace/DiskArb/ImageIO/QL/Spotlight
│       │   └── FilemanUI/            # AppKit 核心视图 + SwiftUI 弹窗/工具/MPVKit 播放 UI
│       └── Resources/                # 捆绑工具 (adb/hdc/7zz/ffmpeg/libimobiledevice) + Localizable.xcstrings
└── scripts/
    ├── build-xcframework.sh          # dev（arm64 单架构快编） / release（arm64+x86_64 Universal）
    ├── migrate-locales.mjs           # 将现 shared/locales/{zh-CN,en-US}.ts 转为 Localizable.xcstrings
    ├── fetch-tools.sh                # 复用根 scripts/ 拉取并校验 adb / hdc / 7zz / ffmpeg / dylib 链
    └── bundle-macos-dmg.sh           # 递归签名 + Hardened Runtime + Apple Notarization + DMG
```

---

## 三、完整技术替换矩阵（逐项对应现 Electron 工程）

| 能力域 | 现 Electron 方案 / 依赖 | 方案 B 目标选型 | 归属层 | 核心收益与注意点 |
|---|---|---|---|---|
| **跨层通信** | Electron IPC（100+ 通道） | **`uniffi` 0.28+** | `fm-ffi` ↔ `FilemanCoreFFI` | 强类型 `async fn` → Swift `async throws`，消除 `reactive Proxy` 克隆等 IPC 坑 |
| **异步并发** | Node.js Event Loop | **`tokio` (multi-thread)** | Rust Core | `CancellationToken` 结构化取消、全局并发限流、真多线程并行 |
| **SSH / SFTP** | `ssh2` | **`russh` + `russh-sftp`** | `fm-adapter-ssh` | 纯 Rust 异步，免 OpenSSL/libssh2 交叉编译；完整支持流式、exec、symlink、chmod/chown |
| **SMB2 / 3** | `@marsaud/smb2` | **`libsmb2`（C-FFI 动态库）** | `fm-adapter-smb` | 成熟稳定、LGPL-2.1 动态链接无 Samba GPL 污染，支持异步流式读写 |
| **WebDAV** | `webdav` | **`reqwest` + `quick-xml`** | `fm-adapter-webdav` | 纯 Rust 流式传输，可控性高（约 400 行） |
| **Android (ADB)** | `@devicefarmer/adbkit` | **自研纯 Rust ADB TCP:5037 客户端** + 捆绑 `adb` | `fm-adapter-android` | sync/shell/track-devices 协议简洁可控；`adb` 二进制用于按用户请求拉起服务，安装通过 Rust 客户端向指定序列号发送 sync 与 shell 请求 |
| **OHOS (HDC)** | `hdcRunner.ts` | **`tokio::process` 封装捆绑 `hdc` + `libusb_shared.dylib`** | `fm-adapter-ohos` | 沿用现有 `ToolPathResolver` 探测优先级（Bundled → `$PATH` → Brew → SDK） |
| **iOS (AFC)** | `native/iosafc/iosafc.cpp`（N-API） | **`libimobiledevice` C-FFI** | `fm-adapter-ios` | 移除 Node N-API 胶水层，直接复用 dylib 链（Phase 0 同步评估纯 Rust `idevice` crate） |
| **内容搜索 (Grep)** | 捆绑 `rg` 二进制 + 流式扫描 | **`grep-searcher` + `ignore`**（ripgrep 官方库） | `fm-search` | **不再需要捆绑 `rg` 二进制**，进程内 SIMD 并行搜索；SSH/ADB/OHOS 保留远端 exec grep |
| **ZIP / 7z / RAR** | `fflate` + `7zz` CLI | **`rc-zip` / `zip`（懒读）+ 捆绑 `7zz`** | `fm-archive` | 完整保留 `zipPath::innerPath` 无全量解压浏览与单文件预览 |
| **文本 Diff** | Monaco DiffEditor | **`similar` crate** | `fm-text` | Patience/Myers/Histogram 算法，输出结构化 Hunk + 字符级内联 Span |
| **目录监听** | `WatchService.ts` | **`notify` crate** | `fm-watch` | 跨平台自动映射 macOS FSEvents；远程目录保留焦点感知轮询 |
| **哈希与重复文件** | Node `crypto` | **`blake3` + `sha2` + `md-5` + `crc32fast`** | `fm-search` | `blake3` SIMD 极速预筛选；对外校验弹窗保留 `md5` / `sha1` / `sha256` |
| **Git 状态 / 编码 / 拼音** | `git` CLI / `pinyin-pro` | **`gix`**（或异步 `git`）+ **`encoding_rs`** + **`pinyin`** | `fm-watch` / `fm-text` / `fm-model` | 自动识别 GBK/Shift-JIS/UTF-16；拼音首字母/全拼匹配毫秒级完成 |
| **本地持久化** | `electron-store` JSON | **`rusqlite` (WAL 模式)** | `fm-storage` | 原子事务，支持颜色标签毫秒级检索；替代全量遍历 JSON 数组 |
| **系统宿主能力** | `osascript` JXA / `safeStorage` / `VolumeScanner` 轮询 | `NSPasteboard` / `NSWorkspace` / `Keychain` / `DiskArbitration` / `NSMetadataQuery` | `FilemanHost` | 彻底清零 JXA 黑魔法、4s 轮询与 Electron 剪贴板缺陷 |
| **图片解码/缩略图/编辑** | `sips` + `sharp` + `exifr` + SVG Overlay | `ImageIO` + `CoreImage` + `QLThumbnailGenerator` + `CALayer` | `FilemanHost` / `FilemanUI` | 硬件加速解码 HEIC/RAW、EXIF 读取、裁剪压缩与矢量标注，零子进程开销 |
| **PDF 预览** | `pdfjs-dist` v5 + 手动 polyfill | **`PDFKit`（`PDFView`）** | `FilemanUI` | 零第三方依赖、内存极低、原生搜索与缩放 |
| **代码/文本/日志预览** | `monaco-editor@0.44`（inline worker） | **`CodeEditTextView` + `SwiftTreeSitter`** | `FilemanUI` | CoreText 渲染，配合 Rust `mmap` 视口读行，告别 Electron worker 坑 |
| **视频播放** | HTML5 `<video>` | **内置 `MPVKit`（`libmpv` + `CAMetalLayer`）** | `FilemanUI` | 硬件解码全格式（MP4/MOV/HEVC/ProRes/MKV/WebM/FLV/AV1） |
| **视频转码 / 元信息** | `ffmpeg-static` + `mediainfo.js` | 内置独立 `ffmpeg`，`ffprobe` 仅用于开发机检查 | `fm-transfer` / `fm-mobile` | 保持 H.264/AAC/faststart MP4 转换队列与多媒体元数据归一化输出 |
| **Hex 预览与编辑** | Vue DOM 虚拟滚动 | 自定义 `NSView` + `CoreText`（数据由 `fm-hex` 提供） | `FilemanUI` + `fm-hex` | 120Hz 字节级选区联动、64KB 分页窗口缓存 |
| **国际化** | `vue-i18n` | **`Localizable.xcstrings`** | `Resources` | 一次性脚本转换现有 `zh-CN.ts` / `en-US.ts` |

---

### APK 双击决策表

| 来源 | 双击行为 | 可用命令 |
| --- | --- | --- |
| 本机，有已授权的在线 Android 设备 | 请求当前 ADB 设备列表，显示安装确认窗口 | 安装、浏览安装包、解压、显示简介 |
| 本机，没有已授权的在线设备 | 按 ZIP 只读浏览 | 浏览安装包、解压、显示简介 |
| Android 共享存储 | 显示安装确认窗口，固定目标为来源设备 | 安装到本机，禁止跨手机安装 |
| WebDAV、SFTP、SMB、iOS、HarmonyOS | 暂存只读副本，打开 ZIP 目录，返回上级时回到来源目录 | 受远端预览 256 MiB 限额约束 |
| 归档内部的 APK | 沿用归档预览 | 禁止安装与嵌套浏览 |

双击和菜单共用 [安装确认窗口](../apps/macos/Packages/FilemanUI/Sources/FilemanUI/PackageInstall.swift)，只有点击「安装」才提交任务。所选序列号和服务端口随任务固定。每个条目开始前重新核对授权，绝不改投另一台设备。本机文件逐块推送，手机文件在设备内复制到随机路径。两条路径共用 `pm install -r -t`，保留已安装应用的数据，允许 testOnly，不启用降级或权限预授予。安装阶段等待设备返回，避免取消时误报最终状态。清理失败会记录临时路径，断线时无法保证设备端清理成功。重试仅重新提交失败和未执行项。

### HAP 双击与安装

本机普通 HAP 双击时查询 hdc 设备，在线时打开确认窗口，离线时浏览 ZIP。右键可直接选择浏览、解压或打开安装窗口重新检测。来自鸿蒙设备的包固定安装到来源设备。其他远端只读预览。归档内部不能安装或嵌套浏览。APK 和 HAP 混选时不允许安装。

[安装队列](../core/crates/fm-ffi/src/install.rs)复用逐项状态、取消和重试。鸿蒙适配器分别通过 hdc 和 bm 安装本机包和设备端包，安装前复核连接键。系统请求发出后等待结果，取消仅停止后续条目。详见[隔离验收范围](local-preview.md#鸿蒙安装队列)。

## 四、打包、签名、合规与老用户数据迁移

### 4.1 打包与 Hardened Runtime 签名（非沙盒）
- **产物形态**：`Fileman-<version>-universal.dmg`（支持 `arm64 + x86_64`）。
- **外部二进制与动态库清单**：`adb`、`hdc` + `libusb_shared.dylib`、`7zz`、`ffmpeg`/`ffprobe`、`libimobiledevice` dylib 链、`libsmb2.dylib`、`MPVKit`（`libmpv` 及依赖 dylib）。
- **签名铁律**：
  1. 对 `Contents/Frameworks/` 与 `Contents/Resources/` 下所有 `.dylib`、`.framework` 与可执行 CLI **从内向外递归执行** `codesign --force --options runtime --timestamp --sign "Developer ID Application: ..."`。
  2. 统一修正 `@rpath` / `install_name_tool`，确保 GUI 启动（无用户 `$PATH`）和移动设备连接时 100% 寻址到包内副本。
  3. 仅对确实需要动态 JIT/未验证库的二进制授予最小 Entitlements，完成后提交 `xcrun notarytool` 公证并 `stapler staple`。

### 4.2 开源许可合规
- `libsmb2`（LGPL-2.1）、`libimobiledevice`（LGPL-2.1）、`libmpv` / `ffmpeg`（LGPL/GPL 取决于编译开关）：如用于闭源商业分发，必须采用**动态库链接（`.dylib` / `.framework`）**方式并确认 `ffmpeg`/`libmpv` 编译为 LGPL 配置（禁用 `--enable-gpl` 专有组件），保留许可声明与可替换动态库结构。

### 4.3 Electron 旧版配置迁移（`migrate_electron_config`）
- 旧版数据位置：`~/Library/Application Support/fileman-electron/`（`electron-store` JSON + Chromium `safeStorage` 加密字段）。
- **迁移策略**：
  1. Native 版首次启动检测到旧目录且 SQLite 为空时，展示原生迁移向导提示。
  2. 无损导入：设备清单（不含密文）、收藏夹、颜色标签、最近路径、界面偏好设置、日志着色方案。
  3. 敏感凭据：旧 `safeStorage` 密文带 Chromium `v10` 前缀，**不在 Rust 中强行解密**；迁移后将对应设备标记为 `AuthRequired`，用户首次连接时引导重输密码并直接存入 macOS **原生 Keychain**。
