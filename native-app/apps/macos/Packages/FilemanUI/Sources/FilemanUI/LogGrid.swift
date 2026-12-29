import AppKit
import FilemanCoreFFI
import SwiftUI

func logTint(_ key: String) -> NSColor {
    switch key {
    case "red": .systemRed
    case "orange": .systemOrange
    case "yellow": .systemYellow
    case "green": .systemGreen
    case "cyan": .systemCyan
    case "blue": .systemBlue
    case "purple": .systemPurple
    case "pink": .systemPink
    default: .systemGray
    }
}

struct LogTable: NSViewRepresentable {
    @ObservedObject private var appearance = AppearanceManager.shared
    let model: LogModel
    let result: LogAnalysis
    let revision: Int
    func makeNSView(context: Context) -> LogGrid { LogGrid(model: model) }
    func updateNSView(_ view: LogGrid, context: Context) {
        if let table = view.documentView as? NSTableView { appearance.theme.styleTable(table, striped: true) }
        view.update(result, revision: revision)
    }
    static func dismantleNSView(_ view: LogGrid, coordinator: ()) { view.stop() }
}

@MainActor
final class LogGrid: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private let column = NSTableColumn(identifier: .init("content"))
    private weak var model: LogModel?
    private var document: LogAnalysis?
    private var revision = -1
    private let stride = 32
    private var pages: [Int: [LogLine]] = [:]
    private var pending: [Int: Task<Void, Never>] = [:]
    private var order: [Int] = []
    private var updating = false

    init(model: LogModel) {
        self.model = model
        super.init(frame: .zero)
        model.grid = self
        table.identifier = .init("logTable")
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 22
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.addTableColumn(column)
        column.maxWidth = 400_000
        documentView = table
        table.delegate = self
        table.dataSource = self
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        if column.width < contentSize.width { column.width = contentSize.width }
    }

    func stop() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        pages.removeAll()
        order.removeAll()
        document = nil
    }

    func update(_ value: LogAnalysis, revision: Int) {
        let reset = document !== value
        guard reset || self.revision != revision else { return }
        updating = true
        defer { updating = false }
        stop()
        document = value
        self.revision = revision
        if reset {
            table.deselectAll(nil)
            column.width = max(200, contentSize.width)
            contentView.scroll(to: .zero)
        }
        table.reloadData()
        if reset && value.count > 0 {
            if let row = model?.initialRow {
                model?.initialRow = nil
                let target = min(row, value.count - 1)
                focus(target)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.document === value, self.table.selectedRow == target else { return }
                    self.model?.selected = IndexSet(integer: target)
                    self.table.scrollRowToVisible(target)
                }
            } else { table.scrollRowToVisible(0) }
        }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        ThemeRowView()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { document?.count ?? 0 }
    func tableViewSelectionDidChange(_ notification: Notification) {
        if !updating { model?.selected = table.selectedRowIndexes }
    }

    func focus(_ row: Int) {
        guard row >= 0, row < table.numberOfRows else { return }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    private func request(_ start: Int) {
        guard pending[start] == nil, let document else { return }
        // Discard stale work during a rapid scroll. Re-request any page
        // newly entering the viewport via the normal table delegate.
        if pending.count >= 6 {
            let range = table.rows(in: table.visibleRect)
            for key in Array(pending.keys) where key + stride <= range.location || key >= NSMaxRange(range) {
                pending.removeValue(forKey: key)?.cancel()
            }
        }
        let palette = model?.colors, size = stride
        pending[start] = Task { [weak self] in
            let lines: [LogLine]
            do { lines = try await document.page(start, colors: palette, limit: size) }
            catch {
                guard !Task.isCancelled else { return }
                self?.pending[start] = nil
                self?.model?.notice = inspectionError(error)
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.pending[start] = nil
            self.pages[start] = lines
            self.order.append(start)
            if self.order.count > 8 { self.pages[self.order.removeFirst()] = nil }
            self.table.reloadData(forRowIndexes: IndexSet(integersIn: start..<start+lines.count), columnIndexes: [0])
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("logCell")
        let cell = table.makeView(withIdentifier: id, owner: nil) as? NSTextField ?? NSTextField(labelWithString: "")
        cell.identifier = id
        cell.maximumNumberOfLines = 1
        cell.lineBreakMode = .byClipping
        cell.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        let start = (row / stride) * stride
        guard let rows = pages[start], rows.indices.contains(row - start) else {
            cell.stringValue = "   …"
            request(start)
            return cell
        }
        let line = rows[row - start]
        let prefix = String(format: "%8d  ", line.number) + (line.context ? "·  " : line.tint != nil ? "◆  " : "   ")
        let value = NSMutableAttributedString(string: prefix, attributes: [.foregroundColor: NSColor.secondaryLabelColor])
        let pos = value.length
        let main = (line.context ? NSColor.secondaryLabelColor : NSColor.labelColor)
        value.append(NSAttributedString(string: line.text + (line.clipped ? "  […]" : ""), attributes: [.foregroundColor: main]))
        if let tint = line.tint {
            value.addAttribute(.backgroundColor, value: logTint(tint).withAlphaComponent(0.17),
                               range: NSRange(location: 0, length: value.length))
        }
        for (range, key) in line.spans {
            let span = NSRange(location: range.location + pos, length: range.length)
            let color = logTint(key)
            value.addAttributes([.backgroundColor: color.withAlphaComponent(0.26),
                                 .underlineStyle: NSUnderlineStyle.single.rawValue, .underlineColor: color], range: span)
        }
        value.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                           range: NSRange(location: 0, length: value.length))
        cell.attributedStringValue = value
        cell.toolTip = line.clipped ? L10n.t("native.logs.clipped") : nil
        let width = ceil(value.size().width) + 22
        if column.width < width { column.width = width }
        return cell
    }
}
