import Foundation
@preconcurrency import FilemanRust
import os

private final class NativeHost: FilemanRust.HostBridge, Sendable {
    let host: HostBridge
    init(_ host: HostBridge) { self.host = host }

    func keychainGet(key: String) -> String? { host.keychainGet(key: key) }
    func keychainSet(key: String, value: String) throws {
        do { try host.keychainSet(key: key, value: value) }
        catch { throw FilemanRust.CoreError.Io(detail: error.localizedDescription) }
    }
    func keychainDelete(key: String) throws {
        do { try host.keychainDelete(key: key) }
        catch { throw FilemanRust.CoreError.Io(detail: error.localizedDescription) }
    }
    func resolveBundledTool(tool: FilemanRust.BundledTool) -> String? {
        let name: BundledTool = switch tool {
        case .adb: .adb
        case .hdc: .hdc
        case .sevenZ: .sevenZip
        case .ffmpeg: .ffmpeg
        case .ffprobe: .ffprobe
        case .smbLibrary: .smbLibrary
        case .iosLibrary: .iosLibrary
        case .ripgrep: .ripgrep
        }
        return host.resolveBundledTool(name)
    }
    func moveToOsTrash(localPath: String) throws -> String {
        do { return try host.moveToOSTrash(localPath: localPath) }
        catch { throw FilemanRust.CoreError.Io(detail: String(describing: error)) }
    }
    func isAppActive() -> Bool { host.isAppActive() }
}

private final class CoreEvents: FilemanRust.CoreEventListener, Sendable {
    private struct State {
        var tasks = [FileTaskSnapshot]()
        var subscribers = [UUID: AsyncStream<[FileTaskSnapshot]>.Continuation]()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func onTaskBatchUpdated(tasks: [FilemanRust.FileTaskSnapshot]) {
        let changes = tasks.map(FileTaskSnapshot.init)
        state.withLock { state in
            for task in changes {
                // Keep active jobs in queue order, but history in completion order.
                // The timestamps have second precision, so ties must retain event order.
                let index = state.tasks.firstIndex { $0.id == task.id }
                if task.status == .running || task.status == .pending {
                    if let index { state.tasks[index] = task }
                    else { state.tasks.append(task) }
                } else {
                    if let index { state.tasks.remove(at: index) }
                    state.tasks.insert(task, at: 0)
                }
            }
            if state.tasks.count > 100 {
                var finished = 0
                state.tasks.removeAll { task in
                    guard task.status != .running, task.status != .pending else { return false }
                    finished += 1
                    return finished > 100
                }
            }
            for stream in state.subscribers.values { stream.yield(state.tasks) }
        }
    }

    func clearHistory(id: String? = nil) {
        state.withLock { state in
            state.tasks.removeAll {
                (id == nil || $0.id == id) && $0.status != .pending && $0.status != .running
            }
            for stream in state.subscribers.values { stream.yield(state.tasks) }
        }
    }

    var tasks: [FileTaskSnapshot] { state.withLock { $0.tasks } }
    func updates() -> AsyncStream<[FileTaskSnapshot]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            continuation.onTermination = { [weak self] _ in
                self?.state.withLock { $0.subscribers[id] = nil }
            }
            state.withLock {
                $0.subscribers[id] = continuation
                continuation.yield($0.tasks)
            }
        }
    }

    func finish() {
        let streams = state.withLock {
            let result = $0.subscribers
            $0.subscribers.removeAll()
            return result
        }
        for stream in streams.values { stream.finish() }
    }

    let directoryEvents = OSAllocatedUnfairLock(initialState: [UUID: @Sendable (String, String) -> Void]())
    func onDirChanged(event: FilemanRust.WatchChangeEvent) {
        let observers = directoryEvents.withLock { $0 }
        for observer in observers.values { observer(event.deviceId, event.dirPath) }
    }
    func onDeviceListChanged(devices: [FilemanRust.Device]) {}
    func onToolProgress(event: FilemanRust.ToolProgressEvent) {}
}

private extension FileTaskSnapshot {
    init(_ raw: FilemanRust.FileTaskSnapshot) {
        let p = raw.progress
        let operation: FileOperationType = switch raw.opType {
        case .copy: .copy
        case .move: .move
        case .mkdir: .mkdir
        case .touch: .touch
        case .rename: .rename
        case .delete: .delete
        case .recycle: .recycle
        case .restore: .restore
        case .batchRename: .batchRename
        case .archive: .archive
        case .imageConvert: .imageConvert
        case .videoConvert: .videoConvert
        case .appInstall: .appInstall
        }
        let status: FileOperationStatus = switch raw.status {
        case .pending: .pending
        case .running: .running
        case .completed: .completed
        case .failed: .failed
        case .cancelled: .cancelled
        }
        self.init(id: raw.id, opType: operation, status: status,
                  progress: .init(currentFile: p.currentFile, currentFileIndex: Int(p.currentFileIndex),
                                  totalFiles: Int(p.totalFiles), bytesTransferred: p.bytesTransferred,
                                  totalBytes: p.totalBytes, speed: p.speed, currentPercent: p.currentPercent,
                                  items: p.itemResults.map {
                                      TaskItem(sourcePath: $0.sourcePath, targetPath: $0.targetPath,
                                               status: $0.status, error: $0.error)
                                  }),
                  sourceDeviceId: raw.sourceDeviceId, targetDeviceId: raw.targetDeviceId,
                  targetPath: raw.targetPath, sourcePaths: raw.sourcePaths,
                  createdAt: Date(timeIntervalSince1970: Double(raw.createdAt)),
                  completedAt: raw.completedAt.map { Date(timeIntervalSince1970: Double($0)) }, error: raw.error)
    }
}

private extension SortSpec {
    var rust: FilemanRust.SortSpec {
        let key: FilemanRust.SortField = switch field {
        case .name: .name
        case .modified: .modified
        case .size: .size
        case .kind: .kind
        }
        return .init(field: key, order: order == .ascending ? .ascending : .descending, foldersFirst: foldersFirst)
    }
}

private extension FileOperationType {
    var rust: FilemanRust.FileOperationType {
        switch self {
        case .copy: .copy
        case .move: .move
        case .mkdir: .mkdir
        case .touch: .touch
        case .rename: .rename
        case .delete: .delete
        case .recycle: .recycle
        case .restore: .restore
        case .batchRename: .batchRename
        case .archive: .archive
        case .imageConvert: .imageConvert
        case .videoConvert: .videoConvert
        case .appInstall: .appInstall
        }
    }
}

func translated(_ error: Error) -> Error {
    guard let ffi = error as? FilemanRust.CoreError else { return error }
    return switch ffi {
    case .NotFound(let path): CoreError.notFound(path: path)
    case .PermissionDenied(let detail): CoreError.permissionDenied(detail: detail)
    case .AuthRequired(let id): CoreError.authRequired(deviceId: id)
    case .DeviceOffline(let id): CoreError.deviceOffline(deviceId: id)
    case .PairingRequired(let id): CoreError.pairingRequired(deviceId: id)
    case .ReadOnlyPath(let path): CoreError.readOnlyPath(path: path)
    case .FileTooLarge(let size): CoreError.fileTooLarge(maxBytes: size)
    case .UnsupportedCapability(let cap): CoreError.unsupportedCapability(cap)
    case .ToolMissing(let tool): CoreError.toolMissing(tool)
    case .Cancelled: CoreError.cancelled
    case .Io(let detail): CoreError.io(detail)
    case .Protocol(let detail): CoreError.protocolError(detail)
    }
}

/// UniFFI never exposes its generated records to AppKit. Shared state only lives in
/// the Rust runtime and the thread-safe event projection above.
public final class LiveFilemanCore: FilemanCoreClient {
    public var metadata: (any FileMetadataClient)? { self }
    public var supportsSevenZip: Bool { host.host.resolveBundledTool(.sevenZip) != nil }
    private let host: NativeHost
    private let events = CoreEvents()
    private let dataDirectory: URL
    private let cacheDirectory: URL
    private let initialDirectory: URL?
    private let favorites = OSAllocatedUnfairLock(initialState: [QuickJumpSuggestion]())

    public init(host: HostBridge, dataDirectory: URL? = nil, cacheDirectory: URL? = nil, initialDirectory: URL? = nil) {
        self.host = NativeHost(host)
        self.dataDirectory = dataDirectory ?? URL.applicationSupportDirectory.appending(path: "com.fileman.native")
        self.cacheDirectory = cacheDirectory ?? URL.cachesDirectory.appending(path: "com.fileman.native")
        self.initialDirectory = initialDirectory
    }

    public func bootstrap() async throws -> WorkspaceBootstrap {
        try await FilemanRust.initCore(dataDir: dataDirectory.path, cacheDir: cacheDirectory.path,
                                       hostBridge: host, eventListener: events)
        return try await workspace()
    }

    public func workspace() async throws -> WorkspaceBootstrap {
        let devices = try await listDevices()
        guard let local = devices.first(where: { $0.deviceType == .local }) else {
            throw CoreError.deviceOffline(deviceId: "local")
        }
        let home = URL(fileURLWithPath: local.rootPath, isDirectory: true)
        let fm = FileManager.default
        let shortcuts: [(String, URL)] = [
            ("personal", home), ("desktop", .desktopDirectory), ("downloads", .downloadsDirectory),
            ("documents", .documentsDirectory), ("pictures", .picturesDirectory), ("movies", .moviesDirectory)
        ]
        var entries = shortcuts.compactMap { key, url -> SidebarEntry? in
            guard fm.fileExists(atPath: url.path) else { return nil }
            return SidebarEntry(id: "fav." + key, kind: .favorite, titleKey: "native.sidebar." + key,
                                deviceId: local.id, path: url.path)
        }
        for device in devices {
            let paths = try await FilemanRust.getFavorites(deviceId: device.id)
            guard !paths.isEmpty else { continue }
            let names = try await FilemanRust.favoriteNames(deviceId: device.id)
            let remote = device.id != local.id
            for path in paths {
                let prefix = remote ? "pinned." + device.id : "pinned."
                let title = names[path] ?? (path as NSString).lastPathComponent
                entries.append(SidebarEntry(id: prefix + path, kind: .favorite,
                    title: remote ? device.name + " · " + title : title, deviceId: device.id, path: path,
                    deviceType: device.deviceType, deviceStatus: device.status, pairingStatus: device.pairingStatus))
            }
        }
        let keys: Set<URLResourceKey> = [.volumeLocalizedNameKey, .volumeIsReadOnlyKey]
        let mounted = fm.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys),
                                           options: [.skipHiddenVolumes]) ?? []
        let volumes = (mounted.contains(where: { $0.path == "/" }) ? mounted : [URL(filePath: "/")] + mounted)
            .map { url in
                let values = try? url.resourceValues(forKeys: keys)
                return SidebarEntry(id: "volume." + url.path, kind: .volume,
                                    title: values?.volumeLocalizedName ?? url.lastPathComponent,
                                    deviceId: local.id, path: url.path,
                                    isReadOnlyVolume: values?.volumeIsReadOnly == true)
            }
        var suggestions = (entries + volumes).map {
            QuickJumpSuggestion(id: $0.id, kind: .favorite, title: $0.title, titleKey: $0.titleKey,
                                subtitle: $0.path, deviceId: $0.deviceId, path: $0.path)
        }
        let recent = UserDefaults.standard.array(forKey: "fileman.recentLocations") as? [[String: String]] ?? []
        for item in recent {
            guard let id = item["deviceId"], let path = item["path"],
                  let device = devices.first(where: { $0.id == id }),
                  !suggestions.contains(where: { $0.path == path && $0.deviceId == id }) else { continue }
            suggestions.append(.init(id: "recent." + id + path, kind: .recent, title: (path as NSString).lastPathComponent,
                                     subtitle: device.name + " · " + path, deviceId: id, path: path))
        }
        favorites.withLock { [suggestions] in $0 = suggestions }
        let left = initialDirectory ?? home
        let right = initialDirectory ?? shortcuts.first(where: { $0.0 == "downloads" && fm.fileExists(atPath: $0.1.path) })?.1 ?? home
        let remote = devices.filter { $0.deviceType != .local }.map { device in
            let badge = device.pairingStatus == .unpaired ?
                (device.deviceType == .ios ? "native.devices.unpaired" : "native.devices.untrusted") : nil
            return SidebarEntry(id: "device." + device.id, kind: .device(deviceId: device.id), title: device.name,
                         subtitleKey: badge, deviceId: device.id, path: device.rootPath, deviceType: device.deviceType,
                         deviceStatus: device.status, pairingStatus: device.pairingStatus)
        }
        var sections: [SidebarSectionModel] = [
            .init(id: "favorites", titleKey: "sidebar.favorites", entries: entries),
            .init(id: "locations", titleKey: "sidebar.locations", entries: volumes)
        ]
        if !remote.isEmpty {
            sections.append(.init(id: "devices", titleKey: "native.sidebar.devices", entries: remote))
        }
        sections.append(.init(id: "tags", titleKey: "native.sidebar.tags", entries:
            FileColorTag.allCases.map { tag in
                SidebarEntry(id: "tag." + tag.rawValue, kind: .tag(tag), titleKey: "native.sidebar.tag." + tag.rawValue,
                             deviceId: local.id, path: "/", tag: tag)
            }))
        return WorkspaceBootstrap(sections: sections, devices: devices, defaultLeft: .init(deviceId: local.id, path: left.path),
           defaultRight: .init(deviceId: local.id, path: right.path), recentLocations: suggestions)
    }

    public func listDevices() async throws -> [Device] {
        try await FilemanRust.listDevices().map { device in
            let type: DeviceType = switch device.deviceType {
            case .local: .local
            case .ssh: .ssh
            case .webdav: .webdav
            case .android: .android
            case .ios: .ios
            case .smb: .smb
            case .ohos: .ohos
            }
            let status: DeviceStatus = switch device.status {
            case .connected: .connected
            case .disconnected: .disconnected
            case .connecting: .connecting
            }
            let pairing: PairingStatus? = switch device.pairingStatus {
            case .paired: .paired
            case .pairing: .pairing
            case .unpaired: .unpaired
            case nil: nil
            }
            let caps = device.capabilities
            return Device(id: device.id, deviceType: type, name: device.name, status: status,
                          rootPath: device.rootPath, config: device.config.map(DeviceConfig.init), pairingStatus: pairing,
                          capabilities: .init(
                            canRead: caps.canRead,
                            canWrite: caps.canWrite,
                            canDelete: caps.canDelete,
                            canRename: caps.canRename,
                            canMkdir: caps.canMkdir,
                            canList: caps.canList,
                            canStat: caps.canStat,
                            canCopy: caps.canCopy,
                            canMove: caps.canMove,
                            canSearch: caps.canSearch,
                            canCopyFrom: caps.canCopyFrom,
                            canCopyTo: caps.canCopyTo,
                            canMoveFrom: caps.canMoveFrom,
                            canMoveTo: caps.canMoveTo,
                            canStream: caps.canStream,
                            canCaptureScreenshot: caps.canCaptureScreenshot,
                            canArchive: caps.canArchive,
                            canRecycle: caps.canRecycle,
                            canGrepContent: caps.canGrepContent,
                            canSymlink: caps.canSymlink,
                            canChmod: caps.canChmod,
                            canChown: caps.canChown,
                            maxFileSize: caps.maxFileSize,
                            readonlyPaths: caps.readonlyPaths ?? [], hiddenPaths: caps.hiddenPaths ?? []))
        }
    }

    public func listDirectory(deviceId: String, path: String, sort: SortSpec, query: String?,
                              showHidden: Bool = false) async throws -> DirectoryListing {
        do {
            if deviceId == "local", let data = try await FilemanRust.listLocalPacked(
                path: path, sort: sort.rust, query: query ?? "", showHidden: showHidden
            ) {
                return try PackedDirectory.decode(data, directory: path)
            }
            let listing = try await FilemanRust.listFiltered(deviceId: deviceId, path: path, sort: sort.rust,
                                                             query: query ?? "", showHidden: showHidden)
            let entries = Self.decodeEntries(listing.entries)
            return DirectoryListing(directoryPath: listing.directoryPath, entries: entries, totalCount: Int(listing.totalCount))
        } catch { throw translated(error) }
    }

    private static func decodeEntries(_ rows: [FilemanRust.FileEntry]) -> [FileEntry] {
        var dates = [String: Date]()
        func date(_ raw: String) -> Date {
            if let value = dates[raw] { return value }
            let parsed = (try? Date(raw, strategy: .iso8601)) ?? .distantPast
            dates[raw] = parsed
            return parsed
        }
        return rows.map { raw in
            let kind: FileKind = switch raw.kind {
            case .file: .file
            case .dir: .dir
            case .symlink: .symlink
            }
            return FileEntry(name: raw.name, path: raw.path, kind: kind, size: raw.size,
                             modifiedTime: date(raw.modifiedTime), createdTime: raw.createdTime.map(date),
                             mode: raw.mode, fileExtension: raw.fileExtension, symlinkTarget: raw.symlinkTarget,
                             gitStatus: raw.gitStatus.flatMap { GitStatusBadge(rawValue: String(describing: $0)) },
                             colorTags: raw.colorTags.compactMap { FileColorTag(rawValue: String(describing: $0)) })
        }
    }

    /// Search returns full entries so a result can be opened and operated on by its original path.
    public func searchDirectory(deviceId: String, path: String, sort: SortSpec, query: String,
                                showHidden: Bool) async throws -> (listing: DirectoryListing, skipped: Int) {
        do {
            var results = [FilemanRust.FileEntry]()
            var skipped = 0
            if query.lowercased().hasPrefix("tag:") {
                let tags = Set(query.dropFirst(4).lowercased().split(separator: ",").compactMap {
                    FileColorTag(rawValue: $0.trimmingCharacters(in: .whitespaces))
                })
                var seen = Set<String>()
                for tag in FileColorTag.allCases where tags.contains(tag) {
                    try Task.checkCancellation()
                    let rows = try await FilemanRust.findFilesByTags(deviceId: deviceId, tag: Self.rustTag(tag))
                    for entry in rows where seen.insert(entry.path).inserted {
                        let parts = entry.path.split(separator: "/")
                        guard !parts.contains(".fileman-recycle-bin"),
                              showHidden || !parts.contains(where: { $0.hasPrefix(".") }) else { continue }
                        results.append(entry)
                    }
                }
            } else {
                let glob = query.contains("*") || query.contains("?") ? query : "*\(query)*"
                let match = NSPredicate(format: "SELF LIKE[cd] %@", glob)
                var folders = [path]
                var visited = Set<String>()
                while let folder = folders.popLast() {
                    try Task.checkCancellation()
                    guard visited.insert(folder).inserted else { continue }
                    let listing: FilemanRust.DirectoryListing
                    do {
                        listing = try await FilemanRust.listFiltered(deviceId: deviceId, path: folder,
                            sort: sort.rust, query: "", showHidden: showHidden)
                    } catch {
                        try Task.checkCancellation()
                        if folder == path { throw error }
                        skipped += 1
                        continue
                    }
                    let prefix = folder.hasSuffix("/") ? folder : folder + "/"
                    for entry in listing.entries {
                        try Task.checkCancellation()
                        guard !entry.name.isEmpty, ![".", "..", ".fileman-recycle-bin"].contains(entry.name),
                              !entry.name.contains("/"), entry.path == prefix + entry.name else { continue }
                        if entry.kind == .dir, entry.symlinkTarget == nil { folders.append(entry.path) }
                        if match.evaluate(with: entry.name) { results.append(entry) }
                    }
                }
            }
            try Task.checkCancellation()
            let sorted = try await FilemanRust.sortEntries(entries: results, sort: sort.rust)
            return (DirectoryListing(directoryPath: path, entries: Self.decodeEntries(sorted)), skipped)
        } catch { throw translated(error) }
    }

    public func prepareArchive(_ path: String, password: String? = nil) async throws {
        do { try await FilemanRust.prepareArchive(path: path, password: password) }
        catch { throw translated(error) }
    }

    public func archiveRoot(_ path: String) throws -> String {
        do { return try FilemanRust.archiveRoot(path: path) }
        catch { throw translated(error) }
    }

    public func pathSegments(deviceId: String, path: String) async throws -> [PathSegment] {
        try await FilemanRust.pathSegments(deviceId: deviceId, path: path).map {
            PathSegment(label: $0.label, fullPath: $0.fullPath, isArchiveRoot: $0.isArchiveRoot,
                        isInsideArchive: $0.isInsideArchive)
        }
    }
    public func parentPath(deviceId: String, path: String) async throws -> String? {
        try await FilemanRust.parentPath(deviceId: deviceId, path: path)
    }

    @MainActor public func recordLocation(device: String, name: String, path: String) {
        let defaults = UserDefaults.standard
        let key = "fileman.recentLocations"
        var recent = defaults.array(forKey: key) as? [[String: String]] ?? []
        recent.removeAll { $0["deviceId"] == device && $0["path"] == path }
        recent.insert(["deviceId": device, "path": path], at: 0)
        defaults.set(Array(recent.prefix(50)), forKey: key)
        favorites.withLock { items in
            items.removeAll { $0.kind == .recent && $0.deviceId == device && $0.path == path }
            guard !items.contains(where: { $0.deviceId == device && $0.path == path }) else { return }
            let index = items.firstIndex { $0.kind == .recent } ?? items.count
            items.insert(.init(id: "recent." + device + path, kind: .recent, title: (path as NSString).lastPathComponent,
                               subtitle: name + " · " + path, deviceId: device, path: path), at: index)
            if items.count > index + 50 { items.removeLast() }
        }
    }

    public func savedJumpSuggestions(query: String) -> [QuickJumpSuggestion] {
        let saved = favorites.withLock { $0 }
        let ordered = saved.filter { $0.kind == .recent } + saved.filter { $0.kind != .recent }
        return query.isEmpty ? ordered : ordered.compactMap { item -> (QuickJumpSuggestion, Int)? in
            let scores = [item.title ?? "", item.path, item.subtitle ?? ""].compactMap { PaletteMatch.score(query, in: $0) }
            guard let best = scores.max() else { return nil }
            return (item, best)
        }.sorted { $0.1 > $1.1 }.map { $0.0 }
    }

    public func quickJumpSuggestions(query: String) async -> [QuickJumpSuggestion] {
        var choices = savedJumpSuggestions(query: query)
        if query.hasPrefix("/") || query.hasPrefix("~") {
            let path = (query as NSString).expandingTildeInPath
            if (try? await isDirectory(deviceId: "local", path: path)) == true {
                choices.insert(.init(id: "path." + path, kind: .folder, title: path, deviceId: "local", path: path), at: 0)
            }
        }
        return choices
    }

    public func isDirectory(deviceId: String, path: String) async throws -> Bool {
        do { return try await FilemanRust.isDirectory(deviceId: deviceId, path: path) }
        catch { throw translated(error) }
    }

    public func resolvePreviewFile(deviceId: String, path: String) async throws -> PreviewFileHandle {
        do {
            let handle = try await FilemanRust.resolvePreviewFile(deviceId: deviceId, path: path)
            return .init(id: handle.id, localPath: URL(fileURLWithPath: handle.localPath),
                         isTempCache: handle.isTempCache, size: handle.size)
        } catch { throw translated(error) }
    }
    public func releasePreviewFile(_ handle: PreviewFileHandle) async {
        try? await FilemanRust.releasePreviewFile(handle: .init(id: handle.id, localPath: handle.localPath.path,
                                                                isTempCache: handle.isTempCache, size: handle.size))
    }

    public func perform(_ request: FileRequest) async throws -> FileResult {
        try await perform(request, returningPartialMoves: false)
    }

    public func perform(_ request: FileRequest, returningPartialMoves: Bool) async throws -> FileResult {
        let id = try await enqueue(request)
        return try await completedTask(id, returningPartialMoves: returningPartialMoves)
    }

    // The create sheet should stay open for validation or enqueue errors.
    // Waiting for the worker here would trap a paused queue behind the sheet.
    public func enqueueCreation(_ request: FileRequest) async throws -> @Sendable () async throws -> FileResult {
        guard request.operation == .mkdir || request.operation == .touch else {
            throw CoreError.protocolError("Expected a create request")
        }
        let id = try await enqueue(request)
        return { [self] in try await completedTask(id) }
    }

    private func enqueue(_ request: FileRequest) async throws -> String {
        let conflict: FilemanRust.ConflictStrategy = switch request.conflict {
        case .skip: .skip
        case .overwrite: .overwrite
        case .rename: .rename
        }
        do {
            return try await FilemanRust.enqueueTask(params: .init(
                video: request.video.map { .init(quality: $0.quality.rawValue,
                                                 resolution: $0.resolution.rawValue, suffix: $0.suffix) },
                opType: request.operation.rust, sourceDeviceId: request.deviceID, targetDeviceId: request.targetDeviceID,
                sourcePaths: request.paths, destination: request.destination, name: request.name, conflict: conflict,
                renameNames: request.renameNames), archivePassword: request.archivePassword)
        } catch { throw translated(error) }
    }

    public func copyArchiveMember(_ path: String, targetDeviceID: String, directory: String) async throws -> [String] {
        do {
            let id = try await FilemanRust.copyArchiveMember(path: path, targetDeviceId: targetDeviceID,
                                                             directory: directory)
            return try await completedTask(id).destinations
        } catch { throw translated(error) }
    }

    /// Finder supplies the final URL. Never substitute the source name or return a preview cache.
    public func exportForFilePromise(deviceID: String, path: String, to destination: URL) async throws {
        guard destination.isFileURL, destination.host == nil || destination.host == "" || destination.host == "localhost"
        else { throw CoreError.protocolError("Expected a local file URL") }
        do {
            let id = try await FilemanRust.exportForFilePromise(deviceId: deviceID, path: path,
                                                               destination: destination.path)
            let result = try await completedTask(id)
            guard result.destinations == [destination.path] else { throw CoreError.io("Promise was not delivered") }
        } catch { throw translated(error) }
    }

    public func canOfferImport() async -> Bool {
        (try? await FilemanRust.canOfferImport()) == true
    }

    public func importElectronConfig(at url: URL) async throws -> String {
        do { return try await FilemanRust.migrateElectronConfig(path: url.path) }
        catch { throw translated(error) }
    }

    public func createClipboardFile(device: String, directory: String, name: String, data: Data) async throws -> String {
        do {
            return try await FilemanRust.createClipboardFile(deviceId: device, directory: directory, name: name, bytes: data)
        } catch { throw translated(error) }
    }

    public func captureScreen(_ deviceID: String) async throws -> Data {
        do { return try await FilemanRust.captureDeviceScreen(deviceId: deviceID) }
        catch { throw translated(error) }
    }

    public func installHAP(source: String, target: String, paths: [String]) async throws -> FileResult {
        do {
            let id = try await FilemanRust.enqueueHapInstall(sourceDeviceId: source, target: target, paths: paths)
            return try await completedTask(id)
        } catch { throw translated(error) }
    }

    public func installAPK(source: String, serial: String, port: UInt16?, paths: [String]) async throws -> FileResult {
        do {
            let id = try await FilemanRust.enqueueApkInstall(sourceDeviceId: source, serial: serial,
                                                           port: port, paths: paths)
            return try await completedTask(id)
        } catch { throw translated(error) }
    }

    public func canRetry(_ id: String) -> Bool { FilemanRust.canRetry(taskId: id) }
    public func retryRequiresPassword(_ id: String) -> Bool { FilemanRust.retryRequiresPassword(taskId: id) }

    public func retry(_ id: String, password: String? = nil) async throws -> FileResult {
        do {
            let replacement: String
            if let password {
                replacement = try await FilemanRust.retryArchiveWithPassword(taskId: id, password: password)
            } else {
                replacement = try await FilemanRust.retryTask(taskId: id)
            }
            events.clearHistory(id: id)
            return try await completedTask(replacement)
        }
        catch { throw translated(error) }
    }

    public var canUndo: Bool { FilemanRust.canUndo() }
    public static func setDuplicateWord(_ word: String) {
        FilemanRust.setDuplicateWord(word: word)
    }

    public var undoableTaskID: String? { FilemanRust.undoableTaskId() }

    public func undoTask(_ id: String) async throws -> FileResult {
        do { return try await completedTask(FilemanRust.undoTask(taskId: id)) }
        catch { throw translated(error) }
    }

    public func undoLast() async throws -> FileResult {
        do { return try await completedTask(FilemanRust.undoLast()) }
        catch { throw translated(error) }
    }

    public func previewRename(paths: [String], deviceID: String = "local", prefix: String = "", find: String = "", replace: String = "",
                              start: Int64? = nil, step: Int64 = 1, padding: UInt8 = 0) async throws -> [RenamePreview] {
        do {
            let rule = FilemanRust.BatchRenameRule(prefix: prefix, find: find, replace: replace,
                                                   start: start, step: step, padding: padding)
            let rows = if deviceID == "local" {
                try await FilemanRust.previewBatchRename(paths: paths, rule: rule)
            } else {
                try await FilemanRust.previewRemoteRename(deviceId: deviceID, paths: paths, rule: rule)
            }
            return rows.map {
                RenamePreview(source: $0.sourcePath, name: $0.newName, conflict: $0.conflict)
            }
        } catch { throw translated(error) }
    }

    func completedTask(_ id: String, returningPartialMoves: Bool = false) async throws -> FileResult {
        do {
            let result = try await withTaskCancellationHandler {
                try await FilemanRust.waitTask(taskId: id)
            } onCancel: {
                self.cancelTask(id)
            }
            // A clipboard move can commit some items before cancellation or an error.
            // Return the committed source paths for clipboard cleanup, but no selection.
            if returningPartialMoves, result.opType == .move, result.status != .completed,
               result.progress.itemResults.contains(where: { $0.status == "completed" }) {
                return FileResult(task: .init(result), destinations: [])
            }
            if result.status == .cancelled { throw CoreError.cancelled }
            if result.status == .failed, result.opType == .appInstall {
                throw CoreError.io(result.progress.itemResults.compactMap(\.error).first ?? result.error ?? "APK_INSTALL_FAILED")
            }
            guard result.status == .completed else { throw CoreError.io(result.error ?? id) }
            let destinations = result.progress.itemResults.compactMap { $0.status == "completed" ? $0.targetPath : nil }
            return FileResult(task: .init(result), destinations: destinations)
        } catch { throw translated(error) }
    }

    public var hasActiveTasks: Bool { FilemanRust.activeTaskCount() > 0 }
    public func currentTasks() async -> [FileTaskSnapshot] { events.tasks }
    public func taskUpdates() -> AsyncStream<[FileTaskSnapshot]> { events.updates() }
    public func cancelTask(_ id: String) { _ = FilemanRust.cancelTask(taskId: id) }
    public func setPaused(_ paused: Bool) throws { try FilemanRust.pauseQueue(paused: paused) }
    public func isQueuePaused() throws -> Bool { try FilemanRust.isQueuePaused() }
    public func clearHistory() throws {
        try FilemanRust.clearHistory()
        events.clearHistory()
    }
    public func shutdown() {
        try? FilemanRust.shutdown()
        events.finish()
    }
}

public struct RenamePreview: Sendable, Identifiable {
    public var id: String { source }
    public let source: String
    public let name: String
    public let conflict: Bool
}

public protocol FileMetadataClient: Sendable {
    func workspace() async throws -> WorkspaceBootstrap
    func observe(deviceID: String, path: String, changed: @escaping @MainActor @Sendable () -> Void) -> DirectoryObserver
    func relativePaths(from: String, paths: [String]) -> [String]
    func setFavorite(deviceID: String, path: String, enabled: Bool) async throws
    func setTags(deviceID: String, paths: [String], tags: [FileColorTag]) async throws
    func symlink(deviceID: String, directory: String, name: String, target: String) async throws
    func chmod(deviceID: String, path: String, mode: UInt32, recursive: Bool) async throws -> [String]
}

/// Always balance a successful watch registration, even if the pane disappears
/// while the FSEvents subscription is being created.
public final class DirectoryObserver: Sendable {
    private let stop: @Sendable () -> Void
    fileprivate init(stop: @escaping @Sendable () -> Void) { self.stop = stop }
    deinit { stop() }
}

extension LiveFilemanCore: FileMetadataClient {
    public func observe(deviceID: String, path: String,
                        changed: @escaping @MainActor @Sendable () -> Void) -> DirectoryObserver {
        let id = UUID()
        events.directoryEvents.withLock { callbacks in
            callbacks[id] = { device, dir in
                if device == deviceID && dir == path { Task { @MainActor in changed() } }
            }
        }
        let start = Task { try await FilemanRust.watchDir(deviceId: deviceID, path: path) }
        return DirectoryObserver { [events] in
            events.directoryEvents.withLock { $0[id] = nil }
            Task {
                try await start.value
                try await FilemanRust.unwatchDir(deviceId: deviceID, path: path)
            }
        }
    }

    public func relativePaths(from: String, paths: [String]) -> [String] {
        FilemanRust.relativePaths(fromDir: from, paths: paths)
    }
    public func editFavorite(_ item: SidebarEntry, name: String? = nil, up: Bool = false) async throws {
        do { try await FilemanRust.editFavorite(deviceId: item.deviceId, path: item.path, name: name, up: up) }
        catch { throw translated(error) }
    }

    public func setFavorite(deviceID: String, path: String, enabled: Bool) async throws {
        do { try await FilemanRust.setFavorite(deviceId: deviceID, path: path, enabled: enabled) }
        catch { throw translated(error) }
    }
    private static func rustTag(_ tag: FileColorTag) -> FilemanRust.FileColorTag {
        switch tag {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .blue: .blue
        case .purple: .purple
        case .gray: .gray
        case .teal: .teal
        }
    }

    public func taggedPaths(deviceID: String, tag: FileColorTag) async throws -> [String] {
        do {
            let entries = try await FilemanRust.findFilesByTags(deviceId: deviceID, tag: Self.rustTag(tag))
            return entries.map(\.path)
        } catch { throw translated(error) }
    }

    public func setTags(deviceID: String, paths: [String], tags: [FileColorTag]) async throws {
        let colors = tags.map { Self.rustTag($0) }
        do { try await FilemanRust.setFileTags(deviceId: deviceID, paths: paths, tags: colors) }
        catch { throw translated(error) }
    }
    public func symlink(deviceID: String, directory: String, name: String, target: String) async throws {
        do { try await FilemanRust.symlink(deviceId: deviceID, directory: directory, name: name, target: target) }
        catch { throw translated(error) }
    }
    public func chmod(deviceID: String, path: String, mode: UInt32, recursive: Bool) async throws -> [String] {
        do { return try await FilemanRust.chmod(deviceId: deviceID, path: path, mode: mode, recursive: recursive) }
        catch { throw translated(error) }
    }
}

private extension DeviceConfig {
    init(_ value: FilemanRust.DeviceConfig) {
        self.init(host: value.host, port: value.port, username: value.username, rootPath: value.rootPath,
                  share: value.share, domain: value.domain, url: value.url)
    }
}

public struct RemoteConnection: Identifiable, Sendable {
    public var id: String
    public var type: DeviceType
    public var name: String
    public var config: DeviceConfig
    public var fingerprint: String?
    public var privateKeyPath: String?

    public init(id: String = UUID().uuidString, type: DeviceType, name: String, config: DeviceConfig,
                fingerprint: String? = nil, privateKeyPath: String? = nil) {
        self.id = id
        self.type = type
        self.name = name
        self.config = config
        self.fingerprint = fingerprint
        self.privateKeyPath = privateKeyPath
    }
}

public typealias AndroidDevice = MobileTarget

public struct MobileTarget: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let authorized: Bool
}

public extension LiveFilemanCore {
    func recoverConnections(wake: Bool) async throws -> Bool {
        do { return try await FilemanRust.recoverConnections(wake: wake) }
        catch { throw translated(error) }
    }

    func refreshUSB(adbPort: UInt16? = nil) async throws -> Bool {
        do { return try await FilemanRust.refreshUsb(adbPort: adbPort) }
        catch { throw translated(error) }
    }

    func iosDevices() async throws -> [MobileTarget] {
        do {
            return try await FilemanRust.iosTargets().map {
                MobileTarget(id: $0.udid, name: "iOS", authorized: $0.paired)
            }
        } catch { throw translated(error) }
    }

    func pairIOS(_ udid: String) async throws {
        let deadline = ContinuousClock.now + .seconds(45)
        repeat {
            try Task.checkCancellation()
            do {
                if try await FilemanRust.pairIos(udid: udid) == .paired { return }
            } catch { throw translated(error) }
            try await Task.sleep(for: .seconds(1))
        } while ContinuousClock.now < deadline
        throw CoreError.pairingRequired(deviceId: udid)
    }

    func startADB() async throws {
        do { try await FilemanRust.startAdbServer() }
        catch { throw translated(error) }
    }

    func ohosDevices() async throws -> [MobileTarget] {
        do {
            return try await FilemanRust.ohosTargets().map {
                MobileTarget(id: $0, name: "HarmonyOS", authorized: true)
            }
        } catch { throw translated(error) }
    }

    func androidDevices(port: UInt16? = nil) async throws -> [MobileTarget] {
        do {
            return try await FilemanRust.androidTargets(port: port).map {
                MobileTarget(id: $0.serial, name: $0.name, authorized: $0.authorized)
            }
        } catch { throw translated(error) }
    }

    func fingerprint(host: String, port: UInt16) async throws -> String {
        do { return try await FilemanRust.sshHostKey(host: host, port: port) }
        catch { throw translated(error) }
    }

    func connections() async throws -> [RemoteConnection] {
        do {
            return try await FilemanRust.savedConnections().map { value in
                let config = value.config
                let type: DeviceType = switch config.deviceType {
                case .webdav: .webdav
                case .smb: .smb
                case .android: .android
                case .ohos: .ohos
                case .ios: .ios
                case .ssh: .ssh
                default: throw CoreError.unsupportedCapability(config.id)
                }
                return RemoteConnection(id: config.id, type: type, name: config.name, config: DeviceConfig(config),
                                        fingerprint: value.fingerprint, privateKeyPath: value.privateKeyPath)
            }
        } catch { throw translated(error) }
    }

    func saveConnection(_ device: RemoteConnection, password: String = "") async throws {
        let type: FilemanRust.DeviceType = switch device.type {
        case .ssh: .ssh
        case .webdav: .webdav
        case .smb: .smb
        case .android: .android
        case .ohos: .ohos
        case .ios: .ios
        default: throw CoreError.unsupportedCapability(device.id)
        }
        let c = device.config
        let config = FilemanRust.DeviceConfig(id: device.id, deviceType: type, name: device.name,
            host: c.host, port: c.port, username: c.username, rootPath: c.rootPath ?? "/",
            share: c.share, domain: c.domain, url: c.url)
        // A failed edit keeps the old key and connection intact.
        let credential = password.isEmpty ? nil : UUID().uuidString
        if let credential { try host.keychainSet(key: "fileman.device." + credential, value: password) }
        do {
            try await FilemanRust.saveConnection(settings: .init(config: config, fingerprint: device.fingerprint,
                privateKeyPath: device.privateKeyPath, credentialId: credential))
        } catch {
            if let credential { try? host.keychainDelete(key: "fileman.device." + credential) }
            throw translated(error)
        }
    }

    func connect(_ id: String) async throws {
        do { try await FilemanRust.connectDevice(deviceId: id) }
        catch { throw translated(error) }
    }

    func disconnect(_ id: String, forget: Bool = false) async throws {
        do { try await FilemanRust.disconnectDevice(deviceId: id, forget: forget) }
        catch { throw translated(error) }
    }
}
