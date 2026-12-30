import AppKit
import SwiftUI
import WebKit
import FilemanCoreFFI
import FilemanHost

/// Exercise the actual window, pane delegates and Rust task queue without
/// foregrounding the application, injecting OS input or accessing the clipboard.
@MainActor
public enum LiveWorkspaceVerification {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static func eventually(_ label: String, _ check: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while !check() {
            if ContinuousClock.now >= limit { throw Failure(label) }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    // A valid nested signature does not guarantee dyld will map the library
    // under the running app's hardened runtime policy. No network is needed.
    private static func verifyBundledSMB(_ host: FilemanHostBridge) throws {
        guard let path = host.resolveBundledTool(.smbLibrary),
              let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST) else {
            let reason = dlerror().map { String(cString: $0) } ?? "Missing bundled SMB library"
            throw Failure(reason)
        }
        defer { dlclose(handle) }
        guard dlsym(handle, "smb2_connect_share") != nil else { throw Failure("Invalid libsmb2 ABI") }
        print("FILEMAN_SMB_LIBRARY_PASS")
    }

    private static func verifyMobileForms(_ host: FilemanHostBridge) throws {
        for (type, path, tool) in [(DeviceType.ohos, "/storage/media/100/local/files", BundledTool.hdc),
                                   (.android, "/sdcard", .adb), (.ios, "/", .iosLibrary)] {
            var form = ConnectionForm(type: type)
            form.name = "USB"
            guard !form.ready else { throw Failure("Mobile target required") }
            form.host = "test-id"
            let saved = form.connection
            guard form.ready, saved.config.rootPath == path, saved.config.port == nil,
                  saved.config.username == nil, ConnectionForm(saved).host == form.host,
                  ConnectionForm(saved).type == type else { throw Failure("Mobile form restore") }
            #if arch(arm64)
            if type == .ios {
                guard let file = host.resolveBundledTool(.iosLibrary),
                      let handle = dlopen(file, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST) else {
                    throw Failure(dlerror().map { String(cString: $0) } ?? "Missing iOS library")
                }
                defer { dlclose(handle) }
                for symbol in ["afc_file_read", "afc_file_write", "lockdownd_pair", "idevice_get_device_list"] {
                    guard dlsym(handle, symbol) != nil else { throw Failure(symbol) }
                }
                print("FILEMAN_IOS_LIBRARY_PASS")
                continue
            }
            let name = type == .ohos ? "hdc" : "adb"
            let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/" + name).path
            if FileManager.default.isExecutableFile(atPath: helper), host.resolveBundledTool(tool) != helper {
                throw Failure("Mobile tool resolution")
            }
            #endif
        }
        print("FILEMAN_MOBILE_FORM_PASS Android HarmonyOS iOS")
    }

    public static func run() async throws {
        let defaults = UserDefaults.standard
        var options = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        let overrides = LaunchConfiguration(arguments: CommandLine.arguments)
        let language = overrides.language ?? .zhHans
        let appearance = overrides.appearance ?? .light
        options[LanguageStore.defaultsKey] = language.rawValue
        options[AppearanceManager.defaultsKey] = appearance.rawValue
        options[SettingsKeys.autoRefresh] = true
        options["fileman.showHidden"] = false
        defaults.setVolatileDomain(options, forName: UserDefaults.argumentDomain)
        L10n.configure(language: language)
        AppearanceManager.shared.install(appearance, notify: false)
        print("FILEMAN_VERIFICATION_PASS isolated \(language.rawValue) \(appearance.rawValue)")
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "FilemanWorkspace-\(UUID().uuidString)")
        let left = root.appending(path: "left")
        let right = root.appending(path: "right")
        for dir in [left, right] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: root) }
        let original = left.appending(path: "验证文档.txt")
        let bytes = Data("Fileman real filesystem".utf8)
        try bytes.write(to: original)
        let config = LaunchConfiguration(arguments: ["Fileman", "--path", left.path])
        let env = FilemanEnvironment(launchConfig: config, dataDirectory: root.appending(path: "db"), cacheDirectory: root.appending(path: "cache"))
        guard env.core is LiveFilemanCore else { throw Failure("Unexpected mock") }
        try verifyBundledSMB(env.hostBridge)
        try verifyMobileForms(env.hostBridge)
        var bootstrap = try await env.prepare()
        defer { env.taskCenter.stop(); env.core.shutdown() }
        bootstrap.defaultRight = .init(deviceId: "local", path: right.path)
        let controller = env.makeMainWindowController(bootstrap: bootstrap, launchConfig: config)
        defer { controller.close() }
        let workspace = controller.workspaceViewController
        let tab = workspace.activeTab
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        _ = workspace.view
        try await eventually("initial list") { tab.left.entries.first?.path == original.path && tab.right.didInitialLoad }
        // Optional second run in a fresh process. Keep the complete UI workload
        // and its historical RSS measurement independent of this baseline.
        let environment = ProcessInfo.processInfo.environment
        let suite = "FilemanLogsTest-" + UUID().uuidString
        guard let isolated = UserDefaults(suiteName: suite) else { throw Failure("Log defaults") }
        workspace.logLibrary = LogLibrary(defaults: isolated)
        workspace.comparisonHistory = ComparisonHistory(defaults: isolated)
        defer { isolated.removePersistentDomain(forName: suite) }
        if environment["FILEMAN_VERIFY_TOOLBAR_ONLY"] == "1" {
            try await verifyFolderToolbar(controller)
            return
        }
        if environment["FILEMAN_VERIFY_FOLDER_SIZE_ONLY"] == "1" {
            try await verifyFolderSize(controller, root: root)
            return
        }
        if environment["FILEMAN_VERIFY_THUMBNAILS_ONLY"] == "1" {
            try await verifyLocalThumbnails(controller)
            return
        }
        if environment["FILEMAN_VERIFY_PICTURES_ONLY"] == "1" {
            try await verifyPictures(controller)
            return
        }
        if environment["FILEMAN_VERIFY_INSTALL_ONLY"] == "1" {
            try await verifyInstall(root: root, controller: controller)
            return
        }
        if environment["FILEMAN_VERIFY_APK_ONLY"] == "1" {
            try await verifyPackage(root: root, controller: controller)
            return
        }
        if environment["FILEMAN_VERIFY_BROWSER_ONLY"] == "1" {
            try await verifyBrowser(controller)
            return
        }
        if environment["FILEMAN_VERIFY_VIDEO_ONLY"] == "1" {
            try await verifyVideo(controller)
            return
        }
        if environment["FILEMAN_VERIFY_COMPARE_ONLY"] == "1" {
            try await verifyComparison(controller)
            return
        }
        if environment["FILEMAN_VERIFY_GIT_ONLY"] == "1" {
            try await verifyGitAndPalette(controller)
            return
        }
        if environment["FILEMAN_LOG_BENCH"] == "1" {
            try await benchmarkLogs(controller)
            return
        }
        if environment["FILEMAN_TRANSFER_ONLY"] == "1" {
            guard environment["FILEMAN_LARGE_TRANSFER"] == "1", let live = env.core as? LiveFilemanCore,
                  let url = environment["FILEMAN_TEST_DAV"], url.hasPrefix("http://127.0.0.1:"),
                  UInt16(url.dropFirst("http://127.0.0.1:".count)) != nil else { throw Failure("Loopback transfer fixture") }
            let dav = RemoteConnection(type: .webdav, name: "Memory fixture", config: .init(url: url + "/open"))
            try await live.saveConnection(dav)
            try await verifyLargeTransfer(core: live, device: dav.id, folder: root)
            try await live.disconnect(dav.id, forget: true)
            if let port = environment["FILEMAN_TEST_SMB"].flatMap(UInt16.init) {
                let smb = RemoteConnection(type: .smb, name: "Loopback SMB",
                                           config: .init(host: "127.0.0.1", port: port, rootPath: "/", share: "fixture"))
                let folder = root.appending(path: "SMB transfer")
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                try await live.saveConnection(smb)
                try await verifyLargeTransfer(core: live, device: smb.id, folder: folder)
                try await live.disconnect(smb.id, forget: true)
            }
            print("FILEMAN_TRANSFER_ONLY_PASS")
            return
        }
        guard let pane = workspace.pane(for: tab.left) else { throw Failure("No bound pane") }
        try verifyPaneLayout(controller)
        try verifyCells(in: pane, file: original)
        if environment["FILEMAN_VERIFY_LAYOUT_ONLY"] == "1" { return }
        pane.selectEntry(at: 0)
        let copy = FileCommand.copyToOther.item()
        guard controller.validateMenuItem(copy) else { throw Failure("Copy unavailable") }
        controller.fileCommand(copy)
        try await eventually("copy to right") {
            tab.right.entries.first?.name == original.lastPathComponent && !tab.right.isLoading
        }
        guard try Data(contentsOf: right.appending(path: original.lastPathComponent)) == bytes else {
            throw Failure("Copy did not preserve content")
        }
        workspace.switchActivePane()
        controller.showGridAction(nil)
        workspace.pane(for: tab.right)?.selectEntry(at: 0)
        controller.fileCommand(FileCommand.duplicate.item())
        try await eventually("grid duplicate") { tab.right.entries.count == 2 && !tab.right.isLoading }
        try verifySelection(state: tab.right)
        let duplicateSuffix = L10n.t("tasks.duplicateWord") + ".txt"
        workspace.setSearchQuery(duplicateSuffix)
        try await eventually("filter") {
            tab.right.entries.count == 1 && tab.right.entries.first?.name == "验证文档 \(duplicateSuffix)"
        }
        workspace.setSearchQuery("")
        try await eventually("clear filter") { tab.right.entries.count == 2 && !tab.right.isLoading }
        try await Task.sleep(for: .milliseconds(500))
        let external = right.appending(path: "external")
        try fm.createDirectory(at: external, withIntermediateDirectories: false)
        try await eventually("external change") { tab.right.entries.contains { $0.path == external.path } }
        guard let folder = tab.right.entries.first(where: { $0.path == external.path }) else { throw Failure("missing folder") }
        try await verifyChecksums(controller, original: original, copy: right.appending(path: original.lastPathComponent),
                                  folder: external, root: root)
        workspace.open(entry: folder)
        try await eventually("open folder") { !tab.right.isLoading && tab.right.path == external.path && tab.right.entries.isEmpty }
        workspace.goBack()
        try await eventually("back") { !tab.right.isLoading && tab.right.path == right.path && tab.right.entries.count == 3 }
        controller.toggleHorizontalSplitAction(nil)
        guard tab.stacked, tab.rightPaneVisible else { throw Failure("stacked layout") }
        workspace.newTab()
        try await eventually("new tab") { workspace.tabs.count == 2 && workspace.activeState.entries.count == 3 }
        controller.cycleTabAction(nil)
        guard workspace.activeTab === tab else { throw Failure("tab switch") }
        do {
            var restored = LaunchConfiguration(arguments: ["Fileman"])
            restored.windowSession = controller.session
            let reopened = env.makeMainWindowController(bootstrap: bootstrap, launchConfig: restored)
            defer { reopened.close() }
            let restoredWorkspace = reopened.workspaceViewController
            _ = restoredWorkspace.view
            try await eventually("restore tabs") {
                restoredWorkspace.tabs.count == 2 && restoredWorkspace.activeTab.stacked &&
                    restoredWorkspace.activeState.path == right.path && restoredWorkspace.activeState.viewMode == .grid &&
                    restoredWorkspace.activeState.entries.count == 3
            }
            try await verifyTabMoves(from: controller, to: reopened, folder: external) {
                env.makeMainWindowController(bootstrap: $0, launchConfig: config)
            }
        }
        workspace.closeActiveTab()
        guard workspace.tabs.count == 1, env.taskCenter.completedTasks.filter({ $0.status == .completed }).count == 2
        else { throw Failure("task updates or tab close") }
        let state = workspace.activeState
        let originalInRight = right.appending(path: original.lastPathComponent)
        let renamed = right.appending(path: "renamed.txt")
        workspace.submit(.init(.rename, paths: [originalInRight.path], name: renamed.lastPathComponent), selectIn: state)
        guard env.taskCenter.hasUnfinishedFileOperations else { throw Failure("quit guard") }
        try await eventually("rename") {
            !env.taskCenter.hasUnfinishedFileOperations && workspace.canUndoFiles &&
                state.entries.contains { $0.path == renamed.path }
        }
        controller.undoFiles(nil)
        try await eventually("undo") {
            !env.taskCenter.hasUnfinishedFileOperations && state.entries.contains { $0.path == originalInRight.path } &&
                !state.entries.contains { $0.path == renamed.path }
        }
        controller.showListAction(nil)
        guard let boundPane = workspace.pane(for: state) else { throw Failure("Missing list") }
        try verifyMarquee(in: boundPane, state: state)
        controller.showGridAction(nil)
        guard try Data(contentsOf: originalInRight) == bytes else { throw Failure("restore content") }
        if ProcessInfo.processInfo.environment["FILEMAN_BENCH_WINDOW"] == "1" {
            try await benchmark(controller, folder: root.appending(path: "large"))
        }
        workspace.submit(.init(.archive, paths: [originalInRight.path], destination: state.path, name: "test.zip"),
                         selectIn: state)
        try await eventually("compress") {
            !env.taskCenter.hasUnfinishedFileOperations && !state.isLoading && state.entries.contains { $0.name == "test.zip" }
        }
        guard let zip = state.entries.first(where: { $0.name == "test.zip" }) else { throw Failure("ZIP missing") }
        workspace.accessArchive(zip, in: state, extract: false)
        try await eventually("enter ZIP") { state.isArchive && !state.isLoading && state.entries.first?.name == original.lastPathComponent }
        workspace.pane(for: state)?.selectEntry(at: 0)
        guard !workspace.canPerform(.checksum), !workspace.canPerform(.delete), !workspace.canPerform(.rename), !workspace.canPerform(.paste) else {
            throw Failure("writable ZIP")
        }
        let zipProvider = try promisedFile(in: workspace)
        workspace.goToParent()
        try await eventually("exit ZIP") { !state.isArchive && !state.isLoading && state.path == right.path }
        try await verifyPromise(zipProvider, in: root.appending(path: "ZIP drop"), expected: bytes)
        // A promise completion may be followed by a directory refresh. The
        // extract command is intentionally disabled until that load finishes.
        try await eventually("ZIP refresh after export") {
            !env.taskCenter.hasUnfinishedFileOperations && !state.isLoading && state.loadError == nil
        }
        guard let index = state.entries.firstIndex(where: { $0.path == zip.path }) else { throw Failure("lost ZIP on exit") }
        workspace.pane(for: state)?.selectEntry(at: index)
        guard workspace.canPerform(.extract) else {
            throw Failure("extract menu: loading=\(state.isLoading), selected=\(state.selectedRows.count), active=\(workspace.activeState === state)")
        }
        controller.fileCommand(FileCommand.extract.item())
        try await eventually("extract ZIP") {
            !env.taskCenter.hasUnfinishedFileOperations && state.entries.contains { $0.name == "test" && $0.kind == .dir }
        }
        guard try Data(contentsOf: right.appending(path: "test").appending(path: original.lastPathComponent)) == bytes
        else { throw Failure("extracted data") }
        try await verifySevenZip(in: workspace, original: originalInRight, expected: bytes, root: root)
        try await verifyClipboard(in: workspace, folder: root, original: originalInRight, expected: bytes)
        try await verifyDuplicates(controller, folder: external)
        try await verifySearch(controller, folder: external)
        try await verifySpaceAndHex(controller, folder: external)
        try await verifyStructured(controller)
        try await verifyComparison(controller)
        try await verifyLogs(controller, defaults: isolated)
        try await verifyGitAndPalette(controller)
        try await verifyLocalThumbnails(controller)
        try await verifyPictures(controller)
        try await verifyVideo(controller)
        try await verifyPackage(root: root, controller: controller)
        try await verifyInstall(root: root, controller: controller)
        if let endpoint = ProcessInfo.processInfo.environment["FILEMAN_TEST_DAV"], let live = env.core as? LiveFilemanCore {
            guard endpoint.hasPrefix("http://127.0.0.1:") else { throw Failure("Loopback only") }
            let localPane = state.side == .left ? workspace.activeTab.right : workspace.activeTab.left
            workspace.navigate(state: localPane, to: .init(deviceId: "local", path: left.path, title: nil,
                                                            sidebarID: nil), recordHistory: false)
            let remote = RemoteConnection(type: .webdav, name: "Fixture", config: .init(url: endpoint + "/open"))
            try await live.saveConnection(remote)
            try await live.disconnect(remote.id)
            workspace.refreshMetadata()
            try await eventually("device sidebar") { workspace.bootstrap.devices.contains { $0.id == remote.id } }
            guard let entry = workspace.bootstrap.sections.flatMap(\.entries).first(where: { $0.deviceId == remote.id }),
                  entry.deviceStatus == .disconnected else { throw Failure("No saved device") }
            let dropBoard = NSPasteboard.withUniqueName()
            defer { dropBoard.releaseGlobally() }
            let sidebarSource = root.appending(path: "sidebar-drop.txt")
            try bytes.write(to: sidebarSource)
            SystemPasteboardService(pasteboard: dropBoard).copyFileURLs([sidebarSource])
            let sidebarDrop = FileDrop(board: dropBoard, mask: [.copy, .move], internalMove: true)
            guard workspace.operation(for: sidebarDrop, deviceID: remote.id, path: entry.path).isEmpty else {
                throw Failure("Drop allowed on disconnected device")
            }
            workspace.openSidebarEntry(entry)
            try await eventually("connect from sidebar") {
                state.deviceId == remote.id && !state.isLoading && state.loadError == nil &&
                    !localPane.isLoading && !localPane.entries.isEmpty
            }
            workspace.switchActivePane()
            guard let source = localPane.entries.firstIndex(where: { $0.path == original.path }) else { throw Failure("Source missing") }
            workspace.pane(for: localPane)?.selectEntry(at: source)
            guard controller.validateMenuItem(copy), workspace.canPerform(.moveToOther) else { throw Failure("Upload menu") }
            controller.fileCommand(copy)
            try await eventually("upload") { state.entries.count == 1 && !state.isLoading && !localPane.isLoading }
            workspace.switchActivePane()
            workspace.pane(for: state)?.selectEntry(at: 0)
            localPane.select(rows: IndexSet(integer: source))
            guard workspace.canPerform(.checksum), workspace.canPerform(.compareChecksum),
                  let pair = workspace.checksumSelection(compare: true), pair.map({ $0.file.deviceID }) == [remote.id, "local"]
            else { throw Failure("Cross-device checksum selection") }
            let comparison = ChecksumModel(core: live, sources: pair)
            comparison.start(.sha256)
            try await eventually("Cross-device comparison") { !comparison.running }
            guard comparison.match == true else { throw Failure("Cross-device comparison result") }
            print("FILEMAN_REMOTE_CHECKSUM_UI_PASS DAV local")
            let hostTab = workspace.activeTab
            guard workspace.canPerform(.compare), let (first,second) = workspace.comparisonSelection(),
                  first.file.deviceID == hostTab.left.deviceId, second.file.deviceID == hostTab.right.deviceId else {
                throw Failure("Compare pane order")
            }
            workspace.run(.compare)
            try await eventually("Cross-device text") {
                guard let viewer = (workspace.activeTab.tool as? ComparisonModel)?.fileView else { return false }
                return viewer.worker == nil && viewer.text?.blocks.isEmpty == true
            }
            guard let viewer = (workspace.activeTab.tool as? ComparisonModel)?.fileView else { throw Failure("File compare") }
            viewer.verify()
            try await eventually("WebDAV compare bytes") { viewer.result == .equal }
            workspace.closeActiveTab()
            try await eventually("WebDAV compare return") { workspace.activeTab === hostTab && !state.isLoading && !localPane.isLoading }
            workspace.pane(for: state)?.selectEntry(at: 0)
            print("FILEMAN_COMPARE_REMOTE_UI_PASS DAV text panes equal")
            workspace.run(.preview)
            let log = try await logPane(workspace).model
            log.query = "co(filesystem)"
            try await eventually("WebDAV text filter") { !log.busy && log.result?.hits == 1 }
            guard try await log.result?.output() == "1\tFileman real filesystem\n" else { throw Failure("WebDAV text output") }
            workspace.closeOverlay()
            workspace.pane(for: state)?.selectEntry(at: 0)
            print("FILEMAN_LOG_REMOTE_UI_PASS DAV filter original-line")
            guard workspace.canPerform(.preview), workspace.canPerform(.copyToOther), workspace.canPerform(.rename),
                  !workspace.canPerform(.copy), !workspace.canPerform(.info), !workspace.canPerform(.reveal),
                  !workspace.canPerform(.trash), !workspace.canPerform(.compress) else { throw Failure("Remote menu") }
            try await verifyPromise(promisedFile(in: workspace), in: root.appending(path: "DAV drop"), expected: bytes)
            controller.fileCommand(copy)
            let downloaded = left.appending(path: "验证文档 2.txt")
            try await eventually("download") { !env.taskCenter.hasUnfinishedFileOperations && fm.fileExists(atPath: downloaded.path) }
            guard try Data(contentsOf: downloaded) == bytes else { throw Failure("Remote copy mismatch") }
            try await eventually("ready to poll") { !state.isLoading }
            _ = try await live.perform(.init(.mkdir, deviceID: remote.id, destination: "/", name: "external"))
            workspace.refreshRemotePanes()
            try await eventually("remote refresh") { state.entries.contains { $0.name == "external" } }
            let sidebar = SidebarViewController()
            sidebar.workspace = workspace
            sidebar.configure(sections: workspace.bootstrap.sections)
            guard workspace.operation(for: sidebarDrop, deviceID: remote.id, path: entry.path) == .copy,
                  sidebar.acceptDrop(sidebarDrop, on: entry.id) else { throw Failure("Remote sidebar drop") }
            try await eventually("sidebar upload") {
                !env.taskCenter.hasUnfinishedFileOperations && !state.isLoading &&
                    state.entries.contains { $0.name == sidebarSource.lastPathComponent }
            }
            let check = try await live.resolvePreviewFile(deviceId: remote.id, path: "/sidebar-drop.txt")
            let remoteBytes = try Data(contentsOf: check.localPath)
            await live.releasePreviewFile(check)
            guard remoteBytes == bytes, try Data(contentsOf: sidebarSource) == bytes else {
                throw Failure("Sidebar upload changed contents")
            }
            print("FILEMAN_SIDEBAR_PASS offline connected copy source-preserved")
            let copies = try await live.perform(.init(.copy, targetDeviceID: remote.id,
                paths: [sidebarSource.path, original.path], destination: "/external"))
            guard let index = state.entries.firstIndex(where: { $0.path == "/external" }),
                  copies.destinations.count == 2 else { throw Failure("DAV duplicate fixtures") }
            workspace.pane(for: state)?.selectEntry(at: index)
            guard workspace.canPerform(.findDuplicates) else { throw Failure("DAV duplicate command") }
            workspace.run(.findDuplicates)
            guard let model = workspace.activeTab.tool as? DuplicateModel else { throw Failure("DAV duplicate tab") }
            try await eventually("DAV duplicate group") { model.report?.totalGroups == 1 }
            model.selectOlder()
            guard model.permanent, model.selected.count == 1, model.canClean else { throw Failure("DAV duplicate action") }
            model.submitCleanup()
            try await eventually("DAV duplicate cleanup") {
                !model.cleaning && !model.running && model.report?.totalGroups == 0 && model.report?.files == 1
            }
            workspace.closeActiveTab()
            try await eventually("DAV duplicate return") { workspace.activeState === state && !state.isLoading }
            print("FILEMAN_DUPLICATE_REMOTE_UI_PASS DAV queue rescan")
            guard let directory = state.entries.firstIndex(where: { $0.path == "/external" }) else {
                throw Failure("Missing remote search directory")
            }
            workspace.pane(for: state)?.selectEntry(at: directory)
            guard workspace.canPerform(.searchContent) else { throw Failure("Remote search command") }
            workspace.run(.searchContent)
            guard let search = workspace.activeTab.tool as? ContentSearchModel else { throw Failure("DAV search tab") }
            search.query.pattern = "real filesystem"
            search.start()
            try await eventually("WebDAV search") { !search.running }
            guard search.count == 1, search.report?.usedRipgrep == false, let path = search.paths.first,
                  let hit = search.groups[path]?.first else { throw Failure("DAV match \(search.message ?? "")") }
            search.show(hit)
            try await eventually("WebDAV preview") { search.preview?.text.contains("Fileman real filesystem") == true }
            workspace.closeActiveTab()
            try await eventually("WebDAV search return") { workspace.activeState === state && !state.isLoading }
            print("FILEMAN_GREP_REMOTE_UI_PASS DAV stream context")
            let raw = root.appending(path: "remote-hex.bin")
            try Data([0, 0x41, 0x7f, 0xff]).write(to: raw)
            _ = try await live.perform(.init(.copy, targetDeviceID: remote.id, paths: [raw.path], destination: "/"))
            workspace.refreshVisible()
            try await eventually("DAV byte fixture") { !state.isLoading && state.entries.contains { $0.name == raw.lastPathComponent } }
            guard let entry = state.entries.first(where: { $0.name == raw.lastPathComponent }) else {
                throw Failure("DAV binary entry")
            }
            workspace.open(entry: entry)
            try await eventually("Remote hex") {
                workspace.view.layoutSubtreeIfNeeded()
                return hexView(workspace.view)?.grid.row(0)?.ascii == ".A.."
            }
            workspace.closeOverlay()
            guard let spaceRoot = state.entries.firstIndex(where: { $0.path == "/external" }) else {
                throw Failure("DAV space entry")
            }
            workspace.pane(for: state)?.selectEntry(at: spaceRoot)
            workspace.run(.analyzeSpace)
            guard let space = workspace.activeTab.tool as? SpaceModel else { throw Failure("DAV space tab") }
            try await eventually("WebDAV usage") { space.report?.usage.bytes == UInt64(bytes.count) }
            workspace.closeActiveTab()
            try await eventually("WebDAV analysis return") { workspace.activeState === state && !state.isLoading }
            let remoteJSON = root.appending(path: "readonly.json")
            try Data(#"{"user":{"id":12}}"#.utf8).write(to: remoteJSON)
            _ = try await live.perform(.init(.copy, targetDeviceID: remote.id, paths: [remoteJSON.path], destination: "/"))
            workspace.refreshVisible()
            try await eventually("Remote JSON fixture") { !state.isLoading && state.entries.contains { $0.name == "readonly.json" } }
            guard let json = state.entries.first(where: { $0.name == "readonly.json" }) else { throw Failure("DAV JSON entry") }
            workspace.open(entry: json)
            try await eventually("Remote JSON read-only") {
                guard let doc = previewPart(workspace.view, StructuredPane.self)?.model.document else { return false }
                return doc.isJSON && !doc.canSave
            }
            workspace.closeOverlay()
            print("FILEMAN_INSPECT_REMOTE_UI_PASS DAV space hex JSON readonly")
            if ProcessInfo.processInfo.environment["FILEMAN_LARGE_TRANSFER"] == "1" {
                try await verifyLargeTransfer(core: live, device: remote.id, folder: root)
            }
            try await live.disconnect(remote.id, forget: true)
            workspace.refreshMetadata()
            try await eventually("forget device") {
                state.entries.isEmpty && state.loadError != nil && !workspace.canPerform(.newFile)
            }
            print("FILEMAN_DEVICE_UI_PASS sidebar connect upload download commands disconnect")
            if let port = ProcessInfo.processInfo.environment["FILEMAN_TEST_SMB"].flatMap(UInt16.init) {
                var form = ConnectionForm()
                form.type = .smb
                form.host = "127.0.0.1"
                form.name = "Loopback SMB"
                form.port = String(port)
                guard !form.ready else { throw Failure("SMB share required") }
                form.share = "fixture"
                guard form.ready else { throw Failure("SMB guest configuration") }
                let smb = form.connection
                try await live.saveConnection(smb)
                try await live.disconnect(smb.id)
                workspace.refreshMetadata()
                try await eventually("SMB sidebar") { workspace.bootstrap.devices.contains { $0.id == smb.id } }
                guard let entry = workspace.bootstrap.sections.flatMap(\.entries).first(where: { $0.deviceId == smb.id }),
                      entry.deviceStatus == .disconnected else { throw Failure("Saved SMB connection") }
                workspace.openSidebarEntry(entry)
                try await eventually("SMB reconnect") {
                    state.deviceId == smb.id && !state.isLoading && state.loadError == nil
                }
                let devices = try await live.connections()
                guard let saved = devices.first(where: { $0.id == smb.id }),
                      ConnectionForm(saved).share == form.share else { throw Failure("SMB form restore") }
                workspace.switchActivePane()
                guard let index = localPane.entries.firstIndex(where: { $0.path == original.path }) else {
                    throw Failure("SMB upload source")
                }
                workspace.pane(for: localPane)?.selectEntry(at: index)
                controller.fileCommand(copy)
                try await eventually("SMB upload") {
                    state.entries.first?.name == original.lastPathComponent && !state.isLoading
                }
                workspace.switchActivePane()
                workspace.pane(for: state)?.selectEntry(at: 0)
                try await verifyPromise(promisedFile(in: workspace), in: root.appending(path: "SMB drop"), expected: bytes)
                if ProcessInfo.processInfo.environment["FILEMAN_LARGE_TRANSFER"] == "1" {
                    let folder = root.appending(path: "SMB transfer")
                    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                    try await verifyLargeTransfer(core: live, device: smb.id, folder: folder)
                }
                try await live.disconnect(smb.id, forget: true)
                print("FILEMAN_SMB_UI_PASS guest reconnect upload export forget")
            }
        }
        print("FILEMAN_LOCAL_PASS list grid copy duplicate filter watch navigation tabs tasks split restore rename undo ZIP")
    }

    private static func verifyFolderSize(_ controller: MainWindowController, root: URL) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let parent = root.appending(path: "Folders")
        let album = parent.appending(path: "旅行照片")
        let sub = album.appending(path: "海边")
        let empty = parent.appending(path: "Empty")
        let fm = FileManager.default
        for dir in [sub, empty] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data(repeating: 1, count: 8192).write(to: sub.appending(path: "cover.bin"))
        try Data(repeating: 2, count: 1024).write(to: album.appending(path: ".hidden"))
        try fm.createSymbolicLink(at: album.appending(path: "loop"), withDestinationURL: album)
        workspace.navigate(state: state, to: .init(deviceId: "local", path: parent.path, title: nil, sidebarID: nil),
                           recordHistory: false)
        try await eventually("Folder fixtures") { !state.isLoading && state.path == parent.path && state.entries.count == 2 }
        guard let pane = workspace.pane(for: state),
              let index = state.entries.firstIndex(where: { $0.path == album.path }) else { throw Failure("Album") }
        pane.selectEntry(at: index)
        workspace.run(.preview)
        defer { workspace.closeOverlay() }
        func current() throws -> QuickLookFolderSize {
            guard let host = previewPart(workspace.view, NSHostingView<QuickLookFallback>.self),
                  let size = host.rootView.folder else { throw Failure("Folder preview") }
            return size
        }
        guard let header = previewPart(workspace.view, NSHostingView<QuickLookHeader>.self) else {
            throw Failure("Quick Look controls")
        }
        let first = try current()
        guard first.running, first.totals == nil else { throw Failure("Blocking folder preview") }
        let delta = index == 0 ? 1 : -1
        header.rootView.step(delta)
        let second = try current()
        try await eventually("Empty folder") { !second.running && !first.running }
        guard first.totals == nil, second.totals == .init(), second.warning == nil else {
            throw Failure("Stale result after changing folders")
        }
        header.rootView.step(-delta)
        let measured = try current()
        try await eventually("Recursive directory size") { !measured.running }
        guard measured.totals == .init(bytes: 9216, files: 2, folders: 1), measured.warning == nil else {
            throw Failure("Folder usage \(String(describing: measured.totals)) \(measured.warning ?? "")")
        }
        try await recordInspection(workspace.view, "FolderSize")
        header.rootView.step(delta)
        let closing = try current()
        header.rootView.close()
        try await eventually("Close during calculation") { !closing.running && !workspace.hasOverlay }
        guard closing.totals == nil else { throw Failure("Scan continued after close") }
        let missing = QuickLookFolderSize()
        await missing.measure(.init(path: parent.appending(path: "missing").path), core: workspace.core, inArchive: false)
        guard missing.warning != nil && missing.totals == nil else { throw Failure("Missing folder reported zero") }
        print("FILEMAN_FOLDER_SIZE_PASS async recursive hidden symlink empty navigate cancel error")
    }

    static func previewPart<T: NSView>(_ view: NSView, _ type: T.Type, id: String? = nil) -> T? {
        if let element = view as? T, id == nil || element.identifier?.rawValue == id { return element }
        for child in view.subviews {
            if let part = previewPart(child, type, id: id) { return part }
        }
        return nil
    }

    private static func verifyStructured(_ controller: MainWindowController) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let root = URL(fileURLWithPath: state.path)
        let file = root.appending(path: "items.json")
        let csv = root.appending(path: "inventory.csv")
        let invalid = root.appending(path: "invalid.json")
        let bytes = Data(#"{"items":[{"name":"照片","count":10,"archived":false},{"name":"文档","count":2}],"version":1,"filter":null}"#.utf8)
        try bytes.write(to: file, options: .withoutOverwriting)
        try Data("名称;文件数;目录;备注\n照片;10;Pictures;\"HEIC, JPEG\"\n文档;2;Documents;PDF\n存档;25;Archive;ZIP".utf8)
            .write(to: csv, options: .withoutOverwriting)
        try Data("{broken".utf8).write(to: invalid, options: .withoutOverwriting)
        workspace.refreshVisible()
        try await eventually("Structured samples") { !state.isLoading && state.entries.contains { $0.path == invalid.path } }
        func show(_ file: URL) async throws -> StructuredPane {
            guard let entry = state.entries.first(where: { $0.path == file.path }) else { throw Failure("Structured fixture") }
            workspace.open(entry: entry)
            try await eventually("Structured document") {
                workspace.view.layoutSubtreeIfNeeded()
                return previewPart(workspace.view, StructuredPane.self)?.model.document != nil
            }
            guard let pane = previewPart(workspace.view, StructuredPane.self) else { throw Failure("Structured pane") }
            return pane
        }
        let csvPane = try await show(csv)
        try await eventually("CSV table") {
            workspace.view.layoutSubtreeIfNeeded()
            return previewPart(csvPane, NSTableView.self, id: "csvTable")?.numberOfRows == 3
        }
        guard let table = previewPart(csvPane, NSTableView.self, id: "csvTable"),
              let delegate = table.delegate as? CSVTable.Coordinator, table.tableColumns.count == 4 else {
            throw Failure("CSV columns")
        }
        for value in ["2", "25", "10"] {
            delegate.tableView(table, didClick: table.tableColumns[1])
            let cell = delegate.tableView(table, viewFor: table.tableColumns[1], row: 0) as? NSTextField
            guard cell?.stringValue == value else { throw Failure("CSV sort \(value)") }
            if value == "2" { try await recordInspection(csvPane, "Table") }
        }
        workspace.closeOverlay()
        let jsonPane = try await show(file)
        let model = jsonPane.model
        try await eventually("JSON tree") {
            workspace.view.layoutSubtreeIfNeeded()
            return previewPart(jsonPane, NSOutlineView.self, id: "jsonTree")?.numberOfRows == 3
        }
        guard let outline = previewPart(jsonPane, NSOutlineView.self, id: "jsonTree"),
              model.document?.canSave == true else { throw Failure("Editable local JSON") }
        outline.expandItem(outline.item(atRow: 0))
        outline.expandItem(outline.item(atRow: 1))
        guard outline.numberOfRows == 8 else { throw Failure("JSON branch expansion \(outline.numberOfRows)") }
        model.path = "$.items[*].name"
        model.query()
        try await eventually("JSON result") { model.answer?.contains("文档") == true }
        try await recordInspection(jsonPane, "JSON")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.copyTypes(to: board)
        try await eventually("Copy interfaces") { model.copied }
        guard board.string(forType: .string)?.contains("archived?: boolean;") == true else {
            throw Failure("TypeScript optional")
        }
        model.path = "$.items["
        model.query()
        try await eventually("JSON query error") { model.errorText != nil && model.answer == nil }
        guard try Data(contentsOf: file) == bytes else { throw Failure("Changed source without explicit save") }
        workspace.closeOverlay()
        let bad = try await show(invalid)
        guard bad.model.document?.issue != nil, bad.model.showSource, bad.model.document?.canSave == false else {
            throw Failure("Invalid JSON")
        }
        workspace.closeOverlay()
        for sample in [file, csv, invalid] { try FileManager.default.removeItem(at: sample) }
        try await eventually("Return after structured preview") {
            !state.isLoading && !state.entries.contains { $0.path == file.path || $0.path == csv.path || $0.path == invalid.path }
        }
        print("FILEMAN_STRUCTURED_UI_PASS delimiter numeric tri-state tree wildcard error TS invalid")
    }

    static func recordInspection(_ view: NSView, _ name: String) async throws {
        guard let folder = ProcessInfo.processInfo.environment["FILEMAN_INSPECTION_SHOTS"] else { return }
        try await Task.sleep(for: .milliseconds(180))
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure("Inspection bitmap") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure("Inspection PNG") }
        try png.write(to: URL(fileURLWithPath: folder).appending(path: name + ".png"), options: .withoutOverwriting)
    }

    private static func hexView(_ view: NSView) -> HexPreview? {
        if let pane = view as? HexPreview { return pane }
        for child in view.subviews {
            if let pane = hexView(child) { return pane }
        }
        return nil
    }

    private static func verifySpaceAndHex(_ controller: MainWindowController, folder: URL) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let original = workspace.activeTab
        let fm = FileManager.default
        let sub = folder.appending(path: "树图")
        let file = sub.appending(path: "window.BIN")
        let empty = sub.appending(path: "empty.dat")
        try fm.createDirectory(at: sub, withIntermediateDirectories: false)
        let stride = Int(ByteWindow.capacity)
        var data = Data()
        for index in 0...5 { data.append(Data(repeating: UInt8(65 + index), count: stride)) }
        for i in 16..<2048 { data[i] = UInt8(truncatingIfNeeded: i) }
        data.append(contentsOf: [0x41, 0, 255])
        let samples = ["Archive.zip": 485_000, "report.pdf": 290_000, "照片.heic": 158_000, "notes.md": 67_000]
        for (name, length) in samples { try Data(count: length).write(to: folder.appending(path: name)) }
        try data.write(to: file)
        try Data().write(to: empty)
        guard let index = state.entries.firstIndex(where: { $0.path == folder.path }) else { throw Failure("Space directory") }
        workspace.pane(for: state)?.selectEntry(at: index)
        let item = FileCommand.analyzeSpace.item()
        guard controller.validateMenuItem(item),
              controller.makeQuickJumpCommands().contains(where: { $0.id == "space" }),
              workspace.canAnalyze(.init(id: "test", kind: .favorite, deviceId: "local", path: folder.path)),
              !workspace.canAnalyze(.init(id: "test", kind: .tag(.red), deviceId: "local", path: folder.path)) else {
            throw Failure("Space menu")
        }
        controller.fileCommand(item)
        guard let model = workspace.activeTab.tool as? SpaceModel else { throw Failure("Space tab") }
        model.cancel()
        guard !model.running && model.report == nil else { throw Failure("Space cancellation") }
        model.start()
        try await eventually("Space result") { !model.running }
        workspace.view.layoutSubtreeIfNeeded()
        let size = CGSize(width: 768, height: 420)
        guard let report = model.report, let tile = report.tiles(in: size).first, tile.entry.path == sub.path,
              tile.entry.isDirectory, tile.entry.usage.bytes == data.count,
              tile.frame.width * tile.frame.height > size.width * size.height / 2 else {
            throw Failure("Space area \(model.message ?? "")")
        }
        try await recordInspection(workspace.view, "Space")
        model.activate(at: CGPoint(x: tile.frame.midX, y: tile.frame.midY), in: size)
        guard let detail = workspace.activeTab.tool as? SpaceModel, detail !== model,
              detail.root.path == sub.path else { throw Failure("Space drill-down") }
        try await eventually("Space drill-down data") { detail.report?.usage.files == 2 }
        guard let large = detail.report?.entries.first, large.path == file.path, !large.isDirectory else {
            throw Failure("Space child entry")
        }
        detail.activate(large)
        let pane = workspace.activeState
        try await eventually("Reveal binary") { !pane.isLoading && pane.primarySelection?.path == file.path }
        guard let binary = pane.primarySelection else { throw Failure("Binary selection") }
        workspace.open(entry: binary)
        try await eventually("Open binary") {
            workspace.view.layoutSubtreeIfNeeded()
            return hexView(workspace.view)?.grid.row(0) != nil
        }
        guard let hex = hexView(workspace.view), let first = hex.grid.row(0),
              first.address == "00000000", first.ascii == String(repeating: "A", count: 16),
              first.hex.hasPrefix("41 41 41"), hex.store.recency == [0] else { throw Failure("Hex three columns") }
        hex.select(77)
        try await recordInspection(hex, "Hex")
        hex.scrollLines(stride / 16 - 45)
        try await eventually("Hex prefetch") { hex.store.byte(at: UInt64(stride)) == 66 }
        for i in 1...5 {
            let position = UInt64(stride * i + 10240)
            hex.select(position)
            try await eventually("Hex page \(i)") { hex.store.byte(at: position) == UInt8(65 + i) }
        }
        guard hex.store.recency.count == 4, hex.store.byte(at: 0) == nil else { throw Failure("Four-page LRU") }
        hex.select(UInt64(data.count - 1))
        try await eventually("Hex partial row") { hex.grid.row(UInt64(6 * stride / 16))?.hex == "41 00 FF" }
        try Data("shorter".utf8).write(to: file)
        hex.select(0)
        try await eventually("Hex file changed") { hex.store.message != nil }
        workspace.closeOverlay()
        guard hex.store.recency.isEmpty, !workspace.hasOverlay else { throw Failure("Hex close") }
        try await eventually("Empty binary present") { !pane.isLoading && pane.entries.contains { $0.path == empty.path } }
        guard let row = pane.entries.firstIndex(where: { $0.path == empty.path }) else { throw Failure("Empty binary") }
        workspace.pane(for: pane)?.selectEntry(at: row)
        workspace.run(.preview)
        workspace.view.layoutSubtreeIfNeeded()
        guard let blank = hexView(workspace.view), blank.store.size == 0, blank.store.recency.isEmpty else {
            throw Failure("Empty binary preview")
        }
        workspace.closeOverlay()
        workspace.closeActiveTab()
        workspace.closeActiveTab()
        workspace.closeActiveTab()
        try await eventually("Space return") { workspace.activeTab === original && !state.isLoading }
        try fm.removeItem(at: sub)
        for name in samples.keys { try fm.removeItem(at: folder.appending(path: name)) }
        print("FILEMAN_SPACE_UI_PASS menu sidebar cancel totals area drill reveal")
        print("FILEMAN_HEX_UI_PASS open preview offset ASCII prefetch LRU EOF changed empty close")
    }

    private static func verifySearch(_ controller: MainWindowController, folder: URL) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let file = folder.appending(path: "示例:1.ts")
        let data = Data(("first\r\n" + String(repeating: "other\r\n", count: 50) +
                         "😀 中文 TeSt42\r\nend\nTeSt43").utf8)
        try data.write(to: file)
        guard let index = state.entries.firstIndex(where: { $0.path == folder.path }) else {
            throw Failure("Search directory")
        }
        workspace.pane(for: state)?.selectEntry(at: index)
        let item = FileCommand.searchContent.item(key: "f", modifiers: [.command, .shift])
        guard controller.validateMenuItem(item) else { throw Failure("Content search menu") }
        controller.fileCommand(item)
        guard let model = workspace.activeTab.tool as? ContentSearchModel,
              model.root.path == folder.path, !workspace.canPerform(.delete) else { throw Failure("Search tool") }
        model.query.pattern = "["
        model.query.isRegex = true
        model.start()
        try await eventually("Invalid regex") { model.message != nil && !model.running }
        model.query.pattern = "TeSt[0-9]+"
        model.query.include = "*.ts"
        model.query.caseSensitive = true
        model.query.limit = 1
        model.start()
        try await eventually("Truncated search") { !model.running }
        guard model.count == 1, model.report?.truncated == true, model.report?.usedRipgrep == true else {
            throw Failure("Bundled rg search \(model.message ?? "") \(model.count)")
        }
        model.query.limit = nil
        model.start()
        model.cancel()
        guard !model.running else { throw Failure("Cancel content search") }
        model.query.exclude = "*.ts"
        model.start()
        try await eventually("Excluded search") { !model.running }
        guard model.report != nil, model.count == 0 else { throw Failure("Search exclusion") }
        model.query.exclude = "*.log"
        guard let rerun = controller.makeQuickJumpCommands().first(where: { $0.id == "search.rerun" }) else {
            throw Failure("Search command registration")
        }
        rerun.perform()
        try await eventually("Restart search") { !model.running }
        guard model.count == 2, model.paths == [file.path], let hit = model.groups[file.path]?.first,
              hit.line == 52, hit.column == 7, hit.length == 6 else { throw Failure("Search line/column") }
        func find<T: NSView>(_ view: NSView, _ type: T.Type, _ id: String? = nil) -> T? {
            if let match = view as? T, id == nil || view.identifier?.rawValue == id { return match }
            for child in view.subviews { if let found = find(child, type, id) { return found } }
            return nil
        }
        try await eventually("Search rows") {
            workspace.view.layoutSubtreeIfNeeded()
            return find(workspace.view, NSTableView.self, "searchResults")?.numberOfRows == 3
        }
        guard let table = find(workspace.view, NSTableView.self, "searchResults") else { throw Failure("Search table") }
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        try await eventually("Search selection") { model.selected == hit }
        // Full documents use Monaco. The bounded context uses the native text view.
        let deadline = ContinuousClock.now + .seconds(8)
        while true {
            workspace.view.layoutSubtreeIfNeeded()
            if let text = find(workspace.view, NSTextView.self, "searchText"),
               text.string.contains("52   😀 中文"),
               (text.string as NSString).substring(with: text.selectedRange()) == "TeSt42" { break }
            if let web = find(workspace.view, WKWebView.self), !web.isLoading,
               let selection = try? await web.evaluateJavaScript("window.fileman?.output('exportSelection')") as? String,
               selection == "TeSt42", model.preview?.text.contains("52   😀 中文") == true { break }
            guard ContinuousClock.now < deadline else { throw Failure("Text preview") }
            try await Task.sleep(for: .milliseconds(50))
        }
        // Activating the row opens a separate tab after the inline preview.
        guard table.sendAction(table.action, to: table.target),
              workspace.activeTab.tool !== model,
              workspace.activeTab.tool?.root.path == hit.path else { throw Failure("Search table action") }
        workspace.closeActiveTab()
        guard workspace.activeTab.tool === model else { throw Failure("Return to search") }
        try Data("changed".utf8).write(to: file)
        model.show(hit)
        try await eventually("Changed result") { model.previewError != nil }
        try FileManager.default.removeItem(at: file)
        workspace.closeActiveTab()
        try await eventually("Search return") { workspace.activeState === state && !state.isLoading }
        guard !controller.makeQuickJumpCommands().contains(where: { $0.id == "search.rerun" }) else {
            throw Failure("Search command retained")
        }
        print("FILEMAN_GREP_UI_PASS menu invalid truncation QuickJump restart grouping TS UTF16 stale")
    }

    private static func verifyDuplicates(_ controller: MainWindowController, folder: URL) async throws {
        let workspace = controller.workspaceViewController
        let original = workspace.activeTab
        let state = workspace.activeState
        let fm = FileManager.default
        let a = folder.appending(path: "a.bin")
        let b = folder.appending(path: "b.bin")
        let payload = Data(repeating: 19, count: 12_345)
        try payload.write(to: a)
        try payload.write(to: b)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -300)], ofItemAtPath: b.path)
        try await eventually("Duplicate root") { !state.isLoading && state.entries.contains { $0.path == folder.path } }
        guard let index = state.entries.firstIndex(where: { $0.path == folder.path }) else {
            throw Failure("Duplicate root missing")
        }
        workspace.pane(for: state)?.selectEntry(at: index)
        let command = FileCommand.findDuplicates.item()
        guard controller.validateMenuItem(command) else { throw Failure("Duplicate command") }
        let tabCount = workspace.tabs.count
        controller.fileCommand(command)
        guard let model = workspace.activeTab.tool as? DuplicateModel, workspace.hasOverlay,
              !workspace.canPerform(.delete), !workspace.canPerform(.findDuplicates),
              let session = workspace.session,
              try JSONDecoder().decode(WindowSession.self, from: session).tabs.count == tabCount else {
            throw Failure("Transient duplicate tab")
        }
        try await eventually("Duplicate results") { !model.running }
        guard let report = model.report, let group = report.groups.first, report.groups.count == 1,
              group.files.map(\.path) == [a.path, b.path], group.redundantBytes == UInt64(payload.count) else {
            throw Failure("Duplicate result \(model.message ?? "")")
        }
        func resultTable(_ view: NSView) -> NSTableView? {
            if view.identifier?.rawValue == "duplicateResults" { return view as? NSTableView }
            for child in view.subviews {
                if let table = resultTable(child) { return table }
            }
            return nil
        }
        try await eventually("Expanded duplicate rows") {
            workspace.view.layoutSubtreeIfNeeded()
            return resultTable(workspace.view)?.numberOfRows == 3
        }
        func button(at row: Int, checkbox: Bool) -> NSButton? {
            guard let table = resultTable(workspace.view), row < table.numberOfRows,
                  let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? DuplicateRowCell else { return nil }
            cell.layoutSubtreeIfNeeded()
            return cell.subviews.compactMap { $0 as? NSButton }.first {
                !$0.isHidden && $0.identifier?.rawValue == (checkbox ? "duplicateCheckbox" : "duplicateDisclosure") &&
                    $0.frame.width > 0
            }
        }
        guard let disclosure = button(at: 0, checkbox: false) else { throw Failure("Group disclosure control") }
        disclosure.performClick(nil)
        try await eventually("Collapsed duplicate rows") { resultTable(workspace.view)?.numberOfRows == 1 }
        model.toggleGroup(group)
        try await eventually("Expanded duplicate rows again") { resultTable(workspace.view)?.numberOfRows == 3 }
        guard let oldCopy = button(at: 2, checkbox: true) else { throw Failure("Duplicate checkbox") }
        oldCopy.performClick(nil)
        try await eventually("Checkbox keeps a survivor") {
            model.selected == [group.files[1].id] && button(at: 1, checkbox: true)?.isEnabled == false
        }
        model.clearSelection()
        try await eventually("Checkbox reset") { button(at: 1, checkbox: true)?.isEnabled == true }
        model.selectOlder()
        model.toggle(group.files[0], in: group)
        guard model.canClean, model.selected == [group.files[1].id] else { throw Failure("Keep newest duplicate") }
        workspace.cycleTab()
        guard workspace.activeTab === original, !workspace.hasOverlay else { throw Failure("Leave duplicate tab") }
        workspace.cycleTab()
        guard workspace.activeTab.tool === model, model.selected == [group.files[1].id] else {
            throw Failure("Duplicate tab lost selection")
        }
        model.reveal(group.files[1])
        try await eventually("Reveal duplicate") { workspace.activeState.selectedPaths == [b.path] }
        workspace.closeActiveTab()
        guard workspace.activeTab.tool === model else { throw Failure("Return to duplicate tab") }
        model.start()
        model.cancel()
        guard !model.running, model.report == nil, model.selected.isEmpty else { throw Failure("Duplicate cancellation") }
        model.start()
        try await eventually("Duplicate rescan") { model.report?.totalGroups == 1 }
        controller.closeTabAction(nil)
        try await eventually("Close duplicate tab") { workspace.activeTab === original && !state.isLoading }
        guard !workspace.hasOverlay, try Data(contentsOf: a) == payload, try Data(contentsOf: b) == payload else {
            throw Failure("Read-only duplicate scan")
        }
        print("FILEMAN_DUPLICATE_UI_PASS menu transient collapse keep-newest reveal cancel rescan close")
    }

    private static func verifyChecksums(_ controller: MainWindowController, original: URL,
                                        copy: URL, folder: URL, root: URL) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let other = workspace.activeTab.left
        try await eventually("Checksum selection ready") { !state.isLoading && !other.isLoading }
        guard let live = workspace.core as? LiveFilemanCore,
              let index = state.entries.firstIndex(where: { $0.path == copy.path }),
              let dir = state.entries.firstIndex(where: { $0.path == folder.path }),
              let left = other.entries.firstIndex(where: { $0.path == original.path }) else {
            throw Failure("Missing checksum fixtures: \(state.side) \(state.entries.map(\.name)) vs \(other.entries.map(\.name))")
        }
        let saved = state.selectedRows, savedOther = other.selectedRows
        defer { state.select(rows: saved); other.select(rows: savedOther) }
        state.select(rows: IndexSet(integer: dir))
        guard !workspace.canPerform(.checksum) else { throw Failure("Folder offered checksum") }
        state.select(rows: IndexSet(state.entries.indices))
        guard !workspace.canPerform(.compareChecksum) else { throw Failure("Too many sources") }
        state.select(rows: IndexSet(state.entries.indices.filter { state.entries[$0].kind == .file }))
        guard workspace.canPerform(.compareChecksum), !workspace.canPerform(.checksum),
              workspace.checksumSelection(compare: true)?.count == 2 else { throw Failure("In-pane comparison") }
        state.select(rows: IndexSet(integer: index))
        other.select(rows: IndexSet(integer: left))
        guard controller.validateMenuItem(FileCommand.checksum.item()),
              controller.validateMenuItem(FileCommand.compareChecksum.item()),
              let pair = workspace.checksumSelection(compare: true), pair.map(\.file.path) == [copy.path, original.path],
              let one = workspace.checksumSelection(compare: false), one.count == 1 else {
            throw Failure("Checksum menu or dual-pane selection")
        }
        let model = ChecksumModel(core: live, sources: pair)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = SystemPasteboardService(pasteboard: board)
        let form = NSHostingView(rootView: ChecksumSheet(model: model, clipboard: clipboard, close: {}))
        model.start(.sha256)
        try await eventually("Checksum comparison") { !model.running }
        form.frame.size = form.fittingSize
        form.layoutSubtreeIfNeeded()
        guard model.match == true, form.frame.width >= 580, form.frame.height >= 260,
              model.hashes.first == "7504008c1804230f8c5d922adeb838ef72eb043f03d75295eb69bbb52bf6bdc4"
        else { throw Failure("Checksum value or layout") }
        model.copy(1, to: clipboard)
        guard clipboard.string() == model.hashes.first, model.copied == 1 else { throw Failure("Checksum copy") }
        model.start(.sha1)
        model.cancel()
        guard !model.running, model.hashes.isEmpty, model.match == nil else { throw Failure("Stale checksum") }
        model.start(.md5)
        try await eventually("Checksum retry") { !model.running }
        guard model.match == true, model.hashes.first?.count == 32 else { throw Failure("Checksum algorithm") }
        let changed = root.appending(path: "different.dat")
        try Data("Fileman real filesysteM".utf8).write(to: changed)
        let unequal = ChecksumModel(core: live, sources: one + [
            .init(file: .init(path: changed.path), deviceName: "Local", name: changed.lastPathComponent)
        ])
        unequal.start(.sha256)
        try await eventually("Checksum mismatch") { !unequal.running }
        guard unequal.match == false else { throw Failure("Expected different digests") }
        try FileManager.default.removeItem(at: changed)
        unequal.start(.sha256)
        try await eventually("Checksum failure") { !unequal.running }
        guard unequal.match == nil, unequal.message != nil else { throw Failure("Expected read failure") }
        print("FILEMAN_CHECKSUM_UI_PASS selection layout copy match mismatch retry cancel failure")
    }

    private static func verifySevenZip(in workspace: WorkspaceViewController, original: URL,
                                       expected: Data, root: URL) async throws {
        let state = workspace.activeState
        let parent = state.path
        var options = ArchiveOptions(stem: "安全归档.zip", password: "密码", confirmation: "密码")
        guard !options.valid else { throw Failure("ZIP password validation") }
        options.format = "7z"
        guard options.valid, options.filename == "安全归档.7z", let core = workspace.core as? LiveFilemanCore else {
            throw Failure("7z options")
        }
        try await eventually("ready to create 7z") {
            !state.isLoading && !workspace.taskCenter.hasUnfinishedFileOperations
        }
        workspace.submit(.init(.archive, paths: [original.path], destination: parent, name: options.filename,
                               archivePassword: options.password), selectIn: state)
        try await eventually("create encrypted 7z") {
            !workspace.taskCenter.hasUnfinishedFileOperations && !state.isLoading &&
                state.entries.contains { $0.name == options.filename }
        }
        guard let entry = state.entries.first(where: { $0.name == options.filename }) else { throw Failure("7z missing") }
        do {
            try await core.prepareArchive(entry.path)
            throw Failure("Expected encrypted headers")
        } catch CoreError.authRequired { }
        try await core.prepareArchive(entry.path, password: options.password)
        workspace.open(entry: entry)
        try await eventually("browse 7z") {
            state.isArchive && !state.isLoading && state.entries.first?.name == original.lastPathComponent
        }
        workspace.pane(for: state)?.selectEntry(at: 0)
        guard !workspace.canPerform(.delete), !workspace.canPerform(.rename), workspace.canPerform(.preview) else {
            throw Failure("7z capabilities")
        }
        let provider = try promisedFile(in: workspace)
        workspace.goToParent()
        try await eventually("leave 7z") { !state.isArchive && !state.isLoading && state.path == parent }
        try await verifyPromise(provider, in: root.appending(path: "7z drop"), expected: expected)
        try await eventually("7z refresh") { !state.isLoading && !workspace.taskCenter.hasUnfinishedFileOperations }
        guard let index = state.entries.firstIndex(where: { $0.path == entry.path }) else { throw Failure("7z disappeared") }
        workspace.pane(for: state)?.selectEntry(at: index)
        guard workspace.canPerform(.extract) else { throw Failure("7z extract unavailable") }
        workspace.run(.extract)
        try await eventually("7z extract") {
            !workspace.taskCenter.hasUnfinishedFileOperations && !state.isLoading &&
                state.entries.contains { $0.name == "安全归档" && $0.kind == .dir }
        }
        let output = URL(fileURLWithPath: parent).appending(path: "安全归档/" + original.lastPathComponent)
        guard try Data(contentsOf: output) == expected else { throw Failure("7z data mismatch") }
        print("FILEMAN_7ZZ_UI_PASS create encrypted-headers browse export extract")
    }

    private static func verifyClipboard(in workspace: WorkspaceViewController, folder: URL,
                                        original: URL, expected: Data) async throws {
        let board = NSPasteboard.withUniqueName()
        let previous = workspace.clipboard
        let clipboard = SystemPasteboardService(pasteboard: board)
        workspace.clipboard = clipboard
        defer { workspace.clipboard = previous; board.releaseGlobally() }
        let fm = FileManager.default
        let state = workspace.activeState
        let target = folder.appending(path: "favorite")
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        guard let index = state.entries.firstIndex(where: { $0.path == original.path }),
              let pane = workspace.pane(for: state) else { throw Failure("Clipboard selection") }
        pane.selectEntry(at: index)
        workspace.run(.copyName)
        guard clipboard.string() == original.lastPathComponent, !workspace.canPerform(.paste) else {
            throw Failure("Text classified as files")
        }
        workspace.run(.copy)
        guard clipboard.fileURLs().map(\.path) == [original.path], workspace.canPerform(.paste),
              !workspace.canPerform(.moveHere) else { throw Failure("File URL clipboard") }
        let drop = FileDrop(board: board, mask: [.copy, .move], internalMove: false)
        let internalDrop = FileDrop(board: board, mask: [.copy, .move], internalMove: true)
        let local = "local"
        guard workspace.operation(for: drop, deviceID: local, path: target.path) == .copy,
              workspace.operation(for: internalDrop, deviceID: local, path: target.path) == .move,
              workspace.operation(for: drop, deviceID: local, path: original.path + "::").isEmpty,
              workspace.operation(for: drop, deviceID: "unavailable", path: "/").isEmpty else {
            throw Failure("Drop operation")
        }
        pane.view.window?.contentView?.layoutSubtreeIfNeeded()
        let pathControl = pane.pathControl
        guard let cell = pathControl.cell as? NSPathCell,
              let ancestor = state.segments.firstIndex(where: { $0.fullPath == folder.path }),
              let parent = cell.pathComponentCells.indices.first(where: { pathControl.segmentIndex(for: $0) == ancestor })
        else { throw Failure("Ancestor segment") }
        let frame = cell.rect(of: cell.pathComponentCells[parent], withFrame: pathControl.bounds, in: pathControl)
        let point = NSPoint(x: frame.midX, y: frame.midY)
        guard !frame.isEmpty, pathControl.validate(drop, at: NSPoint(x: -1, y: -1)).isEmpty,
              pathControl.validate(drop, at: point) == .copy, pathControl.accept(drop, at: point) else {
            throw Failure("Ancestor target \(frame) in \(pathControl.bounds)")
        }
        let parentCopy = folder.appending(path: original.lastPathComponent)
        try await eventually("ancestor delivery") {
            !workspace.taskCenter.hasUnfinishedFileOperations && !state.isLoading && fm.fileExists(atPath: parentCopy.path)
        }
        guard try Data(contentsOf: parentCopy) == expected, state.path == original.deletingLastPathComponent().path else {
            throw Failure("Ancestor drop altered navigation")
        }
        let snapshot = workspace.bootstrap
        workspace.bootstrap.sections.append(.init(id: "mounted", titleKey: "sidebar.locations", entries: [
            .init(id: "ro", kind: .volume, deviceId: local, path: state.path, isReadOnlyVolume: true),
            .init(id: "rw", kind: .volume, deviceId: local, path: state.path + "/nested")
        ]))
        guard workspace.operation(for: drop, deviceID: local, path: state.path + "/child").isEmpty,
              workspace.operation(for: drop, deviceID: local, path: state.path + "/nested/child") == .copy,
              workspace.operation(for: drop, deviceID: local, path: state.path + "2") == .copy,
              !workspace.canPerform(.paste), !workspace.canPerform(.moveToOther), workspace.canPerform(.copy)
        else { throw Failure("Read-only volume policy") }
        workspace.bootstrap = snapshot
        let sidebar = SidebarViewController()
        sidebar.workspace = workspace
        sidebar.configure(sections: [.init(id: "test", titleKey: "sidebar.favorites", entries: [
            .init(id: "favorite", kind: .favorite, title: "Fixture", deviceId: local, path: target.path),
            .init(id: "tag", kind: .tag(.red), deviceId: local, path: target.path)
        ])])
        guard !sidebar.acceptDrop(drop, on: "tag"), !sidebar.acceptDrop(drop, on: "stale"),
              sidebar.acceptDrop(drop, on: "favorite") else { throw Failure("Sidebar drop") }
        let localCopy = target.appending(path: original.lastPathComponent)
        try await eventually("drop completed") {
            !workspace.taskCenter.hasUnfinishedFileOperations && !state.isLoading && fm.fileExists(atPath: localCopy.path)
        }
        guard try Data(contentsOf: original) == expected, try Data(contentsOf: localCopy) == expected else {
            throw Failure("Sidebar drop changed source")
        }
        let source = target.appending(path: "粘贴 #%.txt")
        let second = target.appending(path: "move.txt")
        try expected.write(to: source)
        try expected.write(to: second)
        clipboard.copyFileURLs([source, second])
        workspace.run(.paste)
        try await eventually("paste") {
            !workspace.taskCenter.hasUnfinishedFileOperations && !state.isLoading &&
            state.entries.contains(where: { $0.name == source.lastPathComponent }) &&
            state.entries.contains(where: { $0.name == second.lastPathComponent })
        }
        guard try Data(contentsOf: source) == expected,
              try Data(contentsOf: original.deletingLastPathComponent().appending(path: source.lastPathComponent)) == expected
        else { throw Failure("Clipboard copy") }
        // A local move skips existing names and moves only non-conflicting files.
        let unique = target.appending(path: "unique.txt")
        let moved = original.deletingLastPathComponent().appending(path: unique.lastPathComponent)
        let conflict = original.deletingLastPathComponent().appending(path: second.lastPathComponent)
        let updated = Data("keep source".utf8)
        try updated.write(to: second)
        try expected.write(to: unique)
        clipboard.copyFileURLs([second, unique])
        guard workspace.canPerform(.moveHere) else { throw Failure("Move to another folder unavailable") }
        workspace.run(.moveHere)
        try await eventually("move here") {
            !workspace.taskCenter.hasUnfinishedFileOperations && !state.isLoading &&
                !fm.fileExists(atPath: unique.path) && fm.fileExists(atPath: moved.path)
        }
        guard try Data(contentsOf: moved) == expected, try Data(contentsOf: second) == updated,
              try Data(contentsOf: conflict) == expected else { throw Failure("Clipboard move") }
        print("FILEMAN_CLIPBOARD_PASS private-board copy paste move sidebar ancestor")
    }

    private static func promisedFile(in workspace: WorkspaceViewController) throws -> NSFilePromiseProvider {
        let state = workspace.activeState
        let mode = state.viewMode
        guard let pane = workspace.pane(for: state), let entry = state.entries.first else {
            throw Failure("No promise fixture")
        }
        defer { workspace.setViewMode(mode) }
        workspace.setViewMode(.list)
        guard let table = table(in: pane.view),
              let listWriter = pane.tableView(table, pasteboardWriterForRow: 0) as? NSFilePromiseProvider,
              let writer = listWriter.delegate,
              writer.filePromiseProvider(listWriter, fileNameForType: listWriter.fileType) == entry.name
        else { throw Failure("List promise") }
        workspace.setViewMode(.grid)
        guard let grid = grid(in: pane.view),
              let provider = pane.collectionView(grid, pasteboardWriterForItemAt: IndexPath(item: 0, section: 0))
                  as? NSFilePromiseProvider, provider.fileType == listWriter.fileType else { throw Failure("Grid promise") }
        return mode == .grid ? provider : listWriter
    }

    private static func verifyPromise(_ provider: NSFilePromiseProvider, in folder: URL, expected: Data) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        guard board.writeObjects([provider]),
              board.availableType(from: FileDrop.promiseTypes) != nil,
              board.availableType(from: [.fileURL]) == nil,
              let receivers = board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
              receivers.count == 1 else { throw Failure("Private promise board \(String(describing: board.types))") }
        // Private boards round-trip the receiver metadata. Without a system drag
        // session AppKit never dispatches the request, so exercise the SDK delegate
        // callback directly with a receiver-assigned name.
        guard receivers[0].fileTypes == [provider.fileType], let writer = provider.delegate else {
            throw Failure("Promise metadata")
        }
        let output = folder.appending(path: "交付 2.txt")
        func write() async -> Error? {
            await withCheckedContinuation { continuation in
                writer.filePromiseProvider(provider, writePromiseTo: output) { error in
                    continuation.resume(returning: error)
                }
            }
        }
        if let error = await write() { throw error }
        guard try Data(contentsOf: output) == expected else { throw Failure("Promise bytes") }
        let replacement = Data("preserve".utf8)
        try replacement.write(to: output)
        guard await write() != nil, try Data(contentsOf: output) == replacement,
              try FileManager.default.contentsOfDirectory(atPath: folder.path) == [output.lastPathComponent] else {
            throw Failure("Promise collision")
        }
        print("FILEMAN_PROMISE_PASS list grid private-board metadata delegate collision \(folder.lastPathComponent)")
    }

    private static func verifyTabMoves(from controller: MainWindowController, to other: MainWindowController,
                                       folder: URL, make: @escaping (WorkspaceBootstrap) -> MainWindowController) async throws {
        let source = controller.workspaceViewController
        let target = other.workspaceViewController
        let tab = source.activeTab
        let pane = tab.activeState
        let original = pane.path
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let strip = source.tabStrip
        guard strip.insertionSlot(at: -1) == 0, strip.insertionSlot(at: strip.bounds.maxX) == 2,
              source.receiveTab(tab.id, from: source, slot: 2),
              source.tabs.last === tab, source.activeTab === tab,
              !source.receiveTab(tab.id, from: source, slot: 3) else { throw Failure("Tab reorder") }
        let overflow = (0..<20).map { TabDisplayItem(id: UUID(), title: "Fileman \($0)") }
        strip.configure(tabs: overflow, activeID: overflow.last!.id)
        strip.layoutSubtreeIfNeeded()
        guard strip.insertionSlot(at: 0) > 0, strip.insertionSlot(at: strip.bounds.maxX) == overflow.count else {
            throw Failure("Last tab visibility")
        }
        strip.configure(tabs: overflow, activeID: overflow[0].id)
        strip.layoutSubtreeIfNeeded()
        guard strip.insertionSlot(at: 0) == 0, strip.insertionSlot(at: strip.bounds.maxX) < overflow.count else {
            throw Failure("First tab visibility")
        }
        strip.configure(tabs: source.tabs.map { TabDisplayItem(id: $0.id, title: $0.title) }, activeID: tab.id)
        source.jumpInHistory(tab.id, steps: 1)
        try await eventually("history menu forward") { !pane.isLoading && pane.path == folder.path }
        source.jumpInHistory(tab.id, steps: -1)
        try await eventually("history menu back") { !pane.isLoading && pane.path == original && pane.entries.count == 3 }
        source.pane(for: pane)?.selectEntry(at: 2)
        let selection = pane.selectedPaths
        guard selection.count == 1, target.receiveTab(tab.id, from: source, slot: 1),
              target.activeTab === tab, target.activeState === pane, source.tabs.count == 1,
              !target.receiveTab(tab.id, from: source, slot: 0) else { throw Failure("Tab handoff") }
        try await eventually("tab refresh") { !pane.isLoading && !tab.left.isLoading }
        guard pane.selectedPaths == selection, tab.stacked, tab.activeSide == .right,
              pane.viewMode == .grid, pane.forwardStack.last?.path == folder.path else { throw Failure("Moved tab state") }
        guard source.receiveTab(tab.id, from: target, slot: 0) else { throw Failure("Tab return") }
        try await eventually("tab return load") { !pane.isLoading && !tab.left.isLoading }
        var detached: MainWindowController?
        other.createTabWindow = { bootstrap in
            detached = make(bootstrap)
            return detached
        }
        defer {
            other.createTabWindow = nil
            detached?.close()
        }
        let detachedTab = target.activeTab
        target.detachTab(detachedTab.id)
        guard let separate = detached?.workspaceViewController, separate.tabs.count == 1,
              separate.activeTab === detachedTab, target.tabs.count == 1,
              !target.receiveTab(detachedTab.id, from: separate, slot: 1) else { throw Failure("Tab detach") }
        try await eventually("detached tab load") { !separate.activeState.isLoading && separate.activeState.entries.count == 3 }
        print("FILEMAN_TABS_PASS reorder history transfer selection detach")
    }

    static func grid(in view: NSView) -> NSCollectionView? {
        if let result = view as? NSCollectionView { return result }
        for child in view.subviews {
            if let result = grid(in: child) { return result }
        }
        return nil
    }

    static func table(in view: NSView) -> PaneTableView? {
        if let table = view as? PaneTableView { return table }
        for subview in view.subviews {
            if let result = table(in: subview) { return result }
        }
        return nil
    }

    private static func verifyMarquee(in pane: FilePaneViewController, state: PaneState) throws {
        pane.view.window?.contentView?.layoutSubtreeIfNeeded()
        guard let table = table(in: pane.view), let window = table.window, table.numberOfRows == 3 else {
            throw Failure("Marquee fixture")
        }
        table.layoutSubtreeIfNeeded()
        let name = table.frameOfCell(atColumn: 0, row: 0)
        let start = NSPoint(x: name.maxX - 15, y: name.midY)
        let last = NSPoint(x: name.midX, y: table.rect(ofRow: 2).midY)
        let second = NSPoint(x: name.midX, y: table.rect(ofRow: 1).midY)
        let below = NSPoint(x: start.x, y: table.rect(ofRow: 2).maxY + 12)
        guard table.canStartMarquee(at: start), table.canStartMarquee(at: below),
              !table.canStartMarquee(at: NSPoint(x: name.minX + 10, y: name.midY)),
              !table.canStartMarquee(at: NSPoint(x: name.minX + 30, y: name.midY)) else {
            throw Failure("Marquee name hit regions \(name)")
        }
        for index in table.tableColumns.indices.dropFirst() {
            let rect = table.frameOfCell(atColumn: index, row: 0)
            guard !table.canStartMarquee(at: NSPoint(x: rect.midX, y: rect.midY)) else {
                throw Failure("Metadata drag intercepted")
            }
        }
        func send(_ type: NSEvent.EventType, _ point: NSPoint, command: Bool = false) throws {
            guard let event = NSEvent.mouseEvent(with: type, location: table.convert(point, to: nil),
                modifierFlags: command ? .command : [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { throw Failure("Marquee event") }
            switch type {
            case .leftMouseDown:
                guard table.canStartMarquee(at: table.convert(event.locationInWindow, from: nil))
                else { throw Failure("Unexpected native tracking") }
                table.mouseDown(with: event)
            case .leftMouseDragged: table.mouseDragged(with: event)
            default: table.mouseUp(with: event)
            }
        }
        func check(_ rows: IndexSet) throws {
            guard table.selectedRowIndexes == rows && state.selectedRows == rows else {
                throw Failure("Marquee expected \(Array(rows)), got \(Array(table.selectedRowIndexes)), \(Array(state.selectedRows))")
            }
        }
        try send(.leftMouseDown, start)
        try send(.leftMouseDragged, last)
        try check([0, 1, 2])
        try send(.leftMouseDragged, second)
        try send(.leftMouseUp, second)
        try check([0, 1])
        try send(.leftMouseDown, below)
        try send(.leftMouseDragged, second)
        try check([1, 2])
        table.endMarquee(restore: true)
        try check([0, 1])
        try send(.leftMouseDown, start, command: true)
        try send(.leftMouseUp, start)
        try check([1])
        try send(.leftMouseDown, below, command: true)
        try send(.leftMouseDragged, last)
        try send(.leftMouseUp, last)
        try check([1, 2])
        try send(.leftMouseDown, below)
        try send(.leftMouseUp, below)
        try check([])
        print("FILEMAN_MARQUEE_PASS hotspots reverse cancel toggle additive clear")
    }

    static var expectedListColumns: [String] {
        var expected = ["name", "size", "modified", "kind"]
        if UserDefaults.standard.bool(forKey: "fileman.showPermissions") { expected.append("permissions") }
        return expected
    }

    private static func verifyPaneLayout(_ controller: MainWindowController) throws {
        let workspace = controller.workspaceViewController
        let tab = workspace.activeTab
        guard let window = controller.window, let root = window.contentView,
              let split = window.contentViewController as? MainSplitViewController,
              let left = workspace.pane(for: tab.left), let right = workspace.pane(for: tab.right),
              let a = table(in: left.view), let b = table(in: right.view),
              controller.isInspectorCollapsed else { throw Failure("Initial pane layout") }
        let original = window.frame
        defer { window.setFrame(original, display: false) }

        func checkFit(_ table: PaneTableView) throws {
            guard !table.usesAlternatingRowBackgroundColors,
                  let scroll = table.enclosingScrollView, !scroll.hasHorizontalScroller,
                  scroll.contentSize.width > 0, abs(table.frame.width - scroll.contentSize.width) <= 1,
                  let last = table.tableColumns.lastIndex(where: { !$0.isHidden }),
                  abs(table.rect(ofColumn: last).maxX - scroll.contentSize.width) <= 1 else {
                throw Failure("File columns do not fit \(table.frame) in \(String(describing: table.enclosingScrollView?.contentSize))")
            }
        }

        root.layoutSubtreeIfNeeded()
        let initial = a.tableColumns[0].width
        func checkSize(_ size: NSSize) throws {
            window.setFrame(NSRect(origin: original.origin, size: size), display: false)
            root.layoutSubtreeIfNeeded()
            try checkFit(a)
            try checkFit(b)
            guard a.tableColumns.map(\.isHidden) == b.tableColumns.map(\.isHidden),
                  abs(a.tableColumns[0].width - b.tableColumns[0].width) <= 1 else {
                throw Failure("Unequal filename widths at \(size)")
            }
        }
        for size in [original.size, UITuning.windowMinSize, NSSize(width: 1720, height: 900), original.size] {
            try checkSize(size)
        }
        guard abs(initial - a.tableColumns[0].width) <= 1 else { throw Failure("Initial filename width changed") }
        split.setInspectorCollapsed(false, animated: false)
        defer { split.setInspectorCollapsed(true, animated: false) }
        try checkSize(original.size)
        // Step through the point where the last metadata column just fits.
        let threshold = original.width - 2 * (a.tableColumns[0].width - 132)
        for offset in -2...2 {
            try checkSize(NSSize(width: threshold + CGFloat(offset), height: original.height))
        }
        try checkSize(UITuning.windowMinSize)
        try checkSize(original.size)
        let panes = [left.view.frame, right.view.frame]
        for enabled in [true, false] {
            tab.left.inlinePreview = enabled
            left.syncPreview()
            root.layoutSubtreeIfNeeded()
            try checkFit(a)
            try checkFit(b)
            guard window.frame.size == original.size, [left.view.frame, right.view.frame] == panes else {
                throw Failure("Preview displaced the window or pane divider")
            }
        }
        print("FILEMAN_PANE_LAYOUT_PASS launch resize preview columns")
    }

    private static func verifyCells(in pane: FilePaneViewController, file: URL) throws {
        pane.view.layoutSubtreeIfNeeded()
        guard let table = table(in: pane.view) else { throw Failure("No list") }
        table.layoutSubtreeIfNeeded()
        let visible = table.tableColumns.indices.filter { !table.tableColumns[$0].isHidden }
        guard visible.map({ table.tableColumns[$0].identifier.rawValue }) == expectedListColumns else {
            throw Failure("Unexpected list columns")
        }
        for column in visible {
            guard let cell = table.view(atColumn: column, row: 0, makeIfNecessary: true) as? FileRowCellView
            else { throw Failure("No list cell at column \(column)") }
            cell.layoutSubtreeIfNeeded()
            guard cell.labelField.frame.width > 0, cell.bounds.contains(cell.labelField.frame),
                  !cell.labelField.stringValue.isEmpty else { throw Failure("Column \(column) clipped") }
            if column == 0 {
                guard let icon = cell.imageView, icon.frame.maxX < cell.labelField.frame.minX,
                      cell.labelField.stringValue == file.lastPathComponent else { throw Failure("Filename layout") }
            }
        }
        if let output = ProcessInfo.processInfo.environment["FILEMAN_VERIFY_ROW_PNG"] {
            let rect = table.rect(ofRow: 0)
            guard let bitmap = table.bitmapImageRepForCachingDisplay(in: rect) else { throw Failure("Row bitmap") }
            table.cacheDisplay(in: rect, to: bitmap)
            guard let image = bitmap.representation(using: .png, properties: [:]) else { throw Failure("Row PNG") }
            try image.write(to: URL(fileURLWithPath: output), options: .withoutOverwriting)
        }
    }

    private static func verifySelection(state: PaneState) throws {
        let original = state.entries
        guard original.count == 2 else { throw Failure("Selection fixture") }
        let snapshot = PaneState(side: state.side, location: .init(deviceId: state.deviceId, path: state.path),
                                 deviceName: state.deviceName, deviceType: state.deviceType,
                                 capabilities: state.capabilities)
        snapshot.replaceEntries(original)
        snapshot.select(rows: [0, 1], primary: 1)
        snapshot.replaceEntries(DirectoryRows(Array(original.reversed())))
        guard snapshot.primaryRow == 0, snapshot.primarySelection == original[1],
              snapshot.selectedPaths == [original[1].path, original[0].path] else { throw Failure("Sorted selection") }
        snapshot.replaceEntries([original[0]])
        guard snapshot.primarySelection == original[0], snapshot.selectedRows == [0] else {
            throw Failure("Selection after disappearance")
        }
        snapshot.selectAfterRefresh([original[1].path])
        snapshot.replaceEntries(original)
        guard snapshot.primaryRow == 1, snapshot.selectedRows == [1] else { throw Failure("Result selection") }
    }

    private static func verifyLargeTransfer(core: LiveFilemanCore, device: String, folder: URL) async throws {
        let amount: UInt64 = 1 << 30
        let started = ContinuousClock.now
        var maximum = footprint()
        let sampler = Task {
            while !Task.isCancelled {
                maximum = max(maximum, footprint())
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        defer { sampler.cancel() }
        print("FILEMAN_STREAM_BASELINE \(memory())")
        let download = try await core.perform(.init(.copy, deviceID: device, targetDeviceID: "local",
                                                   paths: ["/.seed/.large.bin"], destination: folder.path))
        let file = folder.appending(path: ".large.bin")
        guard download.task.progress.bytesTransferred == amount,
              try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(amount) else {
            throw Failure("Large download byte count")
        }
        let upload = try await core.perform(.init(.copy, targetDeviceID: device, paths: [file.path], destination: "/"))
        guard upload.task.progress.bytesTransferred == amount else { throw Failure("Large upload byte count") }
        print("FILEMAN_STREAM_1GIB elapsed=\(started.duration(to: .now)) peakFootprintMiB=\(maximum / 1048576) \(memory(sampledPeak: maximum))")
    }

    private static func footprint() -> UInt64 {
        var stats = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? stats.phys_footprint : 0
    }

    static func memory(sampledPeak: UInt64 = 0) -> String {
        var usage = rusage()
        let current = footprint()
        let measured = getrusage(RUSAGE_SELF, &usage) == 0 && usage.ru_maxrss > 0 && current > 0
        let peak = max(UInt64(max(0, usage.ru_maxrss)), current, sampledPeak)
        let result = measured ? (peak <= 500_000_000 ? "pass" : "over") : "unavailable"
        return "peakRSSMiB=\(usage.ru_maxrss / 1048576) footprintMiB=\(current / 1048576) peakBytes=\(peak) memory500MB=\(result)"
    }

    private static func benchmark(_ controller: MainWindowController, folder: URL) async throws {
        // Populate a sibling folder off the UI thread, outside the watched panes.
        try await Task.detached {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for i in 0..<100_000 {
                let fd = Darwin.open(folder.path + "/File-\(i).txt", O_WRONLY | O_CREAT | O_EXCL, 0o600)
                guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                Darwin.close(fd)
            }
        }.value
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        workspace.setViewMode(.list)
        let small = state.currentLocation
        let large = NavigationLocation(deviceId: "local", path: folder.path, title: nil, sidebarID: nil)
        print("FILEMAN_BENCH_WINDOW before=\(memory())")
        for iteration in 1...3 {
            let start = ContinuousClock.now
            workspace.navigate(state: state, to: large, recordHistory: false)
            let submitted = ContinuousClock.now
            while state.isLoading {
                guard ContinuousClock.now - start < .seconds(15) else { throw Failure("large directory timeout") }
                try await Task.sleep(for: .milliseconds(1))
            }
            let bound = ContinuousClock.now
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            let elapsed = ContinuousClock.now - start
            guard state.entries.count == 100_000, state.entries.last?.name == "File-99999.txt" else {
                throw Failure("100k item count or sort order")
            }
            print("FILEMAN_BENCH_WINDOW iteration=\(iteration) elapsed=\(elapsed) submit=\(submitted - start) layout=\(elapsed - (bound - start)) \(memory())")
            state.select(rows: IndexSet(integersIn: state.entries.indices), primary: 99_999)
            guard state.selectedRows.count == 100_000, state.primarySelection?.name == "File-99999.txt" else {
                throw Failure("100k selection")
            }
            state.select(rows: [])
            workspace.navigate(state: state, to: small, recordHistory: false)
            try await eventually("small directory") { !state.isLoading && state.entries.count == 3 }
        }
    }
}
