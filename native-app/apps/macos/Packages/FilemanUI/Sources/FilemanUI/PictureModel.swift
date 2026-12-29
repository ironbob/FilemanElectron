import AppKit
import FilemanCoreFFI
import SwiftUI

@MainActor
func pic(_ key: String, _ args: [String: String] = [:]) -> String { L10n.t("native.pic." + key, args) }

@MainActor @Observable
final class PictureModel: WorkspaceTool {
    let urls: [URL]
    private(set) var index: Int
    private(set) var source: PictureSource?
    private(set) var draft = PictureDraft(crop: .zero)
    var tool: PictureTool = .pan
    var ink = PictureInk()
    var selection = Set<UUID>()
    var ratio: CGFloat = 0
    var candidate: CGRect?
    var hideMarks = false
    var zoom: CGFloat?
    var scale: CGFloat = 1
    var offset = CGSize.zero
    var failure: String?
    var notice: URL?
    var saving = false
    var loading = true
    private var generation = UUID()
    private var loader: Task<Void, Never>?
    private var history: [PictureDraft] = []
    private var future: [PictureDraft] = []
    private(set) weak var workspace: WorkspaceViewController?
    var title: String { urls[index].lastPathComponent }
    var root: ToolFile { .init(deviceID: "local", path: urls[index].path) }
    var dirty: Bool { source.map { draft != PictureDraft(crop: $0.bounds) } ?? false }
    var canUndo: Bool { !history.isEmpty }
    var canRedo: Bool { !future.isEmpty }

    init(urls: [URL], index: Int) {
        self.urls = urls
        self.index = index
    }

    func controller(in workspace: WorkspaceViewController) -> NSViewController {
        self.workspace = workspace
        if loader == nil && source == nil { reload() }
        return NSHostingController(rootView: PictureView(model: self))
    }

    func close() {
        generation = UUID()
        loader?.cancel()
        loader = nil
        workspace = nil
        source = nil
    }

    func reload() {
        let url = urls[index], id = UUID()
        generation = id
        loader?.cancel()
        history = []
        future = []
        source = nil
        draft = .init(crop: .zero)
        failure = nil
        loading = true
        choose(.pan)
        fit()
        loader = Task { [weak self] in
            do {
                guard let core = self?.workspace?.core else { return }
                let handle = try await core.resolvePreviewFile(deviceId: "local", path: url.path)
                defer { Task { await core.releasePreviewFile(handle) } }
                guard !handle.isTempCache, handle.localPath.path == url.path else { throw PictureError.changed }
                try Task.checkCancellation()
                let item = try await PictureSource.load(handle.localPath)
                guard let self, self.generation == id else { return }
                self.source = item
                self.draft = PictureDraft(crop: item.bounds)
                self.ink.width = max(2, min(16, (item.bounds.width / 450).rounded()))
                self.loading = false
            } catch {
                guard let self, self.generation == id else { return }
                self.failure = pic(error as? PictureError == .dimensions ? "limit" : "invalid")
                self.loading = false
            }
        }
    }

    func fit() { zoom = nil; offset = .zero }
    func magnify(_ value: CGFloat) {
        zoom = min(max(0.005, value), 64)
        offset = .zero
    }

    func choose(_ next: PictureTool) {
        tool = next
        candidate = nil
        selection.removeAll()
        hideMarks = false
    }

    func record(_ updated: PictureDraft) {
        guard !saving, updated != draft else { return }
        history.append(draft)
        if history.count > 80 { history.removeFirst() }
        future = []
        draft = updated
        notice = nil
    }

    func undo(_ redo: Bool = false) {
        guard !saving else { return }
        let before = draft
        if redo {
            guard let last = future.popLast() else { return }
            history.append(draft)
            draft = last
        } else {
            guard let last = history.popLast() else { return }
            future.append(draft)
            draft = last
        }
        choose(.select)
        if before.turns != draft.turns || before.crop != draft.crop { fit() }
    }

    func rotate(_ delta: Int) {
        var change = draft
        change.turns = (draft.turns + delta + 4) % 4
        record(change)
        choose(.pan)
        fit()
    }

    func applyCrop() {
        guard let area = candidate?.integral.intersection(draft.crop), area.width >= 1, area.height >= 1 else { return }
        var change = draft
        change.crop = area
        record(change)
        choose(.pan)
        fit()
    }

    func changeStyle(_ value: PictureInk) {
        ink = value
        guard !selection.isEmpty else { return }
        var change = draft
        for i in change.marks.indices where selection.contains(change.marks[i].id) {
            change.marks[i].ink = value
        }
        record(change)
    }

    func update(_ mark: PictureMark) {
        var change = draft
        if let i = change.marks.firstIndex(where: { $0.id == mark.id }) { change.marks[i] = mark }
        else { change.marks.append(mark) }
        record(change)
        selection = [mark.id]
    }

    func removeSelection() {
        var change = draft
        change.marks.removeAll { selection.contains($0.id) }
        selection.removeAll()
        record(change)
    }

    func duplicate() {
        var change = draft
        let extra = change.marks.filter { selection.contains($0.id) }.map { mark in
            var copy = mark.mapped(from: mark.bounds, to: mark.bounds.offsetBy(dx: 12/scale, dy: 12/scale))
            copy.id = UUID()
            return copy
        }
        change.marks += extra
        record(change)
        selection = Set(extra.map(\.id))
    }

    func escape() {
        if tool == .crop || tool != .pan && !dirty { choose(.pan) }
        else { workspace?.returnFromTool() }
    }

    func authorizeChange(_ response: NSApplication.ModalResponse? = nil) -> Bool {
        if saving { return false }
        guard dirty else { return true }
        let alert = NSAlert()
        alert.messageText = pic("unsaved", ["name": title])
        alert.informativeText = pic("discardWarning")
        alert.addButton(withTitle: L10n.t("preview.editToolbar.unsavedStore"))
        alert.addButton(withTitle: L10n.t("preview.editToolbar.unsavedCancel"))
        alert.addButton(withTitle: L10n.t("preview.editToolbar.unsavedDiscard")).hasDestructiveAction = true
        let decision = response ?? alert.runModal()
        if decision == .alertFirstButtonReturn {
            workspace?.activatePicture(self)
            save()
        }
        return decision == .alertThirdButtonReturn
    }

    func step(_ delta: Int) {
        guard urls.indices.contains(index + delta), authorizeChange() else { return }
        index += delta
        notice = nil
        reload()
        workspace?.pictureChanged(self)
    }

    func renameCollection() {
        guard !dirty, !saving, let workspace else { return }
        workspace.renameBatch(urls.map(\.path), in: workspace.activeState, from: self)
    }

    func save() {
        guard !saving, let source else { return }
        if tool == .crop && candidate != nil { applyCrop() }
        workspace?.showPictureExport([source.url], editor: self)
    }
}

extension WorkspaceViewController {
    nonisolated static func isEditablePicture(_ file: FileEntry) -> Bool {
        let ext = (file.name as NSString).pathExtension.lowercased()
        return file.kind == .file && FileKindRegistry.resolve(file.name)?.kind == "image" && !["svg", "ico"].contains(ext)
    }

    func openPicture(_ file: FileEntry) {
        if let editor = tabs.compactMap({ $0.tool as? PictureModel }).first(where: { $0.root.path == file.path }) {
            activatePicture(editor)
            return
        }
        let state = activeState
        let selected = state.selectedRows.count > 1 && state.selectedPaths.contains(file.path)
        let entries = selected ? state.selectedEntries.filter(Self.isEditablePicture) : state.entries.filter(Self.isEditablePicture)
        let urls = entries.map { URL(fileURLWithPath: $0.path) }
        guard let index = urls.firstIndex(where: { $0.path == file.path }) else { return }
        openTool(PictureModel(urls: urls, index: index))
    }

    func activatePicture(_ editor: PictureModel) {
        if let i = tabs.firstIndex(where: { $0.tool === editor }) {
            if tabs[i] !== activeTab { tabs[i].originID = activeTab.id }
            activateTab(index: i)
        }
    }

    func confirmPictureChanges(_ sessions: [TabSession]) -> Bool {
        sessions.compactMap { $0.tool as? PictureModel }.allSatisfy { $0.authorizeChange() }
    }
}
