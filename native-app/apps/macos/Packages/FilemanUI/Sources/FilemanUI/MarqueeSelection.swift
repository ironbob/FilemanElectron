import AppKit

/// Keeps the overlay bounded by the viewport, even when the document spans millions of points.
@MainActor
final class MarqueeSelection: NSView {
    private let origin: NSPoint
    private let initialRows: IndexSet
    private let additive: Bool
    private weak var table: NSTableView?
    private var scrolling: Task<Void, Never>?
    private var lastEvent: NSEvent?

    init(table: NSTableView, origin: NSPoint, additive: Bool) {
        self.table = table
        self.origin = origin
        self.additive = additive
        initialRows = table.selectedRowIndexes
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        FilemanTheme.current.accent.withAlphaComponent(0.16).setFill()
        bounds.fill()
        FilemanTheme.current.accent.setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }

    func drag(_ event: NSEvent) {
        guard let table else { return }
        let point = table.convert(event.locationInWindow, from: nil)
        if superview == nil {
            guard hypot(point.x - origin.x, point.y - origin.y) >= 4 else { return }
            table.addSubview(self, positioned: .above, relativeTo: nil)
        }
        lastEvent = event
        update(in: table, point: point)
        if !table.visibleRect.contains(point), scrolling == nil {
            scrolling = Task { @MainActor [weak self] in
                defer { self?.scrolling = nil }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(24))
                    guard !Task.isCancelled, let table = self?.table, let event = self?.lastEvent,
                          table.autoscroll(with: event) else { return }
                    self?.update(in: table, point: table.convert(event.locationInWindow, from: nil))
                }
            }
        }
    }

    private func update(in table: NSTableView, point: NSPoint) {
        let rect = NSRect(x: min(origin.x, point.x), y: min(origin.y, point.y),
                          width: max(1, abs(point.x - origin.x)), height: max(1, abs(point.y - origin.y)))
        let clipped = rect.intersection(table.visibleRect)
        frame = clipped.isEmpty ? .zero : clipped
        needsDisplay = true
        let range = table.rows(in: rect)
        var rows = additive ? initialRows : IndexSet()
        if range.length > 0 && range.location != NSNotFound {
            rows.insert(integersIn: range.location..<NSMaxRange(range))
        }
        if rows != table.selectedRowIndexes { table.selectRowIndexes(rows, byExtendingSelection: false) }
    }

    func finish(restore: Bool = false, click: Bool = false) {
        scrolling?.cancel()
        lastEvent = nil
        defer { removeFromSuperview() }
        guard let table else { return }
        if restore {
            table.selectRowIndexes(initialRows, byExtendingSelection: false)
        } else if click && superview == nil {
            let row = table.row(at: origin)
            var rows = additive ? initialRows : IndexSet()
            if row >= 0 {
                if rows.contains(row) { rows.remove(row) } else { rows.insert(row) }
            }
            table.selectRowIndexes(rows, byExtendingSelection: false)
        }
    }
}
