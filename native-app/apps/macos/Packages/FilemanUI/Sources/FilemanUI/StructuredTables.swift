import AppKit
import FilemanCoreFFI
import SwiftUI

@MainActor
private func scrollable(_ table: NSTableView) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = true
    scroll.autohidesScrollers = true
    scroll.documentView = table
    table.rowHeight = 23
    table.style = .plain
    table.usesAlternatingRowBackgroundColors = true
    table.allowsColumnReordering = false
    table.columnAutoresizingStyle = .noColumnAutoresizing
    return scroll
}

@MainActor
private func label(_ table: NSTableView, text: String, key: Bool = false) -> NSTextField {
    let id = NSUserInterfaceItemIdentifier(key ? "property" : "value")
    let field = table.makeView(withIdentifier: id, owner: nil) as? NSTextField ?? NSTextField(labelWithString: "")
    field.identifier = id
    field.font = key ? .systemFont(ofSize: 12, weight: .medium) : .monospacedSystemFont(ofSize: 12, weight: .regular)
    field.stringValue = text
    field.lineBreakMode = .byTruncatingTail
    field.maximumNumberOfLines = 1
    field.toolTip = text
    return field
}

struct CSVTable: NSViewRepresentable {
    @ObservedObject private var appearance = AppearanceManager.shared
    let document: StructuredFile
    func makeCoordinator() -> Coordinator { Coordinator(document) }
    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.identifier = .init("csvTable")
        let scroll = scrollable(table)
        for (i, header) in document.headers.enumerated() {
            let column = NSTableColumn(identifier: .init(String(i)))
            column.title = header.isEmpty ? L10n.t("preview.text.colLabel", ["index": String(i+1)]) : header
            column.width = max(130, min(340, CGFloat(header.count * 10 + 50)))
            column.minWidth = 60
            column.headerToolTip = L10n.t("preview.text.sortColumnTip")
            table.addTableColumn(column)
        }
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {
        if let table = view.documentView as? NSTableView { appearance.theme.styleTable(table, striped: true) }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let document: StructuredFile
        private var order: [Int]
        private var sorted: Int?
        private var descending = false

        init(_ document: StructuredFile) {
            self.document = document
            order = Array(document.rows.indices)
        }

        func numberOfRows(in tableView: NSTableView) -> Int { order.count }

        func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
            guard let index = Int(tableColumn.identifier.rawValue) else { return }
            let selection = tableView.selectedRow >= 0 ? order[tableView.selectedRow] : nil
            if sorted != index { sorted = index; descending = false }
            else if !descending { descending = true }
            else { sorted = nil; descending = false }
            order = sorted.map { document.order(column: $0, descending: descending) } ?? Array(document.rows.indices)
            for (id, column) in tableView.tableColumns.enumerated() {
                let icon = descending ? "chevron.down" : "chevron.up"
                tableView.setIndicatorImage(sorted == id ? NSImage(systemSymbolName: icon, accessibilityDescription: nil) : nil,
                                             in: column)
            }
            tableView.reloadData()
            if let selection, let index = order.firstIndex(of: selection) {
                tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            }
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            ThemeRowView()
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let column = tableColumn.flatMap({ Int($0.identifier.rawValue) }), order.indices.contains(row) else { return nil }
            let cells = document.rows[order[row]]
            return label(tableView, text: cells.indices.contains(column) ? cells[column] : "")
        }
    }
}

struct JSONOutline: NSViewRepresentable {
    var treeAction: Int = 0
    @ObservedObject private var appearance = AppearanceManager.shared
    let document: StructuredFile
    func makeCoordinator() -> Coordinator { Coordinator(document) }
    func makeNSView(context: Context) -> NSScrollView {
        let table = NSOutlineView()
        table.identifier = .init("jsonTree")
        let scroll = scrollable(table)
        table.headerView = nil
        let key = NSTableColumn(identifier: .init("key"))
        key.width = 260
        table.addTableColumn(key)
        table.outlineTableColumn = key
        let value = NSTableColumn(identifier: .init("value"))
        value.width = 500
        table.addTableColumn(value)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {
        guard let table = view.documentView as? NSOutlineView else { return }
        appearance.theme.styleTable(table, striped: true)
        guard treeAction != context.coordinator.lastAction else { return }
        context.coordinator.lastAction = treeAction
        if treeAction > 0 { table.expandItem(nil, expandChildren: true) }
        else { table.collapseItem(nil, collapseChildren: true) }
    }

    final class Node: NSObject {
        let keys: [String]
        let title: String
        let summary: String
        let count: Int
        let offset: Int
        var children: [Node]?
        init(_ keys: [String], _ title: String, _ summary: String, _ count: Int, offset: Int = 0) {
            self.keys = keys
            self.title = title
            self.summary = summary
            self.count = count
            self.offset = offset
        }
    }

    @MainActor final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        var lastAction = 0
        let root: Node
        let document: StructuredFile
        init(_ document: StructuredFile) {
            self.document = document
            root = Node([], "$", "", document.childCount)
        }

        private func children(_ parent: Node) -> [Node] {
            if let cached = parent.children { return cached }
            let items: [Node]
            if parent.count > 200 {
                items = stride(from: 0, to: parent.count, by: 200).map { start in
                    let end = min(parent.count, start + 200)
                    return Node(parent.keys, "\(start)…\(end-1)", "", end-start, offset: start)
                }
            } else {
                items = document.children(at: parent.keys, offset: parent.offset).map {
                    Node(parent.keys + [$0.key], $0.key, $0.summary, $0.children)
                }
            }
            parent.children = items
            return items
        }

        func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            ThemeRowView()
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            children(item as? Node ?? root).count
        }
        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            children(item as? Node ?? root)[index]
        }
        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            (item as? Node)?.count ?? 0 > 0
        }
        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? Node else { return nil }
            let key = tableColumn === outlineView.outlineTableColumn
            return label(outlineView, text: key ? node.title : node.summary, key: key)
        }
    }
}
