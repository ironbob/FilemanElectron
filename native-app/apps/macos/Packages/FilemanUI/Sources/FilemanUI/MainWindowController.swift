import AppKit
import Combine
import FilemanCoreFFI
import FilemanHost
import Foundation

private extension NSToolbarItem.Identifier {
    static let navGroup = NSToolbarItem.Identifier("Fileman.navGroup")
    static let refreshFolder = NSToolbarItem.Identifier("Fileman.refreshFolder")
    static let createItem = NSToolbarItem.Identifier("Fileman.createItem")
    static let folderActions = NSToolbarItem.Identifier("Fileman.folderActions")
    static let viewGroup = NSToolbarItem.Identifier("Fileman.viewGroup")
    static let sortMenu = NSToolbarItem.Identifier("Fileman.sortMenu")
    static let compareFiles = NSToolbarItem.Identifier("Fileman.compare")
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
    let workspaceViewController: WorkspaceViewController
    private let inspectorViewController: InspectorViewController
    private var splitViewController: MainSplitViewController!

    private var toolbar: NSToolbar!
    private var navGroupItem: NSToolbarItemGroup?
    private var refreshItem: NSToolbarItem?
    private var refreshDelay: Task<Void, Never>?
    private weak var loadingPane: PaneState?
    private var searchWidth: NSLayoutConstraint?
    private var createItem: NSMenuToolbarItem?
    private var folderActionsItem: NSMenuToolbarItem?
    private var viewGroupItem: NSToolbarItemGroup?
    private var sortItem: NSMenuToolbarItem?
    private var compareItem: NSToolbarItem?
    private var dualPaneItem: NSToolbarItem?
    private var searchItem: NSSearchToolbarItem?
    private var capsuleView: TaskProgressCapsule?

    private var quickJumpController: QuickJumpController?
    private var openedFailure = false
    private var automaticQueue: AnyCancellable?
    private var automaticClose: Task<Void, Never>?
    private var closedDrawer = false
    private var unreadFailures = 0
    private var lastFailureID: String?
    private let notices = TaskNotices()
    private var lastToolbarState: WorkspaceToolbarState?
    private var readyWorkItem: DispatchWorkItem?

    public var onOpenSettings: (() -> Void)?
    public var createTabWindow: ((WorkspaceBootstrap) -> MainWindowController?)? {
        get { workspaceViewController.createTabWindow }
        set { workspaceViewController.createTabWindow = newValue }
    }
    public var session: Data? { workspaceViewController.session }
    public var currentFolder: PaneLocation? {
        guard !workspaceViewController.showingTool else { return nil }
        let state = workspaceViewController.activeState
        guard state.loadError == nil, state.packagePreviews[state.path] == nil else { return nil }
        return PaneLocation(deviceId: state.deviceId, path: state.path, title: state.title)
    }
    public var canClose: (() -> Bool)?
    public func confirmPictureChanges() -> Bool {
        workspaceViewController.confirmPictureChanges(workspaceViewController.tabs)
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        (canClose?() ?? true) && confirmPictureChanges()
    }
    public var onClosed: (() -> Void)?
    public func windowWillClose(_ notification: Notification) {
        readyWorkItem?.cancel()
        stopAutomaticClose()
        notices.dismissAll()
        refreshDelay?.cancel()
        workspaceViewController.windowWillClose()
        for info in Array(workspaceViewController.infoWindows.values) { info.close() }
        quickJumpController?.closePanel()
        onClosed?()
    }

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
            taskCenter: taskCenter,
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
        window.titleVisibility = .hidden
        window.toolbarStyle = .expanded
        window.tabbingMode = .disallowed
        window.minSize = UITuning.windowMinSize
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        window.isMovableByWindowBackground = false
        window.center()
        self.window = window

        inspectorViewController.workspace = workspaceViewController
        splitViewController = MainSplitViewController(
            sidebar: sidebarViewController,
            workspace: workspaceViewController,
            inspector: inspectorViewController
        )
        window.contentViewController = splitViewController
        splitViewController.loadViewIfNeeded()
        window.setContentSize(UITuning.windowDefaultSize)
        window.center()

        sidebarViewController.workspace = workspaceViewController
        sidebarViewController.onSelectEntry = { [weak self] entry in
            self?.workspaceViewController.openSidebarEntry(entry)
        }
        workspaceViewController.onMessage = { [weak self] message in
            guard let self else { return }
            self.notices.showMessage(message, in: self.workspaceViewController.view)
        }
        workspaceViewController.onSidebarRefresh = { [weak self] sections in
            guard let self else { return }
            self.sidebarViewController.configure(sections: sections, selectedID: self.workspaceViewController.activeState.sidebarID)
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
        inspectorViewController.drawer.close = { [weak self] in self?.closeDrawer() }
        inspectorViewController.drawer.onInteraction = { [weak self] in self?.stopAutomaticClose() }
        NotificationCenter.default.addObserver(self, selector: #selector(historyCleared(_:)),
                                               name: .filemanHistoryCleared, object: nil)
        splitViewController.onInspectorVisibilityChange = { [weak self] visible in
            guard let self else { return }
            if visible {
                self.unreadFailures = 0
                self.capsuleView?.setFailures(0)
            }
            self.updateCapsuleTooltip(inspectorVisible: visible)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(taskFinished(_:)),
                                               name: .filemanTaskFinished, object: nil)

        let initialSidebarID = launchConfig.openStress ? "fav.stress" : workspaceViewController.activeState.sidebarID
        sidebarViewController.configure(sections: bootstrap.sections, selectedID: initialSidebarID)

        setupToolbar(on: window)
        installTabs(in: window)
        applyWindowTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(applyWindowTheme),
                                               name: .filemanAppearanceDidChange, object: nil)

        // Leave the workspace stable as tasks start and finish. A manual
        // drawer choice (including a restored window) always wins.
        let showTasks = launchConfig.inspectorOpen ?? (launchConfig.useMock || taskCenter.hasActiveTasks || taskCenter.queuePaused)
        splitViewController.setInspectorCollapsed(!showTasks, animated: false)
        updateCapsuleTooltip(inspectorVisible: showTasks)
    }

    private func installTabs(in window: NSWindow) {
        let strip = workspaceViewController.tabStrip
        // A top accessory spans both rows in expanded mode and intercepts
        // toolbar clicks. Constrain only the title row beside the traffic lights.
        guard let zoom = window.standardWindowButton(.zoomButton), let titlebar = zoom.superview else {
            let accessory = NSTitlebarAccessoryViewController()
            accessory.layoutAttribute = .bottom
            accessory.automaticallyAdjustsSize = false
            strip.frame.size.height = UITuning.tabStripHeight
            accessory.view = strip
            window.addTitlebarAccessoryViewController(accessory)
            return
        }
        titlebar.addSubview(strip)
        NSLayoutConstraint.activate([
            strip.leadingAnchor.constraint(equalTo: zoom.trailingAnchor, constant: 8),
            strip.trailingAnchor.constraint(equalTo: titlebar.trailingAnchor, constant: -6),
            strip.topAnchor.constraint(equalTo: titlebar.topAnchor),
            strip.heightAnchor.constraint(equalToConstant: UITuning.tabStripHeight)
        ])
    }

    @objc private func applyWindowTheme() {
        guard let window else { return }
        let theme = FilemanTheme.current
        window.backgroundColor = theme.chrome
        window.titlebarAppearsTransparent = theme.themed
        sidebarViewController.applyTheme()
        // Template symbols keep normal, disabled and pressed states native across palettes.
        updateToolbarDensity()
    }

    public func windowDidResize(_ notification: Notification) {
        updateToolbarDensity()
    }

    private func updateToolbarDensity() {
        guard let window else { return }
        let wide = window.frame.width >= 1220
        if let createItem, wide != (createItem.image == nil) {
            createItem.title = wide ? createItem.label : ""
            createItem.image = wide ? nil : Symbol.image("plus.circle", pointSize: 14)
        }
        searchItem?.preferredWidthForSearchField = wide ? 360 : 240
        resizeSearch(focused: searchItem?.searchField.currentEditor() != nil, animate: false)
    }

    private func resizeSearch(focused: Bool, animate: Bool) {
        guard let searchWidth, let window else { return }
        let wide = window.frame.width >= 1220
        let target: CGFloat = focused ? (wide ? 360 : 240) : (wide ? 264 : 192)
        guard searchWidth.constant != target else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animate && BrowserMotion.enabled ? 0.15 : 0
            searchWidth.animator().constant = target
        }
    }

    private func updateRefreshMotion(_ pane: PaneState?) {
        guard loadingPane !== pane else { return }
        refreshDelay?.cancel()
        loadingPane = pane
        guard let button = refreshItem?.view as? NSButton else { return }
        button.layer?.removeAnimation(forKey: "refresh")
        guard let pane, BrowserMotion.enabled else { return }
        refreshDelay = Task { @MainActor [weak pane, weak button] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let pane, pane.isLoading, BrowserMotion.enabled else { return }
            guard let layer = button?.layer else { return }
            let spin = CAKeyframeAnimation(keyPath: "transform")
            let dx = layer.bounds.width * (0.5 - layer.anchorPoint.x)
            let dy = layer.bounds.height * (0.5 - layer.anchorPoint.y)
            spin.values = (0...12).map { index in
                let rotation = CATransform3DRotate(CATransform3DMakeTranslation(dx, dy, 0),
                                                   -CGFloat(index) * .pi / 6, 0, 0, 1)
                return NSValue(caTransform3D: CATransform3DTranslate(rotation, -dx, -dy, 0))
            }
            spin.duration = 1
            spin.repeatCount = .infinity
            layer.add(spin, forKey: "refresh")
        }
    }

    private func setupToolbar(on window: NSWindow) {
        let toolbar = NSToolbar(identifier: "FilemanMainToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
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
            .refreshFolder,
            .createItem,
            .viewGroup,
            .sortMenu,
            .dualPane,
            .compareFiles,
            .folderActions,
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
        case .refreshFolder:
            let item = NSToolbarItem(itemIdentifier: .refreshFolder)
            item.label = L10n.t("native.file.refresh")
            item.toolTip = item.label
            let button = StripButton(image: Symbol.image("arrow.clockwise", pointSize: 14),
                                     target: self, action: #selector(refreshFolder))
            button.isBordered = false
            button.wantsLayer = true
            button.setAccessibilityLabel(item.label)
            button.toolTip = item.label
            button.widthAnchor.constraint(equalToConstant: 30).isActive = true
            button.heightAnchor.constraint(equalToConstant: 30).isActive = true
            item.view = button
            item.target = self
            item.action = #selector(refreshFolder)
            item.autovalidates = false
            refreshItem = item
            return item
        case .createItem, .folderActions:
            let create = itemIdentifier == .createItem
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.label = L10n.t(create ? "native.toolbar.create" : "filePane.toolbar.moreActions")
            item.toolTip = item.label
            item.image = Symbol.image(create ? "plus.circle" : "ellipsis.circle", pointSize: 15)
            item.showsIndicator = create
            item.autovalidates = false
            let menu = NSMenu(title: item.label)
            menu.identifier = .init(itemIdentifier.rawValue)
            menu.delegate = self
            menu.autoenablesItems = false
            item.menu = menu
            if create {
                createItem = item
                updateToolbarDensity()
            } else {
                folderActionsItem = item
            }
            return item
        case .viewGroup:
            return makeViewGroup()
        case .sortMenu:
            return makeSortItem()
        case .compareFiles:
            let item = NSToolbarItem(itemIdentifier: .compareFiles)
            item.label = L10n.t("native.file.compare")
            item.toolTip = L10n.t("native.cmp.hint")
            item.image = Symbol.image("arrow.left.arrow.right", pointSize: 14)
            item.action = #selector(startComparison)
            item.target = self
            item.autovalidates = false
            item.isEnabled = workspaceViewController.canPerform(.compare)
            compareItem = item
            return item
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
        let upTitle = L10n.t("filePane.toolbar.goUp")
        let group = NSToolbarItemGroup(
            itemIdentifier: .navGroup,
            images: [
                Symbol.image("chevron.left", pointSize: 14, weight: .medium, description: backTitle),
                Symbol.image("chevron.right", pointSize: 14, weight: .medium, description: forwardTitle),
                Symbol.image("arrow.up", pointSize: 14, weight: .medium, description: upTitle)
            ],
            selectionMode: .momentary,
            labels: [backTitle, forwardTitle, upTitle],
            target: self,
            action: #selector(navigationGroupAction(_:))
        )
        group.label = L10n.t("native.menu.go")
        group.paletteLabel = L10n.t("native.menu.go")
        group.controlRepresentation = .expanded
        group.isNavigational = true
        group.selectedIndex = -1
        group.autovalidates = false
        for (item, label) in zip(group.subitems, [backTitle, forwardTitle, upTitle]) {
            item.toolTip = label
        }
        navGroupItem = group
        return group
    }

    private func makeViewGroup() -> NSToolbarItemGroup {
        let listTitle = L10n.t("filePane.view.list")
        let gridTitle = L10n.t("filePane.view.grid")
        let columnsTitle = L10n.t("filePane.view.columns")
        let group = NSToolbarItemGroup(
            itemIdentifier: .viewGroup,
            images: [
                Symbol.image("list.bullet", pointSize: 14, weight: .regular, description: listTitle),
                Symbol.image("square.grid.2x2", pointSize: 14, weight: .regular, description: gridTitle),
                Symbol.image("rectangle.split.3x1", pointSize: 14, weight: .regular, description: columnsTitle)
            ],
            selectionMode: .selectOne,
            labels: [listTitle, gridTitle, columnsTitle],
            target: self,
            action: #selector(viewGroupAction(_:))
        )
        group.label = L10n.t("native.menu.view")
        group.paletteLabel = L10n.t("native.menu.view")
        group.controlRepresentation = .expanded
        group.selectedIndex = 0
        group.toolTip = "\(listTitle) / \(gridTitle) / \(columnsTitle)"
        if group.subitems.count >= 3 {
            group.subitems[0].toolTip = listTitle
            group.subitems[1].toolTip = gridTitle
            group.subitems[2].toolTip = columnsTitle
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
        field.maximumRecents = 20
        field.recentSearches = UserDefaults.standard.stringArray(forKey: "fileman.searchHistory") ?? []
        NotificationCenter.default.addObserver(self, selector: #selector(updateRecents), name: .filemanHistoryChanged, object: nil)
        let history = NSMenu()
        let recursive = history.addItem(withTitle: L10n.t("native.file.recursiveSearch"),
                                        action: #selector(toggleSubfolderSearch), keyEquivalent: "")
        recursive.target = self
        history.addItem(withTitle: L10n.t("native.search.tags"), action: #selector(searchByTag), keyEquivalent: "").target = self
        history.addItem(.separator())
        // AppKit's NSSearchFieldCell recent-search template tags.
        for (key, tag) in [("history", 1000), ("", 1001), ("empty", 1003)] {
            let item = NSMenuItem(title: key.isEmpty ? "" : L10n.t("native.search." + key), action: nil, keyEquivalent: "")
            item.tag = tag
            history.addItem(item)
        }
        let clear = history.addItem(withTitle: L10n.t("native.search.clear"), action: #selector(clearRecentSearches), keyEquivalent: "")
        clear.target = self
        field.searchMenuTemplate = history
        field.setAccessibilityLabel(L10n.t("native.search.placeholder"))
        let width = field.widthAnchor.constraint(equalToConstant: 264)
        width.priority = .defaultHigh
        width.isActive = true
        searchWidth = width
        item.preferredWidthForSearchField = 360
        item.resignsFirstResponderWithCancel = true
        searchItem = item
        updateToolbarDensity()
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
        let dualChanged = lastToolbarState?.rightPaneVisible != state.rightPaneVisible
        lastToolbarState = state
        guard let window else { return }
        if window.title != state.title {
            window.title = state.title
        }
        if window.subtitle != state.subtitle {
            window.subtitle = state.subtitle
        }

        let workspace = workspaceViewController
        let pane = workspace.activeState
        let browsing = !state.isOverlayOpen && !pane.path.isEmpty
        let canGoUp = browsing && (pane.segments.count > 1 || pane.packagePreviews[pane.path] != nil)
        let navigation = [state.canGoBack, state.canGoForward, canGoUp]
        navGroupItem?.isEnabled = navigation.contains(true)
        for (item, enabled) in zip(navGroupItem?.subitems ?? [], navigation) {
            item.isEnabled = enabled
        }
        refreshItem?.isEnabled = browsing && !pane.isLoading && workspace.canPerform(.refresh)
        updateRefreshMotion(browsing && pane.isLoading ? pane : nil)
        createItem?.isEnabled = browsing && (workspace.canPerform(.newFile) || workspace.canPerform(.newFolder))
        folderActionsItem?.isEnabled = browsing && !launchConfig.useMock
        if let viewGroupItem {
            let index = state.viewMode == .columns ? 2 : (state.viewMode == .grid ? 1 : 0)
            if viewGroupItem.selectedIndex != index {
                viewGroupItem.selectedIndex = index
            }
            viewGroupItem.isEnabled = !state.isOverlayOpen
        }
        sortItem?.isEnabled = !state.isOverlayOpen
        compareItem?.isEnabled = workspaceViewController.canPerform(.compare)
        dualPaneItem?.isEnabled = !state.isOverlayOpen
        if dualChanged {
            dualPaneItem?.image = Symbol.image(state.rightPaneVisible ? "rectangle.split.2x1.fill" : "rectangle.split.2x1")
        }
        dualPaneItem?.toolTip = L10n.t(
            state.rightPaneVisible ? "filePane.toolbar.closeDualPane" : "filePane.toolbar.openDualPane"
        )
        searchItem?.isEnabled = state.isSearchEnabled
        syncSearchField(state.query)
        updateCapsuleTooltip(inspectorVisible: !isInspectorCollapsed)
    }

    private func syncSearchField(_ query: String) {
        guard let field = searchItem?.searchField else { return }
        let recursive = workspaceViewController.activeState.recursiveSearch && workspaceViewController.canPerform(.recursiveSearch)
        let pane = workspaceViewController.activeState
        let name = pane.displayTitle()
        let scoped = workspaceViewController.activeTab.rightPaneVisible && !workspaceViewController.hasOverlay
        let hint = scoped ? L10n.t(recursive ? "native.search.subfolders" : "native.search.folder", ["name": name])
            : L10n.t(recursive ? "native.search.recursiveHint" : "native.search.placeholder")
        if field.placeholderAttributedString?.string != hint {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingMiddle
            field.placeholderAttributedString = NSAttributedString(string: hint, attributes: [
                .paragraphStyle: paragraph, .foregroundColor: NSColor.placeholderTextColor
            ])
            field.setAccessibilityLabel(hint)
        }
        field.toolTip = pane.path
        guard field.stringValue != query else { return }
        let isEditing = (window?.firstResponder as? NSTextView) != nil && (window?.firstResponder === field.currentEditor())
        if query.isEmpty || !isEditing {
            field.stringValue = query
        }
    }

    private func updateCapsuleTooltip(inspectorVisible: Bool) {
        capsuleView?.setDrawerVisible(inspectorVisible)
    }

    // MARK: - Search field

    @objc private func toggleSubfolderSearch() {
        workspaceViewController.run(.recursiveSearch)
    }

    @objc private func searchByTag() {
        guard let field = searchItem?.searchField else { return }
        field.stringValue = "tag:"
        workspaceViewController.setSearchQuery(field.stringValue)
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectedRange = NSRange(location: 4, length: 0)
    }

    @objc private func clearRecentSearches() {
        UserDefaults.standard.set([String](), forKey: "fileman.searchHistory")
        NotificationCenter.default.post(name: .filemanHistoryChanged, object: nil)
    }

    @objc private func updateRecents() {
        searchItem?.searchField.recentSearches = UserDefaults.standard.stringArray(forKey: "fileman.searchHistory") ?? []
    }

    @objc private func searchFieldAction(_ sender: NSSearchField) {
        if NSApp.currentEvent?.type == .keyDown, let code = NSApp.currentEvent?.keyCode, code == 36 || code == 76 {
            let term = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !term.isEmpty {
                var values = UserDefaults.standard.stringArray(forKey: "fileman.searchHistory") ?? []
                values.removeAll { $0 == term }
                values.insert(term, at: 0)
                UserDefaults.standard.set(Array(values.prefix(20)), forKey: "fileman.searchHistory")
                NotificationCenter.default.post(name: .filemanHistoryChanged, object: nil)
            }
        }
        workspaceViewController.setSearchQuery(sender.stringValue)
    }

    public func windowDidUpdate(_ notification: Notification) {
        guard let field = searchItem?.searchField else { return }
        resizeSearch(focused: field.currentEditor() != nil, animate: true)
    }

    public func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSSearchField, field === searchItem?.searchField else { return }
        workspaceViewController.setSearchQuery(field.stringValue)
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSSearchField, field === searchItem?.searchField else { return }
        resizeSearch(focused: false, animate: true)
        workspaceViewController.setSearchQuery(field.stringValue)
    }

    // MARK: - Sort menu

    private func updateFolderMenu(_ menu: NSMenu, create: Bool) {
        let workspace = workspaceViewController
        let groups: [[(FileCommand, String)]] = create ? [
            [(.newFolder, "folder.badge.plus"), (.newFile, "doc.badge.plus"), (.fromClipboard, "doc.on.clipboard")]
        ] : [
            [(.copyFolder, "doc.on.doc"), (.favorite, workspace.isFavorite ? "star.fill" : "star")],
            [(.terminal, "terminal"), (.revealFolder, "finder")],
            [(.hidden, "eye"), (.inlinePreview, "sidebar.right")],
            [(.analyzeSpace, "chart.pie"), (.findDuplicates, "square.on.square"),
             (.searchNames, "doc.text.magnifyingglass"), (.searchContent, "text.magnifyingglass")]
        ]
        menu.removeAllItems()
        for group in groups {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for (command, symbol) in group {
                let item = command.item()
                item.target = self
                item.action = #selector(runFolderAction(_:))
                item.image = Symbol.image(symbol, pointSize: 14)
                item.isEnabled = !workspace.hasOverlay && workspace.canPerform(command, inCurrentFolder: true)
                switch command {
                case .favorite where workspace.isFavorite: item.title = L10n.t("native.file.unpin")
                case .hidden: item.state = workspace.showHidden ? .on : .off
                case .inlinePreview: item.state = workspace.activeState.inlinePreview ? .on : .off
                case .fromClipboard where item.isEnabled:
                    item.title = L10n.t(workspace.clipboard.containsImage ? "filePane.toolbar.newFromClipboardImage" :
                                         "filePane.toolbar.newFromClipboardText")
                default: break
                }
                menu.addItem(item)
            }
        }
    }

    @objc private func refreshFolder() {
        guard !workspaceViewController.hasOverlay, !workspaceViewController.activeState.isLoading else { return }
        workspaceViewController.run(.refresh)
    }

    @objc private func runFolderAction(_ sender: NSMenuItem) {
        guard !workspaceViewController.hasOverlay, let raw = sender.representedObject as? String,
              let command = FileCommand(rawValue: raw) else { return }
        workspaceViewController.run(command, inCurrentFolder: true)
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        if menu.identifier?.rawValue == NSToolbarItem.Identifier.createItem.rawValue {
            updateFolderMenu(menu, create: true)
            return
        }
        if menu.identifier?.rawValue == NSToolbarItem.Identifier.folderActions.rawValue {
            updateFolderMenu(menu, create: false)
            return
        }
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
        case 2: workspaceViewController.goToParent()
        default: break
        }
        sender.selectedIndex = -1
    }

    @objc private func viewGroupAction(_ sender: NSToolbarItemGroup) {
        workspaceViewController.setViewMode(sender.selectedIndex == 2 ? .columns : (sender.selectedIndex == 1 ? .grid : .list))
    }

    @objc private func searchFieldSubmitted(_ sender: Any?) {
        focusSearchAction(sender)
    }

    // MARK: - Menu / responder actions

    @objc public func manageDevices(_ sender: Any?) {
        guard let live = core as? LiveFilemanCore, let window, window.attachedSheet == nil else { return }
        DeviceSheet.present(core: live, on: window)
    }

    @objc public func newTabAction(_ sender: Any?) {
        workspaceViewController.newTab()
    }

    @objc public func closeTabAction(_ sender: Any?) {
        if workspaceViewController.hasOverlay { workspaceViewController.returnFromTool() }
        else if workspaceViewController.canCloseTab { workspaceViewController.closeActiveTab() }
    }

    @objc public func chooseTabAction(_ sender: NSMenuItem) {
        let workspace = workspaceViewController
        let count = workspace.tabs.count
        guard count > 0, !workspace.hasOverlay || workspace.showingTool else { return }
        let index: Int
        switch sender.tag {
        case -1: index = (workspace.activeTabIndex + count - 1) % count
        case 0: index = (workspace.activeTabIndex + 1) % count
        case 9: index = count - 1
        default: index = min(count - 1, sender.tag - 1)
        }
        workspace.activateTab(index: index)
    }

    @objc public func cycleTabAction(_ sender: Any?) {
        workspaceViewController.cycleTab()
    }

    @objc public func toggleHorizontalSplitAction(_ sender: Any?) {
        workspaceViewController.toggleHorizontalSplit()
    }

    @objc public func toggleDualPaneAction(_ sender: Any?) {
        workspaceViewController.toggleDualPane()
    }

    @objc public func showListAction(_ sender: Any?) {
        workspaceViewController.setViewMode(.list)
    }

    @objc public func showComparisonHistory(_ sender: Any?) {
        workspaceViewController.showComparisonHistory()
    }

    @objc public func showColumnsAction(_ sender: Any?) {
        workspaceViewController.setViewMode(.columns)
    }

    @objc public func showGridAction(_ sender: Any?) {
        workspaceViewController.setViewMode(.grid)
    }

    @objc public func toggleTaskDrawerAction(_ sender: Any?) {
        if isInspectorCollapsed {
            showDrawer(taskID: unreadFailures > 0 ? lastFailureID : nil)
        } else {
            closeDrawer()
        }
    }

    private func showDrawer(taskID: String? = nil, focus: Bool = true) {
        stopAutomaticClose()
        let drawer = inspectorViewController.drawer
        if let taskID, taskCenter.completedTasks.contains(where: { $0.id == taskID }) {
            drawer.history = true
            drawer.expanded.insert(taskID)
            drawer.selected = taskID
        } else {
            let history = !taskCenter.hasActiveTasks && !taskCenter.completedTasks.isEmpty
            if drawer.history != history { drawer.selected = nil }
            drawer.history = history
        }
        splitViewController.setInspectorCollapsed(false, animated: true)
        if focus { drawer.focus() }
    }

    private func closeDrawer() {
        stopAutomaticClose()
        closedDrawer = true
        splitViewController.setInspectorCollapsed(true, animated: true)
        workspaceViewController.focusActivePaneNow()
    }

    private func stopAutomaticClose() {
        automaticQueue = nil
        automaticClose?.cancel()
        automaticClose = nil
    }

    private func followQueueAfterFailure() {
        // A failure itself stays visible. Only a subsequent success that drains
        // this same queue may close a drawer opened by the app.
        let outstanding = Set(taskCenter.activeTasks.map(\.id))
        guard !outstanding.isEmpty else { return }
        let existing = Set(taskCenter.tasks.map(\.id))
        automaticQueue = taskCenter.$tasks.dropFirst().sink { [weak self] tasks in
            guard let self else { return }
            if tasks.contains(where: { !existing.contains($0.id) }) {
                self.stopAutomaticClose()
                return
            }
            guard !tasks.contains(where: { $0.status == .pending || $0.status == .running }) else { return }
            guard let last = tasks.first(where: { outstanding.contains($0.id) }), last.status == .completed else {
                self.stopAutomaticClose()
                return
            }
            guard self.automaticClose == nil else { return }
            self.automaticClose = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                self.stopAutomaticClose()
                if !self.taskCenter.hasActiveTasks && !self.isInspectorCollapsed {
                    self.splitViewController.setInspectorCollapsed(true, animated: true)
                }
            }
        }
    }

    @objc private func historyCleared(_ notification: Notification) {
        guard let center = notification.object as? TaskCenter, center === taskCenter else { return }
        stopAutomaticClose()
        unreadFailures = 0
        lastFailureID = nil
        capsuleView?.setFailures(0)
        notices.dismissTasks()
    }

    @objc private func taskFinished(_ notification: Notification) {
        guard let center = notification.object as? TaskCenter, center === taskCenter,
              let task = notification.userInfo?["task"] as? FileTaskSnapshot,
              let window, window.isMainWindow, !workspaceViewController.isClosed else { return }
        if task.status == .failed && isInspectorCollapsed {
            lastFailureID = task.id
            if !openedFailure && !closedDrawer {
                openedFailure = true
                showDrawer(taskID: task.id, focus: false)
                followQueueAfterFailure()
            } else {
                unreadFailures += 1
                capsuleView?.setFailures(unreadFailures)
            }
        }
        var undo: (() -> Void)?
        if task.status == .completed, workspaceViewController.canUndoFiles,
           (core as? LiveFilemanCore)?.undoableTaskID == task.id {
            undo = { [weak self] in self?.workspaceViewController.undoFiles(taskID: task.id) }
        }
        notices.show(task, in: workspaceViewController.view, undo: undo) { [weak self] in
            self?.showDrawer(taskID: task.id)
        }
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
        if quickJumpController != nil { closeQuickJump() }
        else { showQuickJumpPanel() }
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
        workspaceViewController.returnFromTool()
    }

    @objc public func copySelectedPathAction(_ sender: Any?) {
        workspaceViewController.copySelectedPaths()
    }

    public override func cancelOperation(_ sender: Any?) {
        if quickJumpController != nil {
            closeQuickJump()
            return
        }
        if !isInspectorCollapsed, let responder = window?.firstResponder as? NSView,
           responder.isDescendant(of: inspectorViewController.view) {
            closeDrawer()
            return
        }
        if workspaceViewController.hasOverlay {
            if let picture = workspaceViewController.activeTab.tool as? PictureModel {
                picture.escape()
            } else if let model = workspaceViewController.activeTab.tool as? ComparisonModel, model.isFolder {
                if model.fileView != nil { model.back() }
                else { model.selection.removeAll(); model.focus = nil }
            } else if let search = workspaceViewController.activeTab.tool as? ContentSearchModel, search.selected != nil {
                search.dismissPreview()
            } else {
                workspaceViewController.returnFromTool()
            }
            return
        }
        if !workspaceViewController.activeState.query.isEmpty {
            workspaceViewController.setSearchQuery("")
            searchItem?.searchField.stringValue = ""
            return
        }
        if !splitViewController.isInspectorCollapsed {
            closeDrawer()
            return
        }
        super.cancelOperation(sender)
    }

    @objc public func reloadComparison(_ sender: Any?) {
        (workspaceViewController.activeTab.tool as? ComparisonModel)?.reload()
    }

    @objc public func nextChange(_ sender: Any?) { (workspaceViewController.activeTab.tool as? ComparisonModel)?.step(1) }
    @objc public func previousChange(_ sender: Any?) { (workspaceViewController.activeTab.tool as? ComparisonModel)?.step(-1) }

    @objc private func startComparison() { workspaceViewController.run(.compare) }

    @objc public func fileCommand(_ sender: NSMenuItem) {
        guard !(window?.firstResponder is NSTextView) else { return }
        if let raw = sender.representedObject as? String, let command = FileCommand(rawValue: raw) {
            workspaceViewController.run(command)
        }
    }

    @objc(undo:) public func undoFiles(_ sender: Any?) {
        guard !(window?.firstResponder is NSTextView) else { return }
        workspaceViewController.undoFiles()
    }

    @objc(cut:) public func cutFiles(_ sender: Any?) { workspaceViewController.run(.cut) }
    @objc(copy:) public func copyFiles(_ sender: Any?) { workspaceViewController.run(.copy) }
    @objc(paste:) public func pasteFiles(_ sender: Any?) { workspaceViewController.run(.paste) }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleSubfolderSearch) || menuItem.action == #selector(searchByTag) {
            if menuItem.action == #selector(toggleSubfolderSearch) {
                menuItem.state = workspaceViewController.activeState.recursiveSearch ? .on : .off
            }
            return workspaceViewController.canPerform(.recursiveSearch)
        }
        if menuItem.action == #selector(fileCommand(_:)),
           let raw = menuItem.representedObject as? String, let command = FileCommand(rawValue: raw) {
            guard !(window?.firstResponder is NSTextView) else { return false }
            if command == .favorite {
                menuItem.title = L10n.t(workspaceViewController.isFavorite ? "native.file.unpin" : "native.file.favorite")
            }
            if command == .inlinePreview { menuItem.state = workspaceViewController.activeState.inlinePreview ? .on : .off }
            if let points = command.gridPoints {
                let state = workspaceViewController.activeState
                menuItem.state = state.viewMode == .grid && state.iconPoints == points ? .on : .off
            }
            if command == .recursiveSearch { menuItem.state = workspaceViewController.activeState.recursiveSearch ? .on : .off }
            if command == .hidden { menuItem.state = workspaceViewController.showHidden ? .on : .off }
            return workspaceViewController.canPerform(command)
        }
        if menuItem.action == #selector(undoFiles(_:)) {
            return !(window?.firstResponder is NSTextView) && workspaceViewController.canUndoFiles
        }
        if menuItem.action == #selector(cutFiles(_:)) { return workspaceViewController.canPerform(.cut) }
        if menuItem.action == #selector(copyFiles(_:)) { return workspaceViewController.canPerform(.copy) }
        if menuItem.action == #selector(pasteFiles(_:)) { return workspaceViewController.canPerform(.paste) }
        switch menuItem.action {
        case #selector(closeTabAction(_:)):
            return workspaceViewController.hasOverlay || workspaceViewController.canCloseTab
        case #selector(goBackAction(_:)):
            return lastToolbarState?.canGoBack ?? false
        case #selector(goForwardAction(_:)):
            return lastToolbarState?.canGoForward ?? false
        case #selector(goToEnclosingFolderAction(_:)):
            return !(lastToolbarState?.isOverlayOpen ?? false)
        case #selector(showListAction(_:)):
            menuItem.state = lastToolbarState?.viewMode == .list ? .on : .off
            return !(lastToolbarState?.isOverlayOpen ?? false)
        case #selector(showComparisonHistory(_:)):
            return !launchConfig.useMock && !workspaceViewController.hasOverlay
        case #selector(showColumnsAction(_:)):
            menuItem.state = lastToolbarState?.viewMode == .columns ? .on : .off
            return !(lastToolbarState?.isOverlayOpen ?? false)
        case #selector(showGridAction(_:)):
            menuItem.state = lastToolbarState?.viewMode == .grid ? .on : .off
            return !(lastToolbarState?.isOverlayOpen ?? false)
        case #selector(cycleTabAction(_:)), #selector(chooseTabAction(_:)):
            return workspaceViewController.canCloseTab && (!workspaceViewController.hasOverlay || workspaceViewController.showingTool)
        case #selector(reloadComparison(_:)):
            guard let model = workspaceViewController.activeTab.tool as? ComparisonModel else { return false }
            return model.isFolder && model.fileView == nil && !model.busy && window?.attachedSheet == nil
        case #selector(previousChange(_:)), #selector(nextChange(_:)):
            guard let model = workspaceViewController.activeTab.tool as? ComparisonModel else { return false }
            return model.fileView == nil || model.fileView?.text?.blocks.isEmpty == false
        case #selector(toggleHorizontalSplitAction(_:)):
            let tab = workspaceViewController.activeTab
            menuItem.state = tab.stacked && tab.rightPaneVisible ? .on : .off
            return !workspaceViewController.hasOverlay
        case #selector(toggleDualPaneAction(_:)):
            return !(lastToolbarState?.isOverlayOpen ?? false)
        case #selector(toggleTaskDrawerAction(_:)):
            menuItem.state = isInspectorCollapsed ? .off : .on
            return true
        case #selector(focusSearchAction(_:)):
            return lastToolbarState?.isSearchEnabled ?? true
        case #selector(showQuickJumpAction(_:)):
            return canShowQuickJump
        case #selector(openMediaPOCAction(_:)), #selector(openLogPOCAction(_:)), #selector(openStressPOCAction(_:)):
            return !workspaceViewController.hasOverlay
        case #selector(returnToFilePanesAction(_:)):
            return workspaceViewController.hasOverlay
        case #selector(copySelectedPathAction(_:)):
            return !workspaceViewController.hasOverlay && !workspaceViewController.activeState.path.isEmpty
        case #selector(newTabAction(_:)):
            return !workspaceViewController.hasOverlay || workspaceViewController.showingTool
        default:
            return true
        }
    }

    // MARK: - QuickJump

    private var canShowQuickJump: Bool {
        !workspaceViewController.hasOverlay || workspaceViewController.showingTool
    }

    func makeQuickJumpCommands() -> [QuickJumpCommand] {
        if let search = workspaceViewController.activeTab.tool as? ContentSearchModel, search.canSearch {
            return [QuickJumpCommand(id: "search.rerun", title: L10n.t("native.grep.rerun"),
                                     symbol: "arrow.clockwise") { [weak self, weak search] in
                guard let search, self?.workspaceViewController.activeTab.tool === search else { return }
                search.start()
            }]
        }
        var commands = [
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
                symbol: "rectangle.split.2x1", keywords: ["双栏", "split", "dual pane"]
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
                id: "columns",
                title: L10n.t("filePane.view.columns"),
                symbol: "rectangle.split.3x1", keywords: ["分栏", "多列", "columns"]
            ) { [weak self] in
                self?.workspaceViewController.setViewMode(.columns)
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
        if !launchConfig.useMock {
            commands.append(QuickJumpCommand(id: "newTab", title: L10n.t("native.menu.newTab"), symbol: "plus.square") { [weak self] in
                self?.newTabAction(nil)
            })
            if workspaceViewController.canCloseTab {
                commands.append(QuickJumpCommand(id: "closeTab", title: L10n.t("native.menu.closeTab"), symbol: "xmark.square") { [weak self] in
                    self?.closeTabAction(nil)
                })
            }
            for mode in AppearanceMode.allCases {
                commands.append(QuickJumpCommand(id: "appearance." + mode.rawValue,
                    title: L10n.t("settings.appearance") + " · " + L10n.t(mode.titleKey), symbol: "circle.lefthalf.filled") {
                        AppearanceManager.shared.apply(mode)
                    })
            }
            let actions: [(FileCommand, String)] = [(.refresh, "arrow.clockwise"), (.hidden, "eye"),
                (.analyzeText, "doc.text"), (.checksum, "checkmark.seal"), (.findDuplicates, "doc.on.doc"),
                (.inlinePreview, "sidebar.right"), (.terminal, "terminal"), (.revealFolder, "folder"), (.copyFolder, "doc.on.doc"),
                (.fromClipboard, "doc.on.clipboard"), (.searchNames, "doc.text.magnifyingglass"), (.deviceScreenshot, "camera"),
                (.deviceLog, "terminal"), (.installHAP, "square.and.arrow.down"), (.installAPK, "square.and.arrow.down")]
            for (action, icon) in actions where workspaceViewController.canPerform(action) {
                commands.append(QuickJumpCommand(id: action.rawValue, title: L10n.t("native.file." + action.rawValue),
                                                symbol: icon) { [weak self] in self?.workspaceViewController.run(action) })
            }
        }
        if !launchConfig.useMock {
            commands.append(QuickJumpCommand(id: "compare.recent", title: cmp("recent"),
                                             symbol: "clock.arrow.circlepath") { [weak self] in
                self?.workspaceViewController.showComparisonHistory()
            })
        }
        if workspaceViewController.canPerform(.compare) {
            commands.append(QuickJumpCommand(id: "compare", title: L10n.t("native.file.compare"),
                                             symbol: "rectangle.split.2x1") { [weak self] in
                self?.workspaceViewController.run(.compare)
            })
        }
        if workspaceViewController.canPerform(.analyzeSpace) {
            commands.append(QuickJumpCommand(id: "space", title: L10n.t("native.file.analyzeSpace"),
                                             symbol: "rectangle.split.3x3") { [weak self] in
                self?.workspaceViewController.run(.analyzeSpace)
            })
        }
        if workspaceViewController.canPerform(.searchContent) {
            commands.append(QuickJumpCommand(id: "search.contents", title: L10n.t("native.file.searchContent"),
                                             symbol: "text.magnifyingglass") { [weak self] in
                self?.workspaceViewController.run(.searchContent)
            })
        }
        if workspaceViewController.showingTool {
            return commands.filter { !["dual", "grid", "list", "columns", "media", "log", "compare.recent"].contains($0.id) }
        }
        return launchConfig.useMock ? commands : commands.filter { !["media", "log"].contains($0.id) }
    }

    private func showQuickJumpPanel() {
        guard quickJumpController == nil, canShowQuickJump else { return }
        let controller = QuickJumpController(
            core: core,
            parentWindow: window,
            commands: makeQuickJumpCommands(),
            deviceID: workspaceViewController.showingTool ? "local" : workspaceViewController.activeState.deviceId,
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
