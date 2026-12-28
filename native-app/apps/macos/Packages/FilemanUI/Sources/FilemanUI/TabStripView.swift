import AppKit
import Foundation
import FilemanCoreFFI
import SwiftUI

struct TabDisplayItem: Equatable {
    let id: UUID
    let title: String
}

@MainActor
final class TabChipView: NSView {
    let tabID: UUID
    var isActive = false {
        didSet {
            setAccessibilityValue(isActive)
            refreshAppearance()
        }
    }
    weak var strip: TabStripView?
    private var down: NSPoint?
    var onClick: (() -> Void)?
    var onClose: (() -> Void)?
    var onCloseOthers: (() -> Void)?
    var onCloseRight: (() -> Void)?

    private let titleField = NSTextField(labelWithString: "")
    private let closeButton = NSButton(title: "", target: nil, action: nil)
    private var hovered = false
    private var trackingArea: NSTrackingArea?

    init(tabID: UUID, title: String) {
        self.tabID = tabID
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 12, weight: .medium)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleField.stringValue = title
        titleField.toolTip = title

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.isBordered = false
        closeButton.image = Symbol.image("xmark", pointSize: 8.5, weight: .semibold)
        closeButton.imagePosition = .imageOnly
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closePressed)
        closeButton.toolTip = L10n.t("common.close")
        closeButton.setAccessibilityLabel(L10n.t("native.tab.close", ["name": title]))

        addSubview(titleField)
        addSubview(closeButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 92),
            widthAnchor.constraint(lessThanOrEqualToConstant: 210),

            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleField.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -6),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 14),
            closeButton.heightAnchor.constraint(equalToConstant: 14)
        ])
        refreshAppearance()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAppearance),
                                               name: .filemanAppearanceDidChange, object: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { down = nil; strip?.workspace?.renameTab(tabID); return }
        down = event.locationInWindow
    }

    override func mouseUp(with event: NSEvent) {
        defer { down = nil }
        if down != nil, bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down, let strip else { return }
        let point = event.locationInWindow
        guard hypot(point.x - down.x, point.y - down.y) >= 4 else { return }
        self.down = nil
        strip.beginDrag(self, event: event)
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    @objc private func refreshAppearance() {
        titleField.font = .systemFont(ofSize: 12, weight: isActive ? .semibold : .regular)
        let theme = FilemanTheme.current
        titleField.textColor = isActive ? (theme.themed ? .white : .labelColor) : theme.secondary
        closeButton.contentTintColor = isActive && theme.themed ? .white : theme.secondary
        closeButton.isHidden = !isActive && !hovered
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let windowActive = window?.isKeyWindow ?? true
        let fill: NSColor?
        if isActive && FilemanTheme.current.themed {
            FilemanTheme.current.drawSelection(bounds, active: true)
            return
        }
        if isActive {
            fill = windowActive ? NSColor.controlAccentColor.withAlphaComponent(0.16) : NSColor.unemphasizedSelectedContentBackgroundColor
        } else if hovered {
            fill = NSColor.quaternaryLabelColor.withAlphaComponent(0.35)
        } else {
            fill = nil
        }
        if let fill {
            fill.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        if let workspace = strip?.workspace, let tab = workspace.tabs.first(where: { $0.id == tabID }) {
            let state = tab.activeState
            menu.addItem(withTitle: L10n.t(tab.pinned ? "tabs.menu.unpin" : "tabs.menu.pin"),
                         action: #selector(togglePin), keyEquivalent: "").target = self
            menu.addItem(withTitle: L10n.t("tabs.menu.copyPath"), action: #selector(copyLocation), keyEquivalent: "").target = self
            menu.addItem(withTitle: L10n.t("native.tabmenu.rename"), action: #selector(renameTab), keyEquivalent: "").target = self
            if tab.alias != nil {
                menu.addItem(withTitle: L10n.t("tabs.menu.resetAlias"), action: #selector(resetTab), keyEquivalent: "").target = self
            }
            menu.addItem(.separator())
            let history = NSMenu()
            for (stack, direction) in [(state.backStack, -1), (state.forwardStack, 1)] where !stack.isEmpty {
                if history.items.count > 0 { history.addItem(.separator()) }
                for (offset, location) in stack.reversed().prefix(20).enumerated() {
                    let item = NSMenuItem(title: (direction < 0 ? "← " : "→ ") + location.path,
                                          action: #selector(historyPressed(_:)), keyEquivalent: "")
                    item.tag = direction * (offset + 1)
                    item.target = self
                    history.addItem(item)
                }
            }
            if !history.items.isEmpty {
                menu.addItem(withTitle: L10n.t("native.tabmenu.history"), action: nil, keyEquivalent: "").submenu = history
            }
            if workspace.canCloseTab {
                menu.addItem(withTitle: L10n.t("native.tabmenu.detach"), action: #selector(detachPressed),
                             keyEquivalent: "").target = self
                menu.addItem(.separator())
            }
        }
        let close = NSMenuItem(title: L10n.t("tabs.menu.close"), action: #selector(closePressed), keyEquivalent: "")
        close.target = self
        menu.addItem(close)
        let others = NSMenuItem(title: L10n.t("native.tabmenu.closeOthers"), action: #selector(closeOthersPressed), keyEquivalent: "")
        others.target = self
        menu.addItem(others)
        let right = NSMenuItem(title: L10n.t("native.tabmenu.closeRight"), action: #selector(closeRightPressed), keyEquivalent: "")
        right.target = self
        menu.addItem(right)
        return menu
    }

    @objc private func togglePin() { strip?.workspace?.togglePin(tabID) }
    @objc private func renameTab() { strip?.workspace?.renameTab(tabID) }
    @objc private func resetTab() { strip?.workspace?.renameTab(tabID, reset: true) }
    @objc private func copyLocation() {
        guard let workspace = strip?.workspace, let tab = workspace.tabs.first(where: { $0.id == tabID }) else { return }
        workspace.clipboard.copyString(tab.tool?.root.path ?? tab.activeState.path)
    }

    @objc private func historyPressed(_ sender: NSMenuItem) {
        strip?.workspace?.jumpInHistory(tabID, steps: sender.tag)
    }

    @objc private func detachPressed() {
        strip?.workspace?.detachTab(tabID)
    }

    @objc private func closePressed() {
        onClose?()
    }

    @objc private func closeOthersPressed() {
        onCloseOthers?()
    }

    @objc private func closeRightPressed() {
        onCloseRight?()
    }
}

@MainActor
final class TabStripView: NSVisualEffectView, NSDraggingSource {
    static let visibilityChanged = Notification.Name("FilemanTabDragVisibility")
    private static let dragType = NSPasteboard.PasteboardType("com.fileman.workspace-tab")
    weak var workspace: WorkspaceViewController?
    private var draggedID: UUID?
    private let marker = NSView()

    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onAdd: (() -> Void)?
    var onCloseOthers: ((UUID) -> Void)?
    var onCloseRight: ((UUID) -> Void)?

    private let scroll = NSScrollView()
    private let stack = NSStackView()
    private var pendingReveal: UUID?
    private let history = NSButton()
    private let overview = NSButton()
    private var tabsPopup: NSPopover?
    private let addButton = NSButton(title: "", target: nil, action: nil)
    private let separator = NSView()
    private var chips: [TabChipView] = []
    private var currentTabs: [TabDisplayItem] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        NotificationCenter.default.addObserver(self, selector: #selector(updateStripTheme),
                                               name: .filemanAppearanceDidChange, object: nil)
        material = .headerView
        blendingMode = .withinWindow
        state = .followsWindowActiveState

        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        addSubview(scroll)
        stack.detachesHiddenViews = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        scroll.documentView = stack

        addButton.translatesAutoresizingMaskIntoConstraints = false
        addButton.isBordered = false
        addButton.image = Symbol.image("plus", pointSize: 11, weight: .medium)
        addButton.imagePosition = .imageOnly
        addButton.contentTintColor = .secondaryLabelColor
        addButton.target = self
        addButton.action = #selector(addPressed)
        addButton.toolTip = L10n.t("native.tab.new")
        addButton.setAccessibilityLabel(L10n.t("native.tab.new"))
        addSubview(addButton)
        for (button, image, key) in [(history, "clock.arrow.circlepath", "tabs.historyButton"),
                                     (overview, "square.on.square", "tabs.overviewButton")] {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.image = Symbol.image(image, pointSize: 12, weight: .medium)
            button.contentTintColor = .secondaryLabelColor
            button.target = self
            button.action = #selector(showTabs(_:))
            button.toolTip = L10n.t(key)
            button.setAccessibilityLabel(L10n.t(key))
            addSubview(button)
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
            button.heightAnchor.constraint(equalToConstant: 22).isActive = true
            button.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }

        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.wantsLayer = true
        addSubview(separator)
        marker.wantsLayer = true
        marker.isHidden = true
        addSubview(marker)
        registerForDraggedTypes([Self.dragType])

        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            scroll.centerYAnchor.constraint(equalTo: centerYAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 22),
            scroll.trailingAnchor.constraint(equalTo: addButton.leadingAnchor, constant: -4),
            addButton.trailingAnchor.constraint(equalTo: history.leadingAnchor, constant: -4),
            history.trailingAnchor.constraint(equalTo: overview.leadingAnchor, constant: -4),
            overview.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            addButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.widthAnchor.constraint(equalToConstant: 22),
            addButton.heightAnchor.constraint(equalToConstant: 22),

            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        separator.layer?.backgroundColor = NSColor.separatorColor.cgColor
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateStripTheme()
    }

    @objc private func updateStripTheme() {
        let theme = FilemanTheme.current
        for button in [history, overview, addButton] {
            button.contentTintColor = theme.themed ? theme.accent : .secondaryLabelColor
        }
        separator.layer?.backgroundColor = NSColor.separatorColor.cgColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let theme = FilemanTheme.current
        if theme.themed {
            theme.chrome.setFill()
            dirtyRect.fill()
        }
    }

    override func layout() {
        super.layout()
        let width = max(scroll.contentSize.width, ceil(stack.fittingSize.width))
        let size = NSSize(width: width, height: 22)
        if stack.frame.size != size { stack.setFrameSize(size) }
        stack.layoutSubtreeIfNeeded()
        if let id = pendingReveal, let chip = chips.first(where: { $0.tabID == id }), scroll.contentSize.width > 0 {
            pendingReveal = nil
            chip.scrollToVisible(chip.bounds)
        }
    }

    func configure(tabs: [TabDisplayItem], activeID: UUID) {
        if currentTabs == tabs && chips.contains(where: { $0.isActive && $0.tabID == activeID }) { return }
        pendingReveal = activeID
        needsLayout = true
        if currentTabs == tabs {
            for chip in chips { chip.isActive = chip.tabID == activeID }
            return
        }
        currentTabs = tabs
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        chips.removeAll()
        for tab in tabs {
            let chip = TabChipView(tabID: tab.id, title: tab.title)
            chip.strip = self
            chip.setAccessibilityRole(.radioButton)
            chip.setAccessibilityLabel(tab.title)
            chip.isActive = tab.id == activeID
            chip.onClick = { [weak self] in self?.onSelect?(tab.id) }
            chip.onClose = { [weak self] in self?.onClose?(tab.id) }
            chip.onCloseOthers = { [weak self] in self?.onCloseOthers?(tab.id) }
            chip.onCloseRight = { [weak self] in self?.onCloseRight?(tab.id) }
            stack.addArrangedSubview(chip)
            chips.append(chip)
        }
        addButton.toolTip = L10n.t("native.tab.new")
        needsLayout = true
    }

    @objc private func showTabs(_ sender: NSButton) {
        guard let workspace else { return }
        tabsPopup?.close()
        let popup = NSPopover()
        popup.behavior = .transient
        tabsPopup = popup
        let recent = sender === history
        var rows = [TabBrowser.Row]()
        if recent {
            let items = UserDefaults.standard.array(forKey: "fileman.recentLocations") as? [[String: String]] ?? []
            for item in items {
                guard let id = item["deviceId"], let path = item["path"],
                      let device = workspace.bootstrap.devices.first(where: { $0.id == id }) else { continue }
                let entry = SidebarEntry(id: "recent." + id + path, kind: .favorite, deviceId: id,
                                         path: path, deviceType: device.deviceType, deviceStatus: device.status,
                                         pairingStatus: device.pairingStatus)
                rows.append(.init(id: UUID(), title: (path as NSString).lastPathComponent,
                                  detail: device.name + " · " + path, icon: "folder", location: entry))
            }
        } else {
            rows = workspace.tabs.map { tab in
                let state = tab.activeState
                return .init(id: tab.id, title: tab.title,
                             detail: state.deviceName + " · " + (tab.tool?.root.path ?? state.path),
                             icon: tab.pinned ? "pin.fill" : (tab.tool == nil ? "folder" : "wrench"), location: nil)
            }
        }
        popup.contentViewController = NSHostingController(rootView: TabBrowser(
            rows: rows, recent: recent, active: workspace.activeTab.id, action: { [weak self, weak popup] action in
                popup?.close()
                switch action {
                case .add: self?.onAdd?()
                case .close(let id): self?.onClose?(id)
                case .open(let row):
                    if let entry = row.location { self?.workspace?.openSidebarEntry(entry) }
                    else { self?.onSelect?(row.id) }
                case .clear:
                    UserDefaults.standard.removeObject(forKey: "fileman.recentLocations")
                    NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
                }
            }))
        popup.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
    }

    func beginDrag(_ chip: TabChipView, event: NSEvent) {
        guard draggedID == nil, workspace?.canCloseTab == true,
              let bitmap = chip.bitmapImageRepForCachingDisplay(in: chip.bounds) else { return }
        chip.cacheDisplay(in: chip.bounds, to: bitmap)
        let image = NSImage(size: chip.bounds.size)
        image.addRepresentation(bitmap)
        let payload = NSPasteboardItem()
        payload.setString(chip.tabID.uuidString, forType: Self.dragType)
        let item = NSDraggingItem(pasteboardWriter: payload)
        item.setDraggingFrame(convert(chip.bounds, from: chip), contents: image)
        draggedID = chip.tabID
        NotificationCenter.default.post(name: Self.visibilityChanged, object: self)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        let id = draggedID
        draggedID = nil
        marker.isHidden = true
        NotificationCenter.default.post(name: Self.visibilityChanged, object: nil)
        // An Escape cancellation also reports no operation. Only detach on an actual release.
        if operation.isEmpty, let id, NSApp.currentEvent?.type == .leftMouseUp,
           !NSApp.orderedWindows.contains(where: { $0.isVisible && $0.frame.contains(point) }) {
            workspace?.detachTab(id, at: point)
        }
    }

    func insertionSlot(at x: CGFloat) -> Int {
        chips.firstIndex { x < convert($0.bounds, from: $0).midX } ?? chips.count
    }

    private func destination(_ sender: NSDraggingInfo) -> (WorkspaceViewController, UUID, Int)? {
        guard let source = sender.draggingSource as? TabStripView,
              let owner = source.workspace, let id = source.draggedID, owner.canCloseTab,
              owner.taskCenter === workspace?.taskCenter,
              owner.tabs.contains(where: { $0.id == id }) else { return nil }
        return (owner, id, insertionSlot(at: convert(sender.draggingLocation, from: nil).x))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard destination(sender) != nil, let last = chips.last else {
            marker.isHidden = true
            return []
        }
        let cursor = convert(sender.draggingLocation, from: nil).x
        let direction: CGFloat = cursor < scroll.frame.minX + 12 ? -1 : (cursor > scroll.frame.maxX - 12 ? 1 : 0)
        if direction != 0 {
            let offset = scroll.contentView.bounds.minX + direction * 12
            let limit = max(0, stack.bounds.width - scroll.contentSize.width)
            scroll.contentView.scroll(to: NSPoint(x: min(max(0, offset), limit), y: 0))
        }
        let slot = insertionSlot(at: cursor)
        let x = slot == chips.count ? convert(last.bounds, from: last).maxX + 2
                                    : convert(chips[slot].bounds, from: chips[slot]).minX - 2
        marker.layer?.backgroundColor = FilemanTheme.current.accent.cgColor
        marker.frame = NSRect(x: x - 1, y: 3, width: 2, height: bounds.height - 6)
        marker.isHidden = false
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { marker.isHidden = true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        marker.isHidden = true
        guard let (owner, id, slot) = destination(sender), let workspace else { return false }
        return workspace.receiveTab(id, from: owner, slot: slot)
    }

    @objc private func addPressed() {
        onAdd?()
    }
}

private struct TabBrowser: View {
    struct Row: Identifiable {
        let id: UUID
        let title: String
        let detail: String
        let icon: String
        let location: SidebarEntry?
    }
    enum Action { case add, close(UUID), open(Row), clear }
    let rows: [Row]
    let recent: Bool
    let active: UUID
    let action: (Action) -> Void
    @State private var query = ""
    @FocusState private var searching: Bool
    private var filtered: [Row] {
        rows.filter { query.isEmpty || $0.title.localizedStandardContains(query) || $0.detail.localizedStandardContains(query) }
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text(L10n.t(recent ? "tabs.history.title" : "tabs.overview.title", ["count": String(rows.count)])).font(.headline)
                Spacer()
                if recent {
                    Button(L10n.t("tabs.history.clear")) { action(.clear) }.disabled(rows.isEmpty)
                } else {
                    Button(L10n.t("tabs.newTab")) { action(.add) }
                }
            }
            TextField(L10n.t(recent ? "native.menu.search" : "tabs.overview.searchPlaceholder"), text: $query)
                .focused($searching).onSubmit { if let row = filtered.first { action(.open(row)) } }
            if filtered.isEmpty {
                Text(L10n.t(recent ? "tabs.history.empty" : "tabs.overview.noMatch"))
                    .foregroundStyle(.secondary).frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(filtered) { row in
                            HStack {
                                Button {
                                    action(.open(row))
                                } label: {
                                    HStack {
                                        Image(systemName: row.icon).frame(width: 18)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(row.title).lineLimit(1)
                                            Text(row.detail).font(.caption).foregroundStyle(.secondary)
                                                .lineLimit(1).truncationMode(.middle)
                                        }
                                        Spacer()
                                        if row.id == active { Image(systemName: "checkmark").foregroundStyle(Color(nsColor: FilemanTheme.current.accent)) }
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain).help(row.detail)
                                if !recent && rows.count > 1 {
                                    Button { action(.close(row.id)) } label: { Image(systemName: "xmark") }
                                        .buttonStyle(.borderless).help(L10n.t("tabs.menu.close"))
                                }
                            }.padding(7).background(row.id == active ? Color(nsColor: FilemanTheme.current.accent).opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
        }.padding(12).frame(width: 360, height: 355).onAppear { searching = true }
    }
}
