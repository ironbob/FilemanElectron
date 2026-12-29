import AppKit
import FilemanCoreFFI
import Foundation

struct QuickJumpCommand {
    let id: String
    let title: String
    let symbol: String
    var keywords: [String] = []
    let perform: @MainActor () -> Void

    static func ranked(_ commands: [Self], query: String) -> [Self] {
        var seen = Set<String>()
        let unique = commands.filter { seen.insert($0.id).inserted }
        guard !query.isEmpty else { return unique }
        return unique.compactMap { item -> (QuickJumpCommand, Int)? in
            let candidates = [item.title] + item.keywords + [item.id]
            guard let score = candidates.compactMap({ PaletteMatch.score(query, in: $0) }).max() else { return nil }
            return (item, score)
        }.sorted { $0.1 > $1.1 }.map { $0.0 }
    }
}

private struct QuickJumpRow: Identifiable {
    enum Content {
        case section(String)
        case command(QuickJumpCommand)
        case location(QuickJumpSuggestion)
    }

    let id: String
    let content: Content

    var isSection: Bool {
        if case .section = content { return true }
        return false
    }
}

@MainActor
private final class QuickJumpCellView: NSTableCellView {
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let subtitleField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = NSUserInterfaceItemIdentifier("QuickJumpCell")
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 13, weight: .medium)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleField.translatesAutoresizingMaskIntoConstraints = false
        subtitleField.font = .systemFont(ofSize: 11)
        subtitleField.textColor = .secondaryLabelColor
        subtitleField.alignment = .right
        subtitleField.lineBreakMode = .byTruncatingMiddle
        subtitleField.maximumNumberOfLines = 1
        subtitleField.setContentHuggingPriority(.required, for: .horizontal)
        subtitleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(iconView)
        addSubview(titleField)
        addSubview(subtitleField)
        self.imageView = iconView
        self.textField = titleField

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),

            titleField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 9),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: subtitleField.leadingAnchor, constant: -10),

            subtitleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            subtitleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            subtitleField.widthAnchor.constraint(lessThanOrEqualToConstant: 220)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColors() }
    }

    private func updateColors() {
        if backgroundStyle == .emphasized {
            titleField.textColor = .alternateSelectedControlTextColor
            subtitleField.textColor = .alternateSelectedControlTextColor
        } else {
            titleField.textColor = .labelColor
            subtitleField.textColor = .secondaryLabelColor
        }
    }

    func configure(symbol: String, title: String, subtitle: String) {
        iconView.image = Symbol.image(symbol, pointSize: 14, weight: .regular)
        titleField.stringValue = title
        subtitleField.stringValue = subtitle
        updateColors()
        setAccessibilityLabel(subtitle.isEmpty ? title : "\(title) — \(subtitle)")
    }
}

@MainActor
private final class QuickJumpGroupCellView: NSTableCellView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = NSUserInterfaceItemIdentifier("QuickJumpGroupCell")
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        self.textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(title: String) {
        label.stringValue = title
        setAccessibilityLabel(title)
    }
}

@MainActor
private final class QuickJumpListTableView: NSTableView {
    var onCancel: (() -> Void)?
    var onActivate: (() -> Void)?
    var onMoveSelection: ((Int) -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53:
            onCancel?()
        case 36, 76:
            onActivate?()
        case 125:
            onMoveSelection?(1)
        case 126:
            onMoveSelection?(-1)
        default:
            super.keyDown(with: event)
        }
    }
}

@MainActor
private final class QuickJumpPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var dismiss: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if (mods == .command && (key == "p" || key == "k")) || (mods == [.command, .shift] && key == "p") {
            dismiss?()
            return true
        }
        if mods == .command, let key, ["t", "w", "1", "2", "3", "4", "5", "6", "7", "8", "9"].contains(key) {
            return true
        }
        if mods == [.command, .shift], let key, ["t", "[", "]", "{", "}"].contains(key) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class QuickJumpContentController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSWindowDelegate {
    let core: FilemanCoreClient
    var commands: [QuickJumpCommand] = []
    var deviceID = "local"
    private let issueLabel = NSTextField(labelWithString: "")
    private var validation: Task<Void, Never>?
    var onNavigate: ((QuickJumpSuggestion) -> Void)?
    var onCancel: (() -> Void)?

    private let glassView = NSGlassEffectView()
    private let contentView = NSView()
    let searchField = NSSearchField()
    private let separator = NSBox()
    private let scrollView = NSScrollView()
    private let tableView = QuickJumpListTableView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private var rows: [QuickJumpRow] = []
    private var suggestions: [QuickJumpSuggestion] = []
    private var searchTask: Task<Void, Never>?
    private var panel: QuickJumpPanel?

    init(core: FilemanCoreClient) {
        self.core = core
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        searchTask?.cancel()
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 372))
        root.wantsLayer = true
        view = root

        glassView.translatesAutoresizingMaskIntoConstraints = true
        glassView.autoresizingMask = [.width, .height]
        glassView.frame = root.bounds
        glassView.style = .regular
        glassView.cornerRadius = FilemanTheme.current.themed ? FilemanTheme.current.radius * 2 : 18
        glassView.tintColor = FilemanTheme.current.themed ? FilemanTheme.current.accent.withAlphaComponent(0.09) : nil
        root.addSubview(glassView)

        contentView.translatesAutoresizingMaskIntoConstraints = true
        contentView.autoresizingMask = [.width, .height]
        contentView.frame = root.bounds
        glassView.contentView = contentView

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = L10n.t("native.quickJump.placeholder")
        searchField.font = .systemFont(ofSize: 14)
        searchField.controlSize = .large
        searchField.bezelStyle = .roundedBezel
        searchField.focusRingType = .none
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.setAccessibilityLabel(L10n.t("native.quickJump.placeholder"))

        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.boxType = .separator

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.scrollerStyle = .overlay

        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.rowHeight = 38
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.selectionHighlightStyle = .regular
        tableView.allowsEmptySelection = false
        tableView.allowsMultipleSelection = false
        tableView.style = .fullWidth
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("quickjump"))
        column.resizingMask = .autoresizingMask
        column.width = 520
        tableView.addTableColumn(column)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(activateClicked)
        tableView.onCancel = { [weak self] in self?.onCancel?() }
        tableView.onActivate = { [weak self] in self?.activateSelected() }
        tableView.onMoveSelection = { [weak self] delta in self?.moveSelection(delta: delta) }
        scrollView.documentView = tableView

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.stringValue = L10n.t("native.quickJump.empty")
        emptyLabel.isHidden = true

        contentView.addSubview(searchField)
        contentView.addSubview(separator)
        contentView.addSubview(scrollView)
        contentView.addSubview(emptyLabel)
        issueLabel.translatesAutoresizingMaskIntoConstraints = false
        issueLabel.lineBreakMode = .byTruncatingMiddle
        issueLabel.textColor = .systemRed
        issueLabel.font = .systemFont(ofSize: 12)
        contentView.addSubview(issueLabel)

        let pad: CGFloat = 14
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: pad),
            searchField.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -pad),
            searchField.heightAnchor.constraint(equalToConstant: 34),

            separator.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            separator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 6),
            scrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: issueLabel.topAnchor, constant: -4),
            issueLabel.leadingAnchor.constraint(equalTo: searchField.leadingAnchor),
            issueLabel.trailingAnchor.constraint(equalTo: searchField.trailingAnchor),
            issueLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),

            emptyLabel.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor)
        ])
    }

    func show(relativeTo parentWindow: NSWindow?) {
        loadViewIfNeeded()
        let width: CGFloat = 560
        let height: CGFloat = 372
        let frame: NSRect
        if let parent = parentWindow {
            let parentFrame = parent.frame
            let originX = parentFrame.midX - width / 2
            let originY = parentFrame.maxY - height - 124
            frame = NSRect(x: originX, y: originY, width: width, height: height)
        } else if let screen = NSScreen.main {
            frame = NSRect(
                x: screen.frame.midX - width / 2,
                y: screen.frame.midY - height / 2 + 120,
                width: width,
                height: height
            )
        } else {
            frame = NSRect(x: 200, y: 200, width: width, height: height)
        }

        let panel = QuickJumpPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = LaunchConfiguration.current.readyFile == nil
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.transient, .moveToActiveSpace]
        panel.contentViewController = self
        panel.delegate = self
        panel.dismiss = { [weak self] in self?.onCancel?() }
        self.panel = panel

        searchField.stringValue = ""
        refreshResults(query: "")
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
        if let editor = searchField.currentEditor() {
            editor.selectedRange = NSRange(location: 0, length: 0)
        }
    }

    func close() {
        searchTask?.cancel()
        validation?.cancel()
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel?.contentViewController = nil
        panel = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        if LaunchConfiguration.current.readyFile != nil { return }
        onCancel?()
    }

    var selectedID: String? {
        let index = tableView.selectedRow
        return rows.indices.contains(index) ? rows[index].id : nil
    }

    func refreshResults(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchedCommands = QuickJumpCommand.ranked(commands, query: trimmed)
        searchTask?.cancel()
        resetValidation()
        let absolute = trimmed.hasPrefix("/") || (deviceID == "local" && trimmed.hasPrefix("~"))
        var path = trimmed
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        let direct: [QuickJumpSuggestion] = absolute && !path.contains("::")
            ? [.init(id: "direct", kind: .folder, title: path, subtitle: L10n.t("palette.directGo"),
                     deviceId: deviceID, path: path)] : []
        if let live = core as? LiveFilemanCore {
            let saved = live.savedJumpSuggestions(query: "")
            let history = UserDefaults.standard.array(forKey: "fileman.recentLocations") as? [[String: String]] ?? []
            var seen = Set<String>()
            let recent = history.compactMap { place -> QuickJumpSuggestion? in
                guard let item = saved.first(where: { $0.deviceId == place["deviceId"] && $0.path == place["path"] }),
                      seen.insert(item.id).inserted else { return nil }
                let name = (item.path as NSString).lastPathComponent
                let detail = item.subtitle ?? item.path
                guard trimmed.isEmpty || name.localizedCaseInsensitiveContains(trimmed) ||
                        detail.localizedCaseInsensitiveContains(trimmed) else { return nil }
                return item
            }
            let extras = live.savedJumpSuggestions(query: trimmed).filter { $0.kind == .favorite && !seen.contains($0.id) }
            suggestions = direct + recent + extras
            rebuildRows(commands: matchedCommands)
            return
        }
        suggestions = direct
        rebuildRows(commands: matchedCommands)
        searchTask = Task { @MainActor [weak self, core] in
            let fetched = await core.quickJumpSuggestions(query: trimmed)
            guard !Task.isCancelled, let self else { return }
            self.suggestions = direct + fetched.filter { direct.isEmpty || $0.kind != .folder }
            self.rebuildRows(commands: matchedCommands)
        }
    }

    private func resetValidation() {
        validation?.cancel()
        validation = nil
        issueLabel.stringValue = ""
    }

    private func rebuildRows(commands: [QuickJumpCommand]) {
        var newRows: [QuickJumpRow] = []
        if !suggestions.isEmpty {
            newRows.append(QuickJumpRow(id: "section.places", content: .section(L10n.t("native.quickJump.places"))))
            newRows.append(contentsOf: suggestions.map { QuickJumpRow(id: "place.\($0.id)", content: .location($0)) })
        }
        if !commands.isEmpty {
            newRows.append(QuickJumpRow(id: "section.commands", content: .section(L10n.t("native.quickJump.commands"))))
            newRows.append(contentsOf: commands.map { QuickJumpRow(id: "command.\($0.id)", content: .command($0)) })
        }
        rows = newRows
        tableView.reloadData()
        emptyLabel.isHidden = !rows.isEmpty
        selectFirstSelectable()
    }

    private func selectFirstSelectable() {
        for (index, row) in rows.enumerated() where !row.isSection {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            tableView.scrollRowToVisible(index)
            return
        }
        tableView.deselectAll(nil)
    }

    private func moveSelection(delta: Int) {
        guard !rows.isEmpty else { return }
        var index = tableView.selectedRow
        if index < 0 { index = delta > 0 ? -1 : rows.count }
        resetValidation()
        for _ in rows.indices {
            index = (index + delta + rows.count) % rows.count
            if !rows[index].isSection {
                tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                tableView.scrollRowToVisible(index)
                return
            }
        }
    }

    @objc private func activateClicked() {
        let index = tableView.clickedRow
        guard rows.indices.contains(index), !rows[index].isSection else { return }
        tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        activateSelected()
    }

    @objc private func activateSelected() {
        let row = tableView.selectedRow
        guard rows.indices.contains(row) else { return }
        let selected = rows[row]
        switch selected.content {
        case .section:
            return
        case .command(let command):
            onCancel?()
            DispatchQueue.main.async {
                command.perform()
            }
        case .location(let suggestion):
            guard suggestion.id == "direct" else { navigate(suggestion); return }
            guard validation == nil else { return }
            validation = Task { [weak self, core] in
                do {
                    var target = suggestion
                    target.path = try await FolderDestination.resolve(suggestion.path, deviceID: suggestion.deviceId, core: core)
                    target.title = nil
                    guard !Task.isCancelled, let self, self.selectedID == selected.id else { return }
                    self.navigate(target)
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    self.validation = nil
                    self.issueLabel.stringValue = error.localizedDescription
                    self.searchField.selectText(nil)
                }
            }
        }
    }

    private func navigate(_ suggestion: QuickJumpSuggestion) {
        let action = onNavigate
        onCancel?()
        DispatchQueue.main.async { action?(suggestion) }
    }

    // MARK: - Search field delegate

    func controlTextDidChange(_ obj: Notification) {
        refreshResults(query: searchField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            moveSelection(delta: 1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            moveSelection(delta: -1)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            activateSelected()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onCancel?()
            return true
        }
        return false
    }

    // MARK: - Table data source / delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        rows.indices.contains(row) && rows[row].isSection
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        rows.indices.contains(row) && rows[row].isSection ? 26 : 38
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        rows.indices.contains(row) && !rows[row].isSection
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row].content {
        case .section(let title):
            let identifier = NSUserInterfaceItemIdentifier("QuickJumpGroupCell")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? QuickJumpGroupCellView)
                ?? QuickJumpGroupCellView()
            cell.configure(title: title)
            return cell
        case .command(let command):
            let identifier = NSUserInterfaceItemIdentifier("QuickJumpCell")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? QuickJumpCellView)
                ?? QuickJumpCellView()
            cell.configure(symbol: command.symbol, title: command.title, subtitle: "")
            return cell
        case .location(let suggestion):
            let identifier = NSUserInterfaceItemIdentifier("QuickJumpCell")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? QuickJumpCellView)
                ?? QuickJumpCellView()
            let title = suggestion.titleKey.map { L10n.t($0) } ?? suggestion.title ?? ""
            let symbol: String
            switch suggestion.kind {
            case .favorite: symbol = "star"
            case .recent: symbol = "clock.arrow.circlepath"
            case .folder: symbol = "folder"
            }
            cell.configure(symbol: symbol, title: title, subtitle: suggestion.subtitle ?? suggestion.path)
            return cell
        }
    }
}

@MainActor
final class QuickJumpController: NSWindowController {
    private let contentController: QuickJumpContentController
    private let parentWindow: NSWindow?
    private var onClose: (() -> Void)?

    init(
        core: FilemanCoreClient,
        parentWindow: NSWindow?,
        commands: [QuickJumpCommand],
        deviceID: String = "local",
        onNavigate: @escaping (QuickJumpSuggestion) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.parentWindow = parentWindow
        self.contentController = QuickJumpContentController(core: core)
        self.onClose = onClose
        super.init(window: nil)
        contentController.deviceID = deviceID
        contentController.commands = commands
        contentController.onNavigate = onNavigate
        contentController.onCancel = { [weak self] in
            self?.closePanel()
            self?.onClose?()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show() {
        contentController.show(relativeTo: parentWindow)
    }

    func closePanel() {
        contentController.close()
    }
}
