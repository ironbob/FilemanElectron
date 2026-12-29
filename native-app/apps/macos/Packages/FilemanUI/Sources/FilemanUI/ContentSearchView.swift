import AppKit
import FilemanCoreFFI
import SwiftUI

struct ContentSearchView: View {
    @Bindable var model: ContentSearchModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                Text(model.deviceName + "  ·  " + model.root.path)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(model.root.path)
                HStack {
                    TextField(L10n.t("grep.placeholder"), text: $model.query.pattern)
                        .focused($focused)
                    Toggle(L10n.t("native.grep.regex"), isOn: $model.query.isRegex)
                        .toggleStyle(.button).help(L10n.t("grep.regexTip"))
                    Toggle("Aa", isOn: $model.query.caseSensitive)
                        .toggleStyle(.button).help(L10n.t("grep.caseTip")).accessibilityLabel(L10n.t("grep.caseTip"))
                    Button(L10n.t("grep.search")) { model.start() }
                        .disabled(!model.canSearch).buttonStyle(.borderedProminent)
                        .help(L10n.t("native.grep.rerun"))
                    if model.running { Button(L10n.t("native.file.cancel")) { model.cancel() } }
                }
                HStack {
                    TextField(L10n.t("grep.includePlaceholder"), text: $model.query.include)
                    TextField(L10n.t("grep.excludePlaceholder"), text: $model.query.exclude)
                }
            }.textFieldStyle(.roundedBorder).onSubmit { model.start() }.padding(12)
            Divider()
            HStack {
                if model.running { ProgressView().controlSize(.small) }
                Text(status).lineLimit(2).help(status).monospacedDigit()
                Spacer()
                if let report = model.report, report.truncated {
                    Text(L10n.t("grep.status.truncated")).foregroundStyle(.orange)
                }
            }.padding(.horizontal, 12).padding(.vertical, 8)
            if let report = model.report, report.binary + report.oversized + report.skipped > 0 {
                Text(L10n.t("native.grep.skipped", ["binary": "\(report.binary)", "large": "\(report.oversized)",
                                                   "failed": "\(report.skipped)"]))
                    .foregroundStyle(.secondary).help(report.examples.joined(separator: "\n"))
                    .padding(.horizontal, 12).padding(.bottom, 8)
            }
            Divider()
            if model.count == 0 {
                ContentUnavailableView {
                    Label(status, systemImage: "text.magnifyingglass").lineLimit(5).textSelection(.enabled)
                }
            } else {
                HSplitView {
                    SearchResults(model: model, paths: model.paths, groups: model.groups, collapsed: model.collapsed, selected: model.selected).id(model.generation)
                        .frame(minWidth: 225, idealWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                    context.frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .themePanel().onAppear { focused = true }
    }

    private var status: String {
        if let error = model.message { return error }
        if model.running { return L10n.t("grep.status.searching", ["count": model.count.formatted()]) }
        if model.report != nil {
            return model.count == 0 ? L10n.t("grep.noMatches") : L10n.t("grep.status.done",
                ["fileCount": model.paths.count.formatted(), "matchCount": model.count.formatted()])
        }
        return L10n.t("grep.status.idle")
    }

    @ViewBuilder private var context: some View {
        if let hit = model.selected {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    VStack(alignment: .leading) {
                        Text((hit.path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle).help(hit.path)
                        Text(L10n.t("native.grep.location", ["line": "\(hit.line)", "column": "\(hit.column)"]))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L10n.t("preview.quickLook.openFullPreview")) { model.openHit(hit) }
                    if model.canEditHit {
                        Button(L10n.t("native.file.editText")) { model.editHit() }
                    }
                    Button { model.reveal() } label: {
                        Image(systemName: "folder")
                    }.help(L10n.t("native.dupes.go"))
                }.padding(10)
                Divider()
                if let preview = model.preview {
                    if let fullText = preview.fullText {
                        SourceReader(name: hit.path, input: .content(fullText), hit: hit, close: {
                            model.dismissPreview()
                            focused = true
                        }) {
                            SearchText(value: preview)
                        }.id("\(model.generation)-\(hit.path)-\(hit.line)-\(hit.column)")
                    } else {
                        SearchText(value: preview)
                    }
                } else {
                    Spacer()
                    if let error = model.previewError { Text(error).padding() }
                    else { ProgressView().frame(maxWidth: .infinity) }
                    Spacer()
                }
            }
        } else {
            Text(L10n.t("native.grep.preview")).foregroundStyle(.secondary)
        }
    }
}

private struct SearchText: NSViewRepresentable {
    @ObservedObject private var appearance = AppearanceManager.shared
    let value: SearchContext

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let text = scroll.documentView as! NSTextView
        text.identifier = .init("searchText")
        text.isEditable = false
        text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainerInset = NSSize(width: 8, height: 8)
        text.isAutomaticLinkDetectionEnabled = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView else { return }
        let theme = appearance.theme
        text.backgroundColor = theme.surface
        text.textColor = theme.themed ? theme.ink : .textColor
        text.selectedTextAttributes = [.backgroundColor: theme.themed ? theme.selection : NSColor.selectedTextBackgroundColor,
                                       .foregroundColor: theme.themed ? NSColor.white : NSColor.selectedTextColor]
        if text.string == value.text && text.selectedRange() == value.selection { return }
        if text.string != value.text { text.string = value.text }
        text.setSelectedRange(value.selection)
        text.scrollRangeToVisible(value.selection)
        text.centerSelectionInVisibleArea(nil)
    }
}

private struct SearchResults: NSViewRepresentable {
    @ObservedObject private var appearance = AppearanceManager.shared
    let model: ContentSearchModel
    let paths: [String]
    let groups: [String: [ContentHit]]
    let collapsed: Set<String>
    let selected: ContentHit?

    func makeCoordinator() -> Coordinator { Coordinator(model) }
    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.identifier = .init("searchResults")
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 25
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.addTableColumn(NSTableColumn(identifier: .init("text")))
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        table.target = context.coordinator
        table.action = #selector(Coordinator.choose(_:))
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        appearance.theme.styleTable(table)
        context.coordinator.bind(table, paths, groups, collapsed)
        if selected == nil, table.selectedRow >= 0 { table.deselectAll(nil) }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
        let model: ContentSearchModel
        var rows = [(path: String, hit: ContentHit?)]()
        var collapsed = Set<String>()
        var count = -1
        var generation: UUID?
        var updating = false

        init(_ model: ContentSearchModel) { self.model = model }

        func bind(_ table: NSTableView, _ paths: [String], _ groups: [String: [ContentHit]], _ hidden: Set<String>) {
            guard generation != model.generation || count != model.count || collapsed != hidden ||
                    rows.first?.path != paths.first else { return }
            collapsed = hidden
            updating = true
            defer { updating = false }
            let firstLoad = generation != model.generation
            if firstLoad { table.deselectAll(nil) }
            generation = model.generation
            count = model.count
            rows.removeAll(keepingCapacity: true)
            for path in paths {
                rows.append((path, nil))
                if hidden.contains(path) { continue }
                for hit in groups[path] ?? [] { rows.append((path, hit)) }
            }
            table.reloadData()
            if let hit = model.selected, let index = rows.firstIndex(where: { $0.hit == hit }) {
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                if firstLoad { table.scrollRowToVisible(index) }
            } else { table.deselectAll(nil) }
        }

        @objc private func toggleGroup(_ button: NSButton) {
            guard let path = button.toolTip else { return }
            if !model.collapsed.insert(path).inserted { model.collapsed.remove(path) }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { rows[row].hit != nil }
        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { rows[row].hit == nil }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView,
                  rows.indices.contains(table.selectedRow), let hit = rows[table.selectedRow].hit,
                  model.selected != hit else { return }
            model.show(hit)
        }

        @objc func choose(_ table: NSTableView) {
            let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
            guard rows.indices.contains(row), let hit = rows[row].hit else { return }
            if model.selected != hit || model.previewError != nil { model.show(hit) }
            model.openHit(hit)
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            ThemeRowView()
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let (path, hit) = rows[row]
            let id = NSUserInterfaceItemIdentifier(hit == nil ? "path" : "match")
            let label = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField ?? NSTextField(labelWithString: "")
            label.identifier = id
            label.toolTip = path
            if let hit {
                let prefix = "\(hit.line)   "
                let value = NSMutableAttributedString(string: prefix + hit.text,
                    attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)])
                let range = NSRange(location: prefix.utf16.count + hit.highlight.location, length: hit.highlight.length)
                value.addAttribute(.backgroundColor, value: NSColor.findHighlightColor, range: range)
                value.addAttribute(.foregroundColor, value: NSColor.black, range: range)
                label.attributedStringValue = value
                label.lineBreakMode = .byTruncatingTail
            } else {
                let base = model.root.path == "/" ? "/" : model.root.path + "/"
                let name = path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
                let button = NSButton(title: name + "   (" + String(model.groups[path]?.count ?? 0) + ")",
                                      target: self, action: #selector(toggleGroup(_:)))
                button.isBordered = false
                button.alignment = .left
                button.imagePosition = .imageLeading
                button.image = NSImage(systemSymbolName: collapsed.contains(path) ? "chevron.right" : "chevron.down",
                                       accessibilityDescription: nil)
                button.toolTip = path
                button.cell?.lineBreakMode = .byTruncatingMiddle
                button.font = .systemFont(ofSize: 12, weight: .semibold)
                return button
            }
            return label
        }
    }
}
