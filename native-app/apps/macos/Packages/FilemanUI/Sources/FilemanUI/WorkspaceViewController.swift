import AppKit
import FilemanCoreFFI
import FilemanHost
import Foundation
import QuartzCore

struct WorkspaceToolbarState: Equatable {
    var title: String
    var subtitle: String
    var canGoBack: Bool
    var canGoForward: Bool
    var viewMode: PaneViewMode
    var rightPaneVisible: Bool
    var sort: SortSpec
    var query: String
    var isOverlayOpen: Bool
    var canCloseTab: Bool
    var tabCount: Int
    var isSearchEnabled: Bool
    var isBusyWithOverlay: Bool
}

@MainActor
final class WorkspaceViewController: NSViewController, FilePaneDelegate {
    var onStateChange: ((WorkspaceToolbarState) -> Void)?
    var onActiveQuerySync: ((String) -> Void)?
    var onContentReady: (() -> Void)?

    lazy var logLibrary = LogLibrary.shared
    lazy var comparisonHistory = ComparisonHistory.shared
    var clipboard = SystemPasteboardService.shared
    let taskCenter: TaskCenter
    let core: FilemanCoreClient
    var showHidden = UserDefaults.standard.bool(forKey: "fileman.showHidden")
    var infoWindows = [String: FileInfoWindow]()
    var installationPort: UInt16?
    var installationNotice: NSView?
    var packageLookup: Task<Void, Never>?
    var directoryObservers = [String: DirectoryObserver]()
    var remoteRefresh: Task<Void, Never>?
    var refreshTasks = [String: Task<Void, Never>]()
    var onSidebarRefresh: (([SidebarSectionModel]) -> Void)?
    var bootstrap: WorkspaceBootstrap
    private let iconProvider: SystemIconProvider
    lazy var mediaThumbnails = MediaThumbnails(core: core)
    let launchConfig: LaunchConfiguration

    private(set) var tabs: [TabSession] = []
    private(set) var activeTabIndex = 0

    let tabStrip = TabStripView()
    var createTabWindow: ((WorkspaceBootstrap) -> MainWindowController?)?
    private var showingDropTarget = false
    private var tabStripHeightConstraint: NSLayoutConstraint?
    private let contentContainer = NSView()
    private var dualPaneVC: DualPaneViewController!
    private var overlayVC: NSViewController?
    private var overlayTitle: String?
    private var overlaySubtitle: String?
    private var activePreviewHandle: PreviewFileHandle?
    private var searchTask: Task<Void, Never>?

    private var lastSyncedQuery = ""
    private var didEqualizePanes = false
    private var lastDebugLayoutSize: NSSize = .zero

    private var startupPendingCount = 0
    private var startupCompleted = false
    private var readySignaled = false

    var activeTab: TabSession {
        tabs[min(activeTabIndex, tabs.count - 1)]
    }

    var activeState: PaneState {
        activeTab.activeState
    }

    private(set) var isClosed = false

    func windowWillClose() {
        dualPaneVC?.leftPane.stopPreview()
        dualPaneVC?.rightPane.stopPreview()
        isClosed = true
        packageLookup?.cancel()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        searchTask?.cancel()
        remoteRefresh?.cancel()
        for task in refreshTasks.values { task.cancel() }
        refreshTasks.removeAll()
        directoryObservers.removeAll()
        for tab in tabs {
            tab.tool?.close()
            tab.left.gitTask?.cancel()
            tab.right.gitTask?.cancel()
            tab.left.loadGeneration += 1
            tab.right.loadGeneration += 1
        }
        closeOverlay()
    }

    var showingTool: Bool { activeTab.tool != nil }
    var hasOverlay: Bool { overlayVC != nil }
    var canCloseTab: Bool { tabs.count > 1 }

    init(
        core: FilemanCoreClient,
        taskCenter: TaskCenter,
        bootstrap: WorkspaceBootstrap,
        iconProvider: SystemIconProvider,
        launchConfig: LaunchConfiguration
    ) {
        self.taskCenter = taskCenter
        self.core = core
        self.bootstrap = bootstrap
        self.iconProvider = iconProvider
        self.launchConfig = launchConfig
        super.init(nibName: nil, bundle: nil)
        buildInitialTabs()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        remoteRefresh?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Session construction

    var session: Data? {
        guard !launchConfig.useMock else { return nil }
        return try? JSONEncoder().encode(WindowSession(tabs: tabs, index: activeTabIndex))
    }

    private func buildInitialTabs() {
        if !launchConfig.useMock, let data = launchConfig.windowSession,
           let saved = try? JSONDecoder().decode(WindowSession.self, from: data),
           !saved.tabs.isEmpty, saved.tabs.indices.contains(saved.index) {
            func restore(_ pane: WindowSession.Pane, side: PaneSide) -> PaneState {
                let path = pane.path
                let location = PaneLocation(deviceId: "local", path: path)
                let id = bootstrap.sections.flatMap(\.entries).first { $0.deviceId == "local" && $0.path == path }?.id
                let state = makePaneState(side: side, location: location, sidebarID: id)
                state.viewMode = pane.view
                state.iconPoints = min(128, max(40, pane.iconPoints ?? 64))
                state.previewWidth = min(900, max(140, pane.previewWidth ?? 360))
                state.inlinePreview = pane.inlinePreview ?? false
                state.sort = pane.sort
                return state
            }
            tabs = saved.tabs.map { savedTab in
                let tab = TabSession(left: restore(savedTab.left, side: .left), right: restore(savedTab.right, side: .right))
                tab.stacked = savedTab.stacked
                tab.pinned = savedTab.pinned ?? false
                tab.alias = savedTab.alias
                tab.rightPaneVisible = savedTab.dual
                tab.activeSide = savedTab.dual ? savedTab.side : .left
                return tab
            }
            activeTabIndex = saved.index
            return
        }
        var leftLocation = bootstrap.defaultLeft
        var leftSidebarID = bootstrap.sections.flatMap(\.entries).first { $0.path == leftLocation.path }?.id

        if launchConfig.openStress,
           let stress = bootstrap.sections.flatMap(\.entries).first(where: { $0.titleKey == "native.sidebar.stress" }) {
            leftLocation = PaneLocation(
                deviceId: stress.deviceId,
                path: stress.path,
                title: L10n.t("native.sidebar.stress")
            )
            leftSidebarID = stress.id
        }

        let left = makePaneState(side: .left, location: leftLocation, sidebarID: leftSidebarID)
        let right = makePaneState(side: .right, location: bootstrap.defaultRight, sidebarID: nil)
        if launchConfig.gridInitially {
            left.viewMode = .grid
        }
        tabs = [TabSession(left: left, right: right)]

        let extraTabs = max(0, launchConfig.openTabs - 1)
        if extraTabs > 0 {
            for _ in 0..<extraTabs {
                let cloneLeft = makePaneState(
                    side: .left,
                    location: PaneLocation(deviceId: left.deviceId, path: left.path, title: left.title),
                    sidebarID: left.sidebarID
                )
                cloneLeft.viewMode = left.viewMode
                cloneLeft.sort = left.sort
                let cloneRight = makePaneState(
                    side: .right,
                    location: PaneLocation(deviceId: right.deviceId, path: right.path, title: right.title),
                    sidebarID: nil
                )
                cloneRight.sort = right.sort
                tabs.append(TabSession(left: cloneLeft, right: cloneRight))
            }
            activeTabIndex = tabs.count - 1
        }
    }

    private func makePaneState(side: PaneSide, location: PaneLocation, sidebarID: String?) -> PaneState {
        let device = bootstrap.devices.first(where: { $0.id == location.deviceId })
        let state = PaneState(
            side: side,
            location: location,
            deviceName: device?.name ?? location.deviceId,
            deviceType: device?.deviceType ?? .local,
            capabilities: device?.capabilities ?? .local,
            sidebarID: sidebarID
        )
        if !launchConfig.useMock,
           let mode = PaneViewMode(rawValue: UserDefaults.standard.string(forKey: "fileman.defaultView") ?? "") {
            state.viewMode = mode
        }
        if location.path == "/" && device?.deviceType == .local {
            state.title = "Macintosh HD"
        }
        return state
    }

    // MARK: - View lifecycle

    override func loadView() {
        let root = ThemeSurface(.workspace)
        root.wantsLayer = true
        view = root

        let tab = activeTab
        dualPaneVC = DualPaneViewController(
            leftState: tab.left,
            rightState: tab.right,
            iconProvider: iconProvider,
            delegate: self
        )

        tabStrip.workspace = self
        NotificationCenter.default.addObserver(self, selector: #selector(tabDragVisibility(_:)),
                                               name: TabStripView.visibilityChanged, object: nil)
        tabStrip.translatesAutoresizingMaskIntoConstraints = false
        tabStrip.onSelect = { [weak self] id in
            guard let self, let index = self.tabs.firstIndex(where: { $0.id == id }) else { return }
            self.activateTab(index: index)
        }
        tabStrip.onClose = { [weak self] id in self?.closeTab(id: id) }
        tabStrip.onAdd = { [weak self] in self?.newTab() }
        tabStrip.onCloseOthers = { [weak self] id in self?.closeOtherTabs(keeping: id) }
        tabStrip.onCloseRight = { [weak self] id in self?.closeTabsRight(of: id) }
        root.addSubview(tabStrip)
        let tabTop = tabStrip.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor)
        root.inset = tabTop
        let height = tabStrip.heightAnchor.constraint(equalToConstant: 0)
        tabStripHeightConstraint = height

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(contentContainer)

        NSLayoutConstraint.activate([
            tabStrip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabStrip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabTop,
            height,

            contentContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentContainer.topAnchor.constraint(equalTo: tabStrip.bottomAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        addChild(dualPaneVC)
        let dualView = dualPaneVC.view
        dualView.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(dualView)
        dualView.pinEdges(to: contentContainer)

        if !launchConfig.useMock {
            for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                         NSWorkspace.didRenameVolumeNotification] {
                NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(volumeChanged(_:)),
                                                                  name: name, object: nil)
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(hiddenSettingChanged),
                                               name: .filemanHiddenChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(observeVisibleDirectories),
                                               name: .filemanRefreshChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshMetadata),
                                               name: .filemanMetadataChanged, object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(showTabBarSettingChanged),
            name: .filemanShowTabBarDidChange,
            object: nil
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let tab = activeTab
        dualPaneVC.setStacked(tab.stacked)
        dualPaneVC.setRightVisible(tab.rightPaneVisible, animated: false)
        updatePaneFocus()
        refreshTabStrip()
        startupPendingCount = tab.rightPaneVisible ? 2 : 1
        loadState(tab.left, clearEntries: true, resetScroll: true, trackStartup: true)
        if tab.rightPaneVisible {
            loadState(tab.right, clearEntries: true, resetScroll: true, trackStartup: true)
        }
        onActiveQuerySync?(tab.activeState.query)
        notifyStateChanged()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if !didEqualizePanes {
            didEqualizePanes = true
            dualPaneVC.equalizePanesIfNeeded()
        }
        focusActivePaneIfWindowAvailable()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if !didEqualizePanes, view.bounds.width > 0 {
            didEqualizePanes = true
            dualPaneVC.equalizePanesIfNeeded()
        }
        if ProcessInfo.processInfo.environment["FILEMAN_DEBUG_LAYOUT"] == "1", view.bounds.size != lastDebugLayoutSize {
            lastDebugLayoutSize = view.bounds.size
            print("LAYOUT workspace=\(NSStringFromRect(view.frame)) left={\(dualPaneVC.leftPane.debugLayoutSummary)} right={\(dualPaneVC.rightPane.debugLayoutSummary)}")
        }
    }

    @objc private func volumeChanged(_ notification: Notification) {
        refreshMetadata()
    }

    @objc private func hiddenSettingChanged() {
        let enabled = UserDefaults.standard.bool(forKey: "fileman.showHidden")
        guard enabled != showHidden else { return }
        showHidden = enabled
        refreshVisible()
    }

    @objc private func showTabBarSettingChanged() {
        refreshTabStrip()
    }

    // MARK: - Loading

    func loadState(
        _ state: PaneState,
        clearEntries: Bool,
        resetScroll: Bool,
        trackStartup: Bool = false,
        backgroundRefresh: Bool = false,
        revealPath: String? = nil
    ) {
        guard !isClosed else { return }
        state.gitTask?.cancel()
        if clearEntries || state.deviceId != "local" || state.git?.directory != state.path {
            state.git = nil
        }
        state.loadGeneration += 1
        let generation = state.loadGeneration
        let deviceId = state.deviceId
        let path = state.path
        let sort = state.sort
        let query = state.query
        let includeHidden = showHidden || revealPath.map { ($0 as NSString).lastPathComponent.hasPrefix(".") } == true
        state.isLoading = true
        state.loadError = nil
        if clearEntries {
            state.replaceEntries([], reset: true)
            state.totalCount = 0
        }
        if !backgroundRefresh {
            pane(for: state)?.bind(state: state, resetScroll: resetScroll)
            refreshTabStrip()
            notifyStateChanged()
        }

        Task { @MainActor [weak self, core] in
            guard let self else { return }
            let loadStarted = CACurrentMediaTime()
            do {
                async let listing = core.listDirectory(
                    deviceId: deviceId,
                    path: path,
                    sort: sort,
                    query: query.isEmpty ? nil : query,
                    showHidden: includeHidden
                )
                async let segments = core.pathSegments(deviceId: deviceId, path: path)
                let (result, resolvedSegments) = try await (listing, segments)
                guard state.loadGeneration == generation else {
                    if trackStartup { self.startupLoadFinished() }
                    return
                }
                if backgroundRefresh && state.didInitialLoad && state.entries == result.entries {
                    state.isLoading = false
                    self.refreshGit(state, invalidate: true)
                    return
                }
                if let revealPath { state.selectAfterRefresh([revealPath]) }
                state.replaceEntries(result.entries, reset: clearEntries && revealPath == nil)
                state.totalCount = result.totalCount
                state.segments = resolvedSegments
                if !backgroundRefresh, !state.isArchive, state === self.activeState, !self.showingTool,
                   !self.launchConfig.useMock, resetScroll, let live = self.core as? LiveFilemanCore {
                    live.recordLocation(device: deviceId, name: state.deviceName, path: path)
                }
                if let last = resolvedSegments.last {
                    state.title = last.label
                }
                state.isLoading = false
                state.loadError = nil
                state.didInitialLoad = true
                self.refreshGit(state, invalidate: backgroundRefresh)
                if result.entries.count >= 100_000 {
                    let ms = Int(((CACurrentMediaTime() - loadStarted) * 1000).rounded())
                    let line = "FILEMAN_STRESS_LOAD rows=\(result.entries.count) list_ms=\(ms)"
                    print(line)
                    fflush(stdout)
                    LaunchConfiguration.current.writeMetrics(line)
                }
                let listReady = CACurrentMediaTime()
                self.observeVisibleDirectories()
                let beforeBind = CACurrentMediaTime()
                if let pane = self.pane(for: state) {
                    pane.bind(state: state, resetScroll: resetScroll)
                }
                let afterBind = CACurrentMediaTime()
                self.refreshTabStrip()
                if state === self.activeState {
                    self.onActiveQuerySync?(state.query)
                }
                self.notifyStateChanged()
                if result.entries.count >= 100_000, ProcessInfo.processInfo.environment["FILEMAN_BENCH_WINDOW"] == "1" {
                    print("FILEMAN_BIND watch_ms=\((beforeBind-listReady)*1000) bind_ms=\((afterBind-beforeBind)*1000) toolbar_ms=\((CACurrentMediaTime()-afterBind)*1000)")
                }
                if trackStartup { self.startupLoadFinished() }
            } catch {
                guard state.loadGeneration == generation else {
                    if trackStartup { self.startupLoadFinished() }
                    return
                }
                state.isLoading = false
                state.git = nil
                state.loadError = self.mapLoadError(error, state: state)
                let fallback = try? await core.pathSegments(deviceId: deviceId, path: path)
                guard state.loadGeneration == generation else {
                    if trackStartup { self.startupLoadFinished() }
                    return
                }
                state.segments = fallback ?? state.segments
                self.observeVisibleDirectories()
                if clearEntries || deviceId != "local" {
                    state.replaceEntries([], reset: true)
                    state.totalCount = 0
                }
                if let pane = self.pane(for: state) {
                    pane.bind(state: state, resetScroll: resetScroll)
                }
                self.refreshTabStrip()
                self.notifyStateChanged()
                if trackStartup { self.startupLoadFinished() }
            }
        }
    }

    private func mapLoadError(_ error: Error, state: PaneState) -> PaneLoadError {
        guard let coreError = error as? CoreError else {
            return .failed(message: error.localizedDescription)
        }
        switch coreError {
        case .deviceOffline:
            return .offline(deviceName: state.deviceName)
        case .pairingRequired:
            return .pairing(deviceName: state.deviceName)
        case .notFound(let path):
            return .failed(message: path)
        case .permissionDenied(let detail):
            return .failed(message: detail)
        case .authRequired(let deviceId):
            return .offline(deviceName: deviceId)
        case .readOnlyPath(let path):
            return .failed(message: path)
        case .fileTooLarge(let maxBytes):
            return .failed(message: ByteCountFormatter.string(fromByteCount: Int64(maxBytes), countStyle: .file))
        case .unsupportedCapability(let cap):
            return .failed(message: cap)
        case .toolMissing(let tool):
            return .failed(message: tool)
        case .cancelled:
            return .failed(message: "cancelled")
        case .io(let detail), .protocolError(let detail):
            return .failed(message: detail)
        }
    }

    func pane(for state: PaneState) -> FilePaneViewController? {
        if dualPaneVC.leftPane.state === state { return dualPaneVC.leftPane }
        if dualPaneVC.rightPane.state === state { return dualPaneVC.rightPane }
        return nil
    }

    // MARK: - Startup / ready orchestration

    private func startupLoadFinished() {
        startupPendingCount = max(0, startupPendingCount - 1)
        guard startupPendingCount == 0, !startupCompleted else { return }
        startupCompleted = true
        runLaunchConfigurationAfterStartup()
    }

    private func runLaunchConfigurationAfterStartup() {
        let tab = activeTab
        if let selectName = launchConfig.selectName,
           let index = tab.left.entries.firstIndex(where: { $0.name == selectName }) {
            dualPaneVC.leftPane.selectEntry(at: index)
            dualPaneVC.leftPane.focusCurrentRepresentation()
        } else if let row = launchConfig.selectRow {
            dualPaneVC.leftPane.selectEntry(at: row)
            dualPaneVC.leftPane.focusCurrentRepresentation()
        }

        if launchConfig.openMedia {
            openMediaPOC(
                paused: launchConfig.mediaPaused || launchConfig.mediaTime != nil,
                time: launchConfig.mediaTime,
                muted: launchConfig.mediaMuted,
                notifyReady: true
            )
        } else if launchConfig.openLog {
            openLogPOC(
                entryName: "gateway-12-23.log",
                autoBenchmark: launchConfig.screenshotMode,
                notifyReady: true
            )
        } else if launchConfig.openStress && launchConfig.screenshotMode {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let line = await self.dualPaneVC.leftPane.runTableScrollBenchmark()
                print(line)
                fflush(stdout)
                LaunchConfiguration.current.writeMetrics(line)
                self.signalReady()
            }
        } else {
            signalReady()
        }
    }

    private func signalReady() {
        guard !readySignaled else { return }
        readySignaled = true
        onContentReady?()
    }

    private func signalReadyAfterDelay(_ delay: Duration = .milliseconds(600)) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            self?.signalReady()
        }
    }

    // MARK: - Toolbar state

    private func notifyStateChanged() {
        guard isViewLoaded else { return }
        let state = activeState
        let overlayOpen = overlayVC != nil
        let toolbarState = WorkspaceToolbarState(
            title: overlayOpen ? (overlayTitle ?? state.displayTitle()) : state.displayTitle(),
            subtitle: overlayOpen ? (overlaySubtitle ?? state.deviceName) : state.deviceName,
            canGoBack: overlayOpen ? false : state.canGoBack,
            canGoForward: overlayOpen ? false : state.canGoForward,
            viewMode: state.viewMode,
            rightPaneVisible: activeTab.rightPaneVisible,
            sort: state.sort,
            query: overlayOpen ? "" : state.query,
            isOverlayOpen: overlayOpen,
            canCloseTab: tabs.count > 1,
            tabCount: tabs.count,
            isSearchEnabled: !overlayOpen,
            isBusyWithOverlay: overlayOpen
        )
        onStateChange?(toolbarState)
        if lastSyncedQuery != toolbarState.query {
            lastSyncedQuery = toolbarState.query
            onActiveQuerySync?(toolbarState.query)
        }
    }

    private func updatePaneFocus() {
        guard isViewLoaded else { return }
        let side = activeTab.activeSide
        let rightVisible = activeTab.rightPaneVisible
        dualPaneVC.leftPane.isActivePane = side == .left
        dualPaneVC.rightPane.isActivePane = side == .right && rightVisible
    }

    func focusActivePaneIfWindowAvailable() {
        guard overlayVC == nil, let window = view.window, window.isKeyWindow else { return }
        pane(for: activeState)?.focusCurrentRepresentation()
    }

    func focusActivePaneNow() {
        focusActivePaneIfWindowAvailable()
    }

    // MARK: - Tab strip

    @objc private func tabDragVisibility(_ note: Notification) {
        showingDropTarget = note.object != nil
        refreshTabStrip()
    }

    func pictureChanged(_ model: PictureModel) {
        if activeTab.tool === model { updateOverlayTitle(model.title) }
        refreshTabStrip()
    }

    private func refreshTabStrip() {
        guard isViewLoaded else { return }
        let show = showingDropTarget || tabs.count >= 2 || UserDefaults.standard.bool(forKey: SettingsKeys.alwaysShowTabBar)
        tabStripHeightConstraint?.constant = show ? UITuning.tabStripHeight : 0
        tabStrip.isHidden = !show
        guard show else { return }
        let items = tabs.map { tab -> TabDisplayItem in
            let title = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return TabDisplayItem(
                id: tab.id,
                title: (tab.pinned ? "◆ " : "") + (title.isEmpty ? L10n.t("native.tab.untitled") : title)
            )
        }
        tabStrip.configure(tabs: items, activeID: activeTab.id)
    }

    // MARK: - FilePaneDelegate

    func filePaneDidRequestFocus(_ pane: FilePaneViewController) {
        guard overlayVC == nil else { return }
        let side: PaneSide = pane === dualPaneVC.leftPane ? .left : .right
        if side == .right && !activeTab.rightPaneVisible { return }
        guard activeTab.activeSide != side else { return }
        activeTab.activeSide = side
        updatePaneFocus()
        notifyStateChanged()
    }

    func filePane(
        _ pane: FilePaneViewController,
        didRequestNavigateTo location: NavigationLocation,
        recordHistory: Bool
    ) {
        guard let state = stateForPane(pane) else { return }
        navigate(state: state, to: location, recordHistory: recordHistory)
    }

    func filePaneDidRequestBack(_ pane: FilePaneViewController) {
        guard let state = stateForPane(pane), let previous = state.backStack.popLast() else { return }
        state.forwardStack.append(state.currentLocation)
        apply(location: previous, to: state)
        loadState(state, clearEntries: true, resetScroll: true)
        notifyStateChanged()
    }

    func filePaneDidRequestForward(_ pane: FilePaneViewController) {
        guard let state = stateForPane(pane), let next = state.forwardStack.popLast() else { return }
        state.backStack.append(state.currentLocation)
        apply(location: next, to: state)
        loadState(state, clearEntries: true, resetScroll: true)
        notifyStateChanged()
    }

    func filePane(_ pane: FilePaneViewController, didRequestSort sort: SortSpec) {
        filePaneDidRequestFocus(pane)
        applySort(sort)
    }

    func filePane(_ pane: FilePaneViewController, didRequestOpen entry: FileEntry) {
        filePaneDidRequestFocus(pane)
        open(entry: entry)
    }

    func filePane(_ pane: FilePaneViewController, enterColumn path: String, selecting entryPath: String?) {
        guard let state = stateForPane(pane), state.viewMode == .columns else { return }
        filePaneDidRequestFocus(pane)
        navigate(state: state, to: .init(deviceId: state.deviceId, path: path, title: nil, sidebarID: nil),
                 recordHistory: true, revealPath: entryPath)
        pane.focusCurrentRepresentation()
    }

    func filePaneDidChangeSelection(_ pane: FilePaneViewController) {
        notifyStateChanged()
    }

    func filePaneDidRequestClearFilter(_ pane: FilePaneViewController) {
        setSearchQuery("")
    }

    func filePaneDidRequestRetry(_ pane: FilePaneViewController) {
        guard let state = stateForPane(pane) else { return }
        loadState(state, clearEntries: state.entries.isEmpty, resetScroll: true)
    }

    func filePaneDidRequestSwitchPane(_ pane: FilePaneViewController) {
        switchActivePane()
    }

    func filePane(_ pane: FilePaneViewController, didRequestViewMode mode: PaneViewMode) {
        setViewMode(mode)
    }

    func filePane(_ pane: FilePaneViewController, didRequestNavigateToSegment segment: PathSegment) {
        guard let state = stateForPane(pane) else { return }
        let location = NavigationLocation(
            deviceId: state.deviceId,
            path: segment.fullPath,
            title: segment.label,
            sidebarID: nil
        )
        navigate(state: state, to: location, recordHistory: true)
    }

    private func stateForPane(_ pane: FilePaneViewController) -> PaneState? {
        if pane === dualPaneVC.leftPane { return activeTab.left }
        if pane === dualPaneVC.rightPane { return activeTab.right }
        return nil
    }

    // MARK: - Navigation API

    func openSidebarTab(_ entry: SidebarEntry, split: Bool) {
        let current = activeState
        let left = makePaneState(side: .left, location: .init(deviceId: entry.deviceId, path: entry.path), sidebarID: entry.id)
        let right = makePaneState(side: .right, location: .init(deviceId: current.deviceId, path: current.path), sidebarID: current.sidebarID)
        let tab = TabSession(left: left, right: right)
        tab.rightPaneVisible = split
        tabs.append(tab)
        activeTabIndex = tabs.count - 1
        bindActiveTabAndLoadIfNeeded()
    }

    func openSidebarEntry(_ entry: SidebarEntry) {
        if case let .tag(tag) = entry.kind, let live = core as? LiveFilemanCore {
            closeOverlay()
            openTool(TaggedFiles(core: live, tag: tag))
            return
        }
        if showingTool { newTab() }
        closeOverlay()
        if entry.deviceStatus == .disconnected, let live = core as? LiveFilemanCore {
            let device = bootstrap.devices.first { $0.id == entry.deviceId }
            if entry.pairingStatus == .unpaired, let window = view.window {
                if entry.deviceType == .ios {
                    DeviceSheet.present(core: live, on: window, selected: device)
                } else {
                    showFailure(CoreError.pairingRequired(deviceId: entry.deviceId))
                }
                return
            }
            let state = activeState
            let original = state.currentLocation
            Task { [weak self] in
                do {
                    try await live.connect(entry.deviceId)
                    guard let self else { return }
                    let workspace = try await live.workspace()
                    NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
                    guard state === self.activeState, state.currentLocation == original,
                          let connected = workspace.sections.flatMap(\.entries).first(where: { $0.id == entry.id }),
                          connected.deviceStatus == .connected else { return }
                    self.bootstrap = workspace
                    var destination = connected
                    destination.path = entry.path
                    destination.title = entry.title
                    self.openSidebarEntry(destination)
                } catch CoreError.authRequired {
                    if let window = self?.view.window { DeviceSheet.present(core: live, on: window, selected: device) }
                } catch CoreError.pairingRequired where entry.deviceType == .ios {
                    if let window = self?.view.window { DeviceSheet.present(core: live, on: window, selected: device) }
                } catch { self?.showFailure(error) }
            }
            return
        }
        let title = entry.titleKey.map { L10n.t($0) } ?? entry.title
        let location = NavigationLocation(
            deviceId: entry.deviceId,
            path: entry.path,
            title: title,
            sidebarID: entry.id
        )
        let state = activeState
        navigate(state: state, to: location, recordHistory: true)
    }

    func navigate(state: PaneState, to location: NavigationLocation, recordHistory: Bool, revealPath: String? = nil) {
        guard overlayVC == nil else { return }
        guard bootstrap.devices.contains(where: { $0.id == location.deviceId }) || launchConfig.useMock else { return }
        if state.deviceId == location.deviceId && state.path == location.path {
            if state.didInitialLoad && state.loadError == nil { return }
        }
        if recordHistory {
            state.backStack.append(state.currentLocation)
            state.forwardStack.removeAll()
        }
        apply(location: location, to: state)
        loadState(state, clearEntries: true, resetScroll: true, revealPath: revealPath)
        notifyStateChanged()
    }

    private func apply(location: NavigationLocation, to state: PaneState) {
        let device = bootstrap.devices.first(where: { $0.id == location.deviceId })
        state.deviceId = location.deviceId
        state.deviceName = device?.name ?? location.deviceId
        if let device { state.deviceType = device.deviceType }
        state.capabilities = device?.capabilities ?? DeviceCapabilities()
        state.path = location.path
        state.title = location.title ?? (location.path == "/" ? state.deviceName : (location.path as NSString).lastPathComponent)
        if let sidebarID = location.sidebarID {
            state.sidebarID = sidebarID
        }
        state.query = ""
        state.select(rows: [])
        state.segments = []
    }

    func goBack() {
        guard overlayVC == nil, let pane = pane(for: activeState) else { return }
        filePaneDidRequestBack(pane)
    }

    func goForward() {
        guard overlayVC == nil, let pane = pane(for: activeState) else { return }
        filePaneDidRequestForward(pane)
    }

    func goToParent() {
        guard overlayVC == nil else { return }
        let state = activeState
        let original = state.currentLocation
        if let preview = state.packagePreviews[state.path] {
            navigate(state: state, to: preview.origin, recordHistory: true)
            return
        }
        Task { @MainActor [weak self, core] in
            guard let self else { return }
            guard let parent = try? await core.parentPath(deviceId: state.deviceId, path: state.path) else { return }
            guard state === self.activeState, state.currentLocation == original else { return }
            let location = NavigationLocation(
                deviceId: state.deviceId,
                path: parent,
                title: nil,
                sidebarID: self.bootstrap.sections.flatMap(\.entries).first { $0.deviceId == state.deviceId && $0.path == parent }?.id
            )
            self.navigate(state: state, to: location, recordHistory: true)
        }
    }

    func open(entry: FileEntry) {
        guard overlayVC == nil else { return }
        if entry.kind == .symlink && !launchConfig.useMock {
            guard activeState.deviceType == .local else { return }
            let pane = activeState
            let generation = pane.loadGeneration
            Task { [weak self, core] in
                do {
                    let folder = try await core.isDirectory(deviceId: pane.deviceId, path: entry.path)
                    guard let self, self.activeState === pane, pane.loadGeneration == generation else { return }
                    var resolved = entry
                    resolved.kind = folder ? .dir : .file
                    self.open(entry: resolved)
                } catch { self?.showFailure(error) }
            }
            return
        }
        if activeState.deviceType == .local && entry.kind == .dir && !activeState.isArchive && entry.fileExtension == "app" && !launchConfig.useMock {
            SystemPasteboardService.shared.open(URL(fileURLWithPath: entry.path))
            return
        }
        if entry.kind == .dir {
            let state = activeState
            let location = NavigationLocation(
                deviceId: state.deviceId,
                path: entry.path,
                title: entry.name,
                sidebarID: nil
            )
            navigate(state: state, to: location, recordHistory: true)
            return
        }
        let ext = (entry.fileExtension ?? (entry.path as NSString).pathExtension).lowercased()
        let mediaExtensions: Set<String> = ["mkv", "mp4", "mov", "webm", "flv", "m4v", "avi", "wmv", "mpg", "mpeg", "m2ts", "mp3", "aac", "flac", "ogg", "wav", "m4a", "opus", "aiff", "wma"]
        if ["apk", "hap"].contains(ext), !activeState.isArchive, !launchConfig.useMock {
            if activeState.deviceType == .local || activeState.deviceType == (ext == "hap" ? .ohos : .android) {
                offerInstallation([entry], in: activeState, browseIfUnavailable: true)
            } else {
                previewRemotePackage(entry, in: activeState)
            }
            return
        }
        if !launchConfig.useMock, activeState.deviceType == .local, !activeState.isArchive,
           Self.isEditablePicture(entry), activeState.entries.first(where: { $0.path == entry.path })?.kind == .file {
            openPicture(entry)
            return
        }
        if ["zip", "7z", "rar"].contains(ext), activeState.deviceType == .local, !activeState.isArchive, !launchConfig.useMock {
            accessArchive(entry, in: activeState, extract: false)
        } else if !launchConfig.useMock && (HexWindowStore.accepts(entry) || StructuredModel.accepts(entry) || ["log", "logcat", "pdf"].contains(ext) || DocumentPreview.markdown.contains(ext)) {
            if let index = activeState.entries.indexes(matching: [entry.path]).first {
                pane(for: activeState)?.selectEntry(at: index)
                run(.preview)
            }
        } else if mediaExtensions.contains(ext) {
            openMedia(deviceId: activeState.deviceId, path: entry.path, title: entry.name)
        } else if activeState.isArchive || (!launchConfig.useMock && activeState.deviceType != .local) {
            if let index = activeState.entries.firstIndex(where: { $0.path == entry.path }) {
                pane(for: activeState)?.selectEntry(at: index)
            }
            run(.preview)
        } else if ext == "log" && launchConfig.useMock {
            openLogPOC(entryName: entry.name, autoBenchmark: false, notifyReady: false)
        } else if !launchConfig.useMock && activeState.deviceType == .local {
            SystemPasteboardService.shared.open(URL(fileURLWithPath: entry.path))
        }
    }

    // MARK: - Toolbar actions

    func setSearchQuery(_ raw: String) {
        guard overlayVC == nil else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let state = activeState
        guard state.query != trimmed else { return }
        state.query = trimmed
        state.select(rows: [])
        searchTask?.cancel()
        if trimmed.isEmpty {
            loadState(state, clearEntries: false, resetScroll: true)
        } else {
            searchTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, let self, self.tabs.contains(where: { $0.left === state || $0.right === state })
                else { return }
                self.loadState(state, clearEntries: false, resetScroll: true)
            }
        }
        notifyStateChanged()
    }

    func applySort(_ sort: SortSpec) {
        guard overlayVC == nil else { return }
        let state = activeState
        guard state.sort != sort else { return }
        state.sort = sort
        notifyStateChanged()
        loadState(state, clearEntries: false, resetScroll: false)
    }

    func setViewMode(_ mode: PaneViewMode) {
        guard overlayVC == nil else { return }
        let state = activeState
        guard state.viewMode != mode else { return }
        state.viewMode = mode
        if let pane = pane(for: state) {
            pane.bind(state: state, resetScroll: false)
            pane.focusCurrentRepresentation()
        }
        notifyStateChanged()
    }

    func toggleHorizontalSplit() {
        guard overlayVC == nil else { return }
        activeTab.stacked = !activeTab.rightPaneVisible || !activeTab.stacked
        dualPaneVC.setStacked(activeTab.stacked)
        if !activeTab.rightPaneVisible { toggleDualPane() }
        notifyStateChanged()
    }

    func toggleDualPane() {
        guard overlayVC == nil else { return }
        closeOverlay()
        activeTab.rightPaneVisible.toggle()
        dualPaneVC.setRightVisible(activeTab.rightPaneVisible, animated: true)
        observeVisibleDirectories()
        if activeTab.rightPaneVisible {
            if !activeTab.right.isLoading {
                loadState(activeTab.right, clearEntries: !activeTab.right.didInitialLoad, resetScroll: !activeTab.right.didInitialLoad)
            }
            dualPaneVC.equalizePanesIfNeeded()
        } else if activeTab.activeSide == .right {
            activeTab.activeSide = .left
        }
        updatePaneFocus()
        notifyStateChanged()
    }

    func switchActivePane() {
        guard overlayVC == nil, activeTab.rightPaneVisible else { return }
        let newSide: PaneSide = activeTab.activeSide == .left ? .right : .left
        activeTab.activeSide = newSide
        updatePaneFocus()
        notifyStateChanged()
        focusActivePaneIfWindowAvailable()
    }

    // MARK: - Tabs

    func revealToolFile(_ file: ToolFile) {
        let parent = (file.path as NSString).deletingLastPathComponent
        let state = makePaneState(side: .left, location: .init(deviceId: file.deviceID, path: parent), sidebarID: nil)
        let tab = TabSession(left: state, right: makePaneState(side: .right, location: bootstrap.defaultRight, sidebarID: nil))
        tab.rightPaneVisible = false
        tabs.append(tab)
        activeTabIndex = tabs.count - 1
        bindActiveTabAndLoadIfNeeded(revealPath: file.path)
    }

    func openTool(_ tool: any WorkspaceTool) {
        let root = PaneLocation(deviceId: tool.root.deviceID, path: tool.root.path)
        let tab = TabSession(left: makePaneState(side: .left, location: root, sidebarID: nil),
                             right: makePaneState(side: .right, location: bootstrap.defaultRight, sidebarID: nil))
        tab.tool = tool
        tab.rightPaneVisible = false
        tabs.append(tab)
        activeTabIndex = tabs.count - 1
        bindActiveTabAndLoadIfNeeded()
    }

    func returnFromTool() {
        guard showingTool else { closeOverlay(); return }
        if tabs.count > 1 {
            closeActiveTab()
        } else {
            guard confirmPictureChanges([activeTab]) else { return }
            activeTab.tool?.close()
            activeTab.tool = nil
            bindActiveTabAndLoadIfNeeded()
        }
    }

    func newTab() {
        closeOverlay()
        let current = activeState
        let newLeft = makePaneState(
            side: .left,
            location: PaneLocation(deviceId: current.deviceId, path: current.path, title: current.title),
            sidebarID: current.sidebarID
        )
        newLeft.viewMode = current.viewMode
        newLeft.sort = current.sort
        newLeft.inlinePreview = current.inlinePreview
        newLeft.previewWidth = current.previewWidth
        newLeft.iconPoints = current.iconPoints
        let newRight = makePaneState(side: .right, location: bootstrap.defaultRight, sidebarID: nil)
        newRight.sort = current.sort
        let tab = TabSession(left: newLeft, right: newRight)
        tab.stacked = activeTab.stacked
        tab.rightPaneVisible = activeTab.rightPaneVisible
        tabs.append(tab)
        activeTabIndex = tabs.count - 1

        dualPaneVC.leftPane.bind(state: newLeft, resetScroll: true)
        dualPaneVC.rightPane.bind(state: newRight, resetScroll: true)
        dualPaneVC.setStacked(tab.stacked)
        dualPaneVC.setRightVisible(tab.rightPaneVisible, animated: false)
        updatePaneFocus()
        refreshTabStrip()
        loadState(newLeft, clearEntries: true, resetScroll: true)
        if tab.rightPaneVisible {
            loadState(newRight, clearEntries: true, resetScroll: true)
        }
        notifyStateChanged()
        focusActivePaneIfWindowAvailable()
    }

    func jumpInHistory(_ id: UUID, steps: Int) {
        guard steps != 0, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let pane = tabs[index].activeState
        let history = steps < 0 ? pane.backStack : pane.forwardStack
        guard steps.magnitude <= history.count else { return }
        let destination = history[history.count - abs(steps)]
        guard launchConfig.useMock || bootstrap.devices.contains(where: { $0.id == destination.deviceId }) else { return }
        closeOverlay()
        activateTab(index: index)
        let skipped = [pane.currentLocation] + history.suffix(abs(steps) - 1).reversed()
        if steps < 0 {
            pane.backStack.removeLast(-steps)
            pane.forwardStack.append(contentsOf: skipped)
        } else {
            pane.forwardStack.removeLast(steps)
            pane.backStack.append(contentsOf: skipped)
        }
        apply(location: destination, to: pane)
        loadState(pane, clearEntries: true, resetScroll: true)
        onActiveQuerySync?("")
        notifyStateChanged()
    }

    private func groupPinnedTabs() {
        let active = activeTab
        tabs = tabs.filter(\.pinned) + tabs.filter { !$0.pinned }
        activeTabIndex = tabs.firstIndex { $0 === active } ?? 0
    }

    func togglePin(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        tab.pinned.toggle()
        groupPinnedTabs()
        refreshTabStrip()
        notifyStateChanged()
    }

    func renameTab(_ id: UUID, reset: Bool = false) {
        guard let window = view.window, let tab = tabs.first(where: { $0.id == id }) else { return }
        if reset {
            tab.alias = nil
            refreshTabStrip()
            notifyStateChanged()
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.t("native.tabmenu.rename")
        let input = NSTextField(string: tab.title)
        input.frame = .init(x: 0, y: 0, width: 300, height: 24)
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.addButton(withTitle: L10n.t("native.file.confirm"))
        alert.addButton(withTitle: L10n.t("native.file.cancel"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn, self.tabs.contains(where: { $0 === tab }) else { return }
            let value = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            tab.alias = value.isEmpty ? nil : value
            self.refreshTabStrip()
            self.notifyStateChanged()
        }
        input.selectText(nil)
    }

    func detachTab(_ id: UUID, at point: NSPoint? = nil) {
        guard canCloseTab, tabs.contains(where: { $0.id == id }), let target = createTabWindow?(bootstrap) else { return }
        let destination = target.workspaceViewController
        guard destination.receiveTab(id, from: self, slot: 0, replaceInitialTabs: true) else { return }
        if let point, let window = target.window {
            window.setFrameTopLeftPoint(NSPoint(x: point.x - 80, y: point.y + 42))
            window.setFrame(window.constrainFrameRect(window.frame, to: window.screen), display: true)
        }
    }

    @discardableResult
    func receiveTab(_ id: UUID, from source: WorkspaceViewController, slot: Int,
                    replaceInitialTabs: Bool = false) -> Bool {
        guard !isClosed, !source.isClosed, source.taskCenter === taskCenter, source.canCloseTab, (0...tabs.count).contains(slot),
              let index = source.tabs.firstIndex(where: { $0.id == id }) else { return false }
        let moved = source.tabs[index]
        if source === self {
            let selected = activeTab
            tabs.remove(at: index)
            tabs.insert(moved, at: slot > index ? slot - 1 : slot)
            activeTabIndex = tabs.firstIndex(where: { $0 === selected }) ?? 0
            groupPinnedTabs()
            refreshTabStrip()
            notifyStateChanged()
            return true
        }
        guard !tabs.contains(where: { $0.id == id }) else { return false }
        // Invalidate completions bound to the old window before transferring the live panes.
        for pane in [moved.left, moved.right] {
            pane.loadGeneration += 1
            pane.isLoading = false
        }
        source.closeTab(id: id, transferring: true)
        if replaceInitialTabs {
            for tab in tabs {
                tab.tool?.close()
                tab.left.loadGeneration += 1
                tab.right.loadGeneration += 1
            }
            tabs = [moved]
            activeTabIndex = 0
        } else {
            tabs.insert(moved, at: slot)
            activeTabIndex = slot
            groupPinnedTabs()
        }
        bindActiveTabAndLoadIfNeeded()
        return true
    }

    func closeActiveTab() {
        guard tabs.count > 1 else {
            NSSound.beep()
            return
        }
        closeTab(id: activeTab.id)
    }

    private func closeTab(id: UUID, transferring: Bool = false) {
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        if !transferring {
            guard confirmPictureChanges([tabs[index]]) else { return }
            tabs[index].tool?.close()
        }
        let closingActive = index == activeTabIndex
        tabs.remove(at: index)
        if closingActive {
            activeTabIndex = min(index, tabs.count - 1)
            bindActiveTabAndLoadIfNeeded()
        } else {
            if index < activeTabIndex { activeTabIndex -= 1 }
            refreshTabStrip()
            notifyStateChanged()
        }
    }

    private func closeOtherTabs(keeping id: UUID) {
        guard tabs.count > 1, let keep = tabs.first(where: { $0.id == id }) else { return }
        let closing = tabs.filter { $0 !== keep && !$0.pinned }
        guard confirmPictureChanges(closing) else { return }
        for tab in closing { tab.tool?.close() }
        tabs.removeAll { $0 !== keep && !$0.pinned }
        activeTabIndex = tabs.firstIndex { $0 === keep } ?? 0
        bindActiveTabAndLoadIfNeeded()
    }

    private func closeTabsRight(of id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), index < tabs.count - 1 else { return }
        let closing = tabs.dropFirst(index + 1).filter { !$0.pinned }
        guard confirmPictureChanges(closing) else { return }
        let ids = Set(closing.map(\.id))
        let closingActive = ids.contains(activeTab.id)
        for tab in closing { tab.tool?.close() }
        tabs.removeAll { ids.contains($0.id) }
        if closingActive {
            activeTabIndex = index
            bindActiveTabAndLoadIfNeeded()
        } else {
            refreshTabStrip()
            notifyStateChanged()
        }
    }

    func cycleTab() {
        guard tabs.count > 1 else { return }
        activeTabIndex = (activeTabIndex + 1) % tabs.count
        bindActiveTabAndLoadIfNeeded()
    }

    func activateTab(index: Int) {
        guard tabs.indices.contains(index), index != activeTabIndex else { return }
        activeTabIndex = index
        bindActiveTabAndLoadIfNeeded()
    }

    private func bindActiveTabAndLoadIfNeeded(revealPath: String? = nil) {
        closeOverlay()
        guard let dualPaneVC else { return }
        let tab = activeTab
        if let tool = tab.tool {
            refreshTabStrip()
            observeVisibleDirectories()
            presentOverlay(tool.controller(in: self), title: tool.title, subtitle: tool.root.path)
            return
        }
        dualPaneVC.leftPane.bind(state: tab.left, resetScroll: true)
        dualPaneVC.rightPane.bind(state: tab.right, resetScroll: true)
        dualPaneVC.setStacked(tab.stacked)
        dualPaneVC.setRightVisible(tab.rightPaneVisible, animated: false)
        updatePaneFocus()
        refreshTabStrip()
        observeVisibleDirectories()
        if (!tab.left.didInitialLoad || !launchConfig.useMock) && !tab.left.isLoading {
            loadState(tab.left, clearEntries: !tab.left.didInitialLoad, resetScroll: true, revealPath: revealPath)
        }
        if tab.rightPaneVisible && (!tab.right.didInitialLoad || !launchConfig.useMock) && !tab.right.isLoading {
            loadState(tab.right, clearEntries: !tab.right.didInitialLoad, resetScroll: true)
        }
        onActiveQuerySync?(tab.activeState.query)
        notifyStateChanged()
        DispatchQueue.main.async { [weak self] in
            self?.focusActivePaneIfWindowAvailable()
        }
    }

    // MARK: - Overlays & POC entry points

    func presentOverlay(_ controller: NSViewController, title: String, subtitle: String) {
        closeOverlay()
        addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(controller.view)
        controller.view.pinEdges(to: contentContainer)
        dualPaneVC.view.isHidden = true
        overlayVC = controller
        overlayTitle = title
        overlaySubtitle = subtitle
        if let media = controller as? MediaPlayerViewController {
            media.overlayDidAttachToWindow()
        } else if let log = controller as? LogViewerViewController {
            log.overlayDidAttachToWindow()
        }
        notifyStateChanged()
    }

    func updateOverlayTitle(_ title: String) {
        overlayTitle = title
        notifyStateChanged()
    }

    func closeOverlay() {
        guard let overlayVC else { return }
        searchTask?.cancel()
        (overlayVC as? OverlayLifecycle)?.overlayWillClose()
        overlayVC.view.removeFromSuperview()
        overlayVC.removeFromParent()
        self.overlayVC = nil
        overlayTitle = nil
        overlaySubtitle = nil
        dualPaneVC.view.isHidden = false
        if let handle = activePreviewHandle {
            activePreviewHandle = nil
            Task { [core] in await core.releasePreviewFile(handle) }
        }
        updatePaneFocus()
        notifyStateChanged()
        DispatchQueue.main.async { [weak self] in
            self?.focusActivePaneIfWindowAvailable()
        }
    }

    func openMediaPOC(paused: Bool = false, time: Double? = nil, muted: Bool = false, notifyReady: Bool = false) {
        let state = activeState
        let separator = state.path.hasSuffix("/") ? "" : "/"
        let targetPath = state.path + separator + "coastline-4k-hevc.mkv"
        Task { @MainActor [weak self, core] in
            guard let self else { return }
            do {
                let handle = try await core.resolvePreviewFile(deviceId: state.deviceId, path: targetPath)
                self.presentMedia(handle: handle, title: "coastline-4k-hevc.mkv", paused: paused, time: time, muted: muted, notifyReady: notifyReady)
            } catch {
                if notifyReady {
                    self.signalReadyAfterDelay()
                } else {
                    NSSound.beep()
                }
            }
        }
    }

    private func openMedia(deviceId: String, path: String, title: String) {
        Task { @MainActor [weak self, core] in
            guard let self else { return }
            do {
                let handle = try await core.resolvePreviewFile(deviceId: deviceId, path: path)
                guard self.activeState.entries.contains(where: { $0.path == path }), !self.hasOverlay else {
                    await core.releasePreviewFile(handle)
                    return
                }
                self.presentMedia(handle: handle, title: title, paused: false, time: nil, muted: false, notifyReady: false)
            } catch {
                self.showFailure(error)
            }
        }
    }

    private func presentMedia(
        handle: PreviewFileHandle,
        title: String,
        paused: Bool,
        time: Double?,
        muted: Bool,
        notifyReady: Bool
    ) {
        let options = MediaPlaybackOptions(
            startPaused: paused,
            startTime: time,
            muted: muted,
            showControls: paused || time != nil,
            autoBenchmark: false
        )
        let player = MediaPlayerViewController(handle: handle, title: title, options: options)
        player.onClose = { [weak self] in self?.closeOverlay() }
        if notifyReady {
            player.onReady = { [weak self] in self?.signalReady() }
        }
        presentOverlay(
            player,
            title: title,
            subtitle: launchConfig.useMock ? L10n.t("native.media.pocHint") : handle.localPath.deletingLastPathComponent().path
        )
        activePreviewHandle = handle
    }

    func openLogPOC(entryName: String? = nil, autoBenchmark: Bool = false, notifyReady: Bool = false) {
        guard let core = core as? DemoCoreClient else { return }
        let logName = entryName ?? "gateway-12-23.log"
        let viewer = LogViewerViewController(
            core: core,
            fileName: logName,
            targetBytes: 50 * 1024 * 1024,
            autoBenchmark: autoBenchmark
        )
        viewer.onClose = { [weak self] in self?.closeOverlay() }
        if notifyReady {
            viewer.onReady = { [weak self] in self?.signalReady() }
        }
        presentOverlay(
            viewer,
            title: logName,
            subtitle: L10n.t("native.log.renderedWith")
        )
    }

    func openStressPOC() {
        guard let stress = bootstrap.sections.flatMap(\.entries).first(where: { $0.titleKey == "native.sidebar.stress" }) else {
            return
        }
        openSidebarEntry(stress)
    }

    func navigateQuickJump(_ suggestion: QuickJumpSuggestion) {
        if showingTool { newTab() } else { closeOverlay() }
        if suggestion.deviceId != "local", var entry = bootstrap.sections.flatMap(\.entries).first(where: {
            $0.deviceId == suggestion.deviceId && $0.deviceStatus == .disconnected
        }) {
            entry.path = suggestion.path
            entry.title = suggestion.title
            openSidebarEntry(entry)
            return
        }
        let location = NavigationLocation(
            deviceId: suggestion.deviceId,
            path: suggestion.path,
            title: suggestion.titleKey.map { L10n.t($0) } ?? suggestion.title,
            sidebarID: nil
        )
        navigate(state: activeState, to: location, recordHistory: true)
    }

    // MARK: - Host clipboard helpers (UI actions)

    func copySelectedPaths() {
        let paths = activeState.selectedPaths
        if paths.isEmpty { clipboard.copyString(activeState.path); return }
        clipboard.copyString(paths.joined(separator: "\n"))
    }
}
