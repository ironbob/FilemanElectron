import Foundation

/// The single UI-facing Core boundary. `MockFilemanCore` implements this for Phase 0;
/// `LiveFilemanCore` will wrap the UniFFI-generated bindings behind the same protocol.
public protocol FilemanCoreClient: Sendable {
    func bootstrap() async throws -> WorkspaceBootstrap
    func listDevices() async throws -> [Device]

    func listDirectory(
        deviceId: String,
        path: String,
        sort: SortSpec,
        query: String?
    ) async throws -> DirectoryListing

    func pathSegments(deviceId: String, path: String) async throws -> [PathSegment]
    func parentPath(deviceId: String, path: String) async throws -> String?
    func sortEntries(_ entries: [FileEntry], by sort: SortSpec) async -> [FileEntry]
    func searchFiles(deviceId: String, path: String, query: String) async throws -> [FileEntry]

    func quickJumpSuggestions(query: String) async -> [QuickJumpSuggestion]

    func resolvePreviewFile(deviceId: String, path: String) async throws -> PreviewFileHandle
    func releasePreviewFile(_ handle: PreviewFileHandle) async
    func sampleMediaHandle() async throws -> PreviewFileHandle

    func currentTasks() async -> [FileTaskSnapshot]
    func taskUpdates() -> AsyncStream<[FileTaskSnapshot]>

    func makeLogPlan(targetBytes: Int, chunkBytes: Int) async -> LogDocumentPlan
    func logChunk(for plan: LogDocumentPlan, index: Int) async -> LogChunk
}
