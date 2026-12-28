# Fileman Native · macOS 26 本地开发预览

本工程在 `native-app/` 内独立构建。默认运行真实文件系统，操作会修改磁盘文件。原型演示需要显式传入 `--mock`。双架构安装包内的应用名为 `Fileman Native.app`，可以与现有 Electron 版本并存。

## 构建、运行与验证

需要 macOS 26、Xcode 26、Rust 稳定版、CMake、nasm、pkg-config、Homebrew 的 libimobiledevice 1.3、Node 24 和能解析 SwiftPM / Cargo 依赖的环境。首次构建请从仓库根目录运行以下命令。脚本会校验并编译 libsmb2 7.0.0 双架构动态库，下载并校验 7-Zip 26.02 和 ripgrep 15.2.0 双架构工具，从固定源码编译独立的双架构 FFmpeg 9.0.2 和 x264，从仓库图标生成 icns，先生成 UniFFI 绑定和 XCFramework，再调用 Xcode。

```bash
cd native-app
./scripts/build-macos.sh --dev
open -n apps/macos/DerivedData/Build/Products/Debug/Fileman.app --args --path "$HOME"
./scripts/build-macos.sh --test
./scripts/verify-macos-devices.sh --debug
rustup target add aarch64-apple-darwin x86_64-apple-darwin
./scripts/package-macos.sh
```

- `--test` 校验词条，运行 Rust 工作区和 Swift Testing 集成测试，构建 Debug，再执行 `--verify-local`。应用以禁止激活模式在独立临时目录中创建窗口和文件，验证双栏列表、网格、文件复制、名称筛选、目录监听、导航、标签、分栏、会话恢复、重命名与撤销、ZIP 和加密 7z 的创建、只读浏览、文件承诺、解压、校验和、查重和内容搜索。Swift 的废纸篓测试使用隔离的测试宿主。
- `verify-macos-devices.sh` 使用 uv 在构建目录隔离安装 Python 测试依赖 asyncssh，只访问本机临时服务。默认覆盖 SFTP、WebDAV、ADB 服务、测试用 hdc 与 AFC 动态库替身。在安装 Homebrew Samba 的机器上可先设置 `export FILEMAN_TEST_SMBD="$(brew --prefix samba)/sbin/samba-dot-org-smbd"` 增加 SMB 回环测试。设备测试须在对应架构的构建之后运行，可用 `FILEMAN_LARGE_TRANSFER=1 ./scripts/verify-macos-devices.sh --release` 复现 1 GiB 双向传输。打包后将参数换成 `--dmg` 可验证只读挂载的镜像，同时设置 `FILEMAN_BENCH_WINDOW=1` 可额外测量 10 万文件目录的打开耗时。
- `--release` 生成双架构应用，校验签名、架构并执行上述窗口验证。`package-macos.sh` 还会只读挂载镜像，验证包内签名和运行结果，然后输出 `apps/macos/build/Fileman-Native-*-local-universal.dmg`。构建变体共享生成目录，应顺序执行。当前只有本地 ad-hoc 签名，尚未进行 Developer ID 签名和公证。此预览包启用 Hardened Runtime，并针对无团队标识的临时签名使用 `disable-library-validation`。此例外只用于本地测试。
- 在「设置」的外观区点击样图，或按 ⌘K 搜索主题名称。系统模式保留 macOS 的外观和文件图标。自选主题使用 `FilemanUI/Themes` 中的图标，仅三套二次元主题显示场景插画。文件缩略图、视频、图片及颜色标签保留原色。
- 默认启动时左栏打开个人目录，右栏优先打开下载目录。`--path` 将两栏都指向指定目录。可在设置中选择恢复上次窗口的本地标签页和分栏。收藏和标签存放在 `~/Library/Application Support/com.fileman.native/`，不会迁移或覆盖 Electron 配置。
- 已接入列表、网格、分栏视图、[图片和视频缩略图](docs/local-preview.md#手机缩略图)、隐藏文件、QuickJump、目录监听、Finder 文件 URL 粘贴与拖放、跨栏复制及移动、新建、行内与批量改名、废纸篓与永久删除、符号链接、权限、收藏和标签、独立简介窗口、Quick Look 与本地媒体播放。任务列表支持暂停队列、取消任务和重试未完成项。撤销覆盖重命名、同卷移动和移至废纸篓。复制、新建和永久删除不可撤销。批量任务中断后，已提交的项会保留。
- 本机 HAP 支持批量安装到选定的鸿蒙设备。设备上的包只能装到来源设备。未连接手机时双击本机 HAP 可浏览包内文件。详见[鸿蒙安装队列](docs/local-preview.md#鸿蒙安装队列)。
- 选中本机 APK 后选择「显示简介」可查看包名、应用名、版本、Android API 等级和可解析的图标。已授权的 Android 手机在线时，双击本机 APK 可选设备并确认安装，右键「浏览安装包」仍可只读浏览。没有可用手机时双击直接浏览。Android 共享存储内的 APK 只能装到来源手机。确认安装会替换同包名应用并保留数据。安装功能已通过隔离测试，仍待真机验证。[安装包验收记录](docs/local-preview.md#安装包简介)
- 双击本机图片或选择「查看与编辑图片」，在新标签页中浏览同目录或选中的图片。空格仍打开快速查看。使用拖动平移、捏合缩放、旋转、按比例裁剪，或点笔尖添加箭头、矩形、椭圆、画笔和文字。选择工具支持框选、移动和拖动控制点缩放。⌘Z 撤销，⇧⌘Z 重做，⌘S 查看预计尺寸和大小并保存。
- 选中一张或多张本机图片，选择「转换图片…」。支持 JPEG、PNG、WebP、HEIC 和最长边限制。默认另存副本，重复名称自动编号。同格式替换需二次确认并在原目录保留 `.bak` 备份。仅导出首帧，元数据不保留。详见[图片编辑与转换](docs/local-preview.md#图片编辑与转换)。
- 选中一个或多个本机视频，右键选择「视频转换…」。默认在同目录生成 MP4 副本，可改画质、最长边、文件名后缀和保存目录。重名自动编号。在任务面板展开结果可定位副本，取消会保留已完成项。[支持范围与验证](docs/local-preview.md#视频转换)
- 列表可从文件名右侧空白或末行下方开始框选，按住 ⌘ 可追加，Esc 取消。图标、文件名和元数据列保留文件拖放。拖动标签可排序或移到其他窗口，右键可查看当前栏的浏览历史或将标签移到新窗口。拖动时其他窗口的单标签栏会临时显示。源窗口至少保留一个标签。
- 可以把本机文件拖到侧栏收藏目录、已挂载卷、已连接的设备和路径栏的上级目录。跨设备拖入使用复制。侧栏响应卷的挂载、卸载和改名，已知只读卷会禁用写入。本机 ZIP、7z、RAR 内的项目及已连接设备的文件或目录支持通过 AppKit 文件承诺拖出，接收方指定落点后才开始写入。列表和网格也接受外部文件承诺投递到本机可写目录。真实 Finder 拖放仍待实机验证。
- 在本地 Git 工作区，列表、网格和分栏均显示 M、A、U、D、R、C 等状态，底部路径栏显示当前分支及领先、落后数。⌘⇧P、⌘K 或 ⌘P 打开命令面板。输入命令、收藏名或本机绝对路径，用方向键和回车执行，Esc 关闭。[功能与限制](docs/local-preview.md#git-和命令面板)
- 双击 .log、.logcat 或选中文本按空格，打开[只读日志分析](docs/local-preview.md#日志分析)。其他文件可用「文件 → 文本分析」查看原始行。输入 `level(error,warn)`、`co(timeout) and not co(debug)` 或 `lines(1-100)`。可切换上下文和反选、收藏表达式、编辑级别词表及着色方案。选择「结果」可复制或导出带原始行号的内容，导出需要新文件名。
- 选中两个文件或两个文件夹，也可在左右栏各选一个，按 ⇧⌘D 打开「对比」。水平分栏改为 ⌥⇧⌘D。同栏按先选的项目在左侧，双栏保持左右顺序。单击整行选择，双击展开子目录或进入文件对比。F7 与 ⇧F7 跳到下一处与上一处差异。「扫描全部」递归读取，「验证内容」用 SHA-256 流式核对选中、可见或全部已扫描的成对文件。大小和时间相近只表示元数据相同。
- 将一个本机对象拖到对比页顶部左侧或右侧可更换来源。支持组合筛选名称、扩展名、大小与日期，保存为预设。「文件 → 最近对比」可重新读取最近 12 组来源，允许清空或停用本机记录。
- 对比页可向另一侧复制。请先核对确认框中的方向、目录和冲突数。文件夹会包含隐藏文件，启用筛选时不能复制整个目录。同名冲突可跳过或保留两者，本机同名普通文件另可明确选择替换。替换不可撤销。设备连接、大小写与超大文件的限制见[对比验收记录](docs/local-preview.md#文件和目录对比)。
- 文本对比默认只读。可把选中的差异块应用到本机文件的草稿，继续编辑、撤销或重做，保存时自动备份。可切换并排和内联、自动换行、显示空白、忽略尾随空白、差异上下文、查找、忽略大小写和左右独立编码。图片支持并排、滑动、叠加和像素差异，可滚轮缩放、拖动、调节容差、校准偏移、旋转、翻转和查看 EXIF。校准不会改写图片。扩展名与语言规则由 `node scripts/migrate-file-kinds.mjs` 从仓库的 `shared/fileKinds.ts` 生成。
- 选中一个普通文件，在「文件」或右键菜单选择「计算校验和…」，默认使用 SHA-256，也可切换 SHA-1、MD5，查看已读字节、复制结果、取消或重新计算。同一栏选两个文件，或左右栏各选一个不同文件后，选择「校验和对比…」。支持本机、SFTP、WebDAV、SMB、Android 和鸿蒙，排除 iOS、归档内项目和符号链接。远端文件会完整读取，鸿蒙需本机暂存空间。
- 右键单个文件夹、文件栏空白处或已连接的侧栏路径，选「分析空间…」。色块按逻辑大小分配面积，点击目录可在新标签页下钻，点击文件可定位原件。目录树包含隐藏文件，跳过符号链接。硬链接会按目录项分别统计，结果不能直接等同于实际可释放的磁盘空间。
- 双击 .bin、.iso、.dylib、.so、.exe、.dat、.o、.a、.class、.wasm 或按空格进入只读 Hex 预览。输入十六进制偏移量跳转，点字节查看数值并复制。每次按需读取 256 KiB，最多保留 4 块。远端大偏移可能较慢，鸿蒙暂存文件超过 32 MiB 时拒绝读取。
- CSV、TSV 预览会识别逗号、分号、制表符和竖线。点击表头依次升序、降序、取消排序。JSON 支持树、源码、路径查询（如 $.items[*].name）、复制 TypeScript 类型和格式化预览。格式化后需单独确认才能写回可写的本地原件。远端和归档只能预览和复制。
- 按 ⇧⌘F 或在文件栏右键选择「在此搜索内容…」。单选文件夹时搜索该目录，否则搜索当前目录。输入文本后回车，可开启正则、区分大小写，并用逗号或空格分隔路径规则，如包含 `*.ts,*.swift`、排除 `*.spec.ts`。点击命中行查看上下文，点文件夹按钮定位原文件。搜索标签内按 ⌘K 选择「重新执行搜索」。
- 本机优先使用内置 ripgrep，再查找 PATH 和 Homebrew 常用目录中的 rg。没有可用程序时和在远端时，按文件流式读取，跳过首 8 KiB 有空字节或大于 5 MiB 的文件。每行返回首个匹配位置，最多显示 10,000 行。iOS 和归档内不提供内容搜索。
- 右键单个目录或文件栏空白处，选择「查找重复文件…」。扫描范围是当前设备下的该目录和子目录，包含隐藏文件，跳过空文件与符号链接。支持本机、WebDAV、SMB、SFTP、Android 和鸿蒙。可折叠分组、定位文件、取消和重新扫描。结果保留在临时标签页内，退出后不会自动恢复。
- 「勾选旧副本」为每组保留修改时间最新的一份，时间相同时按路径排序。可手动更换要保留的文件。确认前请检查路径。清理任务在执行前重新计算双方的 SHA-256，文件变化或连接失效会停止任务。已完成的操作不会自动回滚。本机移到废纸篓后可撤销，远端删除是永久性的。硬链接和共享存储块会使实际释放量少于预计值。
- 选择同一目录下的文件或文件夹后使用「压缩…」，可创建 ZIP 或 7z。留空密码即可创建普通包。填写密码后，7z 还会加密文件名，支持中文口令。ZIP 采用 AES-256 加密文件内容，文件名仍可见，口令限 99 个可打印 ASCII 字符。
- 双击 ZIP、7z 或 RAR 在当前栏只读浏览，按空格预览所选文件，上限 256 MiB。对包本身使用「解压到新文件夹」将内容写到同目录，同名目标会保留原内容并报告冲突。已解锁归档的口令只在本次进程内缓存，退出时清除。RAR 仅支持读取，未覆盖所有版本和分卷。暂不支持嵌套浏览，压缩和解压拒绝符号链接。
- 在「文件 → 管理设备…」或 ⇧⌘K 添加 SFTP、SMB、WebDAV、Android、HarmonyOS 和 iOS。保存时会先连接并列出根目录。下一次启动后，从侧栏选择设备即可重连。连接使用独立的 SQLite 数据库，密码和私钥口令通过 macOS 钥匙串存取。
- SMB 支持 SMB2/3。连接 `smb://nas.local/media/Photos` 时，主机填 `nas.local`，端口填 `445`，共享名填 `media`，根目录填 `/Photos`。使用账号时请填写用户名和密码，可另填域。访问访客共享请将三项全部留空。使用账号时要求服务器支持消息签名。暂未实现共享自动枚举和中断续传。
- SFTP 请先读取主机指纹，向服务器管理员核对后再确认。可使用密码或本机私钥。WebDAV 网址需指向共享目录，带账号时请使用 HTTPS。Android 需要手机已授权 USB 调试。「扫描已连接的设备」查询本机已运行的 ADB 服务。「启动 ADB 并扫描」会显式启动本机 5037 端口服务。默认根目录为 `/sdcard`，同步协议 v1 仅处理小于 4 GiB 的文件。
- 普通文件栏向手机发送或从手机接收时，[同名询问](docs/local-preview.md#手机传输同名处理)可取消、跳过或自动改名保留两份。普通文件还可确认替换。选择对本次传输的所有同名项生效，替换不可撤销。
- 启动后侧栏约每 4 秒检查一次 iOS 和本机 ADB 服务已识别的 USB 设备，不写入已保存连接。Android 请先在手机允许 USB 调试。首次连接 iPhone 或 iPad 时，解锁手机，选中侧栏的待配对设备并点「配对」，在手机上确认信任。配对后可直接从侧栏打开，也可保存连接。
- iOS 从 AFC 媒体沙盒根目录打开。DCIM、PhotoData、Photos 和 iTunes_Control 按只读处理。其他目录的实际写入权限由系统决定。撤销信任后需重新配对。本版 iOS 库仅包含 arm64，尚未在真实手机上验证。构建脚本从本地 Homebrew 自动整理依赖和许可证，若同时提供两套匹配版本的前缀，可用 FILEMAN_IOS_PREFIXES 指定，路径以冒号分隔。
- HarmonyOS 需打开 USB 调试并在手机上允许连接。点击「扫描已连接的设备」，选择 hdc 目标并确认根目录。默认路径为 `/storage/media/100/local/files`，可按系统版本修改。写入限于 `/storage` 或 `/data/local/tmp` 下允许写入的子项。传输会在 Mac 上临时保存一份文件，需要预留磁盘空间。已用模拟客户端验证，真机兼容性待测。
- 打包工具优先使用仓库根目录 build/tools 中的 adb 和 hdc 目录。也可从 Android SDK 的 platform-tools 和 DevEco Studio 的 OpenHarmony SDK 取用，hdc 目录可通过 FILEMAN_HDC_DIR 指定。本版 ADB 为双架构。包内 hdc 和 libusb 只有 arm64，Intel Mac 依赖本地 DevEco Studio 提供兼容工具。
- 设备目录支持新建、改名、永久删除、过滤、空格预览和双栏传输。远端预览会先下载到临时目录，单文件上限 256 MiB。跨设备移动会先校验内容，成功后才会把本机原件移到废纸篓或永久删除远端原件。远端删除没有废纸篓或撤销。请先用非重要数据试用。
- [本地验收记录](docs/local-preview.md) 给出了真实目录、打包和回归测试的证据与边界。[路线图](docs/04-roadmap.md) 中的跨设备、高级对比、特殊文本编码、效率工具、配置迁移和正式发布仍有缺口。原始 [Core 探针](docs/phase0-reports/core-poc.md) 及下方原型报告仅对应当时的测试环境。

## 工程结构

- Xcode 26 工程 [`apps/macos/Fileman.xcodeproj`](apps/macos/Fileman.xcodeproj) + 4 层 SPM 模块
  - `FilemanApp`（[`FilemanApp/`](apps/macos/FilemanApp)）：AppKit 入口、标准菜单、设置窗口、`⌘,` 入口
  - `FilemanCoreFFI`（[`Packages/FilemanCoreFFI`](apps/macos/Packages/FilemanCoreFFI)）：`FilemanCoreClient` 协议、领域模型、`LiveFilemanCore`、UniFFI 绑定与独立 Mock 夹具
  - `FilemanHost`（[`Packages/FilemanHost`](apps/macos/Packages/FilemanHost)）：`HostBridge`（Keychain / 工具探测 / 废纸篓 / 焦点）、`NSWorkspace` / `QLThumbnailGenerator` 图标与缩略图、剪贴板
  - `FilemanUI`（[`Packages/FilemanUI`](apps/macos/Packages/FilemanUI)）：主窗口三段式 AppKit 界面、SwiftUI Inspector、QuickJump、MPVKit 播放 POC、CodeEditTextView 50MB 日志 POC
- 统一词条目录 [`Resources/Localizable.xcstrings`](apps/macos/Resources/Localizable.xcstrings)：由 [`scripts/migrate-locales.mjs`](scripts/migrate-locales.mjs) 从现有 `shared/locales/{zh-CN,en-US}.ts` 生成。
- Phase 0 截图矩阵：[`docs/phase0-screenshots/`](docs/phase0-screenshots)（14 张，真实运行窗口截屏）
- Phase 0 自检报告：[`docs/phase0-reports/visual-qa.md`](docs/phase0-reports/visual-qa.md)
- 性能与 POC 原始证据：[`docs/phase0-reports/metrics.txt`](docs/phase0-reports/metrics.txt)、[`mpvkit-evidence.txt`](docs/phase0-reports/mpvkit-evidence.txt)

> `CodeEditTextView 0.9.1` 自带 SwiftLint prebuild 插件；在 Xcode 命令行/无交互环境下该插件会因 `Output` 目录校验返回失败。设置
> `DISABLE_SWIFTLINT=1`（插件内置开关）并跳过包插件校验即可；也可直接用 Xcode 打开 `Fileman.xcodeproj` 并选择信任插件。
>
> 工程由 `project.yml` 经 XcodeGen 2.49 生成并已提交 `Fileman.xcodeproj` 与 `Package.resolved`；仅在增删 App target 文件/资源时需重新运行 `xcodegen generate --spec project.yml`。SPM 包内新增源码无需重生成工程。

首次构建会解析：`MPVKit 1.1.1`（LGPL，`libmpv` + FFmpeg + MoltenVK）、`CodeEditTextView 0.9.1` 及其依赖。

## 运行与 QA 参数

下方原型截图与压测命令均应附加 `--mock`（`LaunchConfiguration`，全部为 Phase 0 验证用途）：

| 参数 | 作用 |
|---|---|
| `--language zh-Hans\|en` | 语言（Live 切换亦可，见设置窗口） |
| `--appearance system\|light\|dark\|magic\|mech\|fox` | 依次为跟随系统（默认）、晴湾、深潮、星愿邮局、零号机库、月下稻荷。启动参数会保存选择。 |
| `--verify-themes` | 用模拟文件在同一窗口依次切换主题，检查标签、选中项、列表、网格和素材。可选环境变量 `FILEMAN_THEME_SHOTS` 指向空目录，仅截取测试窗口，需要系统允许截屏。 |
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

## Phase 0 历史原型结构

- **三段式 `NSSplitViewController`**（`MainSplitViewController`）：
  - 左：`.sourceList` `NSOutlineView`（收藏 / 位置 / 设备 / 标签；macOS 26 全高 Liquid Glass 侧边栏，底部**无**任何全局圆钮；`⌥⌘S` 折叠）
  - 中：`WorkspaceViewController`（[`TabStripView`](apps/macos/Packages/FilemanUI/Sources/FilemanUI/TabStripView.swift) + 嵌套双栏 [`DualPaneViewController`](apps/macos/Packages/FilemanUI/Sources/FilemanUI/DualPaneViewController.swift) / 媒体与日志覆盖层）
  - 右：`NSSplitViewItem(inspectorWithViewController:)` 原生 Inspector 任务抽屉（SwiftUI，`⌥⌘I` 或点击工具栏胶囊切换）
- **统一玻璃 `NSToolbar`**（`.unified`，`MainWindowController`）：系统 `.toggleSidebar` + `.sidebarTrackingSeparator`、后退/前进 `NSToolbarItemGroup`、列表/网格/分栏 `NSToolbarItemGroup`、`NSMenuToolbarItem` 排序菜单、双栏开关、`NSSearchToolbarItem`、`NSGlassEffectView` 任务环形进度胶囊（点击开关 Inspector）。
- **标签栏零冗余**：单标签隐藏；≥2 个标签或设置勾选「始终显示标签栏」时显示 28pt 原生风格标签条（选择/关闭/右键关闭其他与右侧/新建；标题条与 Inspector 动效由 AppKit 原生提供）。
- **单 Pane**：顶部零冗余工具条（仅 2pt 活跃强调线，失焦转中性灰）；底栏合并 `NSPathControl` 面包屑（点击祖先跳转，路径段全部来自 Core `pathSegments`）与精简等宽数字统计。
- **列表**：`NSTableView` view-based，列头排序回调 Core `sortEntries`，复用行视图、异步图标缓存与取消；10 万行数据一次性来自 `listDirectory`（无逐行 FFI）。
- **分栏视图**（⌘3）显示上级目录、当前目录及选中文件夹的内容。点击相邻列中的条目可切换到对应目录，左右方向键返回或进入。输入「双栏」可单独切换双窗格。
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
