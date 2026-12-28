import Foundation

/// Shared presentation boundary. Only the explicit demo mode uses in-memory data.
public protocol FilemanCoreClient: Sendable {
    var metadata: (any FileMetadataClient)? { get }
    func bootstrap() async throws -> WorkspaceBootstrap
    func listDevices() async throws -> [Device]

    func listDirectory(
        deviceId: String,
        path: String,
        sort: SortSpec,
        query: String?,
        showHidden: Bool
    ) async throws -> DirectoryListing

    func pathSegments(deviceId: String, path: String) async throws -> [PathSegment]
    func parentPath(deviceId: String, path: String) async throws -> String?

    func quickJumpSuggestions(query: String) async -> [QuickJumpSuggestion]

    func resolvePreviewFile(deviceId: String, path: String) async throws -> PreviewFileHandle
    func releasePreviewFile(_ handle: PreviewFileHandle) async

    func currentTasks() async -> [FileTaskSnapshot]
    func taskUpdates() -> AsyncStream<[FileTaskSnapshot]>

    func isDirectory(deviceId: String, path: String) async throws -> Bool
    func perform(_ request: FileRequest) async throws -> FileResult
    func cancelTask(_ id: String)
    func setPaused(_ paused: Bool) throws
    func clearHistory() throws
    func shutdown()
}

public protocol DemoCoreClient: FilemanCoreClient {
    func makeLogPlan(targetBytes: Int, chunkBytes: Int) async -> LogDocumentPlan
    func logChunk(for plan: LogDocumentPlan, index: Int) async -> LogChunk
}

public struct VideoOptions: Sendable {
    public enum Quality: String, Sendable, CaseIterable { case high, standard, small }
    public enum Resolution: String, Sendable, CaseIterable { case keep, hd = "1080p", compact = "720p" }
    public var quality: Quality = .standard
    public var resolution: Resolution = .keep
    public var suffix = ""

    public init() {}
}

public struct FileRequest: Sendable {
    public let video: VideoOptions?
    public let operation: FileOperationType
    public let deviceID: String
    public let targetDeviceID: String
    public let paths: [String]
    public let destination: String?
    public let name: String?
    public let conflict: ConflictStrategy
    public let renameNames: [String]
    let archivePassword: String?

    public init(_ operation: FileOperationType, deviceID: String = "local", targetDeviceID: String? = nil,
                paths: [String] = [], destination: String? = nil, name: String? = nil, conflict: ConflictStrategy = .rename,
                renameNames: [String] = [], archivePassword: String? = nil, video: VideoOptions? = nil) {
        self.video = video
        self.operation = operation
        self.deviceID = deviceID
        self.targetDeviceID = targetDeviceID ?? deviceID
        self.paths = paths
        self.destination = destination
        self.name = name
        self.conflict = conflict
        self.renameNames = renameNames
        self.archivePassword = archivePassword
    }
}

public struct FileResult: Sendable {
    public let task: FileTaskSnapshot
    public let destinations: [String]
}

extension MockFilemanCore {
    public nonisolated var metadata: (any FileMetadataClient)? { nil }
    public func isDirectory(deviceId: String, path: String) async throws -> Bool {
        _ = try await listDirectory(deviceId: deviceId, path: path, sort: SortSpec(), query: nil)
        return true
    }
    public func perform(_ request: FileRequest) async throws -> FileResult { throw CoreError.readOnlyPath(path: "Demo") }
    public nonisolated func cancelTask(_ id: String) {}
    public nonisolated func setPaused(_ paused: Bool) throws { throw CoreError.readOnlyPath(path: "Demo") }
    public nonisolated func clearHistory() throws { throw CoreError.readOnlyPath(path: "Demo") }
    public nonisolated func shutdown() {}
}
