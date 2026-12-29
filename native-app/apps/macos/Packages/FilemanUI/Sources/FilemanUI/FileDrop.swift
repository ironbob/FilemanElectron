import AppKit
import FilemanCoreFFI
import FilemanHost

/// Inspect only advertised types while hovering. Ask for URLs or promises
/// once, after the destination and operation have been accepted.
@MainActor
struct FileDrop {
    static let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    static let types: [NSPasteboard.PasteboardType] = [.fileURL] + promiseTypes
    let board: NSPasteboard
    let mask: NSDragOperation
    let internalMove: Bool

    init(_ info: NSDraggingInfo) {
        self.init(board: info.draggingPasteboard, mask: info.draggingSourceOperationMask,
                  internalMove: info.draggingSource != nil && !NSEvent.modifierFlags.contains(.option))
    }

    init(board: NSPasteboard, mask: NSDragOperation, internalMove: Bool) {
        self.board = board
        self.mask = mask
        self.internalMove = internalMove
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

    func operation(for drop: FileDrop, deviceID: String, path: String) -> NSDragOperation {
        guard !hasOverlay, canWrite(to: deviceID, path: path),
              let device = bootstrap.devices.first(where: { $0.id == deviceID }),
              device.capabilities.canCopyTo else { return [] }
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
        if !drop.hasURLs {
            guard let receivers = drop.board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
                  !receivers.isEmpty else { return false }
            receivePromises(receivers, into: URL(fileURLWithPath: path, isDirectory: true))
            return true
        }
        let urls = SystemPasteboardService(pasteboard: drop.board).fileURLs()
        guard !urls.isEmpty else { return false }
        submit(.init(action == .move ? .move : .copy, targetDeviceID: deviceID,
                     paths: urls.map(\.path), destination: path), selectIn: state)
        return true
    }
}

/// NSPathControl normally replaces its URL on drop. Keep navigation untouched
/// and use AppKit's actual (possibly shortened) component rectangles instead.
@MainActor
final class FilePathControl: NSPathControl {
    weak var pane: FilePaneViewController?
    private var components: [NSPathControlItem] = []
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
        guard !highlight.isEmpty else { return }
        let shape = NSBezierPath(roundedRect: highlight.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4)
        FilemanTheme.current.accent.withAlphaComponent(0.16).setFill()
        shape.fill()
        FilemanTheme.current.accent.setStroke()
        shape.stroke()
    }

    private func destination(at point: NSPoint) -> (path: String, rect: NSRect)? {
        guard let state = pane?.state, !state.isLoading, state.loadError == nil,
              let cell = cell as? NSPathCell, bounds.contains(point),
              let hit = cell.pathComponentCell(at: point, withFrame: bounds, in: self),
              let item = cell.pathComponentCells.firstIndex(where: { $0 === hit }),
              let index = segmentIndex(for: item),
              state.segments.indices.contains(index) else { return nil }
        let segment = state.segments[index]
        guard !segment.isArchiveRoot, !segment.isInsideArchive else { return nil }
        return (segment.fullPath, cell.rect(of: hit, withFrame: bounds, in: self))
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
