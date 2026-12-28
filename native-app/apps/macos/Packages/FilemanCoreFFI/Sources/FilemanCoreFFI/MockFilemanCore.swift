import Foundation

/// Deterministic in-memory core used for Phase 0 UI development, snapshots and the
/// 100k-row / 50 MB log stress POCs. All domain work (sorting, filtering, path
/// segmentation, plural-safe task progression) stays behind `FilemanCoreClient`.
public actor MockFilemanCore: DemoCoreClient {
    public static let localDeviceId = "local"
    public static let smbDeviceId = "nas"
    public static let sshDeviceId = "ssh"
    public static let webdavDeviceId = "webdav"
    public static let androidDeviceId = "android"
    public static let ohosDeviceId = "ohos"
    public static let iosDeviceId = "ios"

    private enum Paths {
        static let home = "/Users/demo"
        static let work = "/Users/demo/Work"
        static let src = "/Users/demo/Work/src"
        static let app = "/Users/demo/Work/src/app"
        static let core = "/Users/demo/Work/src/core"
        static let ui = "/Users/demo/Work/src/ui"
        static let design = "/Users/demo/Work/Design"
        static let docs = "/Users/demo/Work/Docs"
        static let releases = "/Users/demo/Work/Releases"
        static let videos = "/Users/demo/Work/Videos"
        static let desktop = "/Users/demo/Desktop"
        static let documents = "/Users/demo/Documents"
        static let downloads = "/Users/demo/Downloads"
        static let pictures = "/Users/demo/Pictures"
        static let movies = "/Users/demo/Movies"
        static let stress = "/Users/demo/Stress/100k"
        static let studioSSD = "/Volumes/StudioSSD"
        static let smbShare = "/媒体库"
        static let smb2026 = "/媒体库/2026"
        static let smb2025 = "/媒体库/2025"
        static let sshRoot = "/home/deploy/render-farm"
        static let androidRoot = "/sdcard"
        static let androidCamera = "/sdcard/DCIM/Camera"
        static let androidDownload = "/sdcard/Download"
        static let ohosRoot = "/storage/media/100/local/files"
        static let iosRoot = "/DCIM"
        static let tagsRoot = "/Tags"
    }

    private static let referenceDate = Date(timeIntervalSince1970: 1_797_990_000)
    private let devices: [Device]
    private let sections: [SidebarSectionModel]
    private let recentLocations: [QuickJumpSuggestion]
    private var tasks: [FileTaskSnapshot]
    private var taskSubscribers: [UUID: AsyncStream<[FileTaskSnapshot]>.Continuation] = [:]
    private var simulationTask: Task<Void, Never>?
    private var simulationTick = 0
    private var stressEntriesCache: [FileEntry]?

    public init() {
        let devices = Self.makeDevices()
        self.devices = devices
        self.sections = Self.makeSections(devices: devices)
        self.recentLocations = Self.makeRecentLocations()
        self.tasks = Self.makeInitialTasks()
    }

    deinit {
        simulationTask?.cancel()
    }

    // MARK: - Device & bootstrap

    public func bootstrap() async throws -> WorkspaceBootstrap {
        WorkspaceBootstrap(
            sections: sections,
            devices: devices,
            defaultLeft: PaneLocation(
                deviceId: Self.localDeviceId,
                path: Paths.work,
                title: "Work"
            ),
            defaultRight: PaneLocation(
                deviceId: Self.smbDeviceId,
                path: Paths.smb2026,
                title: "2026"
            ),
            recentLocations: recentLocations
        )
    }

    public func listDevices() async throws -> [Device] {
        devices
    }

    // MARK: - Directory reads

    public func listDirectory(
        deviceId: String,
        path: String,
        sort: SortSpec,
        query: String?,
        showHidden: Bool = true
    ) async throws -> DirectoryListing {
        let device = try deviceOrThrow(deviceId)
        try validateAvailability(device)

        let base = try entries(deviceId: deviceId, path: path)
        var visible = showHidden ? base : base.filter { !$0.name.hasPrefix(".") }
        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedQuery.isEmpty {
            visible = Self.filterEntries(visible, query: trimmedQuery)
        }
        let sorted = sortEntriesSync(visible, by: sort)
        if base.count < 10_000 {
            try? await Task.sleep(for: .milliseconds(30))
        }
        return DirectoryListing(directoryPath: path, entries: sorted, totalCount: base.count)
    }

    public func sortEntries(_ entries: [FileEntry], by sort: SortSpec) async -> [FileEntry] {
        sortEntriesSync(entries, by: sort)
    }

    public func searchFiles(deviceId: String, path: String, query: String) async throws -> [FileEntry] {
        let device = try deviceOrThrow(deviceId)
        try validateAvailability(device)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return sortEntriesSync(try entries(deviceId: deviceId, path: path), by: SortSpec())
        }
        let base = try entries(deviceId: deviceId, path: path)
        return sortEntriesSync(Self.filterEntries(base, query: trimmed), by: SortSpec())
    }

    public func pathSegments(deviceId: String, path: String) async throws -> [PathSegment] {
        guard let device = devices.first(where: { $0.id == deviceId }) else {
            throw CoreError.notFound(path: deviceId)
        }
        return Self.makePathSegments(device: device, path: path)
    }

    public func parentPath(deviceId: String, path: String) async throws -> String? {
        guard let device = devices.first(where: { $0.id == deviceId }) else {
            throw CoreError.notFound(path: deviceId)
        }
        return Self.makeParentPath(device: device, path: path)
    }

    public func quickJumpSuggestions(query: String) async -> [QuickJumpSuggestion] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return recentLocations }
        return recentLocations.filter { item in
            let haystack = [item.title ?? "", item.titleKey ?? "", item.subtitle ?? "", item.path]
                .joined(separator: " ")
                .localizedCaseInsensitiveContains(trimmed)
            return haystack
        }
    }

    // MARK: - Preview

    public func resolvePreviewFile(deviceId: String, path: String) async throws -> PreviewFileHandle {
        guard let device = devices.first(where: { $0.id == deviceId }) else {
            throw CoreError.notFound(path: deviceId)
        }
        try validateAvailability(device)
        let ext = (path as NSString).pathExtension.lowercased()
        if ["png", "heic", "jpg", "jpeg"].contains(ext) {
            let sample = ext == "png" ? "Poster" : "Travel"
            guard let url = Bundle.module.url(forResource: sample, withExtension: "png", subdirectory: "Samples")
            else { throw CoreError.notFound(path: path) }
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            return PreviewFileHandle(localPath: url, isTempCache: false, size: UInt64(size))
        }
        let mediaExtensions: Set<String> = ["mkv", "mp4", "mov", "webm", "flv", "m4v"]
        guard mediaExtensions.contains(ext) else {
            throw CoreError.unsupportedCapability("mock preview: \(ext)")
        }
        return try await sampleMediaHandle()
    }

    public func releasePreviewFile(_ handle: PreviewFileHandle) async {
        // Mock handles point at bundled read-only samples; nothing to evict.
    }

    public func sampleMediaHandle() async throws -> PreviewFileHandle {
        let bundle = Bundle.main
        let url = bundle.url(forResource: "coastline-4k-hevc", withExtension: "mkv", subdirectory: "Samples")
            ?? bundle.url(forResource: "coastline-4k-hevc", withExtension: "mkv")
        guard let url else {
            throw CoreError.notFound(path: "Samples/coastline-4k-hevc.mkv")
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        return PreviewFileHandle(localPath: url, isTempCache: false, size: size)
    }

    // MARK: - Tasks / throttled event stream (100 ms)

    public func currentTasks() async -> [FileTaskSnapshot] {
        tasks
    }

    public nonisolated func taskUpdates() -> AsyncStream<[FileTaskSnapshot]> {
        AsyncStream { continuation in
            let id = UUID()
            let task = Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                await self.addTaskSubscriber(id: id, continuation: continuation)
            }
            continuation.onTermination = { @Sendable [weak self] _ in
                task.cancel()
                Task { [weak self] in
                    await self?.removeTaskSubscriber(id: id)
                }
            }
        }
    }

    private func addTaskSubscriber(
        id: UUID,
        continuation: AsyncStream<[FileTaskSnapshot]>.Continuation
    ) {
        taskSubscribers[id] = continuation
        continuation.yield(tasks)
        startTaskSimulationIfNeeded()
    }

    private func removeTaskSubscriber(id: UUID) {
        taskSubscribers.removeValue(forKey: id)
    }

    private func startTaskSimulationIfNeeded() {
        guard simulationTask == nil else { return }
        simulationTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                await self?.tickTasks()
            }
        }
    }

    private func tickTasks() {
        simulationTick += 1
        let deltaTime = 0.1
        for index in tasks.indices where tasks[index].status == .running {
            var task = tasks[index]
            let phase = Double(simulationTick) * 0.35 + Double(index * 2)
            let jitter = 1.0 + 0.07 * sin(phase)
            let speed = max(256 * 1024, task.progress.speed * jitter)
            let remaining = task.progress.totalBytes &- task.progress.bytesTransferred
            let delta = min(UInt64(Double(remaining)), UInt64(speed * deltaTime))
            task.progress.speed = speed
            task.progress.bytesTransferred = min(task.progress.totalBytes, task.progress.bytesTransferred &+ delta)
            if task.progress.totalFiles > 0, let fraction = Optional(task.progress.fraction) {
                let nextIndex = min(task.progress.totalFiles, max(1, Int(fraction * Double(task.progress.totalFiles))))
                task.progress.currentFileIndex = nextIndex
            }
            if task.progress.bytesTransferred >= task.progress.totalBytes {
                task.status = .completed
                task.progress.speed = 0
            }
            tasks[index] = task
        }
        let snapshot = tasks
        for continuation in taskSubscribers.values {
            continuation.yield(snapshot)
        }
    }

    // MARK: - Log POC

    public func makeLogPlan(targetBytes: Int, chunkBytes: Int) async -> LogDocumentPlan {
        MockLogGenerator.plan(targetBytes: targetBytes, chunkBytes: chunkBytes)
    }

    public func logChunk(for plan: LogDocumentPlan, index: Int) async -> LogChunk {
        MockLogGenerator.chunk(for: plan, index: index)
    }

    // MARK: - Availability

    private func deviceOrThrow(_ deviceId: String) throws -> Device {
        guard let device = devices.first(where: { $0.id == deviceId }) else {
            throw CoreError.notFound(path: deviceId)
        }
        return device
    }

    private func validateAvailability(_ device: Device) throws {
        if device.status == .disconnected {
            throw CoreError.deviceOffline(deviceId: device.id)
        }
        if device.pairingStatus == .unpaired && device.deviceType == .ohos {
            throw CoreError.pairingRequired(deviceId: device.id)
        }
    }

    // MARK: - Entry trees

    private func entries(deviceId: String, path: String) throws -> [FileEntry] {
        if path.hasPrefix(Paths.tagsRoot + "/") {
            let raw = String(path.dropFirst(Paths.tagsRoot.count + 1))
            let tag = FileColorTag(rawValue: raw) ?? .blue
            return Self.entriesForTag(tag)
        }
        if let archiveSplit = Self.splitArchivePath(path) {
            return Self.fallbackEntries(deviceId: deviceId, path: archiveSplit.0 + "::" + archiveSplit.1)
        }
        switch deviceId {
        case Self.localDeviceId:
            if path == Paths.stress { return stressEntries() }
            return try Self.localEntries(path: path)
        case Self.smbDeviceId:
            return Self.smbEntries(path: path)
        case Self.sshDeviceId:
            return Self.sshEntries(path: path)
        case Self.androidDeviceId:
            return Self.androidEntries(path: path)
        case Self.ohosDeviceId:
            return Self.fallbackEntries(deviceId: deviceId, path: path)
        case Self.iosDeviceId:
            return Self.fallbackEntries(deviceId: deviceId, path: path)
        default:
            throw CoreError.notFound(path: path)
        }
    }

    private static func localEntries(path: String) throws -> [FileEntry] {
        switch path {
        case "/": return volumesAndUsersEntries()
        case Paths.home: return homeEntries()
        case Paths.work: return workEntries()
        case Paths.src: return srcEntries()
        case Paths.app: return appEntries()
        case Paths.core: return fallbackEntries(deviceId: localDeviceId, path: path, seed: 11)
        case Paths.ui: return fallbackEntries(deviceId: localDeviceId, path: path, seed: 23)
        case Paths.design: return designEntries()
        case Paths.docs: return docsEntries()
        case Paths.releases: return releasesEntries()
        case Paths.videos: return videosEntries()
        case Paths.desktop: return desktopEntries()
        case Paths.documents: return documentsEntries()
        case Paths.downloads: return downloadsEntries()
        case Paths.pictures: return picturesEntries()
        case Paths.movies: return moviesEntries()
        case Paths.studioSSD: return studioSSDEntries()
        default:
            let fullPath = path.hasPrefix("/") ? path : "/" + path
            if fullPath == Paths.work || fullPath.hasPrefix(Paths.work + "/") {
                return fallbackEntries(deviceId: localDeviceId, path: fullPath)
            }
            if fullPath == Paths.home || fullPath.hasPrefix(Paths.home + "/") {
                return fallbackEntries(deviceId: localDeviceId, path: fullPath)
            }
            throw CoreError.notFound(path: path)
        }
    }

    private static func smbEntries(path: String) -> [FileEntry] {
        switch path {
        case "/", "": return smbRootEntries()
        case "/媒体库": return smbShareEntries()
        case Paths.smb2026: return smb2026Entries()
        case Paths.smb2025: return fallbackEntries(deviceId: smbDeviceId, path: path, seed: 2025)
        default: return fallbackEntries(deviceId: smbDeviceId, path: path, seed: 61)
        }
    }

    private static func sshEntries(path: String) -> [FileEntry] {
        if path == "/" { return [makeEntry("/", "home", .dir, size: 0, hoursAgo: 24)] }
        if path == "/home" || path == "/home/deploy" {
            return [makeEntry("/home/deploy", "render-farm", .dir, size: 0, hoursAgo: 8)]
        }
        if path == Paths.sshRoot { return sshRootEntries() }
        return fallbackEntries(deviceId: sshDeviceId, path: path, seed: 77)
    }

    private static func androidEntries(path: String) -> [FileEntry] {
        switch path {
        case "/", "": return [makeEntry("/sdcard", "sdcard", .dir, size: 0, hoursAgo: 12)]
        case Paths.androidRoot: return androidRootEntries()
        case Paths.androidCamera: return androidCameraEntries()
        case Paths.androidDownload: return androidDownloadEntries()
        default: return fallbackEntries(deviceId: androidDeviceId, path: path, seed: 93)
        }
    }

    // MARK: - Curated listings

    private static func volumesAndUsersEntries() -> [FileEntry] {
        [
            makeEntry("/", "Applications", .dir, size: 0, hoursAgo: 4),
            makeEntry("/", "Library", .dir, size: 0, hoursAgo: 10),
            makeEntry("/", "System", .dir, size: 0, hoursAgo: 240),
            makeEntry("/", "Users", .dir, size: 0, hoursAgo: 22),
            makeEntry("/", "Volumes", .dir, size: 0, hoursAgo: 15),
            makeEntry("/", "private", .dir, size: 0, hoursAgo: 60, mode: 0o755)
        ]
    }

    private static func homeEntries() -> [FileEntry] {
        [
            makeEntry(Paths.home, "Work", .dir, size: 0, hoursAgo: 0.5, tags: [.blue], mode: 0o755),
            makeEntry(Paths.home, "Desktop", .dir, size: 0, hoursAgo: 1.5, mode: 0o755),
            makeEntry(Paths.home, "Documents", .dir, size: 0, hoursAgo: 6, mode: 0o755),
            makeEntry(Paths.home, "Downloads", .dir, size: 0, hoursAgo: 0.25, mode: 0o755),
            makeEntry(Paths.home, "Pictures", .dir, size: 0, hoursAgo: 16, mode: 0o755),
            makeEntry(Paths.home, "Movies", .dir, size: 0, hoursAgo: 20, tags: [.green], mode: 0o755),
            makeEntry(Paths.home, "Music", .dir, size: 0, hoursAgo: 40, mode: 0o755),
            makeEntry(Paths.home, "Stress", .dir, size: 0, hoursAgo: 28, tags: [.orange], mode: 0o755),
            makeEntry(Paths.home, ".zshrc", .file, size: 4_096, hoursAgo: 72),
            makeEntry(Paths.home, ".gitconfig", .file, size: 1_024, hoursAgo: 96)
        ]
    }

    private static func workEntries() -> [FileEntry] {
        let p = Paths.work
        return [
            makeEntry(p, "src", .dir, size: 0, hoursAgo: 2, tags: [.blue], mode: 0o755),
            makeEntry(p, "Design", .dir, size: 0, hoursAgo: 26, tags: [.purple], mode: 0o755),
            makeEntry(p, "Docs", .dir, size: 0, hoursAgo: 50, mode: 0o755),
            makeEntry(p, "Releases", .dir, size: 0, hoursAgo: 120, mode: 0o755),
            makeEntry(p, "Videos", .dir, size: 0, hoursAgo: 20, tags: [.green], mode: 0o755),
            makeEntry(p, "coastline-4k-hevc.mkv", .file, size: 1_284_505_600, hoursAgo: 1.1, tags: [.green], mode: 0o644),
            makeEntry(p, "gateway-12-23.log", .file, size: 52_428_800, hoursAgo: 0.4, mode: 0o644),
            makeEntry(p, "Package.swift", .file, size: 8_920, hoursAgo: 3.2, git: .modified, mode: 0o644),
            makeEntry(p, "README.md", .file, size: 12_480, hoursAgo: 18, mode: 0o644),
            makeEntry(p, "design-tokens.json", .file, size: 114_688, hoursAgo: 5.5, git: .modified, mode: 0o644),
            makeEntry(p, "CHANGELOG.md", .file, size: 24_320, hoursAgo: 30, git: .added, mode: 0o644),
            makeEntry(p, "roadmap-q1.pdf", .file, size: 4_812_800, hoursAgo: 44, tags: [.red], mode: 0o644),
            makeEntry(p, "brand-hero.png", .file, size: 3_145_728, hoursAgo: 7, tags: [.purple], mode: 0o644),
            makeEntry(p, "AppIcon.sketch", .file, size: 9_437_184, hoursAgo: 22, tags: [.purple], mode: 0o644),
            makeEntry(p, "benchmark-results.csv", .file, size: 86_016, hoursAgo: 8.4, git: .untracked, mode: 0o644),
            makeEntry(p, "release-notes.txt", .file, size: 2_048, hoursAgo: 72, mode: 0o644),
            makeEntry(p, "latest", .symlink, size: 0, hoursAgo: 93, mode: 0o755, symlinkTarget: "Releases/v2.4"),
            makeEntry(p, ".env.example", .file, size: 640, hoursAgo: 150, mode: 0o644)
        ]
    }

    private static func srcEntries() -> [FileEntry] {
        let p = Paths.src
        return [
            makeEntry(p, "app", .dir, size: 0, hoursAgo: 1.4, tags: [.blue], mode: 0o755),
            makeEntry(p, "core", .dir, size: 0, hoursAgo: 3.1, mode: 0o755),
            makeEntry(p, "ui", .dir, size: 0, hoursAgo: 2.8, tags: [.purple], mode: 0o755),
            makeEntry(p, "Main.swift", .file, size: 6_144, hoursAgo: 1.2, git: .modified, mode: 0o644),
            makeEntry(p, "Workspace.swift", .file, size: 31_744, hoursAgo: 2.2, git: .modified, mode: 0o644),
            makeEntry(p, "ThumbnailCache.swift", .file, size: 18_432, hoursAgo: 9, mode: 0o644),
            makeEntry(p, "README.md", .file, size: 4_096, hoursAgo: 36, mode: 0o644)
        ]
    }

    private static func appEntries() -> [FileEntry] {
        let p = Paths.app
        return [
            makeEntry(p, "WindowController.swift", .file, size: 21_504, hoursAgo: 0.8, git: .modified, mode: 0o644),
            makeEntry(p, "Toolbar.swift", .file, size: 14_336, hoursAgo: 1.9, git: .modified, mode: 0o644),
            makeEntry(p, "AppDelegate.swift", .file, size: 9_728, hoursAgo: 4.5, mode: 0o644),
            makeEntry(p, "Info.plist", .file, size: 1_492, hoursAgo: 12, mode: 0o644),
            makeEntry(p, "Assets.xcassets", .dir, size: 0, hoursAgo: 11, mode: 0o755)
        ]
    }

    private static func designEntries() -> [FileEntry] {
        let p = Paths.design
        return [
            makeEntry(p, "LiquidGlass.fig", .file, size: 22_020_096, hoursAgo: 25, tags: [.purple], mode: 0o644),
            makeEntry(p, "SidebarSpec.fig", .file, size: 8_388_608, hoursAgo: 28, tags: [.purple], mode: 0o644),
            makeEntry(p, "app-icon-1024.png", .file, size: 1_572_864, hoursAgo: 21, mode: 0o644),
            makeEntry(p, "motion-notes.md", .file, size: 7_168, hoursAgo: 31, mode: 0o644)
        ]
    }

    private static func docsEntries() -> [FileEntry] {
        let p = Paths.docs
        return [
            makeEntry(p, "architecture.md", .file, size: 36_864, hoursAgo: 48, mode: 0o644),
            makeEntry(p, "ffi-contract.md", .file, size: 27_648, hoursAgo: 49, mode: 0o644),
            makeEntry(p, "ui-spec.md", .file, size: 22_528, hoursAgo: 47, mode: 0o644),
            makeEntry(p, "q1-okrs.key", .file, size: 14_745_600, hoursAgo: 52, mode: 0o644)
        ]
    }

    private static func releasesEntries() -> [FileEntry] {
        let p = Paths.releases
        return [
            makeEntry(p, "v2.4", .dir, size: 0, hoursAgo: 120, tags: [.green], mode: 0o755),
            makeEntry(p, "v2.3", .dir, size: 0, hoursAgo: 620, mode: 0o755),
            makeEntry(p, "Fileman-2.4.dmg", .file, size: 114_294_784, hoursAgo: 119, tags: [.green], mode: 0o644),
            makeEntry(p, "notes-2.4.md", .file, size: 5_632, hoursAgo: 119, mode: 0o644)
        ]
    }

    private static func videosEntries() -> [FileEntry] {
        let p = Paths.videos
        return [
            makeEntry(p, "coastline-4k-hevc.mkv", .file, size: 1_284_505_600, hoursAgo: 18, tags: [.green], mode: 0o644),
            makeEntry(p, "studio-tour-prores.mov", .file, size: 8_589_934_592, hoursAgo: 30, tags: [.green], mode: 0o644),
            makeEntry(p, "launch-keynote.mp4", .file, size: 2_147_483_648, hoursAgo: 60, mode: 0o644),
            makeEntry(p, "poster.png", .file, size: 4_194_304, hoursAgo: 18, mode: 0o644)
        ]
    }

    private static func desktopEntries() -> [FileEntry] {
        let p = Paths.desktop
        return [
            makeEntry(p, "Screenshots", .dir, size: 0, hoursAgo: 3, mode: 0o755),
            makeEntry(p, "todo.md", .file, size: 1_536, hoursAgo: 0.7, git: .modified, mode: 0o644),
            makeEntry(p, "mockup.png", .file, size: 5_242_880, hoursAgo: 9, tags: [.purple], mode: 0o644),
            makeEntry(p, "meeting-notes.txt", .file, size: 3_072, hoursAgo: 26, mode: 0o644)
        ]
    }

    private static func documentsEntries() -> [FileEntry] {
        let p = Paths.documents
        return [
            makeEntry(p, "Invoices", .dir, size: 0, hoursAgo: 70, mode: 0o755),
            makeEntry(p, "Contracts", .dir, size: 0, hoursAgo: 210, mode: 0o755),
            makeEntry(p, "spec-draft.pdf", .file, size: 3_145_728, hoursAgo: 6, mode: 0o644),
            makeEntry(p, "budget-2027.numbers", .file, size: 918_528, hoursAgo: 14, mode: 0o644),
            makeEntry(p, "welcome.md", .file, size: 2_048, hoursAgo: 300, mode: 0o644)
        ]
    }

    private static func downloadsEntries() -> [FileEntry] {
        let p = Paths.downloads
        return [
            makeEntry(p, "Swift-6.2-Release.pdf", .file, size: 12_582_912, hoursAgo: 0.8, mode: 0o644),
            makeEntry(p, "sample-footage.mkv", .file, size: 786_432_000, hoursAgo: 5, tags: [.green], mode: 0o644),
            makeEntry(p, "design-assets.zip", .file, size: 64_487_424, hoursAgo: 11, mode: 0o644),
            makeEntry(p, "fileman-notes.txt", .file, size: 2_560, hoursAgo: 3, mode: 0o644)
        ]
    }

    private static func picturesEntries() -> [FileEntry] {
        let p = Paths.pictures
        return [
            makeEntry(p, "2026-12 Iceland", .dir, size: 0, hoursAgo: 16, tags: [.blue], mode: 0o755),
            makeEntry(p, "studio-shoot.heic", .file, size: 8_912_896, hoursAgo: 2, tags: [.purple], mode: 0o644),
            makeEntry(p, "wallpaper-abstract.heic", .file, size: 6_291_456, hoursAgo: 72, mode: 0o644),
            makeEntry(p, "team-offsite.jpg", .file, size: 4_194_304, hoursAgo: 96, mode: 0o644)
        ]
    }

    private static func moviesEntries() -> [FileEntry] {
        let p = Paths.movies
        return [
            makeEntry(p, "coastline-4k-hevc.mkv", .file, size: 1_284_505_600, hoursAgo: 20, tags: [.green], mode: 0o644),
            makeEntry(p, "city-night-8k.webm", .file, size: 2_684_354_560, hoursAgo: 48, mode: 0o644),
            makeEntry(p, "conference-talk.mov", .file, size: 4_294_967_296, hoursAgo: 80, mode: 0o644)
        ]
    }

    private static func studioSSDEntries() -> [FileEntry] {
        let p = Paths.studioSSD
        return [
            makeEntry(p, "Projects", .dir, size: 0, hoursAgo: 5, tags: [.blue], mode: 0o755),
            makeEntry(p, "Footage", .dir, size: 0, hoursAgo: 8, tags: [.green], mode: 0o755),
            makeEntry(p, "Exports", .dir, size: 0, hoursAgo: 12, mode: 0o755),
            makeEntry(p, "project-backup-12-22.tar.zst", .file, size: 21_474_836_480, hoursAgo: 13, mode: 0o644)
        ]
    }

    private static func smbRootEntries() -> [FileEntry] {
        [
            makeEntry("/", "媒体库", .dir, size: 0, hoursAgo: 4, tags: [.blue], mode: 0o755),
            makeEntry("/", "团队共享", .dir, size: 0, hoursAgo: 28, mode: 0o755),
            makeEntry("/", "Time Machine", .dir, size: 0, hoursAgo: 2, mode: 0o755)
        ]
    }

    private static func smbShareEntries() -> [FileEntry] {
        let p = Paths.smbShare
        return [
            makeEntry(p, "2026", .dir, size: 0, hoursAgo: 3, tags: [.blue], mode: 0o755),
            makeEntry(p, "2025", .dir, size: 0, hoursAgo: 4_400, mode: 0o755),
            makeEntry(p, "纪录片", .dir, size: 0, hoursAgo: 30, tags: [.green], mode: 0o755),
            makeEntry(p, "家庭影像", .dir, size: 0, hoursAgo: 60, mode: 0o755),
            makeEntry(p, "README.txt", .file, size: 1_280, hoursAgo: 900, mode: 0o644)
        ]
    }

    private static func smb2026Entries() -> [FileEntry] {
        let p = Paths.smb2026
        return [
            makeEntry(p, "电影", .dir, size: 0, hoursAgo: 4, tags: [.blue], mode: 0o755),
            makeEntry(p, "剧集", .dir, size: 0, hoursAgo: 12, mode: 0o755),
            makeEntry(p, "纪录片", .dir, size: 0, hoursAgo: 28, tags: [.green], mode: 0o755),
            makeEntry(p, "原盘", .dir, size: 0, hoursAgo: 70, tags: [.purple], mode: 0o755),
            makeEntry(p, "海岸线 4K HEVC.mkv", .file, size: 18_790_000_000, hoursAgo: 1.2, tags: [.green], mode: 0o644),
            makeEntry(p, "蓝色星球 S01E01.mkv", .file, size: 4_402_653_184, hoursAgo: 6, mode: 0o644),
            makeEntry(p, "沙丘 第二部分 4K.mkv", .file, size: 22_548_578_304, hoursAgo: 9, tags: [.blue], mode: 0o644),
            makeEntry(p, "旅行照片.heic", .file, size: 25_165_824, hoursAgo: 2.4, tags: [.orange], mode: 0o644),
            makeEntry(p, "音乐会 ProRes.mov", .file, size: 96_636_518_400, hoursAgo: 15, tags: [.purple], mode: 0o644),
            makeEntry(p, "原声带.flac", .file, size: 412_090_368, hoursAgo: 18, mode: 0o644),
            makeEntry(p, "海报.png", .file, size: 12_582_912, hoursAgo: 13, mode: 0o644),
            makeEntry(p, "片单.md", .file, size: 3_840, hoursAgo: 5, mode: 0o644)
        ]
    }

    private static func sshRootEntries() -> [FileEntry] {
        let p = Paths.sshRoot
        return [
            makeEntry(p, "jobs", .dir, size: 0, hoursAgo: 1, tags: [.blue], mode: 0o755),
            makeEntry(p, "cache", .dir, size: 0, hoursAgo: 2, mode: 0o755),
            makeEntry(p, "logs", .dir, size: 0, hoursAgo: 0.5, tags: [.orange], mode: 0o755),
            makeEntry(p, "render-queue.toml", .file, size: 4_096, hoursAgo: 0.8, git: .modified, mode: 0o644),
            makeEntry(p, "worker-01.log", .file, size: 18_874_368, hoursAgo: 0.2, mode: 0o644),
            makeEntry(p, "deploy.sh", .file, size: 2_816, hoursAgo: 72, mode: 0o755)
        ]
    }

    private static func androidRootEntries() -> [FileEntry] {
        let p = Paths.androidRoot
        return [
            makeEntry(p, "DCIM", .dir, size: 0, hoursAgo: 3, tags: [.blue], mode: 0o755),
            makeEntry(p, "Download", .dir, size: 0, hoursAgo: 6, mode: 0o755),
            makeEntry(p, "Documents", .dir, size: 0, hoursAgo: 24, mode: 0o755),
            makeEntry(p, "Pictures", .dir, size: 0, hoursAgo: 11, mode: 0o755),
            makeEntry(p, "Music", .dir, size: 0, hoursAgo: 50, mode: 0o755),
            makeEntry(p, "Movies", .dir, size: 0, hoursAgo: 70, mode: 0o755)
        ]
    }

    private static func androidCameraEntries() -> [FileEntry] {
        let p = Paths.androidCamera
        return [
            makeEntry(p, "IMG_20261222_184501.jpg", .file, size: 6_815_744, hoursAgo: 14, tags: [.green], mode: 0o644),
            makeEntry(p, "IMG_20261222_184527.jpg", .file, size: 7_340_032, hoursAgo: 14, mode: 0o644),
            makeEntry(p, "VID_20261223_091204.mp4", .file, size: 188_743_680, hoursAgo: 1.4, tags: [.green], mode: 0o644),
            makeEntry(p, "IMG_20261223_091520.heic", .file, size: 4_587_520, hoursAgo: 1.1, mode: 0o644)
        ]
    }

    private static func androidDownloadEntries() -> [FileEntry] {
        let p = Paths.androidDownload
        return [
            makeEntry(p, "Fileman-2.4.apk", .file, size: 28_311_552, hoursAgo: 2, tags: [.purple], mode: 0o644),
            makeEntry(p, "travel-guide.pdf", .file, size: 8_388_608, hoursAgo: 30, mode: 0o644),
            makeEntry(p, "voice-memo.m4a", .file, size: 3_145_728, hoursAgo: 4, mode: 0o644)
        ]
    }

    private static func entriesForTag(_ tag: FileColorTag) -> [FileEntry] {
        let pool = workEntries() + videosEntries() + smb2026Entries() + designEntries()
            + androidCameraEntries() + downloadsEntries() + desktopEntries()
        let matching = pool.filter { $0.colorTags.contains(tag) }
        if !matching.isEmpty { return matching }
        return (1...4).map { index in
            makeEntry(
                Paths.tagsRoot + "/" + tag.rawValue,
                "\(tag.rawValue)-asset-\(index).png",
                .file,
                size: UInt64(index) * 1_048_576,
                hoursAgo: Double(index * 7),
                tags: [tag],
                mode: 0o644
            )
        }
    }

    // MARK: - 100,000 entry stress directory

    private func stressEntries() -> [FileEntry] {
        if let cached = stressEntriesCache { return cached }
        let built = Self.makeStressEntries()
        stressEntriesCache = built
        return built
    }

    private static func makeStressEntries() -> [FileEntry] {
        let extensions = ["png", "mkv", "json", "pdf", "zip", "swift", "heic", "log"]
        let base = referenceDate.timeIntervalSince1970
        let parent = Paths.stress
        var result: [FileEntry] = []
        result.reserveCapacity(100_000)
        for index in 0..<100_000 {
            let modified = Date(timeIntervalSince1970: base - Double((index * 37) % 1_440) * 60 - Double(index % 59))
            if index % 1_000 == 0 {
                let name = "batch-\(Self.padded(index / 1_000, width: 3))"
                result.append(FileEntry(
                    name: name,
                    path: parent + "/" + name,
                    kind: .dir,
                    size: 0,
                    modifiedTime: modified,
                    createdTime: modified.addingTimeInterval(-86_400),
                    mode: 0o755,
                    fileExtension: nil,
                    colorTags: index % 5_000 == 0 ? [.blue] : []
                ))
            } else {
                let ext = extensions[index % extensions.count]
                let name = "asset-\(Self.padded(index, width: 6)).\(ext)"
                let size = UInt64(4_096 + (index * 79_139) % 268_435_456)
                result.append(FileEntry(
                    name: name,
                    path: parent + "/" + name,
                    kind: .file,
                    size: size,
                    modifiedTime: modified,
                    createdTime: modified.addingTimeInterval(-172_800),
                    mode: 0o644,
                    fileExtension: ext,
                    colorTags: index % 4_999 == 0 ? [.purple] : []
                ))
            }
        }
        return result
    }

    private static func padded(_ value: Int, width: Int) -> String {
        let text = String(value)
        if text.count >= width { return text }
        return String(repeating: "0", count: width - text.count) + text
    }

    // MARK: - Fallback synthetic folders

    private static func fallbackEntries(deviceId: String, path: String, seed: Int = 0) -> [FileEntry] {
        let hash = stableHash(path) &+ UInt64(seed)
        let p = path == "/" ? "" : path
        let names: [(String, FileKind, UInt64, String?)] = [
            ("Attachments", .dir, 0, nil),
            ("Notes", .dir, 0, nil),
            ("README.md", .file, 4_096, "md"),
            ("preview.png", .file, 2_621_440, "png"),
            ("data.json", .file, 48_128, "json"),
            ("handoff.pdf", .file, 1_572_864, "pdf"),
            ("archive.zip", .file, 16_777_216, "zip")
        ]
        return names.enumerated().map { offset, item in
            let (name, kind, baseSize, ext) = item
            let jitter = UInt64((hash + UInt64(offset) * 7_919) % 9_000)
            let size = kind == .dir ? 0 : baseSize + jitter * 1_024
            let hours = Double((hash + UInt64(offset) * 13) % 240)
            let fullPath = p.isEmpty ? "/" + name : p + "/" + name
            return FileEntry(
                name: name,
                path: fullPath,
                kind: kind,
                size: size,
                modifiedTime: referenceDate.addingTimeInterval(-hours * 3_600),
                createdTime: referenceDate.addingTimeInterval(-(hours + 480) * 3_600),
                mode: kind == .dir ? 0o755 : 0o644,
                fileExtension: ext
            )
        }
    }

    private static func stableHash(_ text: String) -> UInt64 {
        var hash: UInt64 = 5_381
        for scalar in text.unicodeScalars {
            hash = ((hash << 5) &+ hash) &+ UInt64(scalar.value)
        }
        return hash
    }

    // MARK: - Entry factory & sorting/filtering

    private static func makeEntry(
        _ parent: String,
        _ name: String,
        _ kind: FileKind,
        size: UInt64,
        hoursAgo: Double,
        tags: [FileColorTag] = [],
        git: GitStatusBadge? = nil,
        mode: UInt32 = 0o644,
        symlinkTarget: String? = nil
    ) -> FileEntry {
        let path: String
        if parent == "/" {
            path = "/" + name
        } else {
            path = parent + "/" + name
        }
        let modified = referenceDate.addingTimeInterval(-hoursAgo * 3_600)
        return FileEntry(
            name: name,
            path: path,
            kind: kind,
            size: size,
            modifiedTime: modified,
            createdTime: modified.addingTimeInterval(-86_400 * 14),
            mode: mode,
            symlinkTarget: symlinkTarget,
            gitStatus: git,
            colorTags: tags
        )
    }

    private static func filterEntries(_ entries: [FileEntry], query: String) -> [FileEntry] {
        entries.filter { entry in
            entry.name.localizedCaseInsensitiveContains(query)
                || (entry.fileExtension?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private func sortEntriesSync(_ entries: [FileEntry], by sort: SortSpec) -> [FileEntry] {
        entries.sorted { lhs, rhs in
            if sort.foldersFirst, lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory
            }
            let comparison = Self.compare(lhs, rhs, field: sort.field)
            if comparison == .orderedSame {
                let nameOrder = lhs.name.compare(
                    rhs.name,
                    options: [.caseInsensitive, .numeric, .widthInsensitive]
                )
                if nameOrder == .orderedSame { return lhs.path < rhs.path }
                return nameOrder == .orderedAscending
            }
            return sort.order == .ascending
                ? comparison == .orderedAscending
                : comparison == .orderedDescending
        }
    }

    private static func compare(_ lhs: FileEntry, _ rhs: FileEntry, field: SortSpec.Field) -> ComparisonResult {
        switch field {
        case .name:
            return lhs.name.compare(rhs.name, options: [.caseInsensitive, .numeric, .widthInsensitive])
        case .modified:
            if lhs.modifiedTime == rhs.modifiedTime { return .orderedSame }
            return lhs.modifiedTime < rhs.modifiedTime ? .orderedAscending : .orderedDescending
        case .size:
            if lhs.size == rhs.size { return .orderedSame }
            return lhs.size < rhs.size ? .orderedAscending : .orderedDescending
        case .kind:
            let lhsKey = lhs.fileExtension ?? lhs.kind.rawValue
            let rhsKey = rhs.fileExtension ?? rhs.kind.rawValue
            return lhsKey.compare(rhsKey, options: [.caseInsensitive, .numeric])
        }
    }

    // MARK: - Path segmentation (Core owns `::` handling)

    private static func splitArchivePath(_ path: String) -> (String, String)? {
        guard let range = path.range(of: "::") else { return nil }
        let file = String(path[..<range.lowerBound])
        let inner = String(path[range.upperBound...])
        return (file, inner)
    }

    private static func makePathSegments(device: Device, path: String) -> [PathSegment] {
        if let (archiveFile, inner) = splitArchivePath(path) {
            var segments = makePathSegments(device: device, path: archiveFile)
            let archiveName = (archiveFile as NSString).lastPathComponent
            let rootPath = archiveFile + "::"
            segments.append(PathSegment(
                label: archiveName,
                fullPath: rootPath,
                isArchiveRoot: true,
                isInsideArchive: false
            ))
            if !inner.isEmpty {
                var prefix = ""
                let parts = inner.split(separator: "/").map(String.init)
                for (index, part) in parts.enumerated() {
                    prefix += (index == 0 ? part : "/" + part)
                    segments.append(PathSegment(
                        label: part,
                        fullPath: rootPath + prefix,
                        isArchiveRoot: false,
                        isInsideArchive: true
                    ))
                }
            }
            return segments
        }

        if path.hasPrefix(Paths.tagsRoot + "/") || path == Paths.tagsRoot {
            let raw = path == Paths.tagsRoot ? "" : String(path.dropFirst(Paths.tagsRoot.count + 1))
            var segments = [PathSegment(label: "Tags", fullPath: Paths.tagsRoot)]
            if !raw.isEmpty {
                segments.append(PathSegment(label: "#" + raw, fullPath: Paths.tagsRoot + "/" + raw))
            }
            return segments
        }

        if device.deviceType == .local {
            if path == "/" {
                return [PathSegment(label: "Macintosh HD", fullPath: "/")]
            }
            if path == Paths.studioSSD || path.hasPrefix(Paths.studioSSD + "/") {
                var segments = [PathSegment(label: "Studio SSD", fullPath: Paths.studioSSD)]
                let remainder = path.dropFirst(Paths.studioSSD.count)
                var current = Paths.studioSSD
                for part in remainder.split(separator: "/").map(String.init) {
                    current += "/" + part
                    segments.append(PathSegment(label: part, fullPath: current))
                }
                return segments
            }
            var segments = [PathSegment(label: "Macintosh HD", fullPath: "/")]
            var current = ""
            for part in path.split(separator: "/").map(String.init) {
                current += "/" + part
                segments.append(PathSegment(label: part, fullPath: current))
            }
            return segments
        }

        var segments = [PathSegment(label: device.name, fullPath: "/")]
        var current = ""
        for part in path.split(separator: "/").map(String.init) {
            current += "/" + part
            segments.append(PathSegment(label: part, fullPath: current))
        }
        return segments
    }

    private static func makeParentPath(device: Device, path: String) -> String? {
        if let (archiveFile, inner) = splitArchivePath(path) {
            if inner.isEmpty { return archiveFile }
            var parts = inner.split(separator: "/").map(String.init)
            parts.removeLast()
            if parts.isEmpty { return archiveFile + "::" }
            return archiveFile + "::" + parts.joined(separator: "/")
        }
        if path == "/" || path.isEmpty { return nil }
        if path == Paths.tagsRoot { return nil }
        if path.hasPrefix(Paths.tagsRoot + "/") { return Paths.tagsRoot }
        if device.deviceType == .local {
            if path == Paths.studioSSD { return "/" }
            if path == "/Volumes" { return "/" }
        }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let slash = trimmed.lastIndex(of: "/") else { return nil }
        if slash == trimmed.startIndex { return "/" }
        let parent = String(trimmed[..<slash])
        return parent.isEmpty ? "/" : parent
    }

    // MARK: - Static seed data

    private static func makeDevices() -> [Device] {
        [
            Device(
                id: localDeviceId,
                deviceType: .local,
                name: "MacBook Pro",
                status: .connected,
                rootPath: "/",
                config: DeviceConfig(rootPath: "/"),
                pairingStatus: .paired,
                model: "MacBook Pro",
                capabilities: .local
            ),
            Device(
                id: smbDeviceId,
                deviceType: .smb,
                name: "Studio NAS",
                status: .connected,
                rootPath: "/",
                config: DeviceConfig(host: "192.168.1.20", username: "media", rootPath: "/", share: "media"),
                pairingStatus: .paired,
                model: "DS1823xs+",
                capabilities: .smb
            ),
            Device(
                id: sshDeviceId,
                deviceType: .ssh,
                name: "Render SSH",
                status: .connected,
                rootPath: Paths.sshRoot,
                config: DeviceConfig(host: "render.lan", port: 22, username: "deploy", rootPath: Paths.sshRoot),
                pairingStatus: .paired,
                model: "Mac Studio",
                capabilities: .ssh
            ),
            Device(
                id: webdavDeviceId,
                deviceType: .webdav,
                name: "WebDAV Cloud",
                status: .disconnected,
                rootPath: "/",
                config: DeviceConfig(rootPath: "/", url: "https://dav.example.com"),
                pairingStatus: .unpaired,
                capabilities: .webdav
            ),
            Device(
                id: androidDeviceId,
                deviceType: .android,
                name: "Pixel 9 Pro",
                status: .connected,
                rootPath: Paths.androidRoot,
                config: DeviceConfig(rootPath: Paths.androidRoot),
                pairingStatus: .paired,
                model: "Pixel 9 Pro",
                capabilities: .android
            ),
            Device(
                id: ohosDeviceId,
                deviceType: .ohos,
                name: "Mate 70 Pro",
                status: .connected,
                rootPath: Paths.ohosRoot,
                config: DeviceConfig(rootPath: Paths.ohosRoot),
                pairingStatus: .unpaired,
                model: "Mate 70 Pro",
                capabilities: .ohos
            ),
            Device(
                id: iosDeviceId,
                deviceType: .ios,
                name: "iPhone 17 Pro",
                status: .disconnected,
                rootPath: Paths.iosRoot,
                config: DeviceConfig(rootPath: Paths.iosRoot),
                pairingStatus: .unpaired,
                model: "iPhone 17 Pro",
                capabilities: .ios
            )
        ]
    }

    private static func makeSections(devices: [Device]) -> [SidebarSectionModel] {
        let favorites = SidebarSectionModel(
            id: "favorites",
            titleKey: "sidebar.favorites",
            entries: [
                SidebarEntry(
                    id: "fav.work",
                    kind: .favorite,
                    title: "Work",
                    deviceId: localDeviceId,
                    path: Paths.work
                ),
                SidebarEntry(
                    id: "fav.personal",
                    kind: .favorite,
                    titleKey: "native.sidebar.personal",
                    deviceId: localDeviceId,
                    path: Paths.home
                ),
                SidebarEntry(
                    id: "fav.desktop",
                    kind: .favorite,
                    titleKey: "native.sidebar.desktop",
                    deviceId: localDeviceId,
                    path: Paths.desktop
                ),
                SidebarEntry(
                    id: "fav.downloads",
                    kind: .favorite,
                    titleKey: "native.sidebar.downloads",
                    deviceId: localDeviceId,
                    path: Paths.downloads
                ),
                SidebarEntry(
                    id: "fav.documents",
                    kind: .favorite,
                    titleKey: "native.sidebar.documents",
                    deviceId: localDeviceId,
                    path: Paths.documents
                ),
                SidebarEntry(
                    id: "fav.pictures",
                    kind: .favorite,
                    titleKey: "native.sidebar.pictures",
                    deviceId: localDeviceId,
                    path: Paths.pictures
                ),
                SidebarEntry(
                    id: "fav.movies",
                    kind: .favorite,
                    titleKey: "native.sidebar.movies",
                    deviceId: localDeviceId,
                    path: Paths.movies
                ),
                SidebarEntry(
                    id: "fav.stress",
                    kind: .favorite,
                    titleKey: "native.sidebar.stress",
                    deviceId: localDeviceId,
                    path: Paths.stress
                )
            ]
        )

        let locations = SidebarSectionModel(
            id: "locations",
            titleKey: "sidebar.locations",
            entries: [
                SidebarEntry(
                    id: "loc.macintosh",
                    kind: .volume,
                    title: "Macintosh HD",
                    deviceId: localDeviceId,
                    path: "/"
                ),
                SidebarEntry(
                    id: "loc.studio",
                    kind: .volume,
                    title: "Studio SSD",
                    deviceId: localDeviceId,
                    path: Paths.studioSSD
                )
            ]
        )

        let devicePaths: [String: String] = [
            smbDeviceId: "/",
            sshDeviceId: Paths.sshRoot,
            webdavDeviceId: "/",
            androidDeviceId: Paths.androidRoot,
            ohosDeviceId: Paths.ohosRoot,
            iosDeviceId: Paths.iosRoot
        ]
        let deviceEntries = devices
            .filter { $0.deviceType != .local }
            .map { device in
                let subtitleKey: String?
                if device.deviceType == .ohos {
                    subtitleKey = "native.sidebar.unauthorized"
                } else if device.pairingStatus == .unpaired && device.status == .disconnected {
                    subtitleKey = "sidebar.pairUnpaired"
                } else {
                    subtitleKey = nil
                }
                return SidebarEntry(
                    id: "device.\(device.id)",
                    kind: .device(deviceId: device.id),
                    title: device.name,
                    subtitleKey: subtitleKey,
                    deviceId: device.id,
                    path: devicePaths[device.id] ?? device.rootPath,
                    deviceType: device.deviceType,
                    deviceStatus: device.status,
                    pairingStatus: device.pairingStatus
                )
            }
        let devicesSection = SidebarSectionModel(
            id: "devices",
            titleKey: "native.sidebar.devices",
            entries: deviceEntries
        )

        let tagsSection = SidebarSectionModel(
            id: "tags",
            titleKey: "native.sidebar.tags",
            entries: FileColorTag.allCases.map { tag in
                SidebarEntry(
                    id: "tag.\(tag.rawValue)",
                    kind: .tag(tag),
                    titleKey: "native.sidebar.tag.\(tag.rawValue)",
                    deviceId: localDeviceId,
                    path: Paths.tagsRoot + "/" + tag.rawValue,
                    tag: tag
                )
            }
        )

        return [favorites, locations, devicesSection, tagsSection]
    }

    private static func makeRecentLocations() -> [QuickJumpSuggestion] {
        [
            QuickJumpSuggestion(
                id: "recent.work",
                kind: .favorite,
                title: "Work",
                subtitle: Paths.work,
                deviceId: localDeviceId,
                path: Paths.work
            ),
            QuickJumpSuggestion(
                id: "recent.documents",
                kind: .recent,
                title: "Documents",
                subtitle: Paths.documents,
                deviceId: localDeviceId,
                path: Paths.documents
            ),
            QuickJumpSuggestion(
                id: "recent.downloads",
                kind: .recent,
                title: "Downloads",
                subtitle: Paths.downloads,
                deviceId: localDeviceId,
                path: Paths.downloads
            ),
            QuickJumpSuggestion(
                id: "recent.smb2026",
                kind: .favorite,
                title: "Studio NAS · 2026",
                subtitle: Paths.smb2026,
                deviceId: smbDeviceId,
                path: Paths.smb2026
            ),
            QuickJumpSuggestion(
                id: "recent.ssh",
                kind: .recent,
                title: "Render Farm",
                subtitle: Paths.sshRoot,
                deviceId: sshDeviceId,
                path: Paths.sshRoot
            ),
            QuickJumpSuggestion(
                id: "recent.android",
                kind: .recent,
                title: "Pixel 9 Pro · Camera",
                subtitle: Paths.androidCamera,
                deviceId: androidDeviceId,
                path: Paths.androidCamera
            ),
            QuickJumpSuggestion(
                id: "recent.videos",
                kind: .favorite,
                title: "Videos",
                subtitle: Paths.videos,
                deviceId: localDeviceId,
                path: Paths.videos
            )
        ]
    }

    private static func makeInitialTasks() -> [FileTaskSnapshot] {
        let now = referenceDate
        let copyTotal: UInt64 = 68_719_476_736
        let moveTotal: UInt64 = 12_884_901_888
        let archiveTotal: UInt64 = 3_221_225_472
        let convertTotal: UInt64 = 852_000_000

        let copyProgress = FileOperationProgress(
            currentFile: "海岸线 4K HEVC.mkv",
            currentFileIndex: 7,
            totalFiles: 18,
            bytesTransferred: UInt64(Double(copyTotal) * 0.42),
            totalBytes: copyTotal,
            speed: 52_428_800
        )
        let moveProgress = FileOperationProgress(
            currentFile: "旅行照片.heic",
            currentFileIndex: 23,
            totalFiles: 86,
            bytesTransferred: UInt64(Double(moveTotal) * 0.27),
            totalBytes: moveTotal,
            speed: 27_262_976
        )
        let archiveProgress = FileOperationProgress(
            currentFile: "Work",
            currentFileIndex: 0,
            totalFiles: 24,
            bytesTransferred: 0,
            totalBytes: archiveTotal,
            speed: 0
        )
        let completedProgress = FileOperationProgress(
            currentFile: "studio-tour-prores.mov",
            currentFileIndex: 1,
            totalFiles: 1,
            bytesTransferred: convertTotal,
            totalBytes: convertTotal,
            speed: 0
        )

        return [
            FileTaskSnapshot(
                id: "task-copy-1",
                opType: .copy,
                status: .running,
                progress: copyProgress,
                sourceDeviceId: localDeviceId,
                targetDeviceId: smbDeviceId,
                targetPath: Paths.smb2026,
                sourcePaths: [Paths.videos + "/coastline-4k-hevc.mkv"],
                createdAt: now.addingTimeInterval(-42)
            ),
            FileTaskSnapshot(
                id: "task-move-2",
                opType: .move,
                status: .running,
                progress: moveProgress,
                sourceDeviceId: localDeviceId,
                targetDeviceId: androidDeviceId,
                targetPath: Paths.androidDownload,
                sourcePaths: [Paths.pictures + "/2026-12 Iceland"],
                createdAt: now.addingTimeInterval(-31)
            ),
            FileTaskSnapshot(
                id: "task-archive-3",
                opType: .archive,
                status: .pending,
                progress: archiveProgress,
                sourceDeviceId: localDeviceId,
                targetDeviceId: localDeviceId,
                targetPath: Paths.releases,
                sourcePaths: [Paths.work],
                createdAt: now.addingTimeInterval(-12)
            ),
            FileTaskSnapshot(
                id: "task-convert-done",
                opType: .videoConvert,
                status: .completed,
                progress: completedProgress,
                sourceDeviceId: localDeviceId,
                targetDeviceId: localDeviceId,
                targetPath: Paths.releases,
                sourcePaths: [Paths.videos + "/studio-tour-prores.mov"],
                createdAt: now.addingTimeInterval(-1_420)
            )
        ]
    }
}
