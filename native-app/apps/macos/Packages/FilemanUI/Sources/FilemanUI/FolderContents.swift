import AppKit
import SwiftUI
import FilemanCoreFFI
import QuickLookUI

@MainActor @Observable
final class FolderContents: WorkspaceTool {
    let root: ToolFile
    let title: String
    let archive: Bool
    let recursive: Bool
    let hidden: Bool
    var archiveHandle: PreviewFileHandle?
    private weak var workspace: WorkspaceViewController?
    private var worker: Task<Void, Never>?
    private var started = false
    var selected: String?
    var query = ""
    private var fullTree = [Row]()
    private(set) var indexed = false
    private var directoryCache = [String: [FileEntry]]()

    var visibleRows: [Row] {
        guard archive, !query.isEmpty, indexed else { return rows }
        var visible = [Row]()
        var keepParentAt: Int?
        for row in fullTree.reversed() {
            let ancestor = keepParentAt.map { row.depth < $0 } ?? false
            if ancestor || row.entry.name.localizedCaseInsensitiveContains(query) {
                visible.append(row)
                keepParentAt = row.depth == 0 ? nil : row.depth
            }
        }
        return Array(visible.reversed())
    }

    var summary: String {
        let files = (indexed ? fullTree : rows).filter { $0.entry.kind == .file }
        let bytes = files.reduce(UInt64(0)) { $0.addingReportingOverflow($1.entry.size).overflow ? UInt64.max : $0 + $1.entry.size }
        return "\(files.count) · " + Format.bytes(bytes)
    }

    func collapseAll() {
        query = ""
        rows.removeAll { $0.depth > 0 }
        expanded.removeAll()
        if !rows.contains(where: { $0.id == selected }) { selected = nil }
    }

    func expandAll() {
        guard indexed else { indexArchive(expanding: true); return }
        query = ""
        rows = fullTree
        expanded = Set(rows.filter { $0.entry.kind == .dir }.map(\.id))
    }

    func indexArchive(expanding: Bool) {
        guard !running, !indexed, archive, let core = workspace?.core else { return }
        message = ""
        worker = Task {
            defer { if !Task.isCancelled { worker = nil } }
            do {
                var stack = Array(rows.filter { $0.depth == 0 }.reversed())
                var all = [Row]()
                var visited = Set<String>()
                while let row = stack.popLast() {
                    try Task.checkCancellation()
                    guard visited.insert(row.id).inserted else { continue }
                    all.append(row)
                    if row.entry.kind == .dir {
                        if directoryCache[row.id] == nil {
                            let next = try await core.listDirectory(deviceId: root.deviceID, path: row.id,
                                sort: .init(), query: nil, showHidden: true)
                            try Task.checkCancellation()
                            directoryCache[row.id] = Array(next.entries)
                        }
                        for item in (directoryCache[row.id] ?? []).reversed() {
                            stack.append(Row(entry: item, depth: row.depth + 1))
                        }
                    }
                }
                fullTree = all
                indexed = true
                if expanding { expandAll() }
            } catch {
                if !Task.isCancelled { message = inspectionError(error) }
            }
        }
    }
    private(set) var rows = [Row]()
    private(set) var expanded = Set<String>()
    private(set) var message = ""
    var running: Bool { worker != nil }

    struct Row: Identifiable {
        let entry: FileEntry
        let depth: Int
        var id: String { entry.path }
    }

    init(root: ToolFile, title: String) {
        self.root = root
        self.title = title
        archive = true
        recursive = false
        hidden = true
    }

    init(root: ToolFile, recursive: Bool, hidden: Bool) {
        self.root = root
        self.recursive = recursive
        self.hidden = hidden
        archive = false
        title = (root.path as NSString).lastPathComponent
    }

    func controller(in workspace: WorkspaceViewController) -> NSViewController {
        self.workspace = workspace
        if !started { reload() }
        return NSHostingController(rootView: ContentsView(model: self, core: workspace.core))
    }

    func cancel() {
        worker?.cancel()
        worker = nil
        message = L10n.t("grep.cancelled")
    }

    func close() {
        cancel()
        if let archiveHandle, let core = workspace?.core {
            self.archiveHandle = nil
            Task { await core.releasePreviewFile(archiveHandle) }
        }
        workspace = nil
    }

    func reload() {
        guard let core = workspace?.core else { return }
        cancel()
        started = true
        rows = []
        fullTree = []
        indexed = false
        directoryCache = [:]
        query = ""
        expanded = []
        selected = nil
        message = ""
        worker = Task {
            defer { if !Task.isCancelled { self.worker = nil } }
            var pending = [root.path]
            var visited = Set<String>()
            var skipped = 0
            while let path = pending.popLast(), !Task.isCancelled {
                guard visited.insert(path).inserted else { continue }
                do {
                    let listing = try await core.listDirectory(deviceId: root.deviceID, path: path, sort: .init(),
                                                               query: nil, showHidden: hidden)
                    guard !Task.isCancelled else { return }
                    var next = [String]()
                    var found = [Row]()
                    for file in listing.entries {
                        if file.kind == .dir && recursive { next.append(file.path) }
                        if archive || (file.kind == .file && FileKindRegistry.resolve(file.name)?.kind == "image") {
                            found.append(.init(entry: file, depth: 0))
                        }
                    }
                    rows.append(contentsOf: found)
                    if selected == nil && !archive { selected = rows.first?.id }
                    pending.append(contentsOf: next.reversed())
                } catch {
                    guard !Task.isCancelled else { return }
                    if path == root.path { message = inspectionError(error); return }
                    skipped += 1
                }
            }
            if !Task.isCancelled && skipped > 0 { message = L10n.t("native.dupes.skipped", ["count": String(skipped)]) }
        }
    }

    func toggle(_ row: Row) {
        guard let index = rows.firstIndex(where: { $0.id == row.id }), !running, let core = workspace?.core else { return }
        let first = index + 1
        if expanded.remove(row.id) != nil {
            var end = first
            while end < rows.count && rows[end].depth > row.depth {
                expanded.remove(rows[end].id)
                if rows[end].id == selected { selected = nil }
                end += 1
            }
            rows.removeSubrange(first..<end)
            return
        }
        message = ""
        worker = Task {
            defer { if !Task.isCancelled { self.worker = nil } }
            do {
                if directoryCache[row.id] == nil {
                    let listing = try await core.listDirectory(deviceId: root.deviceID, path: row.id, sort: .init(),
                                                               query: nil, showHidden: true)
                    guard !Task.isCancelled else { return }
                    directoryCache[row.id] = Array(listing.entries)
                }
                expanded.insert(row.id)
                rows.insert(contentsOf: (directoryCache[row.id] ?? []).map { Row(entry: $0, depth: row.depth + 1) }, at: first)
            } catch { if !Task.isCancelled { message = inspectionError(error) } }
        }
    }

    func openNested(_ row: Row) {
        guard archive, row.entry.canBrowseArchive, let workspace else { return }
        workspace.accessArchive(row.entry, in: workspace.activeState, extract: false, tree: true)
    }

    func edit(_ row: Row) {
        guard !archive, root.deviceID == "local", let workspace else { return }
        let urls = rows.filter { WorkspaceViewController.isEditablePicture($0.entry) }.map { URL(fileURLWithPath: $0.id) }
        guard let index = urls.firstIndex(where: { $0.path == row.id }) else { return }
        workspace.openTool(PictureModel(urls: urls, index: index))
    }

    func step(_ delta: Int) {
        let files = visibleRows.filter { $0.entry.kind == .file }
        guard !files.isEmpty else { return }
        let i = files.firstIndex(where: { $0.id == selected }) ?? (delta > 0 ? -1 : 0)
        selected = files[(i + delta + files.count) % files.count].id
    }
}

private struct ContentsView: View {
    @Bindable var model: FolderContents
    let core: FilemanCoreClient
    @State private var handle: PreviewFileHandle?
    @State private var error = ""

    private func release() {
        guard let old = handle else { return }
        handle = nil
        Task { await core.releasePreviewFile(old) }
    }

    var body: some View {
        let visibleRows = model.visibleRows
        let current = visibleRows.first { $0.id == model.selected }
        VStack {
            HStack {
                Text(model.title + " · \(visibleRows.count)").lineLimit(1)
                if model.running { ProgressView().controlSize(.small) }
                Text(model.message).foregroundStyle(.secondary).lineLimit(1).help(model.message)
                Spacer()
                if model.archive, let current, current.entry.canBrowseArchive {
                    Button(L10n.t("native.file.archiveTree")) { model.openNested(current) }
                }
                if let current, !model.archive, model.root.deviceID == "local", WorkspaceViewController.isEditablePicture(current.entry) {
                    Button(L10n.t("native.file.editImage")) { model.edit(current) }
                }
                Button { model.step(-1) } label: { Image(systemName: "chevron.left") }
                Button { model.step(1) } label: { Image(systemName: "chevron.right") }
                if model.running {
                    Button(L10n.t("native.file.cancel")) { model.cancel() }
                } else {
                    Button(L10n.t("native.file.refresh")) { model.reload() }
                }
            }.padding(.horizontal).padding(.top, 10)
            if model.archive {
                HStack {
                    TextField(L10n.t("preview.zip.searchPlaceholder"), text: $model.query)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!model.indexed && model.running && model.query.isEmpty)
                        .onChange(of: model.query) { _, query in
                            if !query.isEmpty { model.indexArchive(expanding: false) }
                        }
                        .onSubmit { model.indexArchive(expanding: false) }
                    if !model.query.isEmpty {
                        Button { model.query = "" } label: { Image(systemName: "xmark.circle") }
                    }
                    Button(L10n.t("preview.common.expandAll")) { model.expandAll() }.disabled(model.running)
                    Button(L10n.t("preview.common.collapseAll")) { model.collapseAll() }.disabled(model.running)
                    if model.indexed { Text(model.summary).monospacedDigit().foregroundStyle(.secondary) }
                }.padding(.horizontal)
            }
            HSplitView {
                ScrollViewReader { scroll in
                    List(visibleRows, selection: $model.selected) { row in
                        HStack {
                            if row.entry.kind == .dir {
                                Button { model.toggle(row) } label: {
                                    Image(systemName: !model.query.isEmpty || model.expanded.contains(row.id) ? "chevron.down" : "chevron.right")
                                }.buttonStyle(.plain).disabled(model.running || !model.query.isEmpty)
                            }
                            Image(systemName: row.entry.kind == .dir ? "folder" : (model.archive ? "doc" : "photo"))
                            Text(row.entry.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(Format.fileSize(row.entry)).font(.caption)
                        }.padding(.leading, CGFloat(min(row.depth, 16)) * 12).help(row.id).tag(row.id)
                    }.onChange(of: model.selected) { _, path in if let path { scroll.scrollTo(path) } }
                }.frame(minWidth: 160, idealWidth: 285, maxWidth: 520)
                VStack {
                    if let handle {
                        ContentsQuickLook(url: handle.localPath)
                    } else if !error.isEmpty {
                        Text(error).textSelection(.enabled)
                    } else if current?.entry.kind == .file {
                        ProgressView()
                    } else {
                        Text(visibleRows.isEmpty && !model.running ? L10n.t("native.quickJump.empty") :
                             L10n.t("native.file.previewPrompt")).foregroundStyle(.secondary)
                    }
                    if let current { Text(current.id).font(.caption).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.task(id: current?.id) {
            release()
            error = ""
            guard let current, current.entry.kind == .file else { return }
            do {
                let next = try await core.resolvePreviewFile(deviceId: model.root.deviceID, path: current.id)
                guard !Task.isCancelled, model.selected == current.id else {
                    await core.releasePreviewFile(next)
                    return
                }
                handle = next
            } catch let failure {
                if !Task.isCancelled { error = inspectionError(failure) }
            }
        }.onDisappear { release() }
    }
}

private struct ContentsQuickLook: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> QLPreviewView { QLPreviewView(frame: .zero, style: .normal)! }
    func updateNSView(_ view: QLPreviewView, context: Context) { view.previewItem = url as NSURL }
    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) {
        view.previewItem = nil
        view.close()
    }
}
