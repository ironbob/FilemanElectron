import Foundation
@preconcurrency import FilemanRust

public final class RemoteFileDraft: @unchecked Sendable {
    private let document: FilemanRust.RemoteDocument
    public var original: Data { FilemanRust.remoteDocumentBytes(document: document) }

    public init(_ file: ToolFile) async throws {
        do { document = try await FilemanRust.openRemoteDocument(deviceId: file.deviceID, path: file.path) }
        catch { throw translated(error) }
    }

    public func commit(_ bytes: Data) async throws -> String {
        do { return try await FilemanRust.saveRemoteDocument(document: document, bytes: bytes) }
        catch { throw translated(error) }
    }
}
