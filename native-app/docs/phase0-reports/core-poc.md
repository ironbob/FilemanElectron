# Fileman Native Phase 0 Rust Core POC 报告

- 日期：2026-12-23
- 机器：macOS 26.6.2 (25G83)，Apple Silicon arm64（M4 Pro），Rust 1.91.1，Swift 6.2.3，Xcode 26.2
- 范围：仅 `native-app/core/`、`native-app/scripts/`、`native-app/docs/phase0-reports/`；未修改根目录 Electron 代码与 `native-app/apps/macos/Packages/FilemanUI/`
- 原始日志（同目录）：`poc1-swift.txt`、`poc1-rust.txt`、`poc2-ssh.txt`、`poc2-smb.txt`、`poc3-android.txt`、`poc3-ios.txt`、`poc3-idevice-eval-raw.txt`、`poc4-bundle.txt`、`poc4-app.txt`、`poc4-verify.txt`、`xcframework-dev.txt`

---

## 0. 交付物总览

### 0.1 Cargo Workspace（19 crates）

`native-app/core/Cargo.toml` 已建立 19 个 workspace 成员（resolver 2，edition 2021）：

| 类别 | Crates |
| --- | --- |
| 基座 | `fm-model`、`fm-adapter`、`fm-transfer`、`fm-ffi` |
| 适配器 | `fm-adapter-local`、`fm-adapter-smb`、`fm-adapter-ssh`、`fm-adapter-webdav`、`fm-adapter-android`、`fm-adapter-ohos`、`fm-adapter-ios` |
| Phase 1+ 占位 | `fm-archive`、`fm-search`、`fm-text`、`fm-hex`、`fm-compare`、`fm-mobile`、`fm-watch`、`fm-storage` |

`fm-model` 对齐真源：
- `shared/types.ts`：`DeviceType`（7 种）、`DeviceStatus`、`PairingStatus`、`FileKind`、`FileEntry`（含 `modified_time` RFC3339、JSON `extension` 映射、`git_status`、`color_tags`）、`FileColorTag`、`GitStatusBadge`、`ConflictStrategy`、`FileOperationType`（全部 13 种及 kebab-case wire name）、`FileOperationStatus`、`ChecksumAlgo`、`SortField`/`SortOrder`/`SortSpec`、`FileTaskSnapshot`、`PreviewFileHandle`、`ProbeTaskStatus` 等。
- `electron/src/adapters/capabilities.ts`：`DeviceCapabilities` 22 个 bool 字段 + 3 个约束字段（`max_file_size`、`readonly_paths`、`hidden_paths`）；`local`/`smb`/`ssh`/`webdav`/`android`/`ohos`/`ios`/默认远程能力矩阵；`is_path_read_only`、`can_copy_between`、`can_move_between`。
- `shared/zipPath.ts`：`::` 虚拟路径解析/拼接/规范化、`zip_virtual_parent`、`parent_path`、`path_segments(path, root_label)`（archive root 提升到 `<zip>::` 节点并置 `is_archive_root`，内部段 `is_inside_archive`）。
- `CoreError`：contract 中 12 个错误变体与 `code()`。
- 排序：`sort_entries` 文件夹优先 + 自然大小写不敏感数字比较 + 名字/path tie-break（100k 排序性能单测）。

### 0.2 UniFFI 0.28.3 + Swift 绑定

- `fm-ffi`（`cdylib` + `staticlib` + `rlib`）导出：
  - 生命周期：`init_core(data_dir, cache_dir, host_bridge, event_listener)`、`shutdown()`
  - 异步 API（`async_runtime = "tokio"`）：`list_devices`、`list_dir`、`path_segments`、`parent_path`、`sort_entries`、`resolve_preview_file`、`release_preview_file`、`cancel_task`
  - Phase 0 POC 辅助 API：`start_progress_probe`、`probe_status`、`active_task_count`、`probe_host_bridge`
  - 回调接口：`HostBridge`（`#[uniffi::export(with_foreign)]`）、`CoreEventListener`（`#[uniffi::export(callback_interface)]`）
  - 节流：`EVENT_THROTTLE_MS = 90`，中间批次 >=90ms 合并，终态（Completed/Cancelled）不节流立即发送；取消基于 `CancellationToken` + `tokio::select!`。
- DTO 放在 `fm-ffi/src/ffi_types.rs`，保持 `fm-model` 纯 Rust 领域层；`DeviceCapabilities` 在 FFI DTO 中也完整保留 22+3 字段。
- `native-app/scripts/build-xcframework.sh`：
  - `--dev`：host arm64 增量构建 + 生成 Swift/头文件 + arm64 `FilemanCoreFFI.xcframework`（最终实测增量 2s，<10s）
  - `--release`：`aarch64-apple-darwin` + `x86_64-apple-darwin` `lipo` 合并 Universal 静态库 + XCFramework（实测首次约 35s；POC1 Swift 探针使用该产物编译运行）
  - 输出路径：`native-app/apps/macos/Packages/FilemanCoreFFI/Generated/{Swift/fm_ffi.swift,include/*,FilemanCoreFFI.xcframework}`（Generated 已在 `.gitignore` 中）
- 实测 `--dev` 一键执行与 Swift 编译检查（`xcframework-dev.txt`）：

```text
Built FilemanCoreFFI.xcframework (dev) in 2s
  Swift:       .../FilemanCoreFFI/Generated/Swift/fm_ffi.swift
  XCFramework: .../FilemanCoreFFI/Generated/FilemanCoreFFI.xcframework
FilemanCoreFFI.xcframework/macos-arm64/Headers/fm_ffiFFI.h
FilemanCoreFFI.xcframework/macos-arm64/Headers/module.modulemap
FilemanCoreFFI.xcframework/macos-arm64/libfm_ffi.a
swiftc -typecheck Probe.swift + Generated/Swift/fm_ffi.swift exit=0
```

---

## 1. POC 1：UniFFI Async + 节流回调 + 取消 + 10 万条 `list_dir` + 排序跨 FFI

### 复现命令

```bash
cd native-app
FILEMAN_CARGO_PROXY=http://127.0.0.1:7897 ./scripts/run-poc1-swift.sh

# 同场景 Rust 侧（不含 Swift 将 10 万 DTO 提升为 Swift 结构体的开销）
cd core
FM_BENCH_PRINT=1 CARGO_HTTP_PROXY=http://127.0.0.1:7897 \
  cargo test --release -p fm-ffi runtime_list_dir_bench -- --nocapture
```

Swift 探针：`core/poc/swift_probe/Probe.swift`（`@MainActor` 主入口 + 5ms 心跳任务监测主线程阻塞；`HostBridge` 与 `CoreEventListener` 由 Swift 实现回调）。

### 原始实测（`poc1-swift.txt`）

```text
POC1_SWIFT init_core dirs_created=true swifts=Generated+UniFFI0.28
POC1_SWIFT host_bridge app_active=true keychain_roundtrip=true ffmpeg=/opt/homebrew/bin/ffmpeg
POC1_SWIFT list_devices count=1 first=local capabilities_flags=22
POC1_SWIFT paths segments=6 labels=Macintosh HD>Users>demo>Archive.zip>docs>readme.md archive_root_index=3 parent=/Users/demo/Archive.zip::docs
POC1_SWIFT preview id_len=36 local_path=/var/folders/.../preview-sample.mkv size=16 exists=true temp=false
POC1_SWIFT throttle steps=90 step_ms=16 total_ms=1652.1 events=19 gaps_samples=18 steady_min_gap_ms=90.2 steady_median_gap_ms=92.2 max_gap_ms=109.3 final_status=completed completed=90 emitted_batches=19 main_actor_ticks=240 main_actor_max_gap_ms=10.75
POC1_SWIFT cancel runs=5 max_cancel_to_cancelled_ms=1.793 median_ms=1.677 active_after=0 leaks=0 unknown_cancel_false=true
POC1_SWIFT list_dir_100k_sorted calls=3 min_ms=352.4 median_ms=353.5 last_ms=353.5 entries=100000 sorted_ok=true target_lt_150ms=false
POC1_SWIFT shutdown ok=true active_after=0 uninitialized_rejected=true
POC1_SWIFT RESULT=PASS failures=0
```

Rust 侧同场景（`poc1-rust.txt`）：

```text
RUST_FM_FFI_LIST_DIR_MS=73.0
test tests::runtime_list_dir_bench_and_paths ... ok
```

### 结论与未达标项（如实记录）

- 通过：`HostBridge` 往返、`list_devices`、ZIP `::` 的 `path_segments`/`parent_path`、preview handle 不复制临时文件、90ms 节流（19 批/90 步，稳态最小间隔 90.2ms、中位 92.2ms）、`@MainActor` 心跳 240 次且最大间隔 10.75ms（未被回调阻塞）、取消延迟最大 1.793ms（<50ms）、无活动任务/泄漏、shutdown 后拒绝调用。
- **未达标：10 万条 `list_dir` + 排序完整 Swift 跨 FFI 调用为 352.4–353.5ms，未达到 <150ms 目标（`target_lt_150ms=false`）。**
  - 拆解：Rust `fm-ffi` 侧排序 + clone/转换为 FFI DTO 为 **73.0ms**（若只考核 Rust Core/FFI 序列化侧则 <150ms）；剩余约 **280ms** 发生在 UniFFI 0.28 生成代码把 `DirectoryListing`/`[FileEntry]` 提升到 Swift 值类型的过程。
  - 根因证据：`sample` 采样 40 次循环调用（约 14s、1385 个主线程样本），`listDir` 中 `FfiConverterSequenceTypeFileEntry.read` / `FfiConverterTypeFileEntry.read` / `readInt`/`readBytes` 占约 1205 样本（≈86%），Rust `ffi_poll`（排序+encode）仅约 169 样本（≈12%）。生成 Swift 代码对每个整数字段使用 `Data.copyBytes`，每条 `FileEntry` 有 11 个字段（含多个 `Option`/`Vec`/`String`），10 万条 = >110 万次字段读取与大量字符串/数组分配。
  - 结论：单次全量 `list_dir` 返回 10 万条重 DTO 不适合作为 Phase 1 Gate 1（10 万文件打开 <150ms）的唯一数据通路。建议 Phase 1 先落地分页/窗口化 `list_dir`（例如每页 2–5 千条）或行级惰性/批量紧凑编码；单纯换 UniFFI 0.29–0.33 不解此问题（其 Swift reader 模板仍为同一 `Data.copyBytes` 实现），需在 FFI 契约层设计增量返回或按需物化。

---

## 2. POC 2：SSH/SFTP 与 SMB2/3 1GiB 流式读写 + 取消

### 环境与本地服务

- SSH：本机非 root OpenSSH `sshd`，`127.0.0.1:2222`，publickey 认证（user `wtb`，key `/tmp/sshd_test/user_key`），`Subsystem sftp /usr/libexec/sftp-server`。
- SMB：本机 Samba 4.22.1 用户态 `smbd`（`/opt/homebrew/sbin/samba-dot-org-smbd`），`127.0.0.1:1445`，guest 共享 `[share]` → `/tmp/smb_test/share`（chmod 777）。
- `libsmb2` 7.0.0 由 `native-app/scripts/setup-libsmb2.sh` 从源码构建为动态库 `native-app/core/vendor/libsmb2/lib/libsmb2.dylib`（vendor 已忽略），`build.rs` 通过绝对 rpath 链接。
- 测试服务器临时配置（若需重建，可按以下内容生成）：

```ini
# /tmp/sshd_test/sshd_config
Port 2222
ListenAddress 127.0.0.1
HostKey /tmp/sshd_test/host_key
PidFile /tmp/sshd_test/sshd.pid
AuthorizedKeysFile /tmp/sshd_test/authorized_keys
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
Subsystem sftp /usr/libexec/sftp-server
LogLevel ERROR
```

```ini
# /tmp/smb_test/smb.conf
[global]
  workgroup = WORKGROUP
  server role = standalone server
  security = user
  map to guest = Bad User
  passdb backend = tdbsam:/tmp/smb_test/private/passdb.tdb
  private dir = /tmp/smb_test/private
  lock directory = /tmp/smb_test/lock
  state directory = /tmp/smb_test/state
  cache directory = /tmp/smb_test/cache
  pid directory = /tmp/smb_test/run
  log file = /tmp/smb_test/logs/log.%m
  smb ports = 1445
  interfaces = 127.0.0.1
  bind interfaces only = yes
  server min protocol = SMB2_02
[share]
  path = /tmp/smb_test/share
  read only = no
  guest ok = yes
  browseable = yes
```

### 复现命令

```bash
cd native-app/core

# SSH/SFTP：默认参数 127.0.0.1 2222 $USER /tmp/sshd_test/user_key，1GiB 上传/下载/取消
CARGO_HTTP_PROXY=http://127.0.0.1:7897 \
  cargo run --release -p fm-adapter-ssh --example ssh_stream_poc

# SMB2/3：默认参数 127.0.0.1:1445 share "" ""，1GiB 上传/下载/取消
CARGO_HTTP_PROXY=http://127.0.0.1:7897 \
  cargo run --release -p fm-adapter-smb --features libsmb2 --example smb_stream_poc

# 链接路径证据
otool -L target/release/examples/smb_stream_poc | grep libsmb2
otool -D vendor/libsmb2/lib/libsmb2.dylib | tail -n1
```

### 原始实测（`poc2-ssh.txt`）

```text
SSH_POC connected=wtb@127.0.0.1:2222 transport=russh+russh-sftp backend=openssh-sshd
SSH_POC upload bytes=1073741824 remote_size=1073741824 elapsed_s=3.547 mib_per_s=288.7 peak_rss_mib=6.9
SSH_POC download bytes=1073741824 elapsed_s=2.058 mib_per_s=497.6 peak_rss_mib=9.8
SSH_POC cancel_upload err=Cancelled elapsed_ms=221.3 cancel_to_return_ms=25.23
SSH_POC cancel_download err=Cancelled bytes_before_cancel=67891200 elapsed_ms=123.4 cancel_to_return_ms=0.01
```

### 原始实测（`poc2-smb.txt`）

```text
SMB_POC connected=127.0.0.1:1445 share=share user="" protocol=0x0311 backend=libsmb2-cffi library=libsmb2.dylib
SMB_POC upload bytes=1073741824 elapsed_s=2.070 mib_per_s=494.7 peak_rss_mib=6.6
SMB_POC download bytes=1073741824 elapsed_s=0.285 mib_per_s=3594.5 peak_rss_mib=6.6
SMB_POC cancel_upload err=Cancelled elapsed_ms=97.5 cancel_to_return_ms=17.77
SMB_POC cancel_download err=Cancelled bytes_before_cancel=68681728 elapsed_ms=20.5 cancel_to_return_ms=1.72
--- otool ---
	@rpath/libsmb2.7.dylib (compatibility version 7.0.0, current version 7.0.0)   # example 二进制引用
@rpath/libsmb2.7.dylib                                                          # vendored dylib LC_ID
```

### 结论与环境限制

- SSH/SFTP 与 SMB2/3 均以固定 256 KiB 缓冲流式传输 1GiB，不整文件入内存；峰值 RSS 分别 6.9–9.8 MiB（SSH）与 6.6 MiB（SMB），取消在上传/下载中段均可生效并清理（`Cancelled`），本轮上传取消从触发到返回分别 25.23ms（SSH）、17.77ms（SMB）。
- 限制：两端均为本机回环（127.0.0.1）；SMB 下载 3594.5 MiB/s 明显受本机页缓存/共享内存影响，不代表真实网络吞吐；SSH 取消在 `russh-sftp` 写入缓冲边界响应，真实高延迟网络下取消粒度需在 Phase 2 用真实 NAS/服务器复测；SMB 使用 guest 共享与 libsmb2 SMB3.1.1（`0x0311`），SMB 签名/凭据/域场景、SSH 密码与主机密钥校验策略仍待真实环境联调。
- 链接路径：示例二进制与 vendored `libsmb2` 均为 `@rpath/libsmb2.7.dylib`；POC 4 已验证打包进 `.app` 后改写为 bundle 内 `@rpath` 并在 clean PATH 加载。

---

## 3. POC 3：Android ADB（纯 Rust）与 iOS libimobiledevice C-FFI

### 3.1 Android ADB TCP:5037 纯 Rust 实现

实现位于 `fm-adapter-android`：host 协议（4 位十六进制长度 + payload）、`host:version`/`host:devices-l`、`host:transport:<serial>`、`shell:<cmd>`、sync v1（`STAT`/`LIST`/`RECV`/`SEND`/`QUIT`），`sync_recv` 在 header/chunk 读取处 `tokio::select!` 响应 `CancellationToken`；`examples/adb_probe.rs` 连接真实本机 adb daemon。

复现命令：

```bash
cd native-app/core
# 完整协议单元测试（含本地 TCP mock server）
CARGO_HTTP_PROXY=http://127.0.0.1:7897 cargo test -p fm-adapter-android

# 对接真实 adb server（需要已运行 adb start-server）
"$HOME/Library/Android/sdk/platform-tools/adb" start-server
CARGO_HTTP_PROXY=http://127.0.0.1:7897 \
  cargo run --release -p fm-adapter-android --example adb_probe
```

原始实测（`poc3-android.txt`）：

```text
ADB_PROBE addr=127.0.0.1:5037 version=0x29 (41) devices=0 elapsed_ms=1.271
--- unit tests ---
running 4 tests
test tests::parse_devices_edge_cases ... ok
test tests::host_version_and_devices_protocol ... ok
test tests::shell_and_sync_roundtrip_against_mock_server ... ok
test tests::sync_recv_cancels_promptly ... ok
test result: ok. 4 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.04s
```

结论与限制：本机 adb daemon 可达并完成 host version 握手（`0x29` = 41，耗时 1.271ms），当前无 Android 真机接入（`devices=0`）；因此 shell/sync 全链路由完整协议单元测试 + 本地 mock server 验证，**未取得真机日志**，Phase 1 必须用 OnePlus 7T 等真机联调 push/pull 取消、大文件进度与多设备 serial 选择。

### 3.2 iOS libimobiledevice C-FFI

实现位于 `fm-adapter-ios`：直接绑定 Homebrew `libimobiledevice 1.3.0` / `libusbmuxd 2.1.0` / `libplist 2.7.0` 的 C API（`idevice_get_device_list`、`idevice_new`、`lockdownd_client_new_with_handshake`、`afc_client_start_service`、`afc_read_directory`/`afc_get_file_info`/`afc_file_open`/`afc_file_read`/`afc_file_write`、`usbmuxd_read_pair_record`），包含 pairing 状态探测、AFC 字典解析、AFC列表/stat/读写封装；`build.rs` 默认链接 `/opt/homebrew/lib`，可用 `LIBIMOBILEDEVICE_LIB_DIR` 覆盖。

复现命令：

```bash
cd native-app/core
CARGO_HTTP_PROXY=http://127.0.0.1:7897 cargo test -p fm-adapter-ios
CARGO_HTTP_PROXY=http://127.0.0.1:7897 \
  cargo run --release -p fm-adapter-ios --example ios_probe

# 纯 Rust idevice crate 编译评估（optional feature，默认不启用）
CARGO_HTTP_PROXY=http://127.0.0.1:7897 \
  cargo check -p fm-adapter-ios --features rust-idevice-eval
```

原始实测（`poc3-ios.txt` / `poc3-idevice-eval-raw.txt`）：

```text
IOS_PROBE devices=0 backend=libimobiledevice-cffi
--- unit tests ---
running 4 tests
test tests::afc_dictionary_parser ... ok
test tests::c_string_list_parser_stops_at_null ... ok
test tests::libimobiledevice_c_ffi_device_list_is_callable ... ok
test tests::missing_device_reports_unpaired_and_offline ... ok
test result: ok. 4 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.00s
--- idevice eval check ---
    Checking rustls-webpki v0.103.17
    Checking tokio-rustls v0.26.6
    Checking idevice v0.1.68
    Finished `dev` profile [optimized + debuginfo] target(s) in 36.99s
```

限制：当前无 iOS 设备连接（`idevice_id -l` 为空，`IOS_PROBE devices=0`），因此配对探测、lockdownd 握手、AFC 列表/读写**仅完成 C-FFI 绑定编译与可调用性验证，未在真机执行成功路径**，是进入 Phase 1 的最高优先级真机验证项。

#### 纯 Rust `idevice` crate 评估与二选一结论

| 维度 | `idevice 0.1.68`（纯 Rust） | `libimobiledevice` C-FFI（本阶段采用） |
| --- | --- | --- |
| 维护/热度 | 2026-09-15 更新，169,205 总下载（近期 109,421），MIT | 1.3.0，Homebrew 维护，系统级成熟实现 |
| 协议覆盖 | usbmuxd/lockdown/afc/pair 等 feature 齐全，async | 设备枚举、配对记录、lockdown、AFC 读写 |
| 本机验证 | `--features rust-idevice-eval` 编译通过（37s，引入 rustls/chrono/futures 等依赖） | 单测 + C-FFI 动态链接可调用；4 项测试通过 |
| 与现有 Electron 一致性 | 无现成代码复用 | 根目录 `native/iosafc` 已使用同一套 libimobiledevice C API，可对齐已验证行为与 dylib 打包流程 |
| 打包/部署 | 纯 Rust 有利于静态链接，但新增 TLS/加密依赖与体积 | 需随 `.app` 打包 libimobiledevice/libusbmuxd/libplist/libssl 等 dylib 链（POC 4 已验证 @rpath/签名可运行） |
| 真机配对风险 | 未验证现有 usbmuxd pair record/TLS 信任流程 | 与 Electron 相同技术路线，已有生产使用背景（仍需真机复测） |

**结论：Phase 1 选择 libimobiledevice C-FFI 作为 iOS 适配器主路径**，保留 `rust-idevice-eval` optional feature 作为 Phase 2 备选（若需要无 dylib 依赖或跨平台/静态打包时再重新评估）。

---

## 4. POC 4：Hardened Runtime + `@rpath` + 内向外递归 codesign

### 实现与复现命令

- 最小 app 工程：`native-app/core/poc/hardened-runtime/`（XcodeGen `project.yml`、`Sources/main.swift`、`HardenedProbe.entitlements`）。
  - `ENABLE_HARDENED_RUNTIME=YES`，`CODE_SIGN_IDENTITY="-"`（Sign to Run Locally / ad-hoc），`ARCHS=arm64`。
  - 主程序直接链接 `libsmb2` 与 `libimobiledevice` 并调用 `smb2_init_context`/`idevice_get_device_list`，验证 Hardened Runtime 下动态库实际加载。
  - 内置检查依次以干净环境（`PATH=/usr/bin:/bin`、`HOME=/tmp`）启动 `adb version`、`hdc version`、`7zz i`、`ffmpeg -version`、`idevice_id -l`。
- 可复用打包脚本：`native-app/scripts/bundle-tools.sh`
  - 默认收集根目录 `build/tools/adb`、`build/tools/hdc/hdc` + `libusb_shared.dylib`、`build/tools/7zz/7zz`、Homebrew `ffmpeg`、`idevice_id`，以及 `native-app/core/vendor/libsmb2/lib/libsmb2.dylib`，并递归收集全部非系统 dylib。
  - 将 dylib 拷贝到 `Contents/Frameworks`、工具拷贝到 `Contents/Helpers`；所有非系统依赖与 dylib id 改写为 `@rpath/<basename>`；主程序/Helpers 添加 `@executable_path/../Frameworks`，dylib 添加 `@loader_path`；校验无残留绝对路径。
  - 内向外签名：Frameworks dylibs → Helpers → 主可执行文件 → `.app` bundle，全部带 `--options runtime`；支持 `--identity <Developer ID>` 与 `--entitlements <plist>`。
  - `--checklist` 可打印签名检查清单（见 4.4）。

```bash
cd native-app/core/poc/hardened-runtime
/tmp/xcodegen/xcodegen/bin/xcodegen generate --spec project.yml
xcodebuild -project HardenedProbe.xcodeproj -scheme HardenedProbe -configuration Release \
  -derivedDataPath /tmp/fileman-poc4-build build

cd /Users/wtb/work_space/FilemanElectron
rm -rf /tmp/fileman-poc4 && mkdir -p /tmp/fileman-poc4
cp -R /tmp/fileman-poc4-build/Build/Products/Release/HardenedProbe.app /tmp/fileman-poc4/HardenedProbe.app
./native-app/scripts/bundle-tools.sh \
  --app /tmp/fileman-poc4/HardenedProbe.app \
  --entitlements "$PWD/native-app/core/poc/hardened-runtime/HardenedProbe.entitlements"

# 脱离用户 PATH 执行
env -i PATH=/usr/bin:/bin HOME=/tmp TMPDIR=/tmp \
  /tmp/fileman-poc4/HardenedProbe.app/Contents/MacOS/HardenedProbe
```

### 原始实测（`poc4-bundle.txt`、`poc4-app.txt`、`poc4-verify.txt`）

```text
# bundle-tools.sh（末尾）
/tmp/fileman-poc4/HardenedProbe.app: valid on disk
/tmp/fileman-poc4/HardenedProbe.app: satisfies its Designated Requirement
BUNDLE_TOOLS_OK app=/tmp/fileman-poc4/HardenedProbe.app tools=5 dylibs=27

# env -i PATH=/usr/bin:/bin HOME=/tmp 启动
POC4_APP bundle=/tmp/fileman-poc4/HardenedProbe.app path=/usr/bin:/bin
POC4_APP libsmb2=loaded context=ok
POC4_APP libimobiledevice=loaded rc=0 devices=0
POC4_HELPER tool=adb exit=0 ok=true first_line=Android Debug Bridge version 1.0.41
POC4_HELPER tool=hdc exit=0 ok=true first_line=Ver: 3.1.0e
POC4_HELPER tool=7zz exit=0 ok=true first_line=7-Zip (z) 26.02 (arm64) : Copyright (c) 1999-2026 Igor Pavlov : 2026-06-25
POC4_HELPER tool=ffmpeg exit=0 ok=true first_line=ffmpeg version 9.0.2 Copyright (c) 2000-2026 the FFmpeg developers
POC4_HELPER tool=idevice_id exit=0 ok=true first_line=
POC4_APP RESULT=PASS failures=0
```

签名与 `@rpath` 核验（`poc4-verify.txt` 摘要）：

```text
# Xcode 工程设置
ENABLE_HARDENED_RUNTIME: YES
CODE_SIGN_IDENTITY: "-"
CODE_SIGN_ENTITLEMENTS: HardenedProbe.entitlements

# codesign -dv --verbose=4 HardenedProbe.app
Identifier=com.fileman.HardenedProbe
Format=app bundle with Mach-O thin (arm64)
CodeDirectory v=20500 size=506 flags=0x10002(adhoc,runtime) hashes=5+7 location=embedded
TeamIdentifier=not set
Runtime Version=26.2.0
# entitlement（ad-hoc 嵌套第三方 dylib 必需）
com.apple.security.cs.disable-library-validation = true

codesign --verify --deep --strict --verbose=2 HardenedProbe.app
  -> valid on disk / satisfies its Designated Requirement

# helper 依赖（非系统）
[hdc] @rpath/libusb_shared.dylib
[ffmpeg] @rpath/libavdevice.63.dylib, @rpath/libavcodec.63.dylib, @rpath/libavutil.61.dylib, ...（18 个）
[idevice_id] @rpath/libimobiledevice-1.0.6.dylib, @rpath/libplist-2.0.4.dylib, @rpath/libusbmuxd-2.0.7.dylib, @rpath/libssl.3.dylib, @rpath/libcrypto.3.dylib
[app] @rpath/libsmb2.7.dylib, @rpath/libimobiledevice-1.0.6.dylib
# dylib id 示例
libsmb2.7.dylib id=@rpath/libsmb2.7.dylib
libusb_shared.dylib id=@rpath/libusb_shared.dylib
libavcodec.63.dylib id=@rpath/libavcodec.63.dylib
# 硬路径审计：0 条残留（无 /opt/homebrew、/Users、/private、/tmp 依赖）
absolute_non_system_deps=0
# helper LC_RPATH 均含 @executable_path/../Frameworks；dylib LC_RPATH 含 @loader_path
# 架构
HardenedProbe: arm64
adb: x86_64 arm64
7zz: x86_64 arm64
hdc / ffmpeg / idevice_id / libsmb2.7.dylib: arm64
# spctl（预期：ad-hoc 未公证）
/tmp/fileman-poc4/HardenedProbe.app: rejected
```

Bundle 体积：`68M`（`Contents/Frameworks` 44M，`Contents/Helpers` 24M；共 5 个工具 + 27 个 dylib；由于 ffmpeg + libimobiledevice 分别带 `libssl.3/4` 与 `libcrypto.3/4`，保留各自 basename 避免冲突）。

### 4.4 Hardened Runtime 签名检查清单

1. Xcode 工程设置 `ENABLE_HARDENED_RUNTIME=YES`（本地 POC 使用 Sign to Run Locally / `-`；发布使用 Developer ID）。
2. 工具放 `Contents/Helpers`；所有非系统 dylib 放 `Contents/Frameworks`，递归收集完整依赖链。
3. 每个非系统依赖和 dylib LC_ID 改写为 `@rpath/<basename>`；清掉 Homebrew/用户绝对路径。
4. 可执行文件添加 `LC_RPATH=@executable_path/../Frameworks`；dylib 添加 `LC_RPATH=@loader_path`。
5. `otool -L` 审计所有 Mach-O，确认无 `/opt/`、`/Users/`、`/private/`、`/tmp/` 依赖残留。
6. 内向外递归签名：`Frameworks/*.dylib` → `Helpers/*` → 主可执行文件 → `.app`；全部 `--options runtime`。ad-hoc 下第三方 dylib 必须带 `com.apple.security.cs.disable-library-validation`；Developer ID 分发用 `--identity "Developer ID Application: ..."` 并确保嵌套代码同 Team ID，然后 notarytool 公证 + staple。
7. 验证：`codesign --verify --deep --strict --verbose=2 App.app`、`codesign -dv --verbose=4 App.app`（flags 含 `runtime`）、`otool -l` 查 LC_RPATH。
8. 用 `env -i PATH=/usr/bin:/bin HOME=/tmp App.app/Contents/MacOS/...` 和每个 helper 验证不依赖用户 `$PATH`；`spctl -a -vv` 仅对 Developer ID + 公证产物应通过。

### 限制

- 本机无 Developer ID 证书，POC 使用 ad-hoc 签名；`spctl` 因未公证被拒属预期。正式分发前必须用 Developer ID 重签全部嵌套项、公证并 staple。
- 为使 ad-hoc 主程序/Helpers 加载 ad-hoc 第三方 dylib，使用了 `com.apple.security.cs.disable-library-validation`；生产若所有嵌套 dylib 均由同一 Developer ID Team 签名，可尝试移除该 entitlement 并复测（第三方原始签名会被重签覆盖）。
- 架构：`adb`、`7zz` 为 universal（x86_64+arm64），但 `hdc`、Homebrew `ffmpeg`、`idevice_id` 及多数 dylib 当前仅有 arm64 版本（本机 Homebrew 为 arm64）；若要发布 Intel 版 `.app`，需准备 x86_64 版本的工具/dylib 并重新打包（或裁掉工具的非本机架构）。
- POC 4 尚未覆盖公证后 Gatekeeper 首次启动、App Sandbox（本应用不启用 sandbox）、以及真实设备在 Hardened Runtime 下通过 `adb`/`hdc` 访问 USB 设备（涉及 USB 权限与 helper 进程权限，Phase 1 需真机验证）。

---

## 5. 验收命令与结果

```bash
cd native-app/core
CARGO_HTTP_PROXY=http://127.0.0.1:7897 cargo test --workspace
CARGO_HTTP_PROXY=http://127.0.0.1:7897 cargo clippy --workspace --all-targets

cd native-app
FILEMAN_CARGO_PROXY=http://127.0.0.1:7897 ./scripts/build-xcframework.sh --dev
```

- `cargo test --workspace`：**47 passed，0 failed**（含 `fm-model` 13 单元 + 9 集成对齐测试、`fm-ffi` 4、`fm-adapter-android` 4、`fm-adapter-ios` 4、`fm-adapter-local` 3、`fm-transfer` 3、`fm-adapter-smb` 2、`fm-adapter-ssh` 2、`fm-adapter-ohos` 1 等）。
- `cargo clippy --workspace --all-targets`：退出码 0，无 Rust 警告（仅有 cargo 全局缓存清理 slint-lsp 文件的权限告警，与本 workspace 无关）。
- `build-xcframework.sh --dev`：2s 增量完成，产出 arm64 `FilemanCoreFFI.xcframework` 与 Swift/头文件；`swiftc -typecheck` Swift 探针通过。

---

## 6. 环境限制与进入 Phase 1 的遗留风险

1. **10 万条 `list_dir` 全量跨 FFI 未达 <150ms**：Rust 侧 73ms，但完整 Swift/UniFFI 356ms 左右，瓶颈在 UniFFI 生成的 Swift 值类型解码（约 280ms，sample 占 86%）。需在 Phase 1 设计分页/增量/紧凑列表通路，否则 Gate 1「10 万文件打开 <150ms」有直接风险。
2. **无 Android/iOS 真机**：ADB 仅验证 host 握手 + mock server 协议单测；iOS 仅验证 C-FFI 链接/设备枚举为空 + 解析单测。Phase 1 必须补 OnePlus 7T 真机 ADB push/pull/shell/取消日志，以及 iPhone 真机配对/AFC 列表/读写日志；iOS 当前 build.rs 硬编码 `/opt/homebrew/lib` 链接，并需把 libimobiledevice/libusbmuxd/libplist/openssl dylib 链纳入正式打包与版本锁定。
3. **SSH/SMB 实测为本机回环**：吞吐受页缓存影响、无真实网络延迟/丢包/认证域测试；`russh` 主机密钥当前为 POC 接受策略，Phase 2 需落地 known_hosts 校验；SMB 需真实 NAS/SMB 签名/凭据、大文件多并发与断网恢复验证。
4. **签名/公证**：POC 仅 ad-hoc + `disable-library-validation`，未走 Developer ID/notarytool；工具/库仅 arm64（adb/7zz 除外）；Phase 1 发布链路需补 universal 构建、公证与 USB 设备权限真机验证。
5. **占位 crates**：`fm-archive`/`fm-search`/`fm-text`/`fm-hex`/`fm-compare`/`fm-mobile`/`fm-watch`/`fm-storage` 为脚手架占位，Phase 1 起按里程碑实现；`fm-ffi` 当前 Phase 0 仅开放 local/bench 设备，`stat`/搜索/传输等命令组尚未导出。
6. **UniFFI 版本**：当前锁定 0.28.3（满足 0.28+ 要求）；评估过 0.33.0 的 Swift reader 模板仍为相同 `Data.copyBytes` 方式，升级前需评估 API 变更收益，不解决上述 10 万条瓶颈。
