import AppKit
import FilemanCoreFFI
import Foundation

@MainActor
final class SidebarNode: NSObject {
    let id: String
    let isGroup: Bool
    let groupTitleKey: String?
    let entry: SidebarEntry?
    let children: [SidebarNode]

    init(groupID: String, titleKey: String, children: [SidebarNode]) {
        self.id = "group.\(groupID)"
        self.isGroup = true
        self.groupTitleKey = titleKey
        self.entry = nil
        self.children = children
        super.init()
    }

    init(entry: SidebarEntry) {
        self.id = entry.id
        self.isGroup = false
        self.groupTitleKey = nil
        self.entry = entry
        self.children = []
        super.init()
    }
}

@MainActor
final class SidebarCellView: NSTableCellView, NSTextFieldDelegate {
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let badgeField = NSTextField(labelWithString: "")
    private let statusDot = NSView()
    private let removeButton = NSButton()
    private var hoverArea: NSTrackingArea?
    private var onRemove: (() -> Void)?
    private var editor: NSTextField?
    private var onRename: ((String) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = NSUserInterfaceItemIdentifier("SidebarCell")
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 13)
        titleField.textColor = FilemanTheme.current.ink
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1

        badgeField.translatesAutoresizingMaskIntoConstraints = false
        badgeField.font = .systemFont(ofSize: 10.5, weight: .medium)
        badgeField.textColor = .secondaryLabelColor
        badgeField.alignment = .right
        badgeField.setContentHuggingPriority(.required, for: .horizontal)
        badgeField.setContentCompressionResistancePriority(.required, for: .horizontal)

        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3

        addSubview(iconView)
        addSubview(titleField)
        addSubview(badgeField)
        addSubview(statusDot)
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.isBordered = false
        removeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        removeButton.contentTintColor = .secondaryLabelColor
        removeButton.isHidden = true
        removeButton.target = self
        removeButton.action = #selector(removeFavorite)
        addSubview(removeButton)
        self.imageView = iconView
        self.textField = titleField

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),

            titleField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: badgeField.leadingAnchor, constant: -6),

            statusDot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            statusDot.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusDot.widthAnchor.constraint(equalToConstant: 6),
            statusDot.heightAnchor.constraint(equalToConstant: 6),

            badgeField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            badgeField.centerYAnchor.constraint(equalTo: centerYAnchor),
            removeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            removeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            removeButton.widthAnchor.constraint(equalToConstant: 18),
            removeButton.heightAnchor.constraint(equalToConstant: 18)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStatusDotColor()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { refreshTextColor() }
    }

    private func refreshTextColor() {
        let selected = backgroundStyle == .emphasized
        titleField.textColor = selected ? .alternateSelectedControlTextColor : FilemanTheme.current.ink
        badgeField.textColor = selected ? .alternateSelectedControlTextColor : FilemanTheme.current.secondary
    }

    private var dotColor: NSColor = .tertiaryLabelColor

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard onRemove != nil, editor == nil else { return }
        removeButton.isHidden = false
        statusDot.isHidden = true
    }

    override func mouseExited(with event: NSEvent) {
        removeButton.isHidden = true
        statusDot.isHidden = !showsStatus
    }

    @objc private func removeFavorite() { onRemove?() }

    func rename(_ name: String, save: @escaping (String) -> Void) {
        guard let window, editor == nil else { return }
        removeButton.isHidden = true
        let input = NSTextField(string: name)
        input.translatesAutoresizingMaskIntoConstraints = false
        input.font = titleField.font
        input.cell?.usesSingleLineMode = true
        input.cell?.isScrollable = true
        input.isAutomaticTextCompletionEnabled = false
        input.delegate = self
        input.setAccessibilityLabel(L10n.t("sidebar.menu.renameFavorite"))
        editor = input
        onRename = { value in if !value.isEmpty && value != name { save(value) } }
        addSubview(input)
        NSLayoutConstraint.activate([
            input.leadingAnchor.constraint(equalTo: titleField.leadingAnchor, constant: -3),
            input.centerYAnchor.constraint(equalTo: centerYAnchor),
            input.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2)
        ])
        titleField.isHidden = true
        if window.makeFirstResponder(input) { input.selectText(nil) }
        else { finishRename(save: false) }
    }

    private func finishRename(save: Bool) {
        guard let input = editor else { return }
        let callback = onRename
        editor = nil
        onRename = nil
        input.delegate = nil
        let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        input.removeFromSuperview()
        titleField.isHidden = false
        if save { callback?(name) }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === editor else { return }
        finishRename(save: true)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard control === editor, !textView.hasMarkedText() else { return false }
        if command == #selector(NSResponder.cancelOperation(_:)) {
            finishRename(save: false)
            return true
        }
        if command == #selector(NSResponder.insertNewline(_:)) {
            window?.makeFirstResponder(nil)
            return true
        }
        return false
    }

    private var showsStatus = false

    func configure(entry: SidebarEntry, remove: (() -> Void)? = nil) {
        finishRename(save: false)
        onRemove = remove
        removeButton.isHidden = true
        removeButton.toolTip = L10n.t("sidebar.menu.removeFromSidebar")
        removeButton.setAccessibilityLabel(L10n.t("sidebar.menu.removeFromSidebar"))
        showsStatus = entry.subtitleKey == nil && entry.deviceStatus != nil
        titleField.stringValue = entry.titleKey.map { L10n.t($0) } ?? entry.title ?? ""
        refreshTextColor()
        titleField.toolTip = entry.path
        iconView.image = Self.icon(for: entry)

        if let subtitleKey = entry.subtitleKey {
            badgeField.stringValue = L10n.t(subtitleKey)
            badgeField.isHidden = false
            statusDot.isHidden = true
        } else if let status = entry.deviceStatus {
            badgeField.isHidden = true
            statusDot.isHidden = false
            dotColor = Self.color(for: status)
            updateStatusDotColor()
        } else {
            badgeField.isHidden = true
            statusDot.isHidden = true
        }
        setAccessibilityLabel(titleField.stringValue)
        setAccessibilityHelp(entry.path)
    }

    private func updateStatusDotColor() {
        statusDot.layer?.backgroundColor = dotColor.cgColor
    }

    private static func color(for status: DeviceStatus) -> NSColor {
        switch status {
        case .connected: .systemGreen
        case .connecting: .systemOrange
        case .disconnected: .tertiaryLabelColor
        }
    }

    static func icon(for entry: SidebarEntry) -> NSImage? {
        switch entry.kind {
        case .tag(let tag):
            return Symbol.coloredImage("circle.fill", color: tag.nsColor, pointSize: 9)
        case .favorite:
            let symbol: String
            switch entry.id {
            case "fav.work": symbol = "folder"
            case "fav.personal": symbol = "person.crop.circle"
            case "fav.desktop": symbol = "desktopcomputer"
            case "fav.downloads": symbol = "arrow.down.circle"
            case "fav.documents": symbol = "doc.text"
            case "fav.pictures": symbol = "photo.on.rectangle"
            case "fav.movies": symbol = "film"
            case "fav.stress": symbol = "speedometer"
            default: symbol = "folder"
            }
            let kind: ThemeSymbol = switch symbol {
            case "person.crop.circle": .home
            case "desktopcomputer": .desktop
            case "arrow.down.circle": .download
            case "doc.text": .doc
            case "photo.on.rectangle": .image
            case "film": .film
            default: .folder
            }
            return ThemeAssets.shared.symbol(kind) ?? Symbol.image(symbol, pointSize: 14, description: entry.title)
        case .volume:
            return ThemeAssets.shared.symbol(.drive) ?? Symbol.image(entry.id == "loc.studio" ? "externaldrive" : "internaldrive", pointSize: 14)
        case .device:
            let symbol: String
            switch entry.deviceType ?? .local {
            case .local: symbol = "laptopcomputer"
            case .smb: symbol = "externaldrive.connected.to.line.below"
            case .ssh: symbol = "server.rack"
            case .webdav: symbol = "cloud"
            case .android: symbol = "smartphone"
            case .ohos: symbol = "smartphone"
            case .ios: symbol = "iphone"
            }
            let kind: ThemeSymbol = switch entry.deviceType ?? .local {
            case .webdav: .cloud
            case .android, .ohos, .ios: .phone
            case .local: .desktop
            default: .nas
            }
            return ThemeAssets.shared.symbol(kind) ?? Symbol.image(symbol, pointSize: 14)
        }
    }
}

@MainActor
final class SidebarGroupCellView: NSTableCellView {
    private let crest = NSImageView()
    private lazy var crestWidth = crest.widthAnchor.constraint(equalToConstant: 0)
    private let titleField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = NSUserInterfaceItemIdentifier("SidebarGroupCell")
        crest.translatesAutoresizingMaskIntoConstraints = false
        crest.imageScaling = .scaleProportionallyUpOrDown
        addSubview(crest)
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 11, weight: .semibold)
        titleField.textColor = .secondaryLabelColor
        titleField.lineBreakMode = .byTruncatingTail
        addSubview(titleField)
        self.textField = titleField
        NSLayoutConstraint.activate([
            crest.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            crest.centerYAnchor.constraint(equalTo: centerYAnchor),
            crest.heightAnchor.constraint(equalToConstant: 20), crestWidth,
            titleField.leadingAnchor.constraint(equalTo: crest.trailingAnchor, constant: 2),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(title: String) {
        crest.image = FilemanTheme.current.illustrated ? ThemeAssets.shared.symbol(.crest) : nil
        crestWidth.constant = crest.image == nil ? 0 : 24
        titleField.stringValue = title
        titleField.textColor = FilemanTheme.current.themed ? FilemanTheme.current.accent : .secondaryLabelColor
        setAccessibilityLabel(title)
    }
}

@MainActor
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    weak var workspace: WorkspaceViewController?
    var onSelectEntry: ((SidebarEntry) -> Void)?

    private let scrollView = NSScrollView()
    private let outlineView = NSOutlineView()
    private var outlineColumn: NSTableColumn?
    private var groups: [SidebarNode] = []
    private var nodesByID: [String: SidebarNode] = [:]
    private var isProgrammaticSelection = false

    override func loadView() {
        let root = ThemeSurface(.sidebar)
        root.wantsLayer = true
        view = root

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentView.drawsBackground = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("sidebar.column"))
        column.resizingMask = []
        column.width = 214
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineColumn = column
        outlineView.style = FilemanTheme.current.themed ? .fullWidth : .sourceList
        outlineView.headerView = nil
        outlineView.backgroundColor = .clear
        outlineView.rowHeight = 26
        outlineView.intercellSpacing = NSSize(width: 0, height: 2)
        outlineView.indentationPerLevel = 0
        outlineView.floatsGroupRows = false
        outlineView.allowsMultipleSelection = false
        outlineView.allowsEmptySelection = true
        outlineView.autosaveExpandedItems = false
        outlineView.columnAutoresizingStyle = .noColumnAutoresizing
        outlineView.selectionHighlightStyle = .regular
        outlineView.dataSource = self
        outlineView.delegate = self
        let menu = NSMenu()
        menu.delegate = self
        outlineView.menu = menu
        outlineView.registerForDraggedTypes(FileDrop.types)
        outlineView.setAccessibilityLabel(L10n.t("sidebar.locations"))

        scrollView.documentView = outlineView
        root.addSubview(scrollView)
        let bottom = scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        root.inset = bottom
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            bottom,
            outlineView.widthAnchor.constraint(equalTo: scrollView.widthAnchor)
        ])
    }

    func applyTheme() {
        let selected = outlineView.selectedRowIndexes
        isProgrammaticSelection = true
        defer { isProgrammaticSelection = false }
        outlineView.style = FilemanTheme.current.themed ? .fullWidth : .sourceList
        outlineView.backgroundColor = .clear
        outlineView.reloadData()
        outlineView.selectRowIndexes(selected, byExtendingSelection: false)
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        ThemeRowView()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard isViewLoaded else { return }
        let windowInset = view.window?.contentView?.safeAreaInsets.top ?? 0
        let toolbarInset: CGFloat = view.window?.toolbar != nil ? (view.window?.toolbarStyle == .unified ? 52 : 44) : 0
        let topInset = max(view.safeAreaInsets.top, windowInset, toolbarInset)
        if abs(scrollView.contentInsets.top - topInset) > 0.5 {
            scrollView.contentInsets = NSEdgeInsets(top: topInset, left: 0, bottom: 12, right: 0)
        } else if scrollView.contentInsets.bottom != 12 {
            scrollView.contentInsets = NSEdgeInsets(top: topInset, left: 0, bottom: 12, right: 0)
        }
        let desiredColumnWidth = max(140, scrollView.bounds.width - 32)
        if let outlineColumn, abs(outlineColumn.width - desiredColumnWidth) > 0.5 {
            outlineColumn.width = desiredColumnWidth
        }
    }

    func configure(sections: [SidebarSectionModel], selectedID: String? = nil) {
        loadViewIfNeeded()
        groups = sections.map { section in
            SidebarNode(
                groupID: section.id,
                titleKey: section.titleKey,
                children: section.entries.map { SidebarNode(entry: $0) }
            )
        }
        nodesByID = [:]
        for group in groups {
            for child in group.children {
                nodesByID[child.id] = child
            }
        }
        outlineView.reloadData()
        for group in groups {
            outlineView.expandItem(group)
        }
        if let selectedID {
            select(id: selectedID)
        }
    }

    func select(id: String) {
        guard let node = nodesByID[id] else { return }
        isProgrammaticSelection = true
        defer { isProgrammaticSelection = false }
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return }
        outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        outlineView.scrollRowToVisible(row)
    }

    func refreshLocalization() {
        outlineView.reloadData()
        for group in groups {
            outlineView.expandItem(group)
        }
    }

    private func dropEntry(_ item: Any?) -> SidebarEntry? {
        guard let node = item as? SidebarNode, nodesByID[node.id] === node,
              let entry = node.entry else { return nil }
        if case .tag = entry.kind { return nil }
        return entry
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo,
                     proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard let entry = dropEntry(item), let workspace else { return [] }
        let action = workspace.operation(for: FileDrop(info), deviceID: entry.deviceId, path: entry.path)
        if !action.isEmpty { outlineView.setDropItem(item, dropChildIndex: NSOutlineViewDropOnItemIndex) }
        return action
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo,
                     item: Any?, childIndex index: Int) -> Bool {
        guard let node = item as? SidebarNode, nodesByID[node.id] === node else { return false }
        return acceptDrop(FileDrop(info), on: node.id)
    }

    func acceptDrop(_ drop: FileDrop, on id: String) -> Bool {
        guard let entry = dropEntry(nodesByID[id]), let workspace else { return false }
        return workspace.accept(drop, deviceID: entry.deviceId, path: entry.path, selectIn: nil)
    }

    // MARK: - Data source

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        (item as? SidebarNode)?.isGroup ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        return !node.children.isEmpty
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? SidebarNode else { return groups.count }
        if node.isGroup { return node.children.count }
        return 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? SidebarNode else { return groups[index] }
        return node.children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        return !node.isGroup
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        if let node = item as? SidebarNode, node.isGroup { return 26 }
        return 26
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SidebarNode else { return nil }
        if node.isGroup {
            let identifier = NSUserInterfaceItemIdentifier("SidebarGroupCell")
            let cell = (outlineView.makeView(withIdentifier: identifier, owner: self) as? SidebarGroupCellView)
                ?? SidebarGroupCellView()
            cell.configure(title: node.groupTitleKey.map { L10n.t($0) } ?? "")
            return cell
        }
        guard let entry = node.entry else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("SidebarCell")
        let cell = (outlineView.makeView(withIdentifier: identifier, owner: self) as? SidebarCellView)
            ?? SidebarCellView()
        if entry.id.hasPrefix("pinned.") {
            cell.configure(entry: entry) { [weak self] in self?.removeFavorite(entry) }
        } else {
            cell.configure(entry: entry)
        }
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isProgrammaticSelection else { return }
        let row = outlineView.selectedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? SidebarNode, let entry = node.entry else { return }
        onSelectEntry?(entry)
    }
}

extension SidebarViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outlineView.clickedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? SidebarNode, let entry = node.entry,
              let workspace else { return }
        if !workspace.launchConfig.useMock, let live = workspace.core as? LiveFilemanCore {
            addActions(to: menu, node: node, entry: entry, workspace: workspace, live: live)
        }
        if !workspace.launchConfig.useMock, entry.kind == .volume, entry.path != "/" {
            let url = URL(fileURLWithPath: entry.path)
            if let values = try? url.resourceValues(forKeys: [.volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsLocalKey]),
               values.volumeIsEjectable == true || values.volumeIsRemovable == true || values.volumeIsLocal == false {
                let eject = menu.addItem(withTitle: L10n.t("native.file.eject"), action: #selector(ejectVolume(_:)), keyEquivalent: "")
                eject.target = self
                eject.representedObject = node
            }
        }
        if entry.id.hasPrefix("pinned.") {
            let remove = menu.addItem(withTitle: L10n.t("native.file.unpin"), action: #selector(unpin(_:)), keyEquivalent: "")
            remove.target = self
            remove.representedObject = node
        }
        if case .device = entry.kind, workspace.canCaptureScreen(entry.deviceId) {
            let shot = menu.addItem(withTitle: L10n.t("native.file.deviceScreenshot"),
                                    action: #selector(showDeviceScreen(_:)), keyEquivalent: "")
            shot.representedObject = node
            shot.target = self
        }
        if case .device = entry.kind, workspace.canShowDeviceLog(entry.deviceId) {
            let log = menu.addItem(withTitle: L10n.t("native.file.deviceLog"),
                                   action: #selector(showDeviceLog(_:)), keyEquivalent: "")
            log.representedObject = node
            log.target = self
        }
        guard workspace.canAnalyze(entry) else { return }
        let item = menu.addItem(withTitle: L10n.t("native.file.analyzeSpace"),
                                action: #selector(showSpace(_:)), keyEquivalent: "")
        item.representedObject = node
        item.target = self
    }

    @objc private func ejectVolume(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode, nodesByID[node.id] === node,
              let entry = node.entry, entry.kind == .volume, entry.path != "/" else { return }
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: URL(fileURLWithPath: entry.path))
            NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
        } catch { workspace?.showFailure(error) }
    }

    @objc private func unpin(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode, let entry = node.entry,
              entry.id.hasPrefix("pinned.") else { return }
        removeFavorite(entry)
    }

    private func removeFavorite(_ entry: SidebarEntry) {
        guard nodesByID[entry.id]?.entry?.path == entry.path, entry.id.hasPrefix("pinned.") else { return }
        workspace?.changeMetadata { try await $0.setFavorite(deviceID: entry.deviceId, path: entry.path, enabled: false) }
    }

    @objc private func showDeviceScreen(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode, let entry = node.entry else { return }
        workspace?.showDeviceScreen(entry.deviceId)
    }

    @objc private func showDeviceLog(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode, let entry = node.entry else { return }
        workspace?.showDeviceLog(entry.deviceId)
    }

    @objc private func showSpace(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode, let entry = node.entry,
              let workspace, workspace.canAnalyze(entry) else { return }
        workspace.analyzeSpace(.init(deviceID: entry.deviceId, path: entry.path),
                               deviceName: entry.titleKey.map { L10n.t($0) } ?? entry.title ?? entry.path)
    }
}

@MainActor
private final class SidebarAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

extension SidebarViewController {
    @objc private func performSidebarAction(_ sender: NSMenuItem) {
        (sender.representedObject as? SidebarAction)?.run()
    }

    private func addActions(to menu: NSMenu, node: SidebarNode, entry: SidebarEntry,
                            workspace: WorkspaceViewController, live: LiveFilemanCore) {
        func item(_ key: String, in parent: NSMenu? = nil, checked: Bool = false, enabled: Bool = true,
                  action: @escaping (WorkspaceViewController) -> Void) {
            let title = L10n.t(key.contains(".") ? key : "sidebar.menu." + key)
            let command = (parent ?? menu).addItem(withTitle: title, action: #selector(performSidebarAction(_:)),
                                                   keyEquivalent: key == "getInfo" ? "i" : "")
            command.state = checked ? .on : .off
            command.representedObject = SidebarAction { [weak self, weak workspace] in
                guard let self, let workspace, !workspace.isClosed, self.nodesByID[node.id] === node else { return }
                action(workspace)
            }
            command.target = self
            if !enabled { command.action = nil; command.isEnabled = false }
        }
        item("open") { $0.openSidebarEntry(entry) }
        if case .tag = entry.kind { return }
        let root = ToolFile(deviceID: entry.deviceId, path: entry.path)
        guard let device = workspace.bootstrap.devices.first(where: { $0.id == entry.deviceId }) else { return }
        item("openNewTab") { $0.openSidebarTab(entry, split: false) }
        if case .device = entry.kind {
            menu.addItem(.separator())
            if [.android, .ios, .ohos].contains(device.deviceType), device.config?.host != nil {
                item("native.devices.remember", checked: RememberedPhones.enabled(device)) { _ in
                    RememberedPhones.set(device, enabled: !RememberedPhones.enabled(device))
                }
            }
            item("native.sidebar.editDevice") { ws in
                if let window = ws.view.window { DeviceSheet.present(core: live, on: window, selected: device) }
            }
            if device.status == .connected {
                item("disconnect") { ws in
                    ws.changeMetadata { _ in try await RememberedPhones.disconnect(live, id: device.id) }
                }
            }
            if [.ssh, .smb, .webdav].contains(device.deviceType) {
                item("removeDevice") { ws in
                    guard let window = ws.view.window else { return }
                    let alert = NSAlert()
                    alert.messageText = L10n.t("sidebar.menu.removeDevice") + " · " + device.name
                    alert.addButton(withTitle: L10n.t("native.file.cancel"))
                    alert.addButton(withTitle: L10n.t("sidebar.menu.removeDevice")).hasDestructiveAction = true
                    alert.beginSheetModal(for: window) { [weak ws] result in
                        guard result == .alertSecondButtonReturn else { return }
                        ws?.changeMetadata { _ in try await RememberedPhones.disconnect(live, id: device.id, forget: true) }
                    }
                }
            }
            return
        }
        if !workspace.hasOverlay {
            item("openSplitTab") { $0.openSidebarTab(entry, split: true) }
            if !workspace.showingTool {
                item("openOppositePane") { $0.openSidebarOpposite(entry) }
            }
        }
        if entry.id.hasPrefix("pinned.") {
            menu.addItem(.separator())
            let group = workspace.bootstrap.sections.flatMap(\.entries).filter {
                $0.deviceId == entry.deviceId && $0.id.hasPrefix("pinned.")
            }
            item("renameFavorite") { [weak self] ws in
                guard let self else { return }
                let row = self.outlineView.row(forItem: node)
                guard row >= 0 else { return }
                self.outlineView.scrollRowToVisible(row)
                guard let cell = self.outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCellView else { return }
                let title = entry.title ?? (entry.path as NSString).lastPathComponent
                let prefix = device.name + " · "
                let value = device.deviceType != .local && title.hasPrefix(prefix) ? String(title.dropFirst(prefix.count)) : title
                cell.rename(value) { [weak ws] name in
                    ws?.changeMetadata { _ in try await live.editFavorite(entry, name: name) }
                }
            }
            item("moveUp", enabled: group.first?.id != entry.id) { ws in
                ws.changeMetadata { _ in try await live.editFavorite(entry, up: true) }
            }
            item("moveDown", enabled: group.last?.id != entry.id) { ws in
                ws.changeMetadata { _ in try await live.editFavorite(entry) }
            }
        }
        guard device.status == .connected else { return }
        menu.addItem(.separator())
        if workspace.canAnalyze(entry) {
            item("findDuplicates") { ws in
                let tool = DuplicateModel(core: live, root: root, deviceName: device.name, taskCenter: ws.taskCenter)
                ws.openTool(tool)
                tool.start()
            }
            if device.deviceType != .ios && device.capabilities.canGrepContent {
                item("searchInFolder") { $0.openTool(ContentSearchModel(core: live, root: root, deviceName: device.name)) }
            }
        }
        item("native.file.searchNames") { $0.openTool(NameSearch(core: live, root: root, hidden: $0.showHidden)) }
        if !workspace.hasOverlay && !workspace.showingTool && workspace.canAnalyze(entry) {
            let tab = workspace.activeTab
            let compare = NSMenu()
            for pane in [tab.left, tab.right] {
                let current = ToolFile(deviceID: pane.deviceId, path: pane.path)
                let available = (pane.side == .left || tab.rightPaneVisible) && !pane.isArchive &&
                    pane.loadError == nil && current != root
                let target = ComparisonSource(file: current, deviceName: pane.deviceName, type: pane.deviceType, kind: .dir)
                item(pane.side == .left ? "compareWithLeft" : "compareWithRight", in: compare, enabled: available) { ws in
                    ws.beginComparison(.init(file: root, deviceName: device.name, type: device.deviceType, kind: .dir), target)
                }
            }
            menu.addItem(withTitle: L10n.t("sidebar.menu.compareDir"), action: nil, keyEquivalent: "").submenu = compare
        }
        menu.addItem(.separator())
        let paths = NSMenu()
        item("fileList.menu.copyPathPosix", in: paths) { $0.clipboard.copyString(entry.path) }
        if device.deviceType == .local && !entry.path.contains("::") {
            item("revealInFinder") { $0.clipboard.revealInFinder(URL(fileURLWithPath: entry.path)) }
            item("openInTerminal") { $0.openTerminal(at: entry.path) }
            item("fileList.menu.copyPathUri", in: paths) {
                $0.clipboard.copyString(URL(fileURLWithPath: entry.path, isDirectory: false).absoluteString)
            }
        }
        item("fileList.menu.copyPathName", in: paths) { $0.clipboard.copyString((entry.path as NSString).lastPathComponent) }
        menu.addItem(withTitle: L10n.t("fileList.menu.copyPath"), action: nil, keyEquivalent: "").submenu = paths
        item("getInfo") { ws in
            Task {
                do {
                    let tool = try live.beginTool()
                    let found = try await tool.inspectForComparison(root)
                    let modified = (try? Date(found.modified, strategy: .iso8601)) ?? .distantPast
                    ws.showInfo(.init(name: found.name, path: root.path, kind: found.kind, size: found.size,
                                      modifiedTime: modified), device: root.deviceID)
                } catch { ws.showFailure(error) }
            }
        }
    }
}
