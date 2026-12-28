import CoreGraphics
import Foundation
@preconcurrency import FilemanRust

public struct SpaceUsage: Sendable {
    public let files: UInt64
    public let directories: UInt64
    public let bytes: UInt64
}

public struct SpaceEntry: Sendable, Identifiable {
    public let name: String
    public let path: String
    public let usage: SpaceUsage
    public let others: UInt64
    public var id: String { path }
    public var isDirectory: Bool { others == 0 && usage.directories > 0 }
}

public struct SpaceTile: Sendable, Identifiable {
    public let entry: SpaceEntry
    public let frame: CGRect
    public let share: Double
    public var id: String { entry.path }
}

public struct SpaceReport: Sendable {
    public let usage: SpaceUsage
    public let entries: [SpaceEntry]
    public let skipped: UInt64
    public let examples: [String]

    public func tiles(in size: CGSize) -> [SpaceTile] {
        guard usage.bytes > 0 else { return [] }
        return FilemanRust.layoutSpace(sizes: entries.map(\.usage.bytes), width: size.width, height: size.height).map {
            let entry = entries[Int($0.index)]
            return SpaceTile(entry: entry, frame: .init(x: $0.x, y: $0.y, width: $0.width, height: $0.height),
                             share: Double(entry.usage.bytes) / Double(usage.bytes))
        }
    }
}

private final class SpaceUsageObserver: FilemanRust.SpaceObserver, Sendable {
    let update: @Sendable (SpaceUsage, String) -> Void
    init(_ update: @escaping @Sendable (SpaceUsage, String) -> Void) { self.update = update }
    func onDirectory(files: UInt64, directories: UInt64, bytes: UInt64, path: String) {
        update(.init(files: files, directories: directories, bytes: bytes), path)
    }
}

public struct ByteWindow: Sendable {
    public static let capacity: UInt32 = 256 * 1024
    public let offset: UInt64
    public let data: Data
    public let modified: String
}

extension FileTool {
    public func analyzeSpace(in root: ToolFile,
                             progress: @escaping @Sendable (SpaceUsage, String) -> Void = { _, _ in }) async throws -> SpaceReport {
        try await withTaskCancellationHandler {
            guard !Task.isCancelled else { throw CoreError.cancelled }
            do {
                let result = try await run.analyzeSpace(root: .init(deviceId: root.deviceID, path: root.path),
                                                        observer: SpaceUsageObserver(progress))
                guard !Task.isCancelled else { throw CoreError.cancelled }
                return SpaceReport(usage: .init(files: result.files, directories: result.directories, bytes: result.bytes),
                    entries: result.entries.map {
                        SpaceEntry(name: $0.name, path: $0.path,
                                   usage: .init(files: $0.files, directories: $0.directories, bytes: $0.bytes), others: $0.others)
                    }, skipped: result.skipped, examples: result.examples)
            } catch { throw translated(error) }
        } onCancel: { self.cancel() }
    }

    public func readChunk(file: ToolFile, size: UInt64, offset: UInt64, length: UInt32 = ByteWindow.capacity,
                          modified: String? = nil) async throws -> ByteWindow {
        try await withTaskCancellationHandler {
            guard !Task.isCancelled else { throw CoreError.cancelled }
            do {
                let result = try await run.readChunk(file: .init(deviceId: file.deviceID, path: file.path),
                    expectedSize: size, offset: offset, length: length, modified: modified)
                guard !Task.isCancelled else { throw CoreError.cancelled }
                return .init(offset: result.offset, data: result.data, modified: result.modified)
            } catch { throw translated(error) }
        } onCancel: { self.cancel() }
    }
}
