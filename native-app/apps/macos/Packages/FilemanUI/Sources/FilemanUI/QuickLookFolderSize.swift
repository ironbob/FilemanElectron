import FilemanCoreFFI
import Foundation
import Observation

/// One instance per preview item. A late progress event cannot update a new selection.
@MainActor @Observable
final class QuickLookFolderSize {
    struct Totals: Sendable, Equatable {
        var bytes: UInt64 = 0
        var files: UInt64 = 0
        var folders: UInt64 = 0
    }

    private(set) var totals: Totals?
    private(set) var running = true
    private(set) var warning: String?

    func measure(_ root: ToolFile, core: FilemanCoreClient, inArchive: Bool) async {
        defer { running = false }
        do {
            // Skip directories that the user only passes over with the arrow keys.
            try await Task.sleep(for: .milliseconds(120))
            if !inArchive, let live = core as? LiveFilemanCore {
                let tool = try live.beginTool()
                let report = try await tool.analyzeSpace(in: root) { [weak self] usage, _ in
                    guard usage.files > 0 || usage.directories > 0 else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.running else { return }
                        self.totals = Totals(bytes: usage.bytes, files: usage.files, folders: usage.directories)
                    }
                }
                try Task.checkCancellation()
                totals = Totals(bytes: report.usage.bytes, files: report.usage.files, folders: report.usage.directories)
                if report.skipped > 0 {
                    warning = L10n.t("native.space.skipped", ["count": String(report.skipped)])
                }
            } else {
                let result = try await Self.virtualSize(root, core: core)
                try Task.checkCancellation()
                totals = result
            }
        } catch {
            guard !Task.isCancelled else { return }
            totals = nil
            warning = inspectionError(error)
        }
    }

    // Archive paths are virtual. Count uncompressed entry sizes without extracting files.
    @concurrent private static func virtualSize(_ root: ToolFile, core: FilemanCoreClient) async throws -> Totals {
        var pending = [root.path]
        var result = Totals()
        while let path = pending.popLast() {
            try Task.checkCancellation()
            let children = try await core.listDirectory(deviceId: root.deviceID, path: path, sort: .init(),
                                                        query: nil, showHidden: true)
            let prefix = path.hasSuffix("/") ? path : path + "/"
            for entry in children.entries {
                try Task.checkCancellation()
                guard entry.symlinkTarget == nil, !["", ".", ".."].contains(entry.name),
                      !entry.name.contains("/"), entry.path == prefix + entry.name else { continue }
                switch entry.kind {
                case .dir:
                    pending.append(entry.path)
                    result.folders += 1
                case .file:
                    result.files += 1
                    let sum = result.bytes.addingReportingOverflow(entry.size)
                    result.bytes = sum.overflow ? .max : sum.partialValue
                case .symlink: break
                }
            }
        }
        return result
    }
}
