import AppKit
import FilemanCoreFFI
import SwiftUI

@MainActor @Observable
final class ContentSearchModel: WorkspaceTool {
    let root: ToolFile
    let deviceName: String
    private let core: LiveFilemanCore
    private let session = UUID()
    private weak var workspace: WorkspaceViewController?
    private(set) var generation = UUID()
    private var worker: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var closed = false
    var query = ContentQuery()
    var collapsed = Set<String>()
    var canSearch: Bool {
        !closed && !running && !query.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private(set) var report: ContentReport?
    private(set) var message: String?
    private(set) var paths = [String]()
    private(set) var groups = [String: [ContentHit]]()
    private(set) var count = 0
    private(set) var selected: ContentHit?
    private(set) var preview: SearchContext?
    private(set) var previewError: String?

    init(core: LiveFilemanCore, root: ToolFile, deviceName: String) {
        self.core = core
        self.root = root
        self.deviceName = deviceName
    }

    var title: String {
        let last = (root.path as NSString).lastPathComponent
        return L10n.t("tabs.title.grep", ["pattern": last == "/" ? deviceName : last])
    }

    var running: Bool { worker != nil }

    func controller(in workspace: WorkspaceViewController) -> NSViewController {
        self.workspace = workspace
        return NSHostingController(rootView: ContentSearchView(model: self))
    }

    func close() {
        closed = true
        cancel()
        reader?.cancel()
        workspace = nil
    }

    func cancel() {
        guard let worker else { return }
        generation = UUID()
        worker.cancel()
        self.worker = nil
        message = L10n.t("grep.cancelled")
    }

    func start() {
        guard canSearch else { return }
        collapsed.removeAll()
        dismissPreview()
        report = nil
        message = nil
        groups.removeAll()
        paths.removeAll()
        count = 0
        let request = UUID()
        generation = request
        do {
            let run = try core.beginTool(session: session)
            worker = Task { [weak self, root, query] in
                defer { if self?.generation == request { self?.worker = nil } }
                do {
                    for try await update in run.search(in: root, query: query) {
                        guard let self, generation == request, !Task.isCancelled else { return }
                        switch update {
                        case .batch(let hits):
                            for hit in hits {
                                if groups[hit.path] == nil { paths.append(hit.path) }
                                groups[hit.path, default: []].append(hit)
                            }
                            count += hits.count
                        case .finished(let final): report = final
                        }
                    }
                } catch {
                    guard let self, generation == request else { return }
                    message = detail(error)
                }
            }
        } catch { message = detail(error) }
    }

    func reveal() {
        guard let selected, let workspace, workspace.activeTab.tool === self else { return }
        workspace.revealToolFile(.init(deviceID: root.deviceID, path: selected.path))
    }

    var canEditHit: Bool {
        guard let hit = selected, preview?.fullText != nil, let workspace,
              let caps = workspace.bootstrap.devices.first(where: { $0.id == root.deviceID })?.capabilities,
              caps.canRename, caps.canWrite else { return false }
        return workspace.canWrite(to: root.deviceID, path: hit.path)
    }

    func openHit(_ hit: ContentHit) {
        guard !closed, let workspace, workspace.activeTab.tool === self else { return }
        let entry = FileEntry(name: (hit.path as NSString).lastPathComponent, path: hit.path, kind: .file,
                              size: hit == selected ? (preview?.fileSize ?? 0) : 0, modifiedTime: .distantPast)
        workspace.openFilePreview(entry, device: root.deviceID, hit: hit)
    }

    func editHit() {
        guard canEditHit, let hit = selected, let window = workspace?.view.window else { return }
        SourceEditor.present(.init(deviceID: root.deviceID, path: hit.path), in: window, hit: hit) { [weak self] in
            self?.start()
        }
    }

    func dismissPreview() {
        reader?.cancel()
        reader = nil
        selected = nil
        preview = nil
        previewError = nil
    }

    func show(_ hit: ContentHit) {
        guard !closed else { return }
        reader?.cancel()
        preview = nil
        previewError = nil
        selected = hit
        reader = Task { [weak self, root, core] in
            do {
                let handle = try await core.resolvePreviewFile(deviceId: root.deviceID, path: hit.path)
                let result: SearchContext?
                do { result = try await SearchContext.read(handle.localPath, hit: hit) }
                catch {
                    await core.releasePreviewFile(handle)
                    throw error
                }
                await core.releasePreviewFile(handle)
                guard let self, !Task.isCancelled, selected == hit else { return }
                preview = result
                if result == nil { previewError = L10n.t("native.grep.stale") }
            } catch {
                guard let self, !Task.isCancelled, selected == hit else { return }
                previewError = detail(error)
            }
        }
    }

    private func detail(_ error: Error) -> String {
        switch error as? CoreError {
        case .cancelled: return L10n.t("grep.cancelled")
        case .deviceOffline: return L10n.t("native.devices.offline")
        case .io(let reason), .permissionDenied(let reason), .protocolError(let reason),
             .notFound(let reason), .readOnlyPath(let reason): return L10n.t("grep.failed") + " · " + reason
        default: return error.localizedDescription
        }
    }
}

// Build a fallback context using the scanner’s LF boundaries and UTF-16 offsets.
// A complete, decodable snapshot also enables Monaco navigation.
struct SearchContext: Sendable {
    let text: String
    let selection: NSRange
    var fileSize: UInt64 = 0
    var fullText: String? = nil

    @concurrent static func read(_ url: URL, hit: ContentHit) async throws -> Self? {
        try Task.checkCancellation()
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let first = max(1, hit.line - 30)
        var number = 1
        var buffer = Data()
        var text = ""
        var selection: NSRange?
        func appendLine() -> Bool {
            defer { number += 1; buffer.removeAll(keepingCapacity: true) }
            guard number >= first else { return true }
            if buffer.last == 13 { buffer.removeLast() }
            let prefix = "\(number)   "
            var line = String(decoding: buffer, as: UTF8.self)
            if number == hit.line {
                let range = NSRange(location: hit.column - 1, length: hit.length)
                let original = line as NSString
                guard NSMaxRange(range) <= original.length else { return false }
                let match = original.substring(with: range)
                let expected = (hit.text as NSString).substring(with: hit.highlight)
                guard match.hasPrefix(expected) else { return false }
                let start = max(0, range.location - 2048)
                let end = min(original.length, range.location + min(range.length, 4096) + 2048)
                line = original.substring(with: NSRange(location: start, length: end - start))
                selection = .init(location: text.utf16.count + prefix.utf16.count + range.location - start,
                                  length: min(end - range.location, range.length))
            }
            text += prefix + line + "\n"
            return true
        }
        while number <= hit.line + 30 {
            try Task.checkCancellation()
            guard let data = try file.read(upToCount: 65536), !data.isEmpty else {
                if !buffer.isEmpty && !appendLine() { return nil }
                break
            }
            var rest = data[...]
            while !rest.isEmpty && number <= hit.line + 30 {
                let end = rest.firstIndex(of: 10) ?? rest.endIndex
                if number >= first {
                    let limit = number == hit.line ? 8 * 1024 * 1024 : 4096
                    buffer.append(contentsOf: rest[..<end].prefix(limit - buffer.count))
                }
                if end == rest.endIndex { break }
                if !appendLine() { return nil }
                rest = rest[(end + 1)...]
            }
        }
        guard let selection else { return nil }
        var context = SearchContext(text: text, selection: selection)
        let size = try file.seekToEnd()
        context.fileSize = size
        if size <= 10 * 1024 * 1024 {
            try Task.checkCancellation()
            try file.seek(toOffset: 0)
            if let data = try file.read(upToCount: 10 * 1024 * 1024 + 1), data.count == size {
                context.fullText = try? TextComparison.decode(data)
            }
        }
        return context
    }
}
