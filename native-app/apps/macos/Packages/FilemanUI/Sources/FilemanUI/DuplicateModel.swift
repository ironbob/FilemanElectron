import AppKit
import FilemanCoreFFI
import SwiftUI

@MainActor @Observable
final class DuplicateModel: WorkspaceTool {
    let root: ToolFile
    let deviceName: String
    private let core: LiveFilemanCore
    private let taskCenter: TaskCenter
    private let session = UUID()
    private var generation = UUID()
    private var worker: Task<Void, Never>?
    private var closed = false
    private weak var workspace: WorkspaceViewController?
    private(set) var report: DuplicateScan?
    private(set) var progress: DuplicateProgress?
    private(set) var revision: UInt64 = 0
    private(set) var selected = Set<UInt64>() { didSet { revision &+= 1 } }
    private(set) var collapsed = Set<String>()
    private(set) var message: String?
    private(set) var cleaning = false
    private var counts = [String: Int]()

    init(core: LiveFilemanCore, root: ToolFile, deviceName: String, taskCenter: TaskCenter) {
        self.core = core
        self.root = root
        self.deviceName = deviceName
        self.taskCenter = taskCenter
    }

    var title: String {
        let name = (root.path as NSString).lastPathComponent
        return L10n.t("tabs.title.dupes", ["path": name == "/" ? deviceName : name])
    }
    var running: Bool { worker != nil }
    var permanent: Bool { false }
    var canClean: Bool {
        guard !closed, !running, !cleaning, !selected.isEmpty, let workspace,
              workspace.canWrite(to: root.deviceID, path: root.path),
              let device = workspace.bootstrap.devices.first(where: { $0.id == root.deviceID }) else { return false }
        return permanent ? device.capabilities.canDelete : device.capabilities.canRecycle
    }

    func controller(in workspace: WorkspaceViewController) -> NSViewController {
        self.workspace = workspace
        return NSHostingController(rootView: DuplicateView(model: self))
    }

    func close() {
        closed = true
        cancel()
        workspace = nil
    }

    func cancel() {
        guard let worker else { return }
        generation = UUID()
        worker.cancel()
        self.worker = nil
        progress = nil
        message = L10n.t("dupes.cancelled")
    }

    func start() {
        guard !closed, !cleaning else { return }
        cancel()
        clearSelection()
        report = nil
        message = nil
        progress = nil
        collapsed.removeAll()
        let request = UUID()
        generation = request
        do {
            let run = try core.beginTool(session: session)
            worker = Task { [weak self, root] in
                do {
                    let result = try await run.duplicates(in: root) { [weak self] update in
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == request, self.running else { return }
                            self.progress = update
                        }
                    }
                    guard let self, self.generation == request else { return }
                    self.worker = nil
                    self.progress = nil
                    self.collapsed = Set(result.groups.dropFirst(10).map(\.id))
                    self.report = result
                } catch {
                    guard let self, self.generation == request else { return }
                    self.worker = nil
                    self.progress = nil
                    self.failure(error)
                }
            }
        } catch { failure(error) }
    }

    private func failure(_ error: Error) {
        let detail: String
        switch error as? CoreError {
        case .cancelled: message = L10n.t("dupes.cancelled"); return
        case .deviceOffline: detail = L10n.t("native.devices.offline")
        case .io(let reason), .permissionDenied(let reason), .protocolError(let reason),
             .notFound(let reason), .readOnlyPath(let reason): detail = reason
        default: detail = error.localizedDescription
        }
        message = L10n.t("dupes.phase.failed", ["message": detail])
    }

    func toggleGroup(_ group: DuplicateSet) {
        if !collapsed.insert(group.id).inserted { collapsed.remove(group.id) }
    }

    func clearSelection() {
        guard !cleaning else { return }
        selected.removeAll()
        counts.removeAll()
    }

    func selectOlder() {
        guard !cleaning, let report else { return }
        var ids = Set<UInt64>()
        var totals = [String: Int]()
        for group in report.groups {
            // The core sorts descending by modification time, then ascending by path.
            ids.formUnion(group.files.dropFirst().map(\.id))
            totals[group.id] = group.files.count - 1
        }
        counts = totals
        selected = ids
    }

    func canToggle(_ file: DuplicateMember, in group: DuplicateSet) -> Bool {
        !cleaning && (selected.contains(file.id) || counts[group.id, default: 0] < group.files.count - 1)
    }

    func toggle(_ file: DuplicateMember, in group: DuplicateSet) {
        guard canToggle(file, in: group) else { return }
        if selected.remove(file.id) != nil {
            counts[group.id, default: 0] -= 1
        } else {
            selected.insert(file.id)
            counts[group.id, default: 0] += 1
        }
    }

    func reveal(_ file: DuplicateMember) {
        guard let workspace, workspace.activeTab.tool === self else { return }
        workspace.revealToolFile(.init(deviceID: root.deviceID, path: file.path))
    }

    func confirmCleanup() {
        guard canClean, let report, let workspace, workspace.activeTab.tool === self,
              let window = workspace.view.window, window.attachedSheet == nil else { return }
        let ids = selected
        let alert = NSAlert()
        alert.alertStyle = .warning
        if let icon = ThemeAssets.shared.file(.trash, grid: true) { alert.icon = icon }
        alert.messageText = L10n.t(permanent ? "native.file.confirmDelete" : "native.file.confirmTrash",
                                   ["count": String(ids.count)])
        let sample = report.groups.lazy.flatMap(\.files).filter { ids.contains($0.id) }.prefix(5)
        alert.informativeText = L10n.t("native.dupes.confirm") + "\n\n" + sample.map(\.path).joined(separator: "\n")
            + (ids.count > sample.count ? "\n…" : "")
        if root.deviceID != "local" {
            alert.informativeText = L10n.t("native.file.recycleHint") + "\n\n" + alert.informativeText
        }
        alert.addButton(withTitle: L10n.t("native.file.cancel")).keyEquivalent = "\r"
        let remove = alert.addButton(withTitle: L10n.t(permanent ? "native.file.delete" : "native.file.trash"))
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self, self.report === report, self.selected == ids,
                  self.workspace?.activeTab.tool === self else { return }
            self.submitCleanup()
        }
    }

    func submitCleanup() {
        guard canClean, let report else { return }
        let ids = selected
        cleaning = true
        taskCenter.submit { [weak self, core, permanent] in
            defer { NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil) }
            do {
                _ = try await core.removeDuplicates(report, selected: ids, permanent: permanent)
                self?.cleaning = false
                self?.start()
            } catch {
                self?.cleaning = false
                self?.clearSelection()
                self?.report = nil
                self?.failure(error)
            }
        }
    }
}
