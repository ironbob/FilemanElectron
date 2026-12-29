import AppKit
import FilemanCoreFFI
import SwiftUI

@MainActor
func cmp(_ name: String, _ args: [String: String] = [:]) -> String {
    L10n.t("native.cmp." + name, args)
}

struct ComparisonSource: Equatable, Sendable {
    let file: ToolFile
    let deviceName: String
    let type: DeviceType
    let kind: FileKind

    nonisolated func sensitive() async -> Bool {
        if type == .local {
            let url = URL(fileURLWithPath: file.path, isDirectory: kind == .dir)
            return (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames ?? false
        }
        return type != .smb && type != .webdav
    }
}

extension WorkspaceViewController {
    func comparisonSelection() -> (ComparisonSource, ComparisonSource)? {
        guard !launchConfig.useMock, !hasOverlay else { return nil }
        func source(_ state: PaneState, _ row: Int) -> ComparisonSource? {
            guard !state.isLoading, state.loadError == nil, !state.isArchive, state.capabilities.canRead else { return nil }
            let item = state.entries[row]
            guard item.kind == .file || (item.kind == .dir && state.capabilities.canList) else { return nil }
            return .init(file: ToolFile(deviceID: state.deviceId, path: item.path), deviceName: state.deviceName,
                         type: state.deviceType, kind: item.kind)
        }
        let a: ComparisonSource?, b: ComparisonSource?
        if activeState.selectedRows.count == 2 {
            let indexes = activeState.selectedRows
            let first = activeState.firstSelectedRow ?? indexes.first!
            a = source(activeState, first)
            b = source(activeState, first == indexes.first ? indexes.last! : indexes.first!)
        } else if activeTab.rightPaneVisible, activeTab.left.selectedRows.count == 1,
                  activeTab.right.selectedRows.count == 1, let i = activeTab.left.selectedRows.first,
                  let j = activeTab.right.selectedRows.first {
            a = source(activeTab.left, i)
            b = source(activeTab.right, j)
        } else { return nil }
        guard let a, let b, a.kind == b.kind else { return nil }
        return (a,b)
    }

    func beginComparison() {
        guard let (a,b) = comparisonSelection() else { return }
        beginComparison(a, b)
    }

    func beginComparison(_ a: ComparisonSource, _ b: ComparisonSource) {
        guard let live = core as? LiveFilemanCore else { return }
        let tab = activeTab
        Task { [weak self] in
            guard let self else { return }
            var side = a
            do {
                let run = try live.beginTool()
                let first = try await run.inspectForComparison(a.file)
                guard first.kind == a.kind else { throw CoreError.io(cmp("changed")) }
                side = b
                let second = try await run.inspectForComparison(b.file)
                guard second.kind == b.kind else { throw CoreError.io(cmp("changed")) }
                let sensitiveA = await a.sensitive()
                let sensitiveB = await b.sensitive()
                guard !isClosed, activeTab === tab, !hasOverlay else { return }
                comparisonHistory.record(a, b)
                if let i = tabs.firstIndex(where: {
                    guard let model = $0.tool as? ComparisonModel else { return false }
                    return !model.isDetail && model.left == a && model.right == b
                }), let model = tabs[i].tool as? ComparisonModel {
                    tabs[i].originID = activeTab.id
                    activateTab(index: i)
                    if let window = view.window {
                        let alert = NSAlert()
                        alert.messageText = cmp("reloadAsk")
                        alert.addButton(withTitle: cmp("reload"))
                        alert.addButton(withTitle: cmp("keep"))
                        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { model.reload() } }
                    }
                    return
                }
                let model = ComparisonModel(core: live, left: a, right: b, first: first, second: second,
                                            caseSensitive: sensitiveA && sensitiveB)
                openTool(model)
                model.reload()
            } catch {
                if !isClosed, activeTab === tab {
                    showFailure(CoreError.io("\(side.deviceName) · \(side.file.path)\n\(inspectionError(error))\n\(cmp("retry"))"))
                }
            }
        }
    }
}

enum PairFilter: String, CaseIterable, Codable {
    case all, differences, onlyLeft, onlyRight, different, similar, failed
    func matches(_ status: ComparisonStatus) -> Bool {
        switch self {
        case .all: true
        case .differences: [.onlyLeft,.onlyRight,.different,.leftNewer,.rightNewer,.typeMismatch,.conflict,.failed,.partial].contains(status)
        case .onlyLeft: status == .onlyLeft
        case .onlyRight: status == .onlyRight
        case .different: status == .different
        case .similar: status == .equal || status == .unverified
        case .failed: status == .failed
        }
    }
}

@MainActor
final class CompareNode {
    let id = UUID()
    var pair: ComparisonPair
    var status: ComparisonStatus
    weak var parent: CompareNode?
    var children: [CompareNode]?
    var expanded = false
    var detail: String?
    let depth: Int

    init(_ pair: ComparisonPair, parent: CompareNode? = nil) {
        self.pair = pair
        self.parent = parent
        self.status = pair.status
        self.depth = (parent?.depth ?? -2) + 1
    }

    var name: String { pair.left?.name ?? pair.right?.name ?? "" }
    var directory: Bool {
        pair.status != .conflict && pair.status != .typeMismatch && (pair.left ?? pair.right)?.kind == .dir
    }
    var pairedFiles: Bool { pair.left?.kind == .file && pair.right?.kind == .file }
    var openable: Bool {
        pair.status != .conflict && pair.status != .typeMismatch && (pair.left ?? pair.right)?.kind == .file
    }

    func summarize() {
        guard directory, let children, detail == nil else { return }
        if pair.left == nil || pair.right == nil { status = pair.status }
        else if children.contains(where: { PairFilter.differences.matches($0.status) }) { status = .partial }
        else if children.contains(where: { $0.status == .unscanned || $0.status == .unsupported || $0.status == .unknownTime }) {
            status = .unscanned
        } else { status = .scanned }
    }
}

@MainActor @Observable
final class ComparisonModel: WorkspaceTool {
    let core: LiveFilemanCore
    private(set) var left: ComparisonSource
    private(set) var right: ComparisonSource
    private(set) var caseSensitive: Bool
    private(set) var tree: CompareNode
    weak var workspace: WorkspaceViewController?
    var filter = PairFilter.all { didSet { rebuild() } }
    private(set) var fields = ComparisonFilters()
    var filtering: Bool { filter != .all || !fields.isEmpty }

    func applyFilters(_ preset: ComparisonPreset) {
        guard preset.fields.valid else { return }
        fields = preset.fields
        filter = preset.status
    }

    func clearFilters() {
        applyFilters(.init(status: .all, fields: .init()))
    }

    func scannedPairs() -> [CompareNode] {
        var pairs = [CompareNode]()
        func walk(_ group: CompareNode) {
            guard group.detail == nil else { return }
            for child in group.children ?? [] {
                if child.directory { walk(child) }
                else if child.pairedFiles { pairs.append(child) }
            }
        }
        walk(tree)
        return pairs
    }
    var selection = Set<UUID>()
    private(set) var visible = [CompareNode]()
    private(set) var hidden = 0
    private(set) var total = 0
    private(set) var differences = 0
    private(set) var hasPairs = false
    var revision = 0
    var focus: UUID?
    var progress = ""
    var message: String?
    var worker: Task<Void, Never>?
    var copying = false
    var fileView: ComparisonViewer?
    var opened: CompareNode?
    private var refreshAfterSave = false
    private(set) var isDetail = false
    private weak var directorySource: ComparisonModel?
    var closed = false
    private var current: CompareNode?
    private var generation = UUID()
    private let session = UUID()
    var root: ToolFile {
        if isDetail, let pair = fileView?.pair { return pair.left?.file ?? pair.right?.file ?? left.file }
        return left.file
    }
    var title: String {
        if isDetail, let pair = fileView?.pair {
            let a = pair.left?.name ?? cmp("missing")
            let b = pair.right?.name ?? cmp("missing")
            return a + " ↔ " + b
        }
        let a = (left.file.path as NSString).lastPathComponent
        let b = (right.file.path as NSString).lastPathComponent
        return "\(a) ↔ \(b)"
    }
    var running: Bool { worker != nil }
    private var dropWait: Task<Void, Never>?
    private(set) var pendingDrop: UUID? {
        didSet { if pendingDrop == nil { dropWait?.cancel(); dropWait = nil } }
    }
    var busy: Bool { running || copying || pendingDrop != nil }
    var selected: [CompareNode] { visible.filter { selection.contains($0.id) } }
    var isFolder: Bool { left.kind == .dir }

    init(core: LiveFilemanCore, left: ComparisonSource, right: ComparisonSource,
         first: ComparisonItem, second: ComparisonItem, caseSensitive: Bool) {
        self.core = core
        self.left = left
        self.right = right
        self.caseSensitive = caseSensitive
        tree = CompareNode(.init(left: first, right: second, status: .unscanned))
    }

    private init(directory: ComparisonModel) {
        core = directory.core
        left = directory.left
        right = directory.right
        caseSensitive = directory.caseSensitive
        tree = CompareNode(directory.tree.pair)
        isDetail = true
        directorySource = directory
        // File-to-file navigation uses the order and filters at the time of opening.
        visible = directory.visible.map { item in
            let copy = CompareNode(item.pair)
            copy.status = item.status
            return copy
        }
    }

    func openFromDirectory(_ node: CompareNode) {
        guard node.openable, isFolder, !isDetail, let workspace,
              let row = visible.firstIndex(where: { $0 === node }) else { open(node); return }
        focus = node.id
        for (index, tab) in workspace.tabs.enumerated() {
            guard let session = tab.tool as? ComparisonModel, session.isDetail,
                  let pair = session.fileView?.pair,
                  pair.left?.file == node.pair.left?.file, pair.right?.file == node.pair.right?.file else { continue }
            tab.originID = workspace.activeTab.id
            session.directorySource = self
            workspace.activateTab(index: index)
            return
        }
        let session = ComparisonModel(directory: self)
        session.open(session.visible[row])
        workspace.openTool(session)
    }

    func controller(in workspace: WorkspaceViewController) -> NSViewController {
        self.workspace = workspace
        return NSHostingController(rootView: ComparisonView(model: self))
    }

    func close() {
        pendingDrop = nil
        closed = true
        cancel()
        fileView?.cancel()
        fileView = nil
        workspace = nil
    }

    func cancel() {
        guard let worker else { return }
        generation = UUID()
        worker.cancel()
        self.worker = nil
        if let current, current.status == .verifying { current.status = current.pair.status }
        current = nil
        progress = ""
        message = L10n.t("dupes.cancelled")
        rebuild()
    }

    func rebuild() {
        var rows = [CompareNode]()
        var count = 0, excluded = 0, changed = 0
        var foundPair = false
        func summarize(_ node: CompareNode) {
            for child in node.children ?? [] where child.directory { summarize(child) }
            node.summarize()
        }
        summarize(tree)
        let matches = fields.predicate()
        let filtered = filtering
        func walk(_ node: CompareNode, show: Bool) -> Bool {
            count += 1
            if node.pairedFiles { foundPair = true }
            if !node.directory && PairFilter.differences.matches(node.status) { changed += 1 }
            let index = rows.count
            if show { rows.append(node) }
            var include = filter.matches(node.status) || (filter == .failed && node.detail != nil)
            if include && !fields.isEmpty {
                include = node.pair.left.map(matches) == true || node.pair.right.map(matches) == true
            }
            for child in node.children ?? [] {
                if walk(child, show: show && (node.expanded || filtered)) { include = true }
            }
            if !include {
                if show { rows.remove(at: index) }
                excluded += 1
            }
            return include
        }
        for child in tree.children ?? [] { _ = walk(child, show: true) }
        total = count
        differences = changed
        hasPairs = foundPair && tree.detail == nil
        hidden = excluded
        visible = rows
        if !selection.isEmpty { selection.formIntersection(rows.lazy.map(\.id)) }
        revision += 1
    }

    private func launch(_ work: @escaping @MainActor (FileTool) async throws -> Void) {
        guard !busy, !closed else { return }
        message = nil
        generation = UUID()
        let request = generation
        worker = Task {
            do {
                try Task.checkCancellation()
                let run = try core.beginTool(session: session)
                try await work(run)
            } catch {
                if request == generation { message = inspectionError(error) }
            }
            guard request == generation else { return }
            current = nil
            progress = ""
            worker = nil
            rebuild()
        }
    }

    func reload() {
        guard !busy else { return }
        if let fileView { fileView.load(); return }
        if !isFolder { open(tree); return }
        scan([tree], mode: .refresh)
    }

    func swap() {
        guard !busy else { return }
        if let fileView, isFolder { fileView.swap(); return }
        let old = left
        left = right
        right = old
        tree = CompareNode(.init(left: tree.pair.right, right: tree.pair.left, status: .unscanned))
        fileView?.cancel()
        fileView = nil
        opened = nil
        selection.removeAll()
        clearFilters()
        workspace?.comparisonHistory.record(left, right)
        workspace?.updateOverlayTitle(title)
        reload()
    }

    enum Scan { case level, refresh, all }
    func scan(_ roots: [CompareNode], mode: Scan) {
        guard isFolder else { return }
        launch { [self] run in
            var queue = roots
            var next = 0
            var updated = ContinuousClock.now
            while next < queue.count {
                try Task.checkCancellation()
                let node = queue[next]
                next += 1
                guard node.depth < 256 else {
                    node.detail = cmp("deep")
                    node.status = .failed
                    continue
                }
                progress = "\(next) / \(queue.count)   " + node.name
                do {
                    let list = try await run.compareLevel(left: node.pair.left?.file, right: node.pair.right?.file,
                                                          caseSensitive: caseSensitive)
                    try Task.checkCancellation()
                    var previous = [String: CompareNode]()
                    for n in node.children ?? [] where n.directory { previous[n.name] = n }
                    var items = [CompareNode]()
                    items.reserveCapacity(list.count)
                    for pair in list {
                        let child = CompareNode(pair, parent: node)
                        if child.directory {
                            let prior = previous[child.name]
                            child.expanded = prior?.expanded ?? false
                            if mode == .all || (mode == .refresh && prior?.children != nil) {
                                if prior?.pair.left?.file == pair.left?.file && prior?.pair.right?.file == pair.right?.file {
                                    child.children = prior?.children
                                    child.children?.forEach { $0.parent = child }
                                }
                                queue.append(child)
                            }
                        }
                        items.append(child)
                    }
                    node.detail = nil
                    node.children = items
                    node.summarize()
                } catch {
                    try Task.checkCancellation()
                    node.status = .failed
                    node.detail = inspectionError(error)
                    message = (node.detail ?? "") + " · " + cmp("retry")
                    continue
                }
                if next == 1 || updated.duration(to: .now) > .milliseconds(120) {
                    rebuild()
                    updated = .now
                    await Task.yield()
                }
            }
        }
    }

    func open(_ node: CompareNode) {
        if node.directory {
            guard !busy else { return }
            node.expanded.toggle()
            if node.children == nil || node.detail != nil {
                node.expanded = true
                scan([node], mode: .level)
            }
            rebuild()
        } else if node.openable {
            opened = node
            fileView?.cancel()
            let viewer = ComparisonViewer(core: core, pair: node.pair)
            viewer.invalidated = { [weak self, weak node] detail in
                guard let self, let node else { return }
                node.detail = detail
                node.status = .failed
                self.message = detail
                if !self.isDetail { self.rebuild() }
            }
            configureSave(viewer)
            fileView = viewer
            if isDetail { workspace?.comparisonChanged(self) }
            viewer.load()
        }
    }

    private func configureSave(_ viewer: ComparisonViewer) {
        viewer.writable = { [weak self] file in
            if file.deviceID == "local" { return true }
            guard let workspace = self?.workspace,
                  let caps = workspace.bootstrap.devices.first(where: { $0.id == file.deviceID })?.capabilities,
                  caps.canRename && caps.canWrite else { return false }
            return workspace.canWrite(to: file.deviceID, path: file.path)
        }
        viewer.didSave = { [weak self] in
            guard let self else { return }
            if isDetail {
                if let parent = directorySource, !parent.closed { parent.reload() }
            } else {
                refreshAfterSave = isFolder
            }
            if let opened {
                opened.status = .unverified
                opened.detail = nil
            }
        }
    }

    func back() {
        if isDetail {
            guard let workspace, workspace.activeTab.tool === self else { return }
            let parent = directorySource
            workspace.closeActiveTab()
            if let parent, let i = workspace.tabs.firstIndex(where: { $0.tool === parent }) {
                workspace.activateTab(index: i)
            }
            return
        }
        fileView?.cancel()
        fileView = nil
        if !isFolder { workspace?.returnFromTool() }
        else if let opened { focus = opened.id; selection = [opened.id] }
        opened = nil
        if refreshAfterSave {
            refreshAfterSave = false
            reload()
        }
    }

    func step(_ delta: Int) {
        if let fileView {
            fileView.step(delta)
            return
        }
        let items = visible.filter { $0.status != .partial && PairFilter.differences.matches($0.status) }
        guard !items.isEmpty else { return }
        let i = items.firstIndex { selection.contains($0.id) } ?? (delta > 0 ? -1 : 0)
        let node = items[(i + delta + items.count) % items.count]
        selection = [node.id]
        focus = node.id
    }

    func nextFile(_ delta: Int) {
        guard let opened, let fileView, let i = visible.firstIndex(where: { $0 === opened }) else { return }
        for k in 1..<visible.count {
            let other = visible[(i + delta * k + visible.count) % visible.count]
            guard other.pairedFiles, PairFilter.differences.matches(other.status), ComparisonViewer.mode(other.pair) == fileView.kind else { continue }
            open(other)
            return
        }
        fileView.notice = cmp("noMore")
    }

    func verify(_ items: [CompareNode]) {
        let pairs = items.filter(\.pairedFiles)
        guard !pairs.isEmpty else { return }
        launch { [self] run in
            let request = generation
            var last = ContinuousClock.now
            for (i,node) in pairs.enumerated() {
                try Task.checkCancellation()
                guard let a = node.pair.left, let b = node.pair.right else { continue }
                current = node
                node.status = .verifying
                node.detail = nil
                let label = "\(i + 1) / \(pairs.count)  \(node.name)"
                progress = label
                if i == 0 || last.duration(to: .now) > .milliseconds(120) { rebuild(); last = .now }
                do {
                    let equal = try await run.verifyPair(a,b) { [weak self, weak node] event in
                        Task { @MainActor in
                            guard let self, let node, self.generation == request, self.current === node else { return }
                            self.progress = label + (event.index == 0 ? "  ← " : "  → ") + Format.bytes(event.completed) + " / " + Format.bytes(event.total)
                        }
                    }
                    try Task.checkCancellation()
                    node.status = equal ? .equal : .different
                } catch {
                    try Task.checkCancellation()
                    node.status = .failed
                    node.detail = inspectionError(error)
                    message = node.detail
                }
                current = nil
            }
        }
    }
}

extension ComparisonModel {
    func receive(_ providers: [NSItemProvider], onLeft: Bool) -> Bool {
        guard !busy, !closed, fileView?.worker == nil, fileView?.draft == nil else { return false }
        let type = NSPasteboard.PasteboardType.fileURL.rawValue
        guard providers.count == 1, let provider = providers.first,
              provider.hasItemConformingToTypeIdentifier(type) else {
            reportDrop(cmp("oneDrop"))
            return false
        }
        let request = UUID()
        pendingDrop = request
        let currentView = fileView
        let reversed = currentView?.reversed
        dropWait = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self, pendingDrop == request else { return }
            pendingDrop = nil
            reportDrop(cmp("dropTimeout"))
        }
        provider.loadDataRepresentation(forTypeIdentifier: type) { [weak self, weak currentView] data, _ in
            Task { @MainActor in
                await self?.finishDrop(data, request: request, onLeft: onLeft, currentView: currentView, reversed: reversed)
            }
        }
        return true
    }

    private func finishDrop(_ data: Data?, request: UUID, onLeft: Bool,
                            currentView: ComparisonViewer?, reversed: Bool?) async {
        guard pendingDrop == request else { return }
        guard let data, let url = URL(dataRepresentation: data, relativeTo: nil),
              url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              !url.path.isEmpty else {
            pendingDrop = nil
            reportDrop(cmp("oneDrop"))
            return
        }
        do {
            let run = try core.beginTool()
            let item = try await run.inspectForComparison(.init(deviceID: "local", path: url.path))
            let previous = currentView?.pair ?? tree.pair
            let other = onLeft ? previous.right : previous.left
            guard let other, item.kind == other.kind, item.kind == .file || item.kind == .dir,
                  item.file != other.file else { throw CoreError.io(cmp("incompatible")) }
            let retained = try await run.inspectForComparison(other.file)
            guard retained.kind == item.kind else { throw CoreError.io(cmp("changed")) }
            let pair = ComparisonPair(left: onLeft ? item : retained, right: onLeft ? retained : item, status: .unscanned)
            if item.kind == .file {
                let kind = FileKindRegistry.resolve(item.name)?.kind ?? "unknown"
                if ComparisonViewer.mode(pair) == .metadata && kind != FileKindRegistry.resolve(retained.name)?.kind {
                    throw CoreError.io(cmp("incompatible"))
                }
            }
            let local = ComparisonSource(file: item.file,
                deviceName: workspace?.bootstrap.devices.first(where: { $0.id == "local" })?.name ?? "Mac",
                type: .local, kind: item.kind)
            let a = onLeft ? local : left, b = onLeft ? right : local
            let sensitiveA = await a.sensitive()
            let sensitiveB = await b.sensitive()
            guard pendingDrop == request else { return }
            pendingDrop = nil
            guard !closed, fileView === currentView, fileView?.reversed == reversed,
                  workspace?.activeTab.tool === self else { return }
            currentView?.cancel()
            message = nil
            if isFolder && currentView != nil {
                // A child comparison can be changed without mutating its parent tree.
                let viewer = ComparisonViewer(core: core, pair: pair)
                viewer.reversed = reversed ?? false
                configureSave(viewer)
                fileView = viewer
                if isDetail { workspace?.comparisonChanged(self) }
                viewer.load()
            } else {
                left = a
                right = b
                caseSensitive = sensitiveA && sensitiveB
                tree = CompareNode(pair)
                fileView = nil
                opened = nil
                focus = nil
                selection.removeAll()
                clearFilters()
                workspace?.comparisonHistory.record(left, right)
                workspace?.updateOverlayTitle(title)
                reload()
            }
        } catch {
            guard pendingDrop == request else { return }
            pendingDrop = nil
            if fileView === currentView { reportDrop(inspectionError(error)) }
        }
    }

    private func reportDrop(_ detail: String) {
        if let fileView { fileView.notice = detail }
        else { message = detail }
    }
}
