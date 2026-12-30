import AppKit
import Foundation
import FilemanCoreFFI
import SwiftUI

struct TabDisplayItem: Equatable {
    let id: UUID
    let title: String
    var pair: FolderPair?
}

@MainActor
final class TabChipView: NSView, NSMenuItemValidation, NSTextFieldDelegate {
    let tabID: UUID
    var isActive = false {
        didSet {
            if oldValue != isActive { BrowserMotion.fade(self, duration: 0.15) }
            setAccessibilityValue(isActive)
            refreshAppearance()
        }
    }
    weak var strip: TabStripView?
    private var down: NSPoint?
    private var editor: NSTextField?
    var onClick: (() -> Void)?
    var onClose: (() -> Void)?
    var onCloseOthers: (() -> Void)?
    var onCloseRight: (() -> Void)?

    private let titleField = NSTextField(labelWithString: "")
    private let closeButton = StripButton(title: "", target: nil, action: nil)
    private var hovered = false
    var pair: FolderPair?

    override func layout() {
        super.layout()
        updatePairLabel()
    }

    private func updatePairLabel() {
        guard let pair, titleField.frame.width > 0 else { return }
        let label = pair.label(width: titleField.frame.width, active: isActive,
                               prefix: strip?.workspace?.tabs.first(where: { $0.id == tabID })?.pinned == true ? "◆ " : "")
        if !titleField.attributedStringValue.isEqual(to: label) { titleField.attributedStringValue = label }
    }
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
            heightAnchor.constraint(equalToConstant: UITuning.tabHeight),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 92),
            widthAnchor.constraint(lessThanOrEqualToConstant: 210),

            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleField.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -2),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22)
        ])
        refreshAppearance()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAppearance),
                                               name: .filemanAppearanceDidChange, object: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(_ tab: TabDisplayItem, active: Bool) {
        guard titleField.toolTip != tab.title || pair != tab.pair || isActive != active else { return }
        pair = tab.pair
        titleField.stringValue = tab.title
        titleField.toolTip = tab.title
        setAccessibilityLabel(tab.title)
        closeButton.setAccessibilityLabel(L10n.t("native.tab.close", ["name": tab.title]))
        isActive = active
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
        BrowserMotion.fade(self, duration: 0.09)
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            down = nil
            renameTab()
            return
        }
        BrowserMotion.animate(self, property: "opacity", from: 0.68, to: 1, duration: 0.08)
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
        titleField.font = .systemFont(ofSize: 13, weight: isActive ? .semibold : .regular)
        let theme = FilemanTheme.current
        titleField.textColor = isActive ? theme.ink : theme.secondary
        closeButton.contentTintColor = theme.secondary
        updatePairLabel()
        let tab = strip?.workspace?.tabs.first { $0.id == tabID }
        closeButton.isHidden = editor != nil || (!isActive && !hovered) || tab?.pinned == true ||
            (strip?.workspace?.canCloseTab != true && tab?.tool == nil)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let theme = FilemanTheme.current
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 1.5),
                                 xRadius: theme.radius + 2, yRadius: theme.radius + 2)
        if isActive {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 2
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.shadowColor = .black.withAlphaComponent(0.14)
            shadow.set()
            (theme.surface.blended(withFraction: 0.08, of: theme.accent) ?? theme.surface).setFill()
            shape.fill()
            NSGraphicsContext.restoreGraphicsState()
            theme.secondary.withAlphaComponent(0.2).setStroke()
            shape.stroke()
        } else if hovered {
            theme.ink.withAlphaComponent(0.065).setFill()
            shape.fill()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        if let workspace = strip?.workspace, let tab = workspace.tabs.first(where: { $0.id == tabID }) {
            let state = tab.activeState
            menu.addItem(withTitle: L10n.t(tab.pinned ? "tabs.menu.unpin" : "tabs.menu.pin"),
                         action: #selector(togglePin), keyEquivalent: "").target = self
            menu.addItem(withTitle: L10n.t("tabs.menu.copyPath"), action: #selector(copyLocation), keyEquivalent: "").target = self
            if tab.tool == nil {
                menu.addItem(withTitle: L10n.t("native.tabmenu.copyWindow"),
                             action: #selector(copyWindow), keyEquivalent: "").target = self
            }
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

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let workspace = strip?.workspace, let index = workspace.tabs.firstIndex(where: { $0.id == tabID }) else { return false }
        let tabs = workspace.tabs
        switch item.action {
        case #selector(renameTab): return !tabs[index].pinned
        case #selector(closePressed): return tabs.count > 1 || tabs[index].tool != nil
        case #selector(closeOthersPressed): return tabs.contains { $0.id != tabID && !$0.pinned }
        case #selector(closeRightPressed): return tabs.dropFirst(index + 1).contains { !$0.pinned }
        default: return true
        }
    }

    @objc private func togglePin() { strip?.workspace?.togglePin(tabID) }
    @objc private func renameTab() {
        guard editor == nil, let window, let tab = strip?.workspace?.tabs.first(where: { $0.id == tabID }),
              !tab.pinned else { return }
        let input = NSTextField(string: tab.title)
        input.translatesAutoresizingMaskIntoConstraints = false
        input.delegate = self
        input.font = titleField.font
        input.controlSize = .small
        input.cell?.usesSingleLineMode = true
        input.cell?.isScrollable = true
        input.isAutomaticTextCompletionEnabled = false
        editor = input
        titleField.isHidden = true
        refreshAppearance()
        addSubview(input)
        NSLayoutConstraint.activate([
            input.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            input.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            input.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        window.makeFirstResponder(input)
        input.selectText(nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === editor, !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)): endRename(save: false)
        case #selector(NSResponder.insertNewline(_:)): endRename(save: true)
        default: return false
        }
        strip?.workspace?.focusActivePaneNow()
        return true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        endRename(save: true)
    }

    private func endRename(save: Bool) {
        guard let editor else { return }
        let title = (editor.currentEditor()?.string ?? editor.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
        self.editor = nil
        editor.delegate = nil
        editor.removeFromSuperview()
        titleField.isHidden = false
        refreshAppearance()
        if save, !title.isEmpty { strip?.workspace?.setTabAlias(tabID, value: title) }
    }

    @objc private func resetTab() { strip?.workspace?.setTabAlias(tabID, value: nil) }
    @objc private func copyLocation() {
        guard let workspace = strip?.workspace, let tab = workspace.tabs.first(where: { $0.id == tabID }) else { return }
        workspace.clipboard.copyString(tab.tool?.root.path ?? tab.activeState.path)
    }

    @objc private func historyPressed(_ sender: NSMenuItem) {
        strip?.workspace?.jumpInHistory(tabID, steps: sender.tag)
    }

    @objc private func copyWindow() {
        strip?.workspace?.openTabInNewWindow(tabID)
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
    private static let dragType = NSPasteboard.PasteboardType("com.fileman.workspace-tab")
    weak var workspace: WorkspaceViewController?
    private var draggedID: UUID?
    private let marker = NSView()

    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onAdd: (() -> Void)?
    var onCloseOthers: ((UUID) -> Void)?
    var onCloseRight: ((UUID) -> Void)?

    override var mouseDownCanMoveWindow: Bool { true }
    private let scroll = NSScrollView()
    private let stack = NSStackView()
    private let previous = StripButton()
    private let nextPage = StripButton()
    private var tabStride: CGFloat = 0
    private var pendingReveal = false
    private var previousPositions: [UUID: CGFloat] = [:]
    private let history = StripButton()
    private let overview = StripButton()
    private var tabsPopup: NSPopover?
    private weak var tabsAnchor: NSButton?
    private let addButton = StripButton(title: "", target: nil, action: nil)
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

        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        addSubview(scroll)
        stack.detachesHiddenViews = false
        stack.orientation = .horizontal
        stack.distribution = .fillEqually
        stack.alignment = .centerY
        stack.spacing = 4
        scroll.documentView = stack
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(updatePagingButtons),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(snapToTab),
                                               name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        for (button, symbol, key) in [(previous, "chevron.left", "native.menu.previousTab"),
                                      (nextPage, "chevron.right", "native.menu.nextTab")] {
            button.isBordered = false
            button.image = Symbol.image(symbol, pointSize: 11, weight: .medium)
            button.imagePosition = .imageOnly
            button.toolTip = L10n.t(key)
            button.setAccessibilityLabel(L10n.t(key))
            button.target = self
            button.action = #selector(pageTabs(_:))
            addSubview(button)
        }

        addButton.identifier = .init("newPathTab")
        addButton.isBordered = false
        addButton.image = Symbol.image("plus", pointSize: 16, weight: .medium)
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
            button.heightAnchor.constraint(equalToConstant: UITuning.tabHeight).isActive = true
            button.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }

        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.wantsLayer = true
        addSubview(separator)
        marker.wantsLayer = true
        marker.isHidden = true
        addSubview(marker)
        registerForDraggedTypes([Self.dragType] + FileDrop.types)

        NSLayoutConstraint.activate([
            history.trailingAnchor.constraint(equalTo: overview.leadingAnchor, constant: -4),
            overview.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),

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
        for button in [history, overview, addButton, previous, nextPage] {
            button.contentTintColor = theme.secondary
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
        let available = history.frame.minX - UITuning.tabHeight - 18
        guard available > 0, !chips.isEmpty else { return }
        let spacing = stack.spacing
        let count = CGFloat(chips.count)
        let minimumStride: CGFloat = 136 + spacing
        let overflow = count * minimumStride - spacing > available
        let buttonWidth: CGFloat = overflow ? 24 : 0
        let width = max(0, available - 2 * buttonWidth)
        let visible = max(1, min(count, floor((width + spacing) / minimumStride)))
        let stride = min(210 + spacing, floor((width + spacing) / visible))
        let viewport = visible * stride - spacing
        let resized = stride != tabStride || scroll.frame.width != viewport
        tabStride = stride
        let height = UITuning.tabHeight
        let y = bounds.midY - height / 2
        previous.isHidden = !overflow
        nextPage.isHidden = !overflow
        previous.frame = NSRect(x: 10, y: y, width: buttonWidth, height: height)
        scroll.frame = NSRect(x: previous.frame.maxX, y: y, width: viewport, height: height)
        nextPage.frame = NSRect(x: scroll.frame.maxX, y: y, width: buttonWidth, height: height)
        addButton.frame = NSRect(x: nextPage.frame.maxX + 4, y: y, width: height, height: height)
        let size = NSSize(width: count * stride - spacing, height: height)
        if stack.frame.size != size { stack.setFrameSize(size) }
        stack.layoutSubtreeIfNeeded()
        if resized || pendingReveal {
            let active = chips.first(where: { $0.isActive })
            pendingReveal = false
            if let active { active.scrollToVisible(active.bounds) }
            snapToTab()
        }
        animateTabLayout()
        updatePagingButtons()
    }

    private func animateTabLayout() {
        guard !previousPositions.isEmpty else { return }
        defer { previousPositions.removeAll() }
        for chip in chips where !chip.visibleRect.isEmpty {
            if let previous = previousPositions[chip.tabID] {
                BrowserMotion.animate(chip, property: "transform.translation.x", from: previous - chip.frame.minX,
                                      to: 0, duration: 0.15)
            } else {
                BrowserMotion.animate(chip, property: "opacity", from: 0, to: 1, duration: 0.18)
                BrowserMotion.animate(chip, property: "transform.scale.x", from: 0.82, to: 1, duration: 0.18)
            }
        }
    }

    @objc private func updatePagingButtons() {
        let viewport = scroll.contentView.bounds
        previous.isEnabled = viewport.minX > 0.5
        nextPage.isEnabled = viewport.maxX < stack.bounds.width - 0.5
    }

    @objc private func pageTabs(_ sender: NSButton) {
        scrollByTabs(sender === previous ? -1 : 1)
    }

    @objc private func snapToTab() { scrollByTabs(0) }

    private func scrollByTabs(_ delta: CGFloat) {
        guard tabStride > 0 else { return }
        let start = (scroll.contentView.bounds.minX / tabStride).rounded()
        let limit = max(0, stack.bounds.width - scroll.contentSize.width)
        let offset = min(limit, max(0, (start + delta) * tabStride))
        scroll.contentView.scroll(to: NSPoint(x: offset, y: 0))
        updatePagingButtons()
    }

    func configure(tabs: [TabDisplayItem], activeID: UUID) {
        if currentTabs == tabs && chips.contains(where: { $0.isActive && $0.tabID == activeID }) { return }
        pendingReveal = true
        needsLayout = true
        if currentTabs.map({ $0.id }) == tabs.map({ $0.id }) {
            for (chip, tab) in zip(chips, tabs) {
                chip.update(tab, active: tab.id == activeID)
            }
            currentTabs = tabs
            return
        }
        if BrowserMotion.enabled && window?.isVisible == true {
            previousPositions = Dictionary(uniqueKeysWithValues: chips.map { ($0.tabID, $0.frame.minX) })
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
            chip.pair = tab.pair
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
        if let previous = tabsPopup, previous.isShown {
            let same = tabsAnchor === sender
            previous.close()
            if same { return }
        }
        let popup = NSPopover()
        popup.behavior = .transient
        tabsPopup = popup
        tabsAnchor = sender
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
                case .cancel: break
                case .add: self?.onAdd?()
                case .close(let id): self?.onClose?(id)
                case .open(let row):
                    if let entry = row.location { self?.workspace?.openRecentTab(entry) }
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
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        let id = draggedID
        draggedID = nil
        marker.isHidden = true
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

    private func folderSource(_ drag: NSDraggingInfo) -> FilePaneViewController? {
        guard drag.draggingSourceOperationMask.contains(.copy) else { return nil }
        let pane = ((drag.draggingSource as? NSTableView)?.dataSource as? FilePaneViewController)
            ?? ((drag.draggingSource as? NSCollectionView)?.dataSource as? FilePaneViewController)
        guard let pane, let folder = pane.draggedFolder, folder.source.deviceId == folder.device,
              workspace?.bootstrap.devices.contains(where: { $0.id == folder.device && $0.status == .connected }) == true
        else { return nil }
        return pane
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if folderSource(sender) != nil {
            marker.layer?.backgroundColor = FilemanTheme.current.accent.cgColor
            marker.frame = NSRect(x: 6, y: 1, width: max(0, bounds.width - 12), height: 2)
            marker.isHidden = false
            return .copy
        }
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

    override func draggingExited(_ sender: NSDraggingInfo?) {
        marker.isHidden = true
        snapToTab()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        marker.isHidden = true
        defer { snapToTab() }
        if let folder = folderSource(sender)?.draggedFolder, let workspace {
            workspace.openSidebarTab(.init(id: "folder." + folder.entry.path, kind: .favorite, title: folder.entry.name,
                                           deviceId: folder.device, path: folder.entry.path), split: false, source: folder.source)
            return true
        }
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
    enum Action { case add, close(UUID), open(Row), clear, cancel }
    let rows: [Row]
    let recent: Bool
    let active: UUID
    let action: (Action) -> Void
    @State private var query = ""
    @State private var cursor = 0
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
            TabSearchField(placeholder: L10n.t(recent ? "native.menu.search" : "tabs.overview.searchPlaceholder"),
                           changed: { query = $0; cursor = 0 },
                           move: { cursor = min(max(0, cursor + $0), max(0, filtered.count - 1)) },
                           open: { if filtered.indices.contains(cursor) { action(.open(filtered[cursor])) } },
                           cancel: { action(.cancel) })
                .frame(height: 26)
            if filtered.isEmpty {
                Text(L10n.t(recent ? "tabs.history.empty" : "tabs.overview.noMatch"))
                    .foregroundStyle(.secondary).frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { index, row in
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
                                }.padding(7)
                                 .background(index == cursor ? Color(nsColor: FilemanTheme.current.accent).opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                 .id(row.id)
                                 .onHover { if $0 { cursor = index } }
                            }
                        }
                    }
                    .onChange(of: cursor) { _, next in
                        if filtered.indices.contains(next) { proxy.scrollTo(filtered[next].id) }
                    }
                }
            }
        }.padding(12).frame(width: 360, height: 355)
    }
}

private struct TabSearchField: NSViewRepresentable {
    let placeholder: String
    let changed: (String) -> Void
    let move: (Int) -> Void
    let open: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        DispatchQueue.main.async { [weak field] in
            if let field { field.window?.makeFirstResponder(field) }
        }
        return field
    }
    func updateNSView(_ view: NSSearchField, context: Context) { context.coordinator.owner = self }

    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var owner: TabSearchField
        init(_ owner: TabSearchField) { self.owner = owner }
        func controlTextDidChange(_ obj: Notification) {
            if let field = obj.object as? NSSearchField { owner.changed(field.stringValue) }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)): owner.move(-1)
            case #selector(NSResponder.moveDown(_:)): owner.move(1)
            case #selector(NSResponder.insertNewline(_:)): owner.open()
            case #selector(NSResponder.cancelOperation(_:)): owner.cancel()
            default: return false
            }
            return true
        }
    }
}
