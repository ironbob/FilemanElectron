import AppKit
import FilemanCoreFFI
import FilemanHost
import Foundation
import QuartzCore
import UniformTypeIdentifiers

@MainActor
protocol FilePaneDelegate: AnyObject {
    func filePaneDidRequestFocus(_ pane: FilePaneViewController)
    func filePane(_ pane: FilePaneViewController, didRequestNavigateTo location: NavigationLocation, recordHistory: Bool)
    func filePaneDidRequestBack(_ pane: FilePaneViewController)
    func filePaneDidRequestForward(_ pane: FilePaneViewController)
    func filePane(_ pane: FilePaneViewController, didRequestSort sort: SortSpec)
    func filePane(_ pane: FilePaneViewController, didRequestOpen entry: FileEntry)
    func filePaneDidChangeSelection(_ pane: FilePaneViewController)
    func filePaneDidRequestClearFilter(_ pane: FilePaneViewController)
    func filePaneDidRequestRetry(_ pane: FilePaneViewController)
    func filePaneDidRequestSwitchPane(_ pane: FilePaneViewController)
    func filePane(_ pane: FilePaneViewController, didRequestViewMode mode: PaneViewMode)
    func filePane(_ pane: FilePaneViewController, didRequestNavigateToSegment segment: PathSegment)
}

@MainActor
enum PanePathIcons {
    static let folder: NSImage = NSWorkspace.shared.icon(for: .folder)
    static let archive: NSImage = NSWorkspace.shared.icon(for: .zip)
    static let volume: NSImage = NSWorkspace.shared.icon(forFile: "/")
    static let backup: NSImage = NSWorkspace.shared.icon(for: .diskImage)
}

@MainActor
final class FilePaneViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSCollectionViewDataSource, NSCollectionViewDelegate {
    weak var delegate: FilePaneDelegate?
    private(set) var state: PaneState

    var isActivePane = false {
        didSet {
            if oldValue != isActivePane { updateFocusAppearance() }
        }
    }

    private let iconProvider: SystemIconProvider

    private let activeIndicator = PaneIndicatorView()
    private let bannerView = PaneBannerView()
    private var bannerHeightConstraint: NSLayoutConstraint?
    private let contentContainer = NSView()

    private let listScrollView = NSScrollView()
    private let tableView = PaneTableView()
    private let gridScrollView = NSScrollView()
    private let gridView = PaneCollectionView()
    private let flowLayout = NSCollectionViewFlowLayout()

    private let statusBar = PaneStatusBarView()
    private let pathControl = NSPathControl()
    private let statsLabel = NSTextField(labelWithString: "")

    private let spinner = NSProgressIndicator()
    private let emptyStateView = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "")

    private var isSyncingSelection = false
    private var isSyncingSort = false
    private var gridIconSize: CGFloat = 64
    private var perfDisplayLink: CADisplayLink?
    private var perfFrames = 0
    private var perfStart: CFTimeInterval = 0
    private var perfMaxGap: CFTimeInterval = 0
    private var perfLastTick: CFTimeInterval = 0
    private var perfDisplayHz: Double = 0

    var debugLayoutSummary: String {
        guard isViewLoaded else { return "unloaded" }
        let cols = tableView.tableColumns.map { "\($0.identifier.rawValue)=\(Int($0.width))" }.joined(separator: ",")
        return "pane=\(NSStringFromRect(view.frame)) table=\(NSStringFromRect(tableView.frame)) cols=[\(cols)]"
    }

    init(state: PaneState, iconProvider: SystemIconProvider, delegate: FilePaneDelegate?) {
        self.state = state
        self.iconProvider = iconProvider
        self.delegate = delegate
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - View lifecycle

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        view = root

        activeIndicator.translatesAutoresizingMaskIntoConstraints = false
        activeIndicator.isActive = isActivePane
        root.addSubview(activeIndicator)

        bannerView.translatesAutoresizingMaskIntoConstraints = false
        bannerView.isHidden = true
        bannerView.onAction = { [weak self] in
            guard let self else { return }
            self.delegate?.filePaneDidRequestRetry(self)
        }
        bannerView.onClose = { [weak self] in
            guard let self else { return }
            if self.state.query.isEmpty {
                self.delegate?.filePaneDidRequestRetry(self)
            } else {
                self.delegate?.filePaneDidRequestClearFilter(self)
            }
        }
        root.addSubview(bannerView)
        let bannerHeight = bannerView.heightAnchor.constraint(equalToConstant: 0)
        bannerHeightConstraint = bannerHeight

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(contentContainer)

        setupStatusBar()
        root.addSubview(statusBar)

        NSLayoutConstraint.activate([
            activeIndicator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            activeIndicator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            activeIndicator.topAnchor.constraint(equalTo: root.topAnchor),
            activeIndicator.heightAnchor.constraint(equalToConstant: 2),

            bannerView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bannerView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bannerView.topAnchor.constraint(equalTo: activeIndicator.bottomAnchor),
            bannerHeight,

            contentContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentContainer.topAnchor.constraint(equalTo: bannerView.bottomAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: statusBar.topAnchor),

            statusBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: UITuning.statusBarHeight)
        ])

        setupList()
        setupGrid()
        setupOverlays()
    }

    private func setupStatusBar() {
        statusBar.translatesAutoresizingMaskIntoConstraints = false

        pathControl.translatesAutoresizingMaskIntoConstraints = false
        pathControl.pathStyle = .standard
        pathControl.controlSize = .small
        pathControl.isEditable = false
        pathControl.backgroundColor = .clear
        pathControl.focusRingType = .none
        pathControl.target = self
        pathControl.action = #selector(pathItemClicked(_:))
        pathControl.cell?.lineBreakMode = .byTruncatingMiddle
        pathControl.setContentHuggingPriority(.defaultLow, for: .horizontal)
        pathControl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathControl.setAccessibilityLabel(L10n.t("fileList.columns.name"))

        statsLabel.translatesAutoresizingMaskIntoConstraints = false
        statsLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statsLabel.textColor = .secondaryLabelColor
        statsLabel.alignment = .right
        statsLabel.lineBreakMode = .byTruncatingTail
        statsLabel.maximumNumberOfLines = 1
        statsLabel.setContentHuggingPriority(.required, for: .horizontal)
        statsLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        statusBar.addSubview(pathControl)
        statusBar.addSubview(statsLabel)
        NSLayoutConstraint.activate([
            pathControl.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 6),
            pathControl.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            pathControl.trailingAnchor.constraint(lessThanOrEqualTo: statsLabel.leadingAnchor, constant: -8),
            pathControl.heightAnchor.constraint(equalToConstant: 22),

            statsLabel.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -10),
            statsLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor)
        ])
    }

    private func setupList() {
        listScrollView.translatesAutoresizingMaskIntoConstraints = false
        listScrollView.drawsBackground = true
        listScrollView.backgroundColor = .textBackgroundColor
        listScrollView.hasVerticalScroller = true
        listScrollView.hasHorizontalScroller = true
        listScrollView.autohidesScrollers = true
        listScrollView.scrollerStyle = .overlay
        listScrollView.borderType = .noBorder
        listScrollView.automaticallyAdjustsContentInsets = false

        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.rowHeight = UITuning.paneRowHeight
        tableView.rowSizeStyle = .custom
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.gridStyleMask = []
        tableView.backgroundColor = .textBackgroundColor
        tableView.selectionHighlightStyle = .regular
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = true
        tableView.allowsColumnSelection = false
        tableView.style = .fullWidth
        tableView.usesAutomaticRowHeights = false
        tableView.floatsGroupRows = false
        tableView.headerView = NSTableHeaderView()
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(tableDoubleClicked(_:))
        tableView.setAccessibilityLabel(L10n.t("native.pane.selectHint"))

        addColumn(identifier: "name", titleKey: "fileList.columns.name", width: 124, minWidth: 86, maxWidth: 640, alignment: .left)
        addColumn(identifier: "size", titleKey: "fileList.columns.size", width: 64, minWidth: 56, maxWidth: 106, alignment: .right)
        addColumn(identifier: "modified", titleKey: "fileList.columns.dateModified", width: 90, minWidth: 84, maxWidth: 170, alignment: .left)
        addColumn(identifier: "kind", titleKey: "fileList.columns.kind", width: 78, minWidth: 56, maxWidth: 140, alignment: .left)

        listScrollView.documentView = tableView
        contentContainer.addSubview(listScrollView)
        listScrollView.pinEdges(to: contentContainer)

        tableView.onTab = { [weak self] in
            guard let self else { return }
            self.delegate?.filePaneDidRequestSwitchPane(self)
        }
        tableView.onOpen = { [weak self] in
            self?.openSelectedEntry()
        }
        tableView.onInteraction = { [weak self] in
            guard let self else { return }
            self.delegate?.filePaneDidRequestFocus(self)
        }
    }

    private func addColumn(
        identifier: String,
        titleKey: String,
        width: CGFloat,
        minWidth: CGFloat,
        maxWidth: CGFloat,
        alignment: NSTextAlignment
    ) {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
        column.title = L10n.t(titleKey)
        column.width = width
        column.minWidth = minWidth
        column.maxWidth = maxWidth
        column.resizingMask = identifier == "name" ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
        column.headerCell.alignment = alignment
        column.sortDescriptorPrototype = NSSortDescriptor(key: identifier, ascending: true)
        tableView.addTableColumn(column)
    }

    private func setupGrid() {
        gridScrollView.translatesAutoresizingMaskIntoConstraints = false
        gridScrollView.drawsBackground = true
        gridScrollView.backgroundColor = .textBackgroundColor
        gridScrollView.hasVerticalScroller = true
        gridScrollView.hasHorizontalScroller = false
        gridScrollView.autohidesScrollers = true
        gridScrollView.scrollerStyle = .overlay
        gridScrollView.borderType = .noBorder
        gridScrollView.automaticallyAdjustsContentInsets = false

        flowLayout.scrollDirection = .vertical
        flowLayout.itemSize = NSSize(width: 112, height: 104)
        flowLayout.minimumInteritemSpacing = 8
        flowLayout.minimumLineSpacing = 10
        flowLayout.sectionInset = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)

        gridView.collectionViewLayout = flowLayout
        gridView.isSelectable = true
        gridView.allowsMultipleSelection = true
        gridView.allowsEmptySelection = true
        gridView.backgroundColors = [.textBackgroundColor]
        gridView.register(FileGridItem.self, forItemWithIdentifier: FileGridItem.identifier)
        gridView.dataSource = self
        gridView.delegate = self
        gridView.setAccessibilityLabel(L10n.t("native.pane.selectHint"))

        gridView.onTab = { [weak self] in
            guard let self else { return }
            self.delegate?.filePaneDidRequestSwitchPane(self)
        }
        gridView.onOpen = { [weak self] in
            self?.openSelectedEntry()
        }
        gridView.onInteraction = { [weak self] in
            guard let self else { return }
            self.delegate?.filePaneDidRequestFocus(self)
        }
        gridView.onMagnify = { [weak self] delta in
            self?.handleMagnify(delta)
        }

        gridScrollView.documentView = gridView
        contentContainer.addSubview(gridScrollView)
        gridScrollView.pinEdges(to: contentContainer)
        gridScrollView.isHidden = true
    }

    private func setupOverlays() {
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        contentContainer.addSubview(spinner)

        let emptyIcon = NSImageView()
        emptyIcon.translatesAutoresizingMaskIntoConstraints = false
        emptyIcon.image = Symbol.image("folder", pointSize: 30, weight: .light)
        emptyIcon.contentTintColor = .tertiaryLabelColor
        emptyIcon.imageScaling = .scaleProportionallyDown

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.lineBreakMode = .byTruncatingTail

        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.orientation = .vertical
        emptyStateView.alignment = .centerX
        emptyStateView.spacing = 8
        emptyStateView.addArrangedSubview(emptyIcon)
        emptyStateView.addArrangedSubview(emptyLabel)
        emptyStateView.isHidden = true
        contentContainer.addSubview(emptyStateView)

        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: contentContainer.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: contentContainer.centerYAnchor),
            emptyStateView.centerXAnchor.constraint(equalTo: contentContainer.centerXAnchor),
            emptyStateView.centerYAnchor.constraint(equalTo: contentContainer.centerYAnchor),
            emptyStateView.leadingAnchor.constraint(greaterThanOrEqualTo: contentContainer.leadingAnchor, constant: 16),
            emptyStateView.trailingAnchor.constraint(lessThanOrEqualTo: contentContainer.trailingAnchor, constant: -16),
            emptyIcon.widthAnchor.constraint(equalToConstant: 34),
            emptyIcon.heightAnchor.constraint(equalToConstant: 34)
        ])
    }

    // MARK: - State binding

    func bind(state newState: PaneState, resetScroll: Bool) {
        guard isViewLoaded else {
            state = newState
            return
        }
        state = newState
        reloadFromState(resetScroll: resetScroll)
    }

    func reloadFromState(resetScroll: Bool) {
        guard isViewLoaded else { return }
        syncSortIndicators()
        applyViewModeFromState()
        reloadCurrentContent()
        updatePathControl()
        updateBanner()
        updateStatus()
        updateLoadingAndEmpty()
        if resetScroll { scrollToTop() }
    }

    private func syncSortIndicators() {
        isSyncingSort = true
        tableView.sortDescriptors = [
            NSSortDescriptor(key: state.sort.field.rawValue, ascending: state.sort.order == .ascending)
        ]
        isSyncingSort = false
    }

    private func applyViewModeFromState() {
        let isList = state.viewMode == .list
        listScrollView.isHidden = !isList
        gridScrollView.isHidden = isList
    }

    private func reloadCurrentContent() {
        reloadList()
        if state.viewMode == .grid {
            reloadGrid()
        }
    }

    private func reloadList() {
        isSyncingSelection = true
        tableView.reloadData()
        var rows = IndexSet()
        if !state.selectedPaths.isEmpty {
            for (index, entry) in state.entries.enumerated() where state.selectedPaths.contains(entry.path) {
                rows.insert(index)
            }
        }
        if rows.isEmpty {
            tableView.deselectAll(nil)
        } else {
            tableView.selectRowIndexes(rows, byExtendingSelection: false)
        }
        isSyncingSelection = false
    }

    private func reloadGrid() {
        isSyncingSelection = true
        gridView.reloadData()
        var selection = Set<IndexPath>()
        if !state.selectedPaths.isEmpty {
            for (index, entry) in state.entries.enumerated() where state.selectedPaths.contains(entry.path) {
                selection.insert(IndexPath(item: index, section: 0))
            }
        }
        gridView.selectionIndexPaths = selection
        isSyncingSelection = false
    }

    private func scrollToTop() {
        if !listScrollView.isHidden {
            if tableView.numberOfRows > 0 { tableView.scrollRowToVisible(0) }
            listScrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
            listScrollView.reflectScrolledClipView(listScrollView.contentView)
        }
        if !gridScrollView.isHidden {
            gridScrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
            gridScrollView.reflectScrolledClipView(gridScrollView.contentView)
        }
    }

    func focusCurrentRepresentation() {
        guard isViewLoaded else { return }
        if state.viewMode == .list {
            view.window?.makeFirstResponder(tableView)
        } else {
            view.window?.makeFirstResponder(gridView)
        }
    }

    func selectEntry(at index: Int) {
        guard isViewLoaded, state.entries.indices.contains(index) else { return }
        let entry = state.entries[index]
        isSyncingSelection = true
        if state.viewMode == .list {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            tableView.scrollRowToVisible(index)
        } else {
            let path = IndexPath(item: index, section: 0)
            gridView.selectionIndexPaths = [path]
            gridView.scrollToItems(at: [path], scrollPosition: .centeredVertically)
        }
        isSyncingSelection = false
        state.selectedPaths = [entry.path]
        state.primarySelectedPath = entry.path
        updateStatus()
        delegate?.filePaneDidChangeSelection(self)
    }

    // MARK: - Path / banner / status

    private func updatePathControl() {
        let items: [NSPathControlItem] = state.segments.enumerated().map { index, segment in
            let item = NSPathControlItem()
            let active = isActivePane && (view.window?.isKeyWindow ?? true)
            let color: NSColor = active ? .labelColor : .secondaryLabelColor
            let font = NSFont.systemFont(ofSize: 11, weight: isActivePane ? .medium : .regular)
            item.attributedTitle = NSAttributedString(
                string: segment.label,
                attributes: [.font: font, .foregroundColor: color]
            )
            item.title = segment.label
            item.image = segmentIcon(for: segment, index: index)
            return item
        }
        pathControl.pathItems = items
    }

    private func segmentIcon(for segment: PathSegment, index: Int) -> NSImage? {
        if index == 0, state.deviceType != .local {
            return Symbol.image(Self.deviceSymbol(for: state.deviceType), pointSize: 12)
        }
        if segment.isArchiveRoot {
            return PanePathIcons.archive
        }
        if index == 0 {
            if state.deviceType == .local {
                return PanePathIcons.volume
            }
        }
        if segment.isInsideArchive {
            return PanePathIcons.folder
        }
        if state.deviceType == .local && index == 0 {
            return PanePathIcons.volume
        }
        return PanePathIcons.folder
    }

    private static func deviceSymbol(for type: DeviceType) -> String {
        switch type {
        case .local: "laptopcomputer"
        case .smb: "externaldrive.connected.to.line.below"
        case .ssh: "server.rack"
        case .webdav: "cloud"
        case .android: "smartphone"
        case .ohos: "smartphone"
        case .ios: "iphone"
        }
    }

    @objc private func pathItemClicked(_ sender: NSPathControl) {
        guard let clicked = sender.clickedPathItem,
              let index = sender.pathItems.firstIndex(where: { $0 === clicked }),
              state.segments.indices.contains(index)
        else { return }
        delegate?.filePane(self, didRequestNavigateToSegment: state.segments[index])
    }

    private func updateBanner() {
        if let error = state.loadError {
            let icon: String
            let text: String
            switch error {
            case .offline(let name):
                icon = "wifi.slash"
                text = L10n.t("native.pane.offlineBanner", ["name": name])
            case .pairing(let name):
                icon = "link.badge.plus"
                text = L10n.t("native.pane.pairingBanner", ["name": name])
            case .failed:
                icon = "exclamationmark.triangle"
                text = L10n.t("native.pane.loadFailed")
            }
            bannerView.configure(
                icon: icon,
                text: text,
                actionTitle: L10n.t("native.pane.retry"),
                closeTooltip: L10n.t("common.close")
            )
            bannerView.isHidden = false
            bannerHeightConstraint?.constant = 30
        } else if !state.query.isEmpty {
            bannerView.configure(
                icon: "line.3.horizontal.decrease.circle",
                text: L10n.t("native.pane.searchBanner", ["query": state.query]),
                actionTitle: nil,
                closeTooltip: L10n.t("filePane.toolbar.clearSearch")
            )
            bannerView.isHidden = false
            bannerHeightConstraint?.constant = 30
        } else {
            bannerView.isHidden = true
            bannerHeightConstraint?.constant = 0
        }
    }

    private func updateStatus() {
        let total = state.entries.count
        let selected = state.selectedPaths.count
        let compact: String
        let accessibility: String
        if selected == 0 {
            compact = L10n.t("app.statusBar.itemCount", ["count": Format.integer(total)])
            accessibility = compact
        } else if selected < total {
            compact = "\(Format.integer(selected)) / \(Format.integer(total))"
            accessibility = L10n.t("app.statusBar.selectedOfTotal", [
                "selected": Format.integer(selected),
                "total": Format.integer(total)
            ])
        } else {
            compact = "\(Format.integer(selected)) / \(Format.integer(total))"
            accessibility = L10n.t("app.statusBar.selectedOnly", ["selected": Format.integer(selected)])
        }
        statsLabel.stringValue = compact
        statsLabel.textColor = isActivePane ? .secondaryLabelColor : .tertiaryLabelColor
        statsLabel.toolTip = accessibility
        statsLabel.setAccessibilityLabel(accessibility)
    }

    private func updateLoadingAndEmpty() {
        let loading = state.isLoading && state.entries.isEmpty
        if loading {
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
        }
        let empty = !state.isLoading && state.entries.isEmpty && state.loadError == nil
        emptyStateView.isHidden = !empty
        if empty {
            emptyLabel.stringValue = L10n.t(state.query.isEmpty ? "native.pane.empty" : "native.quickJump.empty")
        }
    }

    private func updateFocusAppearance() {
        guard isViewLoaded else { return }
        activeIndicator.isActive = isActivePane
        updatePathControl()
        updateStatus()
    }

    // MARK: - Selection & actions

    private func handleSelectionChanged() {
        if state.viewMode == .list {
            let indexes = tableView.selectedRowIndexes
            var paths = Set<String>()
            var primary: String?
            for row in indexes where state.entries.indices.contains(row) {
                paths.insert(state.entries[row].path)
                if primary == nil { primary = state.entries[row].path }
            }
            state.selectedPaths = paths
            state.primarySelectedPath = primary
        } else {
            var paths = Set<String>()
            var primary: String?
            for indexPath in gridView.selectionIndexPaths.sorted() {
                if state.entries.indices.contains(indexPath.item) {
                    paths.insert(state.entries[indexPath.item].path)
                    if primary == nil { primary = state.entries[indexPath.item].path }
                }
            }
            state.selectedPaths = paths
            state.primarySelectedPath = primary
        }
        updateStatus()
        delegate?.filePaneDidRequestFocus(self)
        delegate?.filePaneDidChangeSelection(self)
    }

    private func openSelectedEntry() {
        if let entry = state.primarySelection ?? state.selectedEntries.first {
            delegate?.filePane(self, didRequestOpen: entry)
        }
    }

    @objc private func tableDoubleClicked(_ sender: Any?) {
        let row = tableView.clickedRow
        if state.entries.indices.contains(row) {
            let entry = state.entries[row]
            state.primarySelectedPath = entry.path
            state.selectedPaths = [entry.path]
            updateStatus()
            delegate?.filePane(self, didRequestOpen: entry)
        } else {
            openSelectedEntry()
        }
    }

    private func handleMagnify(_ delta: CGFloat) {
        let candidate = min(104, max(40, gridIconSize + delta * 190))
        guard abs(candidate - gridIconSize) > 0.5 else { return }
        gridIconSize = candidate
        applyGridMetrics()
    }

    private func applyGridMetrics() {
        let width = max(112, (gridIconSize + 44).rounded())
        let height = (gridIconSize + 40).rounded()
        flowLayout.itemSize = NSSize(width: width, height: height)
        flowLayout.invalidateLayout()
        for item in gridView.visibleItems() {
            if let gridItem = item as? FileGridItem, let cellView = gridItem.view as? FileGridItemView {
                cellView.iconSize = gridIconSize
            }
        }
    }

    // MARK: - 100k scroll benchmark (POC harness)

    @objc private func perfDisplayLinkFired(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        perfFrames += 1
        if link.duration > 0 {
            let hz = 1.0 / link.duration
            if hz > perfDisplayHz { perfDisplayHz = hz }
        }
        if perfLastTick > 0 {
            let gap = now - perfLastTick
            if gap > perfMaxGap { perfMaxGap = gap }
        }
        perfLastTick = now
    }

    func runTableScrollBenchmark() async -> String {
        guard isViewLoaded, state.viewMode == .list, tableView.numberOfRows >= 50_000 else {
            return "FILEMAN_STRESS_SCROLL skipped=true"
        }
        if perfDisplayLink == nil {
            let link = view.displayLink(target: self, selector: #selector(perfDisplayLinkFired(_:)))
            link.add(to: .main, forMode: .common)
            perfDisplayLink = link
        }
        // 1) Smooth wheel/trackpad traversal with row reuse.
        let smooth = await runScrollPass(label: "smooth", steps: 110, rowsPerStep: 12)
        // 2) Aggressive fling that evicts the whole viewport every step.
        let fling = await runScrollPass(label: "fling", steps: 48, rowsPerStep: 84)
        perfDisplayLink?.invalidate()
        perfDisplayLink = nil
        return smooth + "\n" + fling
    }

    private func runScrollPass(label: String, steps: Int, rowsPerStep: Int) async -> String {
        let clip = listScrollView.contentView
        let initialOrigin = clip.bounds.origin
        let viewport = max(1, clip.bounds.height)
        let documentHeight = CGFloat(tableView.numberOfRows) * UITuning.paneRowHeight
        let maxScroll = max(0, documentHeight - viewport)
        let traversedRows = steps * rowsPerStep
        let distance = max(1, min(maxScroll, CGFloat(traversedRows) * UITuning.paneRowHeight))
        clip.scroll(to: NSPoint(x: 0, y: 0))
        listScrollView.reflectScrolledClipView(clip)

        perfFrames = 0
        perfMaxGap = 0
        perfStart = CACurrentMediaTime()
        perfLastTick = perfStart
        for step in 0...steps {
            if Task.isCancelled { break }
            let t = Double(step) / Double(steps)
            let eased = t * t * (3 - 2 * t)
            let y = min(maxScroll, distance * eased)
            clip.scroll(to: NSPoint(x: 0, y: y))
            listScrollView.reflectScrolledClipView(clip)
            try? await Task.sleep(for: .milliseconds(16))
        }
        let elapsed = max(0.001, CACurrentMediaTime() - perfStart)
        let fps = Double(perfFrames) / elapsed
        let line = String(
            format: "FILEMAN_STRESS_SCROLL mode=%@ rows=%d avg_fps=%.1f frames=%d elapsed_ms=%.0f max_frame_gap_ms=%.1f display_hz=%.0f scroll_rows=%d",
            label,
            tableView.numberOfRows,
            fps,
            perfFrames,
            elapsed * 1000,
            perfMaxGap * 1000,
            perfDisplayHz,
            traversedRows
        )
        clip.scroll(to: initialOrigin)
        listScrollView.reflectScrolledClipView(clip)
        return line
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        state.entries.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn, state.entries.indices.contains(row) else { return nil }
        let entry = state.entries[row]
        let columnID = column.identifier.rawValue
        if columnID == "name" {
            let identifier = NSUserInterfaceItemIdentifier("cell.name")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? FileRowCellView)
                ?? FileRowCellView(mode: .name, identifier: identifier)
            cell.configureName(entry: entry, provider: iconProvider)
            return cell
        }
        let mode: FileRowCellView.Mode
        switch columnID {
        case "size": mode = .size
        case "modified": mode = .modified
        default: mode = .kind
        }
        let identifier = NSUserInterfaceItemIdentifier("cell.\(columnID)")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? FileRowCellView)
            ?? FileRowCellView(mode: mode, identifier: identifier)
        cell.configureMeta(entry: entry)
        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        UITuning.paneRowHeight
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !isSyncingSort, let descriptor = tableView.sortDescriptors.first, let key = descriptor.key else { return }
        let field = SortSpec.Field(rawValue: key) ?? .name
        let sort = SortSpec(
            field: field,
            order: descriptor.ascending ? .ascending : .descending,
            foldersFirst: state.sort.foldersFirst
        )
        delegate?.filePane(self, didRequestSort: sort)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncingSelection else { return }
        handleSelectionChanged()
    }

    // MARK: - NSCollectionViewDataSource / Delegate

    func numberOfSections(in collectionView: NSCollectionView) -> Int {
        1
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        state.entries.count
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        itemForRepresentedObjectAt indexPath: IndexPath
    ) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: FileGridItem.identifier, for: indexPath)
        guard let gridItem = item as? FileGridItem, state.entries.indices.contains(indexPath.item) else {
            return item
        }
        gridItem.configure(entry: state.entries[indexPath.item], provider: iconProvider, iconSize: gridIconSize)
        return gridItem
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        guard !isSyncingSelection else { return }
        handleSelectionChanged()
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        guard !isSyncingSelection else { return }
        handleSelectionChanged()
    }
}
