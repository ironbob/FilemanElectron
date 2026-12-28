import Foundation
@preconcurrency import FilemanRust

public struct DuplicateMember: Sendable, Identifiable {
    public let id: UInt64
    public let path: String
    public let modified: String
}

public struct DuplicateSet: Sendable, Identifiable {
    public let id: String
    public let size: UInt64
    public let files: [DuplicateMember]
    public var redundantBytes: UInt64 {
        let result = size.multipliedReportingOverflow(by: UInt64(files.count - 1))
        return result.overflow ? .max : result.partialValue
    }
}

public struct DuplicateProgress: Sendable {
    public enum Stage: Sendable { case scan, prefix, full }
    public let stage: Stage
    public let files: UInt64
    public let candidates: UInt64
    public let processed: UInt64
    public let path: String
}

private final class ScanObserver: FilemanRust.DuplicateObserver, Sendable {
    let update: @Sendable (DuplicateProgress) -> Void
    init(_ update: @escaping @Sendable (DuplicateProgress) -> Void) { self.update = update }

    func onScan(stage: FilemanRust.ScanStage, files: UInt64, candidates: UInt64, processed: UInt64, path: String) {
        let value: DuplicateProgress.Stage = switch stage {
        case .scan: .scan
        case .prefix: .prefix
        case .full: .full
        }
        update(.init(stage: value, files: files, candidates: candidates, processed: processed, path: path))
    }
}

// The Rust object owns an immutable report and the original connection.
// IDs refer only to files from this specific report.
public final class DuplicateScan: @unchecked Sendable {
    fileprivate let handle: FilemanRust.DuplicateScan
    public let groups: [DuplicateSet]
    public let totalGroups: UInt64
    public let redundantBytes: UInt64
    public let files: UInt64
    public let skipped: UInt64
    public let examples: [String]

    fileprivate init(_ raw: FilemanRust.DuplicateScan) {
        handle = raw
        let summary = raw.summary()
        totalGroups = summary.totalGroups
        redundantBytes = summary.redundantBytes
        files = summary.files
        skipped = summary.skipped
        examples = summary.examples
        groups = summary.groups.map { group in
            DuplicateSet(id: group.hash, size: group.size, files: group.files.map {
                DuplicateMember(id: $0.id, path: $0.path, modified: $0.modified)
            })
        }
    }
}

extension FileTool {
    public func duplicates(in root: ToolFile, minimumSize: UInt64 = 1,
                           progress: @escaping @Sendable (DuplicateProgress) -> Void = { _ in }) async throws -> DuplicateScan {
        try await withTaskCancellationHandler {
            guard !Task.isCancelled else { throw CoreError.cancelled }
            do {
                let result = try await run.findDuplicates(root: .init(deviceId: root.deviceID, path: root.path),
                                                          minSize: minimumSize, observer: ScanObserver(progress))
                guard !Task.isCancelled else { throw CoreError.cancelled }
                return DuplicateScan(result)
            } catch { throw translated(error) }
        } onCancel: { self.cancel() }
    }
}

extension LiveFilemanCore {
    public func removeDuplicates(_ scan: DuplicateScan, selected: Set<UInt64>, permanent: Bool) async throws -> FileResult {
        guard !Task.isCancelled else { throw CoreError.cancelled }
        do {
            let id = try await scan.handle.enqueueCleanup(selected: Array(selected), permanent: permanent)
            return try await completedTask(id)
        } catch { throw translated(error) }
    }
}
