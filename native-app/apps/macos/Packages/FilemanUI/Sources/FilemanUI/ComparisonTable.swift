import AppKit
import FilemanCoreFFI
import SwiftUI

struct ComparisonTable: NSViewRepresentable {
    @ObservedObject private var appearance = AppearanceManager.shared
    let model: ComparisonModel
    let revision: Int
    let selection: Set<UUID>
    let focus: UUID?

    func makeCoordinator() -> Coordinator { Coordinator(model) }
    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.identifier = .init("comparisonTable")
        table.style = .plain
        table.rowHeight = 27
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        for (key,title) in [("left",model.left.deviceName),("status",cmp("status")),("right",model.right.deviceName)] {
            let column = NSTableColumn(identifier: .init(key))
            column.title = key == "status" ? title : cmp(key) + "  ·  " + title
            column.width = key == "status" ? 196 : 276
            column.minWidth = key == "status" ? 172 : 140
            if key == "status" { column.resizingMask = .userResizingMask }
            table.addTableColumn(column)
        }
        let action = context.coordinator
        table.target = action
        table.doubleAction = #selector(Coordinator.open)
        table.delegate = action
        table.dataSource = action
        action.table = table
        let menu = NSMenu()
        menu.delegate = action
        table.menu = menu
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        guard let table = coordinator.table else { return }
        appearance.theme.styleTable(table, striped: true)
        coordinator.updating = true
        defer { coordinator.updating = false }
        if coordinator.revision != revision {
            coordinator.revision = revision
            coordinator.rows = model.visible
            table.tableColumns[0].title = cmp("left") + "  ·  " + model.left.deviceName
            table.tableColumns[2].title = cmp("right") + "  ·  " + model.right.deviceName
            table.reloadData()
        }
        let indexes = selection.isEmpty ? IndexSet() : IndexSet(coordinator.rows.indices.filter { selection.contains(coordinator.rows[$0].id) })
        if table.selectedRowIndexes != indexes { table.selectRowIndexes(indexes,byExtendingSelection:false) }
        if let focus, coordinator.focus != focus, let i = coordinator.rows.firstIndex(where: { $0.id == focus }) {
            table.scrollRowToVisible(i)
        }
        coordinator.focus = focus
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        weak var table: NSTableView?
        let model: ComparisonModel
        var revision = -1
        var focus: UUID?
        var rows = [CompareNode]()
        var updating = false

        init(_ model: ComparisonModel) { self.model = model }
        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table else { return }
            model.selection = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
            model.focus = nil
        }
        @objc func open() {
            guard let table, rows.indices.contains(table.clickedRow) else { return }
            model.openFromDirectory(rows[table.clickedRow])
        }
        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, rows.indices.contains(table.clickedRow) else { return }
            let node = rows[table.clickedRow]
            if !table.isRowSelected(table.clickedRow) { table.selectRowIndexes(IndexSet(integer:table.clickedRow),byExtendingSelection:false) }
            func add(_ label: String, _ action: Selector) {
                menu.addItem(withTitle: label, action: action, keyEquivalent: "").target = self
            }
            if node.directory || node.openable { add(cmp("open"), #selector(openSelected)) }
            if !model.busy, model.selected.contains(where: \.pairedFiles) { add(cmp("verify"), #selector(verify)) }
            if !model.plan(toRight:false).isEmpty { add(cmp("toLeft"), #selector(copyLeft)) }
            if !model.plan(toRight:true).isEmpty { add(cmp("toRight"), #selector(copyRight)) }
            for (side,item) in [(true,node.pair.left),(false,node.pair.right)] {
                if let item {
                    let prefix = cmp(side ? "left" : "right") + " · "
                    add(prefix + cmp("reveal"), #selector(reveal(_:)))
                    menu.items.last?.representedObject = item
                    if item.file.deviceID == "local" {
                        add(prefix + L10n.t("native.file.info"), #selector(info(_:)))
                        menu.items.last?.representedObject = item
                    }
                }
            }
        }
        @objc func openSelected() { if let item = model.selected.first { model.openFromDirectory(item) } }
        @objc func verify() { model.verify(model.selected) }
        @objc func copyRight() { model.askCopy(toRight:true) }
        @objc func copyLeft() { model.askCopy(toRight:false) }
        @objc func reveal(_ sender: NSMenuItem) {
            if let item = sender.representedObject as? ComparisonItem { model.workspace?.revealToolFile(item.file) }
        }
        @objc func info(_ sender: NSMenuItem) {
            if let item = sender.representedObject as? ComparisonItem {
                model.workspace?.showInfo(.init(name:item.name,path:item.file.path,kind:item.kind,size:item.size,
                                                 modifiedTime:(try? Date(item.modified,strategy:.iso8601)) ?? .distantPast))
            }
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            ThemeRowView()
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, rows.indices.contains(row) else { return nil }
            let node = rows[row]
            let key = column.identifier.rawValue
            let field = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? NSTextField ?? NSTextField(labelWithString:"")
            field.identifier = column.identifier
            field.lineBreakMode = .byTruncatingMiddle
            field.maximumNumberOfLines = 1
            field.font = .systemFont(ofSize: 12)
            field.textColor = .labelColor
            field.toolTip = nil
            if key == "status" {
                field.alignment = .center
                let symbol: String
                switch node.status {
                case .equal: symbol = "✓"; field.textColor = .systemGreen
                case .unverified: symbol = "◌"
                case .different,.partial: symbol = "≠"; field.textColor = .systemOrange
                case .onlyLeft,.leftNewer: symbol = "←"; field.textColor = .systemBlue
                case .onlyRight,.rightNewer: symbol = "→"; field.textColor = .systemIndigo
                case .failed,.conflict,.typeMismatch: symbol = "⚠"; field.textColor = .systemRed
                default: symbol = "·"; field.textColor = .secondaryLabelColor
                }
                field.stringValue = symbol + " " + cmp(node.status.rawValue)
                field.toolTip = node.detail ?? cmp(node.pair.status.rawValue)
            } else if let item = key == "left" ? node.pair.left : node.pair.right {
                let indent = String(repeating:"   ", count:min(node.depth,10))
                let arrow = node.directory ? (node.expanded || model.filtering ? "▾  " : "▸  ") : "    "
                let title = indent + arrow + item.name
                let value = NSMutableAttributedString(string:title, attributes:[.font:NSFont.systemFont(ofSize:12, weight:node.directory ? .medium : .regular)])
                if item.kind != .dir {
                    value.append(NSAttributedString(string:"    " + Format.bytes(item.size),attributes:[
                        .font:NSFont.monospacedDigitSystemFont(ofSize:10.5, weight:.regular),.foregroundColor:NSColor.secondaryLabelColor]))
                }
                field.attributedStringValue = value
                field.toolTip = item.file.path + "\n" + item.modified
            } else { field.stringValue = "" }
            return field
        }
    }
}
