import AppKit
import Combine
import FilemanCoreFFI
import FilemanHost
import Foundation

private extension NSToolbarItem.Identifier {
    static let navGroup = NSToolbarItem.Identifier("Fileman.navGroup")
    static let viewGroup = NSToolbarItem.Identifier("Fileman.viewGroup")
    static let sortMenu = NSToolbarItem.Identifier("Fileman.sortMenu")
    static let dualPane = NSToolbarItem.Identifier("Fileman.dualPane")
    static let search = NSToolbarItem.Identifier("Fileman.search")
    static let taskCapsule = NSToolbarItem.Identifier("Fileman.taskCapsule")
}

@MainActor
public final class MainWindowController: NSWindowController, NSToolbarDelegate, NSSearchFieldDelegate, NSControlTextEditingDelegate, NSMenuDelegate, NSMenuItemValidation, NSWindowDelegate {
    private let core: FilemanCoreClient
    private let taskCenter: TaskCenter
    private let iconProvider: SystemIconProvider
    private let bootstrap: WorkspaceBootstrap
    private let launchConfig: LaunchConfiguration

    private let sidebarViewController: SidebarViewController
    private let workspaceViewController: WorkspaceViewController
    private let inspectorViewController: InspectorViewController
    private var splitViewController: MainSplitViewController!

    private var toolbar: NSToolbar!
    private var navGroupItem: NSToolbarItemGroup?
    private var viewGroupItem: NSToolbarItemGroup?
    private var sortItem: NSMenuToolbarItem?
    private var dualPaneItem: NSToolbarItem?
    private var searchItem: NSSearchToolbarItem?
    private var capsuleView: TaskProgressCapsule?

    private var quickJumpController: QuickJumpController?
    private var lastToolbarState: WorkspaceToolbarState?
    private var readyWorkItem: DispatchWorkItem?

    public var onOpenSettings: (() -> Void)?

    public init(
        core: FilemanCoreClient,
        taskCenter: TaskCenter,
        iconProvider: SystemIconProvider,
        bootstrap: WorkspaceBootstrap,
        launchConfig: LaunchConfiguration
    ) {
        self.core = core
        self.taskCenter = taskCenter
        self.iconProvider = iconProvider
        self.bootstrap = bootstrap
        self.launchConfig = launchConfig
        self.sidebarViewController = SidebarViewController()
        self.workspaceViewController = WorkspaceViewController(
            core: core,
            bootstrap: bootstrap,
            iconProvider: iconProvider,
            launchConfig: launchConfig
        )
        self.inspectorViewController = InspectorViewController(taskCenter: taskCenter)
        super.init(window: nil)
        buildWindow()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Window & toolbar setup

    private func buildWindow() {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: UITuning.windowDefaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Fileman"
        window.titleVisibility = .visible
        window.toolbarStyle = .unified
        window.tabbingMode = .disallowed
        window.minSize = UITuning.windowMinSize
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        window.isMovableByWindowBackground = false
        window.center()
        self.window = window

        splitViewController = MainSplitViewController(
            sidebar: sidebarViewController,
            workspace: workspaceViewController,
            inspector: inspectorViewController
        )
        window.contentViewController = splitViewController
        splitViewController.loadViewIfNeeded()
        window.setContentSize(UITuning.windowDefaultSize)
        window.center()

        sidebarViewController.onSelectEntry = { [weak self] entry in
            self?.workspaceViewController.openSidebarEntry(entry)
        }
        workspaceViewController.onStateChange = { [weak self] state in
            self?.apply(toolbarState: state)
        }
        workspaceViewController.onActiveQuerySync = { [weak self] query in
            self?.syncSearchField(query)
        }
        workspaceViewController.onContentReady = { [weak self] in
            self?.handleContentReady()
        }
        splitViewController.onInspectorVisibilityChange = { [weak self] visible in
            self?.updateCapsuleTooltip(inspectorVisible: visible)
        }

        let initialSidebarID = launchConfig.openStress ? "fav.stress" : "fav.work"
        sidebarViewController.configure(sections: bootstrap.sections, selectedID: initialSidebarID)

        setupToolbar(on: window)

        if let inspectorOpen = launchConfig.inspectorOpen, !inspectorOpen {
            splitViewController.setInspectorCollapsed(true, animated: false)
        }
    }

    private func setupToolbar(on window: NSWindow) {
        let toolbar = NSToolbar(identifier: "FilemanMainToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.showsBaselineSeparator = false
        self.toolbar = toolbar
        window.toolbar = toolbar
    }

    public func showMainWindow() {
        guard let window else { return }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        DispatchQueue.main.async { [weak self] in
            self?.workspaceViewController.focusActivePaneNow()
        }
    }

    public var isInspectorCollapsed: Bool {
        splitViewController?.isInspectorCollapsed ?? true
    }

    // MARK: - NSToolbarDelegate

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .toggleSidebar,
            .sidebarTrackingSeparator,
            .navGroup,
            .viewGroup,
            .sortMenu,
            .dualPane,
            .flexibleSpace,
            .search,
            .taskCapsule
        ]
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space, .flexibleSpace]
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case .navGroup:
            return makeNavigationGroup()
        case .viewGroup:
            return makeViewGroup()
        case .sortMenu:
            return makeSortItem()
        case .dualPane:
            return makeDualPaneItem()
        case .search:
            return makeSearchItem()
        case .taskCapsule:
            return makeTaskCapsuleItem()
        default:
            return nil
        }
    }

    private func makeNavigationGroup() -> NSToolbarItemGroup {
        let backTitle = L10n.t("filePane.toolbar.goBack")
        let forwardTitle = L10n.t("filePane.toolbar.goForward")
        let group = NSToolbarItemGroup(
            itemIdentifier: .navGroup,
            images: [
                Symbol.image("chevron.left", pointSize: 14, weight: .medium, description: backTitle),
                Symbol.image("chevron.right", pointSize: 14, weight: .medium, description: forwardTitle)
            ],
            selectionMode: .momentary,
            labels: [backTitle, forwardTitle],
            target: self,
            action: #selector(navigationGroupAction(_:))
        )
        group.label = L10n.t("native.menu.go")
        group.paletteLabel = L10n.t("native.menu.go")
        group.controlRepresentation = .expanded
        group.isNavigational = true
        group.selectedIndex = -1
        group.toolTip = "\(backTitle) / \(forwardTitle)"
        if group.subitems.count >= 2 {
            group.subitems[0].toolTip = backTitle
            group.subitems[1].toolTip = forwardTitle
        }
        navGroupItem = group
        return group
    }

    private func makeViewGroup() -> NSToolbarItemGroup {
        let listTitle = L10n.t("filePane.view.list")
        let gridTitle = L10n.t("filePane.view.grid")
        let group = NSToolbarItemGroup(
            itemIdentifier: .viewGroup,
            images: [
                Symbol.image("list.bullet", pointSize: 14, weight: .regular, description: listTitle),
                Symbol.image("square.grid.2x2", pointSize: 14, weight: .regular, description: gridTitle)
            ],
            selectionMode: .selectOne,
            labels: [listTitle, gridTitle],
            target: self,
            action: #selector(viewGroupAction(_:))
        )
        group.label = L10n.t("native.menu.view")
        group.paletteLabel = L10n.t("native.menu.view")
        group.controlRepresentation = .expanded
        group.selectedIndex = 0
        group.toolTip = "\(listTitle) / \(gridTitle)"
        if group.subitems.count >= 2 {
            group.subitems[0].toolTip = listTitle
            group.subitems[1].toolTip = gridTitle
        }
        viewGroupItem = group
        return group
    }

    private func makeSortItem() -> NSMenuToolbarItem {
        let item = NSMenuToolbarItem(itemIdentifier: .sortMenu)
        item.label = L10n.t("filePane.toolbar.sortMenu")
        item.paletteLabel = L10n.t("filePane.toolbar.sortMenu")
        item.image = Symbol.image("arrow.up.arrow.down", pointSize: 14, weight: .regular)
        item.toolTip = L10n.t("filePane.toolbar.sortMenu")
        item.showsIndicator = true
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        sortItem = item
        return item
    }

    private func makeDualPaneItem() -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: .dualPane)
        item.label = L10n.t("native.toolbar.dualPane")
        item.paletteLabel = L10n.t("native.toolbar.dualPane")
        item.image = Symbol.image("rectangle.split.2x1", pointSize: 14, weight: .regular)
        item.isBordered = true
        item.target = self
        item.action = #selector(toggleDualPaneAction(_:))
        item.toolTip = L10n.t("filePane.toolbar.closeDualPane")
        dualPaneItem = item
        return item
    }

    private func makeSearchItem() -> NSSearchToolbarItem {
        let item = NSSearchToolbarItem(itemIdentifier: .search)
        item.label = L10n.t("native.search.placeholder")
        item.paletteLabel = L10n.t("native.search.placeholder")
        item.toolTip = L10n.t("filePane.toolbar.searchPlaceholder")
        let field = item.searchField
        field.placeholderString = L10n.t("native.search.placeholder")
        field.font = .systemFont(ofSize: 13)
        field.delegate = self
        field.target = self
        field.action = #selector(searchFieldAction(_:))
        field.sendsSearchStringImmediately = true
        field.setAccessibilityLabel(L10n.t("native.search.placeholder"))
        item.preferredWidthForSearchField = 238
        item.resignsFirstResponderWithCancel = true
        searchItem = item
        return item
    }

    private func makeTaskCapsuleItem() -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: .taskCapsule)
        item.label = L10n.t("tasks.drawer.title")
        item.paletteLabel = L10n.t("tasks.drawer.title")
        item.toolTip = L10n.t("tasks.drawer.openTip")
        item.isBordered = false
        item.visibilityPriority = .high
        let capsule = TaskProgressCapsule()
        capsule.bind(taskCenter: taskCenter)
        capsule.onToggle = { [weak self] in
            self?.toggleTaskDrawerAction(nil)
        }
        item.view = capsule
        capsuleView = capsule
        updateCapsuleTooltip(inspectorVisible: !isInspectorCollapsed)
        return item
    }

    // MARK: - Toolbar state application

    private func apply(toolbarState state: WorkspaceToolbarState) {
        lastToolbarState = state
        guard let window else { return }
        if window.title != state.title {
            window.title = state.title
        }
        if window.subtitle != state.subtitle {
            window.subtitle = state.subtitle
        }

        if let navGroupItem {
            if navGroupItem.subitems.count >= 2 {
                navGroupItem.subitems[0].isEnabled = state.canGoBack
                navGroupItem.subitems[1].isEnabled = state.canGoForward
            }
            navGroupItem.isEnabled = state.canGoBack || state.canGoForward
        }
        if let viewGroupItem {
            let index = state.viewMode == .list ? 0 : 1
            if viewGroupItem.selectedIndex != index {
                viewGroupItem.selectedIndex = index
            }
            viewGroupItem.isEnabled = !state.isOverlayOpen
        }
        sortItem?.isEnabled = !state.isOverlayOpen
        dualPaneItem?.isEnabled = !state.isOverlayOpen
        dualPaneItem?.toolTip = L10n.t(
            state.rightPaneVisible ? "filePane.toolbar.closeDualPane" : "filePane.toolbar.openDualPane"
        )
        searchItem?.isEnabled = state.isSearchEnabled
        syncSearchField(state.query)
        updateCapsuleTooltip(inspectorVisible: !isInspectorCollapsed)
    }

    private func syncSearchField(_ query: String) {
        guard let field = searchItem?.searchField else { return }
        guard field.stringValue != query else { return }
        let isEditing = (window?.firstResponder as? NSTextView) != nil && (window?.firstResponder === field.currentEditor())
        if query.isEmpty || !isEditing {
            field.stringValue = query
        }
    }

    private func updateCapsuleTooltip(inspectorVisible: Bool) {
        capsuleView?.toolTip = inspectorVisible
            ? L10n.t("tasks.drawer.closeTip")
            : L10n.t("tasks.drawer.openTip")
    }

    // MARK: - Search field

    @objc private func searchFieldAction(_ sender: NSSearchField) {
        workspaceViewController.setSearchQuery(sender.stringValue)
    }

    public func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSSearchField, field === searchItem?.searchField else { return }
        workspaceViewController.setSearchQuery(field.stringValue)
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSSearchField, field === searchItem?.searchField else { return }
        workspaceViewController.setSearchQuery(field.stringValue)
    }

    // MARK: - Sort menu

    public func menuNeedsUpdate(_ menu: NSMenu) {
        guard let state = lastToolbarState else { return }
        menu.removeAllItems()
        let fields: [(SortSpec.Field, String, String)] = [
            (.name, "fileList.columns.name", "textformat"),
            (.modified, "fileList.columns.dateModified", "clock"),
            (.size, "fileList.columns.size", "arrow.up.arrow.down.square"),
            (.kind, "fileList.columns.kind", "tag")
        ]
        for (index, field) in fields.enumerated() {
            let item = NSMenuItem(title: L10n.t(field.1), action: #selector(sortFieldAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.image = Symbol.image(field.2, pointSize: 13)
            item.state = state.sort.field == field.0 ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let ascending = NSMenuItem(
            title: L10n.t("filePane.toolbar.sortAscending"),
            action: #selector(sortAscendingAction(_:)),
            keyEquivalent: ""
        )
        ascending.target = self
        ascending.state = state.sort.order == .ascending ? .on : .off
        menu.addItem(ascending)
        let descending = NSMenuItem(
            title: L10n.t("filePane.toolbar.sortDescending"),
            action: #selector(sortDescendingAction(_:)),
            keyEquivalent: ""
        )
        descending.target = self
        descending.state = state.sort.order == .descending ? .on : .off
        menu.addItem(descending)
        menu.addItem(.separator())
        let foldersFirst = NSMenuItem(
            title: L10n.t("filePane.toolbar.foldersFirst"),
            action: #selector(sortFoldersFirstAction(_:)),
            keyEquivalent: ""
        )
        foldersFirst.target = self
        foldersFirst.state = state.sort.foldersFirst ? .on : .off
        menu.addItem(foldersFirst)
    }

    @objc private func sortFieldAction(_ sender: NSMenuItem) {
        guard let current = lastToolbarState?.sort else { return }
        let fields: [SortSpec.Field] = [.name, .modified, .size, .kind]
        guard fields.indices.contains(sender.tag) else { return }
        var next = current
        let chosen = fields[sender.tag]
        if next.field == chosen {
            next.order = next.order == .ascending ? .descending : .ascending
        } else {
            next.field = chosen
            next.order = chosen == .modified ? .descending : .ascending
        }
        workspaceViewController.applySort(next)
    }

    @objc private func sortAscendingAction(_ sender: Any?) {
        guard var sort = lastToolbarState?.sort else { return }
        sort.order = .ascending
        workspaceViewController.applySort(sort)
    }

    @objc private func sortDescendingAction(_ sender: Any?) {
        guard var sort = lastToolbarState?.sort else { return }
        sort.order = .descending
        workspaceViewController.applySort(sort)
    }

    @objc private func sortFoldersFirstAction(_ sender: Any?) {
        guard var sort = lastToolbarState?.sort else { return }
        sort.foldersFirst.toggle()
        workspaceViewController.applySort(sort)
    }

    // MARK: - Toolbar actions

    @objc private func navigationGroupAction(_ sender: NSToolbarItemGroup) {
        switch sender.selectedIndex {
        case 0: workspaceViewController.goBack()
        case 1: workspaceViewController.goForward()
        default: break
        }
        sender.selectedIndex = -1
    }

    @objc private func viewGroupAction(_ sender: NSToolbarItemGroup) {
        workspaceViewController.setViewMode(sender.selectedIndex == 1 ? .grid : .list)
    }

    @objc private func searchFieldSubmitted(_ sender: Any?) {
        focusSearchAction(sender)
    }

    // MARK: - Menu / responder actions

    @objc public func newTabAction(_ sender: Any?) {
        workspaceViewController.newTab()
    }

    @objc public func closeTabAction(_ sender: Any?) {
        workspaceViewController.closeActiveTab()
    }

    @objc public func cycleTabAction(_ sender: Any?) {
        workspaceViewController.cycleTab()
    }

    @objc public func toggleDualPaneAction(_ sender: Any?) {
        workspaceViewController.toggleDualPane()
    }

    @objc public func showListAction(_ sender: Any?) {
        workspaceViewController.setViewMode(.list)
    }

    @objc public func showGridAction(_ sender: Any?) {
        workspaceViewController.setViewMode(.grid)
    }

    @objc public func toggleTaskDrawerAction(_ sender: Any?) {
        splitViewController.toggleInspectorDrawer(animated: true)
    }

    @objc public func focusSearchAction(_ sender: Any?) {
        guard let searchItem, searchItem.isEnabled else { return }
        searchItem.beginSearchInteraction()
        window?.makeFirstResponder(searchItem.searchField)
    }

    @objc public func goBackAction(_ sender: Any?) {
        workspaceViewController.goBack()
    }

    @objc public func goForwardAction(_ sender: Any?) {
        workspaceViewController.goForward()
    }

    @objc public func goToEnclosingFolderAction(_ sender: Any?) {
        workspaceViewController.goToParent()
    }

    @objc public func showQuickJumpAction(_ sender: Any?) {
        showQuickJumpPanel()
    }

    @objc public func openMediaPOCAction(_ sender: Any?) {
        workspaceViewController.openMediaPOC()
    }

    @objc public func openLogPOCAction(_ sender: Any?) {
        workspaceViewController.openLogPOC(
            entryName: "gateway-12-23.log",
            autoBenchmark: false,
            notifyReady: false
        )
    }

    @objc public func openStressPOCAction(_ sender: Any?) {
        workspaceViewController.openStressPOC()
        sidebarViewController.select(id: "fav.stress")
    }

    @objc public func returnToFilePanesAction(_ sender: Any?) {
        workspaceViewController.closeOverlay()
    }

    @objc public func copySelectedPathAction(_ sender: Any?) {
        workspaceViewController.copySelectedPaths()
    }

    public override func cancelOperation(_ sender: Any?) {
        if quickJumpController != nil {
            closeQuickJump()
            return
        }
        if workspaceViewController.hasOverlay {
            workspaceViewController.closeOverlay()
            return
        }
        if !workspaceViewController.activeState.query.isEmpty {
            workspaceViewController.setSearchQuery("")
            searchItem?.searchField.stringValue = ""
            return
        }
        if !splitViewController.isInspectorCollapsed {
            splitViewController.setInspectorCollapsed(true, animated: true)
            return
        }
        super.cancelOperation(sender)
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(closeTabAction(_:)):
            return workspaceViewController.canCloseTab
        case #selector(goBackAction(_:)):
            return lastToolbarState?.canGoBack ?? false
        case #selector(goForwardAction(_:)):
            return lastToolbarState?.canGoForward ?? false
        case #selector(goToEnclosingFolderAction(_:)):
            return !(lastToolbarState?.isOverlayOpen ?? false)
        case #selector(showListAction(_:)):
            menuItem.state = lastToolbarState?.viewMode == .list ? .on : .off
            return !(lastToolbarState?.isOverlayOpen ?? false)
        case #selector(showGridAction(_:)):
            menuItem.state = lastToolbarState?.viewMode == .grid ? .on : .off
            return !(lastToolbarState?.isOverlayOpen ?? false)
        case #selector(toggleDualPaneAction(_:)):
            return !(lastToolbarState?.isOverlayOpen ?? false)
        case #selector(toggleTaskDrawerAction(_:)):
            menuItem.state = isInspectorCollapsed ? .off : .on
            return true
        case #selector(focusSearchAction(_:)):
            return lastToolbarState?.isSearchEnabled ?? true
        case #selector(showQuickJumpAction(_:)):
            return !workspaceViewController.hasOverlay
        case #selector(openMediaPOCAction(_:)), #selector(openLogPOCAction(_:)), #selector(openStressPOCAction(_:)):
            return !workspaceViewController.hasOverlay
        case #selector(returnToFilePanesAction(_:)):
            return workspaceViewController.hasOverlay
        case #selector(copySelectedPathAction(_:)):
            return !workspaceViewController.hasOverlay && !workspaceViewController.activeState.selectedEntries.isEmpty
        case #selector(newTabAction(_:)):
            return !workspaceViewController.hasOverlay
        case #selector(cycleTabAction(_:)):
            return workspaceViewController.tabs.count > 1
        default:
            return true
        }
    }

    // MARK: - QuickJump

    private func makeQuickJumpCommands() -> [QuickJumpCommand] {
        [
            QuickJumpCommand(
                id: "settings",
                title: L10n.t("native.quickJump.cmd.settings"),
                symbol: "gearshape"
            ) { [weak self] in
                self?.onOpenSettings?()
            },
            QuickJumpCommand(
                id: "dual",
                title: L10n.t("native.quickJump.cmd.toggleDual"),
                symbol: "rectangle.split.2x1"
            ) { [weak self] in
                self?.workspaceViewController.toggleDualPane()
            },
            QuickJumpCommand(
                id: "inspector",
                title: L10n.t("native.quickJump.cmd.toggleInspector"),
                symbol: "sidebar.right"
            ) { [weak self] in
                self?.toggleTaskDrawerAction(nil)
            },
            QuickJumpCommand(
                id: "sidebar",
                title: L10n.t("native.quickJump.cmd.toggleSidebar"),
                symbol: "sidebar.left"
            ) { [weak self] in
                self?.splitViewController.toggleSidebar(nil)
            },
            QuickJumpCommand(
                id: "list",
                title: L10n.t("native.quickJump.cmd.list"),
                symbol: "list.bullet"
            ) { [weak self] in
                self?.workspaceViewController.setViewMode(.list)
            },
            QuickJumpCommand(
                id: "grid",
                title: L10n.t("native.quickJump.cmd.grid"),
                symbol: "square.grid.2x2"
            ) { [weak self] in
                self?.workspaceViewController.setViewMode(.grid)
            },
            QuickJumpCommand(
                id: "media",
                title: L10n.t("native.quickJump.cmd.mediaPOC"),
                symbol: "play.rectangle"
            ) { [weak self] in
                self?.workspaceViewController.openMediaPOC()
            },
            QuickJumpCommand(
                id: "log",
                title: L10n.t("native.quickJump.cmd.logPOC"),
                symbol: "doc.text.magnifyingglass"
            ) { [weak self] in
                self?.workspaceViewController.openLogPOC(
                    entryName: "gateway-12-23.log",
                    autoBenchmark: false,
                    notifyReady: false
                )
            }
        ]
    }

    private func showQuickJumpPanel() {
        guard quickJumpController == nil, !workspaceViewController.hasOverlay else { return }
        let controller = QuickJumpController(
            core: core,
            parentWindow: window,
            commands: makeQuickJumpCommands(),
            onNavigate: { [weak self] suggestion in
                self?.workspaceViewController.navigateQuickJump(suggestion)
            },
            onClose: { [weak self] in
                self?.quickJumpController = nil
                self?.window?.makeKeyAndOrderFront(nil)
            }
        )
        quickJumpController = controller
        controller.show()
    }

    private func closeQuickJump() {
        quickJumpController?.closePanel()
        quickJumpController = nil
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Screenshot / QA readiness

    private func handleContentReady() {
        if launchConfig.showQuickJump {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.showQuickJumpPanel()
            }
            scheduleReadyWrite(delay: 0.85)
        } else if launchConfig.openSettings {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.onOpenSettings?()
            }
            scheduleReadyWrite(delay: 0.85)
        } else {
            scheduleReadyWrite(delay: 0.4)
        }
    }

    private func scheduleReadyWrite(delay: TimeInterval) {
        guard launchConfig.readyFile != nil else { return }
        readyWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let window = self.window else { return }
            if self.quickJumpController == nil, !self.launchConfig.openSettings {
                window.makeKeyAndOrderFront(nil)
            }
            let number = window.windowNumber
            if let path = self.launchConfig.readyFile {
                try? "\(number)\n".write(toFile: path, atomically: true, encoding: .utf8)
            }
            print("FILEMAN_READY window=\(number)")
            fflush(stdout)
        }
        readyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
