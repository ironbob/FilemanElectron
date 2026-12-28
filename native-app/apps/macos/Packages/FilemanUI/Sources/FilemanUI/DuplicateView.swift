import AppKit
import FilemanCoreFFI
import SwiftUI

struct DuplicateView: View {
    let model: DuplicateModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.title).font(.headline).lineLimit(1)
                    Text(model.deviceName + "  ·  " + model.root.path)
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        .truncationMode(.middle).help(model.root.path)
                }
                Spacer()
                if model.running {
                    Button(L10n.t("native.file.cancel")) { model.cancel() }
                } else {
                    Button { model.start() } label: {
                        Label(L10n.t("dupes.rescan"), systemImage: "arrow.clockwise")
                    }.disabled(model.cleaning)
                }
            }.padding(14)
            Divider()
            if let report = model.report {
                summary(report)
                Divider()
                if report.groups.isEmpty {
                    ContentUnavailableView(L10n.t("dupes.noDuplicates"), systemImage: "checkmark.circle")
                } else {
                    DuplicateTable(model: model, report: report, collapsed: model.collapsed,
                                   revision: model.revision, cleaning: model.cleaning)
                    Divider()
                    footer
                }
            } else if let message = model.message {
                ContentUnavailableView {
                    Label(message, systemImage: "info.circle").lineLimit(4).help(message)
                }
            } else {
                Spacer()
                VStack(spacing: 10) {
                    if let update = model.progress {
                        Text(progressTitle(update)).monospacedDigit()
                        if update.stage != .scan && update.candidates > 0 {
                            ProgressView(value: Double(update.processed), total: Double(update.candidates))
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        Text(update.path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    } else {
                        ProgressView()
                    }
                }.frame(maxWidth: 440).frame(maxWidth: .infinity).padding()
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .themePanel()
    }

    private func progressTitle(_ value: DuplicateProgress) -> String {
        switch value.stage {
        case .scan: L10n.t("dupes.phase.scanning", ["count": value.files.formatted()])
        case .prefix, .full:
            L10n.t(value.stage == .prefix ? "dupes.phase.partialHashing" : "dupes.phase.fullHashing",
                   ["count": "\(value.processed.formatted()) / \(value.candidates.formatted())"])
        }
    }

    private func summary(_ report: DuplicateScan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.t("dupes.phase.completed", ["count": report.totalGroups.formatted()]))
                Text(L10n.t("native.dupes.size", ["size": Format.bytes(report.redundantBytes)])).fontWeight(.medium)
                Spacer()
                Text(L10n.t("native.dupes.fileCount", ["count": report.files.formatted()])).foregroundStyle(.secondary)
            }.monospacedDigit()
            if report.totalGroups > UInt64(report.groups.count) {
                Text(L10n.t("dupes.truncatedNotice")).foregroundStyle(.orange)
            }
            if report.skipped > 0 {
                DisclosureGroup(L10n.t("native.dupes.skipped", ["count": report.skipped.formatted()])) {
                    ScrollView {
                        Text(report.examples.joined(separator: "\n")).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 80)
                }
            }
        }.padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("native.dupes.keep")).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(L10n.t("dupes.selectOlder")) { model.selectOlder() }
                Button(L10n.t("dupes.clearSelection")) { model.clearSelection() }.disabled(model.selected.isEmpty)
                Spacer()
                if model.cleaning {
                    ProgressView().controlSize(.small)
                    Text(L10n.t("native.dupes.removing"))
                } else {
                    Button(role: .destructive) { model.confirmCleanup() } label: {
                        Label(L10n.t(model.permanent ? "native.dupes.permanent" : "native.dupes.recycle",
                                     ["count": model.selected.count.formatted()]), systemImage: "trash")
                    }.disabled(!model.canClean)
                }
            }.disabled(model.cleaning)
        }.padding(12)
    }
}

private struct DuplicateTable: NSViewRepresentable {
    @ObservedObject private var appearance = AppearanceManager.shared
    let model: DuplicateModel
    let report: DuplicateScan
    let collapsed: Set<String>
    let revision: UInt64
    let cleaning: Bool

    func makeCoordinator() -> Coordinator { Coordinator(model, report) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.identifier = NSUserInterfaceItemIdentifier("duplicateResults")
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.rowHeight = 38
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: .init("duplicates"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        guard let table = view.documentView as? NSTableView else { return }
        appearance.theme.styleTable(table)
        context.coordinator.bind(table, report: report, collapsed: collapsed)
        context.coordinator.syncChecks(table, revision: revision, cleaning: cleaning)
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let model: DuplicateModel
        var report: DuplicateScan
        private var hidden: Set<String>?
        private var rows = [(group: Int, member: Int?)]()

        init(_ model: DuplicateModel, _ report: DuplicateScan) {
            self.model = model
            self.report = report
        }

        func bind(_ table: NSTableView, report: DuplicateScan, collapsed: Set<String>) {
            guard self.report !== report || hidden != collapsed else { return }
            self.report = report
            hidden = collapsed
            rows.removeAll(keepingCapacity: true)
            for (index, group) in report.groups.enumerated() {
                rows.append((index, nil))
                if !collapsed.contains(group.id) {
                    for member in group.files.indices { rows.append((index, member)) }
                }
            }
            table.reloadData()
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            ThemeRowView()
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row) else { return nil }
            let value = rows[row]
            let key = NSUserInterfaceItemIdentifier("duplicateRow")
            let cell = tableView.makeView(withIdentifier: key, owner: self) as? DuplicateRowCell
                ?? DuplicateRowCell(frame: .zero)
            cell.identifier = key
            cell.bind(model, group: report.groups[value.group], index: value.member)
            return cell
        }

        private var revision: UInt64?
        private var cleaning = false

        func syncChecks(_ table: NSTableView, revision: UInt64, cleaning: Bool) {
            guard self.revision != revision || self.cleaning != cleaning else { return }
            self.revision = revision
            self.cleaning = cleaning
            let visible = table.rows(in: table.visibleRect)
            guard visible.location != NSNotFound else { return }
            for row in visible.location..<NSMaxRange(visible) where rows.indices.contains(row) {
                (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? DuplicateRowCell)?.syncCheck()
            }
        }
    }
}

// Reuse a small set of actual AppKit cells rather than hosting a separate
// SwiftUI view graph for every visible member and group header.
@MainActor final class DuplicateRowCell: NSTableCellView {
    private weak var model: DuplicateModel?
    private var group: DuplicateSet?
    private var member: DuplicateMember?
    private let check = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let disclosure = NSButton(title: "", target: nil, action: nil)
    private let reveal = NSButton(title: "", target: nil, action: nil)
    private let path = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private static let dates = ISO8601DateFormatter()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        check.identifier = .init("duplicateCheckbox")
        disclosure.identifier = .init("duplicateDisclosure")
        for control in [check, disclosure, reveal] {
            control.target = self
            control.action = #selector(pressed(_:))
            addSubview(control)
        }
        for button in [disclosure, reveal] {
            button.isBordered = false
            button.imagePosition = .imageOnly
        }
        reveal.image = NSImage(systemSymbolName: "folder", accessibilityDescription: L10n.t("native.dupes.go"))
        reveal.toolTip = L10n.t("native.dupes.go")
        disclosure.alignment = .left
        detail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        path.lineBreakMode = .byTruncatingMiddle
        addSubview(path)
        addSubview(detail)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func bind(_ model: DuplicateModel, group: DuplicateSet, index: Int?) {
        self.model = model
        self.group = group
        member = index.map { group.files[$0] }
        check.isHidden = member == nil
        reveal.isHidden = member == nil
        disclosure.isHidden = member != nil
        if let member {
            path.stringValue = member.path
            path.font = .systemFont(ofSize: 12)
            path.toolTip = member.path
            check.setAccessibilityLabel(L10n.t("native.dupes.item", ["path": member.path]))
            let date = Self.dates.date(from: member.modified).map { Format.date($0) } ?? member.modified
            detail.stringValue = (index == 0 ? L10n.t("native.dupes.newest") + "  " : "") + date
            syncCheck()
        } else {
            let title = L10n.t("dupes.group.identicalCount", ["count": group.files.count.formatted()])
            let closed = model.collapsed.contains(group.id)
            disclosure.image = NSImage(systemSymbolName: closed ? "chevron.right" : "chevron.down",
                                       accessibilityDescription: title)
            disclosure.setAccessibilityLabel(title)
            disclosure.setAccessibilityExpanded(!closed)
            path.stringValue = title + "    " + L10n.t("dupes.group.eachSize", ["size": Format.bytes(group.size)])
            path.toolTip = "SHA-256  " + group.id
            path.font = .systemFont(ofSize: 13, weight: .semibold)
            detail.stringValue = L10n.t("dupes.group.redundant", ["size": Format.bytes(group.redundantBytes)])
        }
        needsLayout = true
        needsDisplay = true
    }

    func syncCheck() {
        guard let member, let group, let model else { return }
        check.state = model.selected.contains(member.id) ? .on : .off
        check.isEnabled = model.canToggle(member, in: group)
    }

    @objc private func pressed(_ sender: NSButton) {
        guard let group, let model else { return }
        if let member {
            if sender === reveal { model.reveal(member) }
            else { model.toggle(member, in: group); syncCheck() }
        } else { model.toggleGroup(group) }
    }

    override func draw(_ dirtyRect: NSRect) {
        if member == nil { NSColor.quaternaryLabelColor.withAlphaComponent(0.08).setFill(); dirtyRect.fill() }
        super.draw(dirtyRect)
    }

    override func layout() {
        super.layout()
        let y = bounds.midY
        let last = max(0, bounds.width - (member == nil ? 15 : 48))
        let first: CGFloat = member == nil ? 36 : 53
        let width = min(detail.intrinsicContentSize.width + 3, last * 0.43)
        reveal.frame = NSRect(x: bounds.width - 39, y: y - 12, width: 27, height: 24)
        check.frame = NSRect(x: 28, y: y - 10, width: 21, height: 20)
        disclosure.frame = NSRect(x: 7, y: y - 13, width: 25, height: 26)
        path.frame = NSRect(x: first, y: y - 9, width: max(0, last - first - width - 10), height: 18)
        detail.frame = NSRect(x: last - width, y: y - 8, width: width, height: 16)
    }
}
