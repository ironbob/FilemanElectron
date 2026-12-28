import AppKit
import SwiftUI
import FilemanCoreFFI

extension LiveWorkspaceVerification {
    static func verifyPackage(root: URL, controller: MainWindowController) async throws {
        let invalid = root.appending(path: "invalid.apk")
        try Data("invalid".utf8).write(to: invalid)
        let broken = FileInfoWindow(entry: .init(name: invalid.lastPathComponent, path: invalid.path, kind: .file,
                                                size: 7, modifiedTime: Date()))
        defer { broken.close() }
        try await eventually("APK failure fallback") { broken.packageLoaded }
        guard broken.package == nil else { throw Failure("Invalid package") }
        guard let sample = ProcessInfo.processInfo.environment["FILEMAN_APK_FIXTURE"] else { return }
        let start = ContinuousClock.now
        let zh = await PackageMetadata.inspect(path: sample, locale: "zh-CN")
        let elapsed = ContinuousClock.now - start
        let en = await PackageMetadata.inspect(path: sample, locale: "en-US")
        guard zh?.label == "安装包样本", en?.label == "Sample App", zh?.package == "org.fileman.fixture",
              zh?.minSDK == 24, zh?.targetSDK == 34, zh?.version == "3.4 (29)",
              let image = zh?.icon, NSImage(data: image) != nil else { throw Failure("APK metadata") }
        let bytes = try FileManager.default.attributesOfItem(atPath: sample)[.size] as? NSNumber
        let info = FileInfoWindow(entry: .init(name: "sample.apk", path: sample, kind: .file,
                                              size: bytes?.uint64Value ?? 0, modifiedTime: Date()))
        defer { info.close() }
        try await eventually("APK package summary") { info.packageLoaded }
        guard info.package?.package == zh?.package, let view = info.window?.contentView else {
            throw Failure("Get Info APK")
        }
        view.layoutSubtreeIfNeeded()
        guard let stack = view as? NSStackView, stack.arrangedSubviews.count >= 10,
              stack.arrangedSubviews.allSatisfy({ stack.bounds.contains($0.frame) && $0.frame.height > 0 })
        else { throw Failure("Get Info layout \(view.bounds) \(view.subviews.map(\.frame))") }
        try await recordInspection(view, "Package")
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let previous = state.currentLocation
        workspace.installationPort = 0
        defer { workspace.installationPort = nil }
        workspace.open(entry: .init(name: "sample.apk", path: sample, kind: .file, size: bytes?.uint64Value ?? 0,
                                    modifiedTime: Date()))
        try await eventually("APK ZIP contents") {
            state.isArchive && !state.isLoading && state.entries.contains { $0.name == "AndroidManifest.xml" }
        }
        guard !workspace.canPerform(.newFile) else { throw Failure("APK writable") }
        workspace.navigate(state: state, to: previous, recordHistory: false)
        try await eventually("Return after package") { state.currentLocation == previous && !state.isLoading }
        print("FILEMAN_APK_INFO_PASS bytes=\(bytes?.uint64Value ?? 0) elapsed=\(elapsed) label icon SDK version malformed")
    }
}

extension LiveWorkspaceVerification {
    static func verifyInstall(root: URL, controller: MainWindowController) async throws {
        let env = ProcessInfo.processInfo.environment
        guard let fixture = env["FILEMAN_TEST_APK_ROOT"], let port = env["FILEMAN_TEST_ADB"].flatMap(UInt16.init),
              port > 1024, port != 5037 else { return }
        let workspace = controller.workspaceViewController
        guard let live = workspace.core as? LiveFilemanCore else { throw Failure("Live install") }
        let targets = try await live.androidDevices(port: port)
        guard targets.first?.id == "test123", targets.first?.name == "Fixture",
              targets.last?.id == "locked", targets.last?.authorized == false else { throw Failure("ADB fixture") }
        let folder = root.appending(path: "Install")
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let apk = folder.appending(path: "示例.apk")
        if let sample = env["FILEMAN_APK_FIXTURE"].map({ URL(fileURLWithPath: $0).deletingLastPathComponent().appending(path: "small.apk") }),
           fm.fileExists(atPath: sample.path) {
            try fm.copyItem(at: sample, to: apk)
        } else {
            try Data("fixture".utf8).write(to: apk)
        }
        try Data().write(to: folder.appending(path: "other.txt"))
        let original = workspace.activeState.currentLocation
        let state = workspace.activeState
        workspace.navigate(state: state, to: .init(deviceId: "local", path: folder.path, title: nil, sidebarID: nil), recordHistory: false)
        try await eventually("APK fixture") { !state.isLoading && state.entries.count == 2 }
        state.select(rows: state.entries.indexes(matching: [apk.path]))
        guard !workspace.canPerform(.installAPK), workspace.canPerform(.browseAPK), workspace.canPerform(.extract)
        else { throw Failure("APK offline menu") }
        try await verifyHAP(controller, apk: apk)
        let phone = RemoteConnection(type: .android, name: "测试手机", config: .init(host: "test123", port: port, rootPath: "/sdcard"))
        let remote = URL(fileURLWithPath: fixture).appending(path: "sdcard/phone.apk")
        try Data("on-phone".utf8).write(to: remote, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: remote) }
        try await live.saveConnection(phone)
        workspace.bootstrap = try await live.workspace()
        workspace.installationPort = port
        defer { workspace.installationPort = nil }
        state.select(rows: IndexSet(integersIn: 0..<2))
        guard !workspace.canPerform(.installAPK) else { throw Failure("Mixed APK") }
        state.select(rows: state.entries.indexes(matching: [apk.path]))
        guard workspace.canPerform(.installAPK) else { throw Failure("Install APK menu") }
        workspace.run(.installAPK)
        try await eventually("Install confirmation") { controller.window?.attachedSheet != nil }
        guard let host = controller.window?.attachedSheet?.contentViewController as? NSHostingController<InstallSheet>,
              host.rootView.selectable?.id == "test123", host.rootView.targets.count == 2
        else { throw Failure("Install selection") }
        try await recordInspection(host.view, "Install")
        host.rootView.done(host.rootView.selectable, nil)
        try await eventually("Install receipt") {
            workspace.installationNotice != nil &&
            workspace.taskCenter.completedTasks.contains { $0.opType == .appInstall && $0.status == .completed }
        }
        workspace.installationNotice?.removeFromSuperview()
        workspace.installationNotice = nil
        workspace.navigate(state: state, to: .init(deviceId: phone.id, path: "/sdcard", title: nil, sidebarID: nil), recordHistory: false)
        try await eventually("Device package") {
            !state.isLoading && state.entries.contains { $0.name == "phone.apk" }
        }
        guard let entry = state.entries.first(where: { $0.name == "phone.apk" }) else { throw Failure("Device entry") }
        workspace.open(entry: entry)
        try await eventually("Fixed Android target") { controller.window?.attachedSheet != nil }
        guard let device = controller.window?.attachedSheet?.contentViewController as? NSHostingController<InstallSheet>,
              device.rootView.fixed == "test123", device.rootView.targets.count == 1 else { throw Failure("Fixed target") }
        device.rootView.done(nil, nil)
        try await verifyTransferConflict(controller, source: folder, fixture: remote.deletingLastPathComponent())
        try await verifyMobileThumbnails(workspace, fixture: remote.deletingLastPathComponent())
        workspace.navigate(state: state, to: original, recordHistory: false)
        try await eventually("Return after install") { !state.isLoading && state.currentLocation == original }
        try await live.disconnect(phone.id, forget: true)
        workspace.bootstrap = try await live.workspace()
        var remotes = [RemoteConnection]()
        if let endpoint = env["FILEMAN_TEST_DAV"], endpoint.hasPrefix("http://127.0.0.1:") {
            remotes.append(.init(type: .webdav, name: "WebDAV", config: .init(url: endpoint + "/open/.packages")))
        }
        if let port = env["FILEMAN_TEST_SFTP"].flatMap(UInt16.init),
           let identity = env["FILEMAN_TEST_IDENTITY"], let key = env["FILEMAN_TEST_HOST_KEY"] {
            remotes.append(.init(type: .ssh, name: "SFTP", config: .init(host: "127.0.0.1", port: port,
                                  username: "tester", rootPath: "/home/.packages"), fingerprint: key, privateKeyPath: identity))
        }
        if let port = env["FILEMAN_TEST_SMB"].flatMap(UInt16.init) {
            remotes.append(.init(type: .smb, name: "SMB", config: .init(host: "127.0.0.1", port: port,
                                  rootPath: "/.packages", share: "fixture")))
        }
        for remote in remotes {
            try await live.saveConnection(remote)
            workspace.bootstrap = try await live.workspace()
            workspace.navigate(state: state, to: .init(deviceId: remote.id, path: remote.config.rootPath ?? "/", title: nil, sidebarID: nil),
                               recordHistory: false)
            try await eventually("\(remote.name) APK") { !state.isLoading && state.entries.first?.name == "preview.apk" }
            state.select(rows: [0])
            guard !workspace.canPerform(.installAPK), let package = state.primarySelection else {
                throw Failure("Install offered on \(remote.name)")
            }
            workspace.open(entry: package)
            try await eventually("Read-only \(remote.name) APK") {
                state.isArchive && !state.isLoading && state.entries.first?.name == "AndroidManifest.xml"
            }
            workspace.goToParent()
            try await eventually("Remote package parent") {
                state.deviceId == remote.id && !state.isLoading && state.entries.first?.name == "preview.apk"
            }
            workspace.navigate(state: state, to: original, recordHistory: false)
            try await eventually("Return after \(remote.name)") { !state.isLoading && state.currentLocation == original }
            try await live.disconnect(remote.id, forget: true)
            workspace.bootstrap = try await live.workspace()
            print("FILEMAN_INSTALL_REMOTE_UI_PASS \(remote.name) readonly parent")
        }
        for (code, key) in [
            ("UPDATE_INCOMPATIBLE", "SignatureMismatch"), ("VERSION_DOWNGRADE", "Downgrade"),
            ("INSUFFICIENT_STORAGE", "Storage"), ("NO_MATCHING_ABIS", "Abi"), ("OLDER_SDK", "OlderSdk"),
            ("MIN_SDK", "NewerSdk"), ("NEWER_SDK", "NewerSdk"), ("INVALID_APK", "Invalid"), ("TEST_ONLY", "TestOnly")
        ] {
            guard InstallIssue.message("INSTALL_FAILED_" + code) == L10n.t("errors.main.apkInstall" + key)
            else { throw Failure("APK error \(code)") }
        }
        guard InstallIssue.message("INSTALL_PARSE_FAILED_EXCEPTION") == L10n.t("errors.main.apkInstallInvalid"),
              InstallIssue.message("NEW_ERROR_123").contains("NEW_ERROR_123") else { throw Failure("APK error fallback") }
        print("FILEMAN_INSTALL_UI_PASS menu mixed target unauthorized fixed confirm toast failure-mapping")
    }
}

extension LiveWorkspaceVerification {
    static func verifyHAP(_ controller: MainWindowController, apk: URL) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let original = state.currentLocation
        let folder = apk.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Harmony")
        let hap = folder.appending(path: "测试应用.HAP")
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        guard let source = ProcessInfo.processInfo.environment["FILEMAN_TEST_HAP"] else { throw Failure("HAP fixture missing") }
        try fm.copyItem(at: URL(fileURLWithPath: source), to: hap)
        try Data().write(to: folder.appending(path: "other.apk"))
        workspace.navigate(state: state, to: .init(deviceId: "local", path: folder.path, title: nil, sidebarID: nil), recordHistory: false)
        try await eventually("HAP fixture") { !state.isLoading && state.entries.count == 2 && state.path == folder.path }
        state.select(rows: IndexSet(integersIn: 0..<2))
        guard !workspace.canPerform(.installHAP), !workspace.canPerform(.installAPK) else { throw Failure("Mixed HAP") }
        state.select(rows: state.entries.indexes(matching: [hap.path]))
        guard let entry = state.primarySelection, workspace.canPerform(.installHAP), !workspace.canPerform(.installAPK),
              workspace.canPerform(.browseAPK), workspace.canPerform(.extract) else { throw Failure("HAP menu") }
        workspace.offerInstallation([entry], in: state, browseIfUnavailable: false, discover: { [] })
        try await eventually("HAP sheet") { controller.window?.attachedSheet != nil }
        guard let host = controller.window?.attachedSheet?.contentViewController as? NSHostingController<InstallSheet>,
              host.rootView.harmony, host.rootView.selectable == nil, host.rootView.targets.isEmpty
        else { throw Failure("HAP offline") }
        try await recordInspection(host.view, "InstallHAP")
        host.rootView.done(nil, nil)
        try await eventually("HAP close") { controller.window?.attachedSheet == nil }
        workspace.offerInstallation([entry], in: state, browseIfUnavailable: true, discover: { [] })
        try await eventually("HAP ZIP contents") {
            state.isArchive && !state.isLoading && state.entries.contains { $0.name == "module.json" }
        }
        guard !workspace.canPerform(.installHAP), !workspace.canPerform(.newFile) else { throw Failure("HAP read-only") }
        workspace.navigate(state: state, to: original, recordHistory: false)
        try await eventually("After HAP") { state.currentLocation == original && !state.isLoading && state.entries.count == 2 }
        state.select(rows: state.entries.indexes(matching: [apk.path]))
        print("FILEMAN_HAP_UI_PASS mixed menu offline sheet cancel browse")
    }
}
