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

    private let core: FilemanCoreClient
    private let bootstrap: WorkspaceBootstrap
    private let iconProvider: SystemIconProvider
    let launchConfig: LaunchConfiguration

    private(set) var tabs: [TabSession] = []
    private(set) var activeTabIndex = 0

    private let tabStrip = TabStripView()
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

    var hasOverlay: Bool { overlayVC != nil }
    var canCloseTab: Bool { tabs.count > 1 }

    init(
        core: FilemanCoreClient,
        bootstrap: WorkspaceBootstrap,
        iconProvider: SystemIconProvider,
        launchConfig: LaunchConfiguration
    ) {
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
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Session construction

    private func buildInitialTabs() {
        var leftLocation = bootstrap.defaultLeft
        var leftSidebarID = "fav.work"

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
        if location.path == "/" && device?.deviceType == .local {
            state.title = "Macintosh HD"
        }
        return state
    }

    // MARK: - View lifecycle

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        view = root

        let tab = activeTab
        dualPaneVC = DualPaneViewController(
            leftState: tab.left,
            rightState: tab.right,
            iconProvider: iconProvider,
            delegate: self
        )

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
        let height = tabStrip.heightAnchor.constraint(equalToConstant: 0)
        tabStripHeightConstraint = height

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(contentContainer)

        NSLayoutConstraint.activate([
            tabStrip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabStrip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabStrip.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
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

    @objc private func showTabBarSettingChanged() {
        refreshTabStrip()
    }

    // MARK: - Loading

    private func loadState(
        _ state: PaneState,
        clearEntries: Bool,
        resetScroll: Bool,
        trackStartup: Bool = false
    ) {
        state.loadGeneration += 1
        let generation = state.loadGeneration
        let deviceId = state.deviceId
        let path = state.path
        let sort = state.sort
        let query = state.query
        state.isLoading = true
        state.loadError = nil
        if clearEntries {
            state.entries = []
            state.totalCount = 0
            state.selectedPaths = []
            state.primarySelectedPath = nil
        }
        if let pane = pane(for: state) {
            pane.bind(state: state, resetScroll: resetScroll)
        }
        refreshTabStrip()
        notifyStateChanged()

        Task { @MainActor [weak self, core] in
            guard let self else { return }
            let loadStarted = CACurrentMediaTime()
            do {
                async let listing = core.listDirectory(
                    deviceId: deviceId,
                    path: path,
                    sort: sort,
                    query: query.isEmpty ? nil : query
                )
                async let segments = core.pathSegments(deviceId: deviceId, path: path)
                let (result, resolvedSegments) = try await (listing, segments)
                guard state.loadGeneration == generation else {
                    if trackStartup { self.startupLoadFinished() }
                    return
                }
                state.entries = result.entries
                state.totalCount = result.totalCount
                state.segments = resolvedSegments
                if let last = resolvedSegments.last {
                    state.title = last.label
                }
                state.isLoading = false
                state.loadError = nil
                state.didInitialLoad = true
                if result.entries.count >= 100_000 {
                    let ms = Int(((CACurrentMediaTime() - loadStarted) * 1000).rounded())
                    let line = "FILEMAN_STRESS_LOAD rows=\(result.entries.count) list_ms=\(ms)"
                    print(line)
                    fflush(stdout)
                    LaunchConfiguration.current.writeMetrics(line)
                }
                if clearEntries || !query.isEmpty {
                    state.selectedPaths = []
                    state.primarySelectedPath = nil
                }
                if let pane = self.pane(for: state) {
                    pane.bind(state: state, resetScroll: resetScroll)
                }
                self.refreshTabStrip()
                if state === self.activeState {
                    self.onActiveQuerySync?(state.query)
                }
                self.notifyStateChanged()
                if trackStartup { self.startupLoadFinished() }
            } catch {
                guard state.loadGeneration == generation else {
                    if trackStartup { self.startupLoadFinished() }
                    return
                }
                state.isLoading = false
                state.loadError = self.mapLoadError(error, state: state)
                state.segments = (try? await core.pathSegments(deviceId: deviceId, path: path)) ?? state.segments
                if clearEntries {
                    state.entries = []
                    state.totalCount = 0
                    state.selectedPaths = []
                    state.primarySelectedPath = nil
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

    private func pane(for state: PaneState) -> FilePaneViewController? {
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

    private func refreshTabStrip() {
        guard isViewLoaded else { return }
        let show = tabs.count >= 2 || UserDefaults.standard.bool(forKey: SettingsKeys.alwaysShowTabBar)
        tabStripHeightConstraint?.constant = show ? UITuning.tabStripHeight : 0
        tabStrip.isHidden = !show
        guard show else { return }
        let items = tabs.map { tab -> TabDisplayItem in
            let title = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return TabDisplayItem(
                id: tab.id,
                title: title.isEmpty ? L10n.t("native.tab.untitled") : title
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
        applySort(sort)
    }

    func filePane(_ pane: FilePaneViewController, didRequestOpen entry: FileEntry) {
        open(entry: entry)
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

    func openSidebarEntry(_ entry: SidebarEntry) {
        closeOverlay()
        if entry.deviceStatus == .disconnected || entry.subtitleKey != nil {
            // Still let Core decide availability so the pane shows its native banner.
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

    private func navigate(state: PaneState, to location: NavigationLocation, recordHistory: Bool) {
        guard overlayVC == nil else { return }
        if state.deviceId == location.deviceId && state.path == location.path {
            if state.didInitialLoad { return }
        }
        if recordHistory {
            state.backStack.append(state.currentLocation)
            state.forwardStack.removeAll()
        }
        apply(location: location, to: state)
        loadState(state, clearEntries: true, resetScroll: true)
        notifyStateChanged()
    }

    private func apply(location: NavigationLocation, to state: PaneState) {
        let device = bootstrap.devices.first(where: { $0.id == location.deviceId })
        state.deviceId = location.deviceId
        state.deviceName = device?.name ?? location.deviceId
        state.deviceType = device?.deviceType ?? .local
        state.capabilities = device?.capabilities ?? .local
        state.path = location.path
        state.title = location.title ?? (location.path == "/" ? state.deviceName : (location.path as NSString).lastPathComponent)
        if let sidebarID = location.sidebarID {
            state.sidebarID = sidebarID
        }
        state.query = ""
        state.selectedPaths = []
        state.primarySelectedPath = nil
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
        let currentTitle = state.sidebarID
        Task { @MainActor [weak self, core] in
            guard let self else { return }
            guard let parent = try? await core.parentPath(deviceId: state.deviceId, path: state.path) else { return }
            guard state.deviceId == self.activeState.deviceId, state.path == self.activeState.path else { return }
            let location = NavigationLocation(
                deviceId: state.deviceId,
                path: parent,
                title: nil,
                sidebarID: currentTitle == "fav.work" && parent.contains("/Work") ? "fav.work" : nil
            )
            self.navigate(state: state, to: location, recordHistory: true)
        }
    }

    func open(entry: FileEntry) {
        guard overlayVC == nil else { return }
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
        let mediaExtensions: Set<String> = ["mkv", "mp4", "mov", "webm", "flv", "m4v"]
        if mediaExtensions.contains(ext) {
            openMedia(deviceId: activeState.deviceId, path: entry.path, title: entry.name)
        } else if ext == "log" {
            openLogPOC(entryName: entry.name, autoBenchmark: false, notifyReady: false)
        }
    }

    // MARK: - Toolbar actions

    func setSearchQuery(_ raw: String) {
        guard overlayVC == nil else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let state = activeState
        guard state.query != trimmed else { return }
        state.query = trimmed
        state.selectedPaths = []
        state.primarySelectedPath = nil
        searchTask?.cancel()
        if trimmed.isEmpty {
            loadState(state, clearEntries: false, resetScroll: true)
        } else {
            searchTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, let self else { return }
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
        let generation = state.loadGeneration
        Task { @MainActor [weak self, core] in
            let sorted = await core.sortEntries(state.entries, by: sort)
            guard let self, state.loadGeneration == generation, state.sort == sort else { return }
            state.entries = sorted
            let visiblePaths = Set(sorted.map(\.path))
            state.selectedPaths = state.selectedPaths.intersection(visiblePaths)
            if let primary = state.primarySelectedPath, !visiblePaths.contains(primary) {
                state.primarySelectedPath = nil
            }
            if let pane = self.pane(for: state) {
                pane.bind(state: state, resetScroll: false)
            }
            self.notifyStateChanged()
        }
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

    func toggleDualPane() {
        guard overlayVC == nil else { return }
        closeOverlay()
        activeTab.rightPaneVisible.toggle()
        dualPaneVC.setRightVisible(activeTab.rightPaneVisible, animated: true)
        if activeTab.rightPaneVisible {
            if !activeTab.right.didInitialLoad && !activeTab.right.isLoading {
                loadState(activeTab.right, clearEntries: true, resetScroll: true)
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
        let newRight = makePaneState(side: .right, location: bootstrap.defaultRight, sidebarID: nil)
        newRight.sort = current.sort
        let tab = TabSession(left: newLeft, right: newRight)
        tabs.append(tab)
        activeTabIndex = tabs.count - 1

        dualPaneVC.leftPane.bind(state: newLeft, resetScroll: true)
        dualPaneVC.rightPane.bind(state: newRight, resetScroll: true)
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

    func closeActiveTab() {
        guard tabs.count > 1 else {
            NSSound.beep()
            return
        }
        closeTab(id: activeTab.id)
    }

    private func closeTab(id: UUID) {
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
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
        tabs = [keep]
        activeTabIndex = 0
        bindActiveTabAndLoadIfNeeded()
    }

    private func closeTabsRight(of id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), index < tabs.count - 1 else { return }
        tabs = Array(tabs.prefix(index + 1))
        if activeTabIndex > index {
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

    private func activateTab(index: Int) {
        guard tabs.indices.contains(index), index != activeTabIndex else { return }
        activeTabIndex = index
        bindActiveTabAndLoadIfNeeded()
    }

    private func bindActiveTabAndLoadIfNeeded() {
        closeOverlay()
        guard let dualPaneVC else { return }
        let tab = activeTab
        dualPaneVC.leftPane.bind(state: tab.left, resetScroll: true)
        dualPaneVC.rightPane.bind(state: tab.right, resetScroll: true)
        dualPaneVC.setRightVisible(tab.rightPaneVisible, animated: false)
        updatePaneFocus()
        refreshTabStrip()
        if !tab.left.didInitialLoad && !tab.left.isLoading {
            loadState(tab.left, clearEntries: true, resetScroll: true)
        }
        if tab.rightPaneVisible && !tab.right.didInitialLoad && !tab.right.isLoading {
            loadState(tab.right, clearEntries: true, resetScroll: true)
        }
        onActiveQuerySync?(tab.activeState.query)
        notifyStateChanged()
        DispatchQueue.main.async { [weak self] in
            self?.focusActivePaneIfWindowAvailable()
        }
    }

    // MARK: - Overlays & POC entry points

    private func presentOverlay(_ controller: NSViewController, title: String, subtitle: String) {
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
                self.presentMedia(handle: handle, title: title, paused: false, time: nil, muted: false, notifyReady: false)
            } catch {
                NSSound.beep()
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
            subtitle: L10n.t("native.media.pocHint")
        )
        activePreviewHandle = handle
    }

    func openLogPOC(entryName: String? = nil, autoBenchmark: Bool = false, notifyReady: Bool = false) {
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
        closeOverlay()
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
        let entries = activeState.selectedEntries
        guard !entries.isEmpty else { return }
        SystemPasteboardService.shared.copyString(entries.map(\.path).joined(separator: "\n"))
    }
}
