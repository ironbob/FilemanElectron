import AppKit
import FilemanCoreFFI
import FilemanHost

/// Immutable paths from the in-process drag source. Finder and other apps
/// still consume file URLs or promises.
struct PaneTransfer {
    let device: String
    let paths: [String]
    var archiveNames: [String]? = nil
    var archiveLease: PackagePreview? = nil

    func allows(destination: String, on target: String, moving: Bool) -> Bool {
        guard !paths.isEmpty else { return false }
        guard target == device else { return true }
        for path in paths {
            if destination == path || destination.hasPrefix(path + "/") { return false }
            if moving && (path as NSString).deletingLastPathComponent == destination { return false }
        }
        return true
    }
}

/// Inspect only advertised types while hovering. Ask for URLs or promises
/// once, after the destination and operation have been accepted.
@MainActor
struct FileDrop {
    static let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    static let types: [NSPasteboard.PasteboardType] = [.fileURL] + promiseTypes
    let board: NSPasteboard
    let mask: NSDragOperation
    let internalMove: Bool
    let transfer: PaneTransfer?

    init(_ info: NSDraggingInfo) {
        let pane = ((info.draggingSource as? NSTableView)?.dataSource as? FilePaneViewController)
            ?? ((info.draggingSource as? NSCollectionView)?.dataSource as? FilePaneViewController)
        board = info.draggingPasteboard
        mask = info.draggingSourceOperationMask
        transfer = pane?.draggedTransfer
        internalMove = transfer != nil && !NSEvent.modifierFlags.contains(.option)
    }

    init(board: NSPasteboard, mask: NSDragOperation, internalMove: Bool) {
        self.board = board
        self.mask = mask
        self.internalMove = internalMove
        transfer = nil
    }

    var hasURLs: Bool { board.availableType(from: [.fileURL]) != nil }
}

extension WorkspaceViewController {
    func canWrite(to deviceID: String, path: String) -> Bool {
        guard !launchConfig.useMock, !isClosed, path.hasPrefix("/"), !path.contains("::"),
              let device = bootstrap.devices.first(where: { $0.id == deviceID }),
              device.status == .connected, device.capabilities.canWrite,
              !device.capabilities.readonlyPaths.contains(where: {
                  let candidate = device.deviceType == .ios ? path.lowercased() : path
                  let prefix = device.deviceType == .ios ? $0.lowercased() : $0
                  return prefix == "/" || candidate == prefix || candidate.hasPrefix(prefix + "/")
              }) else { return false }
        if device.deviceType == .ohos && !["/storage", "/data/local/tmp"].contains(where: {
            path == $0 || path.hasPrefix($0 + "/")
        }) { return false }
        guard device.deviceType == .local else {
            return device.rootPath == "/" || path == device.rootPath || path.hasPrefix(device.rootPath + "/")
        }
        // The sealed system root can contain writable data volumes. For other
        // mounts the most specific matching volume controls the destination.
        var mount: SidebarEntry?
        for section in bootstrap.sections {
            for entry in section.entries where entry.kind == .volume && entry.deviceId == deviceID {
                guard path == entry.path || path.hasPrefix(entry.path + "/") else { continue }
                if entry.path.count > (mount?.path.count ?? 0) { mount = entry }
            }
        }
        return mount?.isReadOnlyVolume != true
    }

    func destinationPane(device: String, path: String) -> PaneState? {
        guard !showingTool else { return nil }
        let states = activeTab.rightPaneVisible ? [activeTab.left, activeTab.right] : [activeTab.left]
        return states.first { $0.deviceId == device && $0.path == path }
    }

    func operation(for drop: FileDrop, deviceID: String, path: String) -> NSDragOperation {
        guard !hasOverlay, canWrite(to: deviceID, path: path),
              let device = bootstrap.devices.first(where: { $0.id == deviceID }),
              device.capabilities.canCopyTo else { return [] }
        if let transfer = drop.transfer {
            guard let source = bootstrap.devices.first(where: { $0.id == transfer.device && $0.status == .connected }),
                  source.capabilities.canCopyFrom else { return [] }
            let moving = transfer.archiveNames == nil && drop.internalMove && transfer.device == deviceID && drop.mask.contains(.move) &&
                device.capabilities.canMove && transfer.paths.allSatisfy { canWrite(to: deviceID, path: $0) }
            guard transfer.allows(destination: path, on: deviceID, moving: moving) else { return [] }
            if moving { return .move }
            return drop.mask.contains(.copy) ? .copy : []
        }
        if drop.hasURLs {
            if device.deviceType == .local, drop.internalMove, drop.mask.contains(.move),
               device.capabilities.canMoveTo { return .move }
        } else {
            guard device.deviceType == .local, drop.board.availableType(from: FileDrop.promiseTypes) != nil
            else { return [] }
        }
        return drop.mask.contains(.copy) ? .copy : []
    }

    func accept(_ drop: FileDrop, deviceID: String, path: String, selectIn state: PaneState?) -> Bool {
        let action = operation(for: drop, deviceID: deviceID, path: path)
        guard !action.isEmpty else { return false }
        let destinationPane = state ?? self.destinationPane(device: deviceID, path: path)
        if let transfer = drop.transfer {
            if let names = transfer.archiveNames {
                copyMembers(transfer.paths, names: names, lease: transfer.archiveLease,
                            device: deviceID, directory: path, selectIn: destinationPane)
                return true
            }
            submit(.init(action == .move ? .move : .copy, deviceID: transfer.device, targetDeviceID: deviceID,
                         paths: transfer.paths, destination: path), selectIn: destinationPane)
            return true
        }
        if !drop.hasURLs {
            guard let receivers = drop.board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
                  !receivers.isEmpty else { return false }
            receivePromises(receivers, into: URL(fileURLWithPath: path, isDirectory: true))
            return true
        }
        let urls = SystemPasteboardService(pasteboard: drop.board).fileURLs()
        let files = PaneTransfer(device: "local", paths: urls.map(\.path))
        guard files.allows(destination: path, on: deviceID, moving: action == .move) else { return false }
        submit(.init(action == .move ? .move : .copy, targetDeviceID: deviceID,
                     paths: files.paths, destination: path), selectIn: destinationPane)
        return true
    }
}

/// NSPathControl normally replaces its URL on drop. Keep navigation untouched
/// and use AppKit's actual (possibly shortened) component rectangles instead.
@MainActor
final class FilePathControl: NSPathControl {
    weak var pane: FilePaneViewController?
    private var components: [NSPathControlItem] = []
    private var hoverRect = NSRect.zero {
        didSet { if oldValue != hoverRect { needsDisplay = true } }
    }
    private var installedTracking = false
    private var feedback: Task<Void, Never>?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hoverRect = .zero
        if !installedTracking {
            BrowserMotion.track(self, moves: true)
            installedTracking = true
        }
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        hoverRect = component(at: convert(event.locationInWindow, from: nil))?.rect ?? .zero
    }
    override func mouseExited(with event: NSEvent) { hoverRect = .zero }

    func confirmCopy() {
        feedback?.cancel()
        let message = L10n.t("native.path.copied")
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        guard let bar = superview else { return }
        let label = NSTextField(labelWithString: "  " + message + "  ")
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = FilemanTheme.current.ink
        label.wantsLayer = true
        label.layer?.backgroundColor = FilemanTheme.current.chrome.cgColor
        label.layer?.cornerRadius = 6
        label.sizeToFit()
        label.frame = NSRect(x: frame.minX, y: frame.midY - 11, width: label.frame.width, height: 22)
        bar.addSubview(label)
        BrowserMotion.animate(label, property: "opacity", from: 0, to: 1, duration: 0.1)
        feedback = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            label.removeFromSuperview()
        }
    }
    private var componentWidths: [CGFloat] = []
    private(set) var hiddenCount = 0

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { pane?.editPath(); return }
        super.mouseDown(with: event)
    }

    func display(_ items: [NSPathControlItem]) {
        components = items
        // Allow for a small icon, separator and the cell's horizontal padding.
        componentWidths = items.map { ceil($0.attributedTitle.size().width) + 36 }
        fitPath(force: true)
    }

    override func layout() {
        super.layout()
        fitPath(force: false)
    }

    private func fitPath(force: Bool) {
        var start = 0
        var width = componentWidths.reduce(0, +)
        if width > bounds.width {
            width += 36 // collapsed ancestors
            while start + 1 < components.count && width > bounds.width {
                width -= componentWidths[start]
                start += 1
            }
        }
        // Keep a drop target for a long parent when AppKit has space to
        // truncate its label without taking space from the current folder.
        if start > 0, start == components.count - 1, width + 72 <= bounds.width { start -= 1 }
        guard force || start != hiddenCount else { return }
        hiddenCount = start
        var visible = Array(components.dropFirst(start))
        if start > 0 {
            let more = NSPathControlItem()
            more.title = "…"
            more.image = nil
            visible.insert(more, at: 0)
        }
        hoverRect = .zero
        pathItems = visible
    }

    // A shortened breadcrumb must resolve to the same destination on click
    // and drop. The overflow menu itself is never a drop target.
    func segmentIndex(for item: Int) -> Int? {
        if hiddenCount > 0 && item == 0 { return nil }
        return item + max(0, hiddenCount - 1)
    }

    private var highlight = NSRect.zero {
        didSet { if oldValue != highlight { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let cell = cell as? NSPathCell, let last = cell.pathComponentCells.last,
           pane?.dualVisible == true, pane?.isActivePane == true {
            let rect = cell.rect(of: last, withFrame: bounds, in: self).insetBy(dx: 0.5, dy: 0.5)
            FilemanTheme.current.accent.withAlphaComponent(0.55).setStroke()
            NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).stroke()
        }
        if !hoverRect.isEmpty && highlight.isEmpty {
            FilemanTheme.current.accent.withAlphaComponent(0.1).setFill()
            NSBezierPath(roundedRect: hoverRect, xRadius: 5, yRadius: 5).fill()
        }
        guard !highlight.isEmpty else { return }
        let shape = NSBezierPath(roundedRect: highlight.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4)
        FilemanTheme.current.accent.withAlphaComponent(0.16).setFill()
        shape.fill()
        FilemanTheme.current.accent.setStroke()
        shape.stroke()
    }

    private func component(at point: NSPoint) -> (item: Int, rect: NSRect)? {
        guard let cell = cell as? NSPathCell, bounds.contains(point),
              let hit = cell.pathComponentCell(at: point, withFrame: bounds, in: self),
              let item = cell.pathComponentCells.firstIndex(where: { $0 === hit }) else { return nil }
        return (item, cell.rect(of: hit, withFrame: bounds, in: self))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        copyMenu(at: convert(event.locationInWindow, from: nil))
    }

    func copyMenu(at point: NSPoint) -> NSMenu? {
        guard let state = pane?.state, !state.path.isEmpty else { return nil }
        let menu = NSMenu()
        func add(_ label: String, _ path: String) {
            let item = menu.addItem(withTitle: label, action: #selector(copyLocation(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = path
            item.toolTip = path
        }
        if let hit = component(at: point) {
            if let index = segmentIndex(for: hit.item), state.segments.indices.contains(index) {
                let path = state.segments[index].fullPath
                add(L10n.t("native.file.copyPath"), path)
                if path == state.path { return menu }
            } else if hiddenCount > 0 {
                for segment in state.segments.prefix(hiddenCount).reversed() {
                    add(segment.fullPath, segment.fullPath)
                }
                menu.addItem(.separator())
            }
        }
        add(L10n.t("native.file.copyFolder"), state.path)
        return menu
    }

    @objc private func copyLocation(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        let workspace = pane?.delegate as? WorkspaceViewController
        (workspace?.clipboard ?? SystemPasteboardService.shared).copyString(path)
        confirmCopy()
    }

    private func destination(at point: NSPoint) -> (path: String, rect: NSRect)? {
        guard let state = pane?.state, !state.isLoading, state.loadError == nil,
              let hit = component(at: point), let index = segmentIndex(for: hit.item),
              state.segments.indices.contains(index) else { return nil }
        let segment = state.segments[index]
        guard !segment.isArchiveRoot, !segment.isInsideArchive else { return nil }
        return (segment.fullPath, hit.rect)
    }

    func validate(_ drop: FileDrop, at point: NSPoint) -> NSDragOperation {
        guard let pane, let delegate = pane.delegate, let target = destination(at: point) else {
            highlight = .zero
            return []
        }
        let action = delegate.operation(for: drop, deviceID: pane.state.deviceId, path: target.path)
        highlight = action.isEmpty ? .zero : target.rect
        return action
    }

    func accept(_ drop: FileDrop, at point: NSPoint) -> Bool {
        defer { highlight = .zero }
        guard let pane, let delegate = pane.delegate, let target = destination(at: point) else { return false }
        return delegate.accept(drop, deviceID: pane.state.deviceId, path: target.path,
                               selectIn: target.path == pane.state.path ? pane.state : nil)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        validate(FileDrop(sender), at: convert(sender.draggingLocation, from: nil))
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { highlight = .zero }
    override func draggingEnded(_ sender: NSDraggingInfo) { highlight = .zero }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !draggingUpdated(sender).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        accept(FileDrop(sender), at: convert(sender.draggingLocation, from: nil))
    }
}
