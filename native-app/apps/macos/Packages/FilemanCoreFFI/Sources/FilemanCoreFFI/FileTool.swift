import Foundation
@preconcurrency import FilemanRust

public struct ToolFile: Sendable, Equatable {
    public let deviceID: String
    public let path: String
    public init(deviceID: String = "local", path: String) {
        self.deviceID = deviceID
        self.path = path
    }
}

public struct ChecksumProgress: Sendable, Equatable {
    public let index: Int
    public let completed: UInt64
    public let total: UInt64
}

final class ByteObserver: FilemanRust.ChecksumObserver, Sendable {
    let report: @Sendable (ChecksumProgress) -> Void
    init(_ report: @escaping @Sendable (ChecksumProgress) -> Void) { self.report = report }

    func onBytes(index: UInt32, completed: UInt64, total: UInt64) {
        report(.init(index: Int(index), completed: completed, total: total))
    }
}

// UniFFI wraps an immutable Arc. Its Rust methods are Send + Sync and
// cancellation is safe from the Swift concurrency cancellation handler.
public final class FileTool: @unchecked Sendable {
    let run: FilemanRust.FileToolRun

    fileprivate init(session: UUID) throws {
        do { run = try FilemanRust.beginFileTool(sessionId: session.uuidString) }
        catch { throw translated(error) }
    }

    public func cancel() { run.cancel() }

    public func checksums(_ files: [ToolFile], algorithm: ChecksumAlgo = .sha256,
                          progress: @escaping @Sendable (ChecksumProgress) -> Void = { _ in }) async throws -> [String] {
        let algo: FilemanRust.ChecksumAlgo = switch algorithm {
        case .md5: .md5
        case .sha1: .sha1
        case .sha256: .sha256
        }
        return try await withTaskCancellationHandler {
            guard !Task.isCancelled else { throw CoreError.cancelled }
            do {
                let results = try await run.checksums(
                    files: files.map { FilemanRust.ToolFile(deviceId: $0.deviceID, path: $0.path) },
                    algorithm: algo, observer: ByteObserver(progress))
                guard !Task.isCancelled else { throw CoreError.cancelled }
                return results
            } catch { throw translated(error) }
        } onCancel: { self.cancel() }
    }
}

extension LiveFilemanCore {
    public func beginTool(session: UUID = UUID()) throws -> FileTool {
        try FileTool(session: session)
    }
}
