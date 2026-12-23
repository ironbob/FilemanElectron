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
final class SidebarCellView: NSTableCellView {
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let badgeField = NSTextField(labelWithString: "")
    private let statusDot = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = NSUserInterfaceItemIdentifier("SidebarCell")
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 13)
        titleField.textColor = .labelColor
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
            badgeField.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStatusDotColor()
    }

    private var dotColor: NSColor = .tertiaryLabelColor

    func configure(entry: SidebarEntry) {
        titleField.stringValue = entry.titleKey.map { L10n.t($0) } ?? entry.title ?? ""
        titleField.textColor = .labelColor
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
            return Symbol.image(symbol, pointSize: 14, description: entry.title)
        case .volume:
            return Symbol.image(entry.id == "loc.studio" ? "externaldrive" : "internaldrive", pointSize: 14)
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
            return Symbol.image(symbol, pointSize: 14)
        }
    }
}

@MainActor
final class SidebarGroupCellView: NSTableCellView {
    private let titleField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = NSUserInterfaceItemIdentifier("SidebarGroupCell")
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 11, weight: .semibold)
        titleField.textColor = .secondaryLabelColor
        titleField.lineBreakMode = .byTruncatingTail
        addSubview(titleField)
        self.textField = titleField
        NSLayoutConstraint.activate([
            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(title: String) {
        titleField.stringValue = title
        setAccessibilityLabel(title)
    }
}

@MainActor
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var onSelectEntry: ((SidebarEntry) -> Void)?

    private let scrollView = NSScrollView()
    private let outlineView = NSOutlineView()
    private var outlineColumn: NSTableColumn?
    private var groups: [SidebarNode] = []
    private var nodesByID: [String: SidebarNode] = [:]
    private var isProgrammaticSelection = false

    override func loadView() {
        let root = NSView()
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
        outlineView.style = .sourceList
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
        outlineView.setAccessibilityLabel(L10n.t("sidebar.locations"))

        scrollView.documentView = outlineView
        root.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            outlineView.widthAnchor.constraint(equalTo: scrollView.widthAnchor)
        ])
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
        cell.configure(entry: entry)
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isProgrammaticSelection else { return }
        let row = outlineView.selectedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? SidebarNode, let entry = node.entry else { return }
        onSelectEntry?(entry)
    }
}
