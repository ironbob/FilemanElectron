import AppKit
import FilemanCoreFFI
import FilemanHost
import Foundation
import QuartzCore
import UniformTypeIdentifiers

@MainActor
protocol FilePaneDelegate: AnyObject {
    var core: FilemanCoreClient { get }
    var showHidden: Bool { get }
    var mediaThumbnails: MediaThumbnails { get }
    func filePane(_ pane: FilePaneViewController, enterColumn path: String, selecting entryPath: String?)
    func applyColor(_ color: FileColorTag?)
    func run(_ command: FileCommand)
    func canPerform(_ command: FileCommand) -> Bool
    func promisedItem(_ entry: FileEntry, in state: PaneState) -> NSFilePromiseProvider?
    func operation(for drop: FileDrop, deviceID: String, path: String) -> NSDragOperation
    func accept(_ drop: FileDrop, deviceID: String, path: String, selectIn state: PaneState?) -> Bool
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

    override func swipe(with event: NSEvent) {
        if event.deltaX > 0 { delegate?.filePaneDidRequestBack(self) }
        else if event.deltaX < 0 { delegate?.filePaneDidRequestForward(self) }
        else { super.swipe(with: event) }
    }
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
    private let sidePreview = SidePreview()
    private var previewWidth: NSLayoutConstraint!
    private let locator = NameLocator()

    private let listScrollView = NSScrollView()
    private(set) lazy var columns = ColumnBrowser(current: listScrollView, icons: iconProvider)
    private let tableView = PaneTableView()
    var isRenaming: Bool { inlineEditor != nil }
    private var inlineEditor: NSTextField?
    private var commitName: ((String) -> Void)?
    private let gridScrollView = NSScrollView()
    private let gridView = PaneCollectionView()
    private let flowLayout = NSCollectionViewFlowLayout()

    private let statusBar = PaneStatusBarView()
    let pathControl = FilePathControl()
    let branchLabel = NSTextField(labelWithString: "")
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
        sidePreview.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sidePreview)
        previewWidth = sidePreview.widthAnchor.constraint(equalToConstant: 0)
        previewWidth.priority = .defaultHigh
        sidePreview.resize = { [weak self] width in
            guard let self else { return }
            self.state.previewWidth = min(900, max(140, width))
            self.previewWidth.constant = self.state.previewWidth
        }
        sidePreview.dismiss = { [weak self] in
            self?.state.inlinePreview = false
            self?.syncPreview()
        }
        tableView.locate = { [weak self] in self?.locate($0) ?? false }
        gridView.locate = tableView.locate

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
            contentContainer.trailingAnchor.constraint(equalTo: sidePreview.leadingAnchor),
            sidePreview.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sidePreview.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            sidePreview.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            sidePreview.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, multiplier: 0.60),
            previewWidth,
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
        applyTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged),
                                               name: .filemanAppearanceDidChange, object: nil)
    }

    private func applyTheme() {
        let theme = FilemanTheme.current
        for scroll in [listScrollView, gridScrollView, columns.parent.scroll, columns.child.scroll] {
            scroll.drawsBackground = !theme.themed
            scroll.contentView.drawsBackground = !theme.themed
        }
        for table in [tableView, columns.parent.table, columns.child.table] {
            table.usesAlternatingRowBackgroundColors = !theme.themed
            table.backgroundColor = theme.themed ? .clear : .textBackgroundColor
        }
        gridView.backgroundColors = theme.themed ? [.clear] : [.textBackgroundColor]
        branchLabel.textColor = theme.accent
        activeIndicator.needsDisplay = true
        statusBar.needsDisplay = true
    }

    @objc private func themeChanged() {
        applyTheme()
        updatePathControl()
        updateStatus()
        // Keep the field editor, scroll offsets and selection when switching themes.
        for table in [tableView, columns.parent.table, columns.child.table] where table.numberOfRows > 0 {
            let range = table.rows(in: table.visibleRect)
            if range.length > 0 {
                table.reloadData(forRowIndexes: IndexSet(integersIn: range.location..<NSMaxRange(range)),
                                 columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
            }
            table.needsDisplay = true
        }
        if state.viewMode == .grid {
            for case let item as FileGridItem in gridView.visibleItems() {
                guard let index = gridView.indexPath(for: item)?.item, state.entries.indices.contains(index) else { continue }
                let entry = state.displayEntry(index)
                item.configure(entry: entry, provider: iconProvider, iconSize: gridIconSize,
                               thumbnail: delegate?.mediaThumbnails.request(entry, in: state),
                               local: state.deviceType == .local && !state.isArchive && delegate?.canPerform(.refresh) == true)
            }
        }
    }

    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        (rowView.view(atColumn: 0) as? FileRowCellView)?.cancelIconLoad()
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        ThemeRowView()
    }

    private func setupStatusBar() {
        statusBar.translatesAutoresizingMaskIntoConstraints = false

        pathControl.translatesAutoresizingMaskIntoConstraints = false
        pathControl.pathStyle = .standard
        pathControl.controlSize = .small
        pathControl.isEditable = false
        pathControl.pane = self
        pathControl.registerForDraggedTypes(FileDrop.types)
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

        branchLabel.translatesAutoresizingMaskIntoConstraints = false
        branchLabel.textColor = .controlAccentColor
        branchLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        branchLabel.lineBreakMode = .byTruncatingMiddle
        branchLabel.maximumNumberOfLines = 1
        branchLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        statusBar.addSubview(branchLabel)
        statusBar.addSubview(pathControl)
        statusBar.addSubview(statsLabel)
        NSLayoutConstraint.activate([
            pathControl.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 6),
            pathControl.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            pathControl.trailingAnchor.constraint(lessThanOrEqualTo: branchLabel.leadingAnchor, constant: -4),
            branchLabel.trailingAnchor.constraint(equalTo: statsLabel.leadingAnchor, constant: -6),
            branchLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            branchLabel.widthAnchor.constraint(lessThanOrEqualTo: statusBar.widthAnchor, multiplier: 0.35),
            pathControl.heightAnchor.constraint(equalToConstant: 22),

            statsLabel.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -10),
            statsLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor)
        ])
    }

    private func setupList() {
        columns.translatesAutoresizingMaskIntoConstraints = false
        listScrollView.drawsBackground = true
        listScrollView.backgroundColor = .textBackgroundColor
        listScrollView.hasVerticalScroller = true
        listScrollView.hasHorizontalScroller = true
        listScrollView.autohidesScrollers = true
        listScrollView.scrollerStyle = .overlay
        listScrollView.borderType = .noBorder
        listScrollView.automaticallyAdjustsContentInsets = true

        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        // NSTableView can compute row offsets directly when the delegate
        // does not implement heightOfRow for every item in the directory.
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = UITuning.paneRowHeight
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

        addColumn(identifier: "permissions", titleKey: "native.info.mode", width: 94, minWidth: 84, maxWidth: 134, alignment: .left)
        NotificationCenter.default.addObserver(self, selector: #selector(permissionsChanged),
                                               name: .filemanPermissionsChanged, object: nil)
        listScrollView.documentView = tableView
        contentContainer.addSubview(columns)
        columns.pinEdges(to: contentContainer)
        for column in [columns.parent, columns.child] {
            column.enter = { [weak self] path, entry in
                guard let self else { return }
                self.delegate?.filePane(self, enterColumn: path, selecting: entry?.path)
            }
        }
        tableView.onColumnArrow = { [weak self] right in
            guard let self, self.state.viewMode == .columns else { return false }
            if right {
                if let path = self.columns.child.path {
                    self.delegate?.filePane(self, enterColumn: path, selecting: nil)
                }
            } else if let path = self.columns.parent.path {
                self.delegate?.filePane(self, enterColumn: path, selecting: self.state.path)
            }
            return true
        }

        tableView.onCommand = { [weak self] command in self?.delegate?.run(command) }
        tableView.contextMenu = { [weak self] index in self?.contextMenu(at: index) }
        tableView.registerForDraggedTypes(FileDrop.types)
        tableView.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        tableView.setDraggingSourceOperationMask(.copy, forLocal: false)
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
        if identifier != "permissions" {
            column.sortDescriptorPrototype = NSSortDescriptor(key: identifier, ascending: true)
        }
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

        gridView.onCommand = { [weak self] command in self?.delegate?.run(command) }
        gridView.contextMenu = { [weak self] index in self?.contextMenu(at: index) }
        gridView.registerForDraggedTypes(FileDrop.types)
        gridView.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        gridView.setDraggingSourceOperationMask(.copy, forLocal: false)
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
            emptyStateView.centerXAnchor.constraint(equalTo: listScrollView.centerXAnchor),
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
        if inlineEditor != nil { finishRename(save: false) }
        state = newState
        reloadFromState(resetScroll: resetScroll)
    }

    func reloadFromState(resetScroll: Bool) {
        guard isViewLoaded else { return }
        tableView.endMarquee()
        locator.clear()
        updateGridSize()
        syncPreview()
        syncSortIndicators()
        let returningToList = columns.isHidden && state.viewMode != .grid
        applyViewModeFromState()
        reloadCurrentContent()
        updatePathControl()
        updateBanner()
        updateStatus()
        updateLoadingAndEmpty()
        if resetScroll || returningToList {
            scrollToTop()
            if state.viewMode == .columns, let row = state.primaryRow { tableView.scrollRowToVisible(row) }
        }
    }

    private func syncSortIndicators() {
        if let descriptor = tableView.sortDescriptors.first,
           descriptor.key == state.sort.field.rawValue,
           descriptor.ascending == (state.sort.order == .ascending) { return }
        isSyncingSort = true
        tableView.sortDescriptors = [
            NSSortDescriptor(key: state.sort.field.rawValue, ascending: state.sort.order == .ascending)
        ]
        isSyncingSort = false
    }

    @objc private func permissionsChanged() {
        let showPermissions = UserDefaults.standard.bool(forKey: "fileman.showPermissions")
        for column in tableView.tableColumns.dropFirst() {
            let hidden = state.viewMode == .columns || (column.identifier.rawValue == "permissions" && !showPermissions)
            if column.isHidden != hidden { column.isHidden = hidden }
        }
    }

    private func applyViewModeFromState() {
        columns.isHidden = state.viewMode == .grid
        gridScrollView.isHidden = !columns.isHidden
        let browsing = state.viewMode == .columns
        let name = tableView.tableColumns[0]
        name.title = browsing ? state.displayTitle() : L10n.t("fileList.columns.name")
        name.maxWidth = browsing ? 10_000 : 640
        permissionsChanged()
        columns.update(state, delegate: delegate, refresh: true)
    }

    private func reloadCurrentContent() {
        // Keep the hidden representation out of layout and selection work.
        if state.viewMode == .grid {
            if tableView.numberOfRows > 0 {
                isSyncingSelection = true
                tableView.reloadData()
                isSyncingSelection = false
            }
            reloadGrid()
        } else {
            if gridView.numberOfSections > 0 && gridView.numberOfItems(inSection: 0) > 0 {
                isSyncingSelection = true
                gridView.reloadData()
                isSyncingSelection = false
            }
            reloadList()
        }
    }

    private func reloadList() {
        isSyncingSelection = true
        tableView.reloadData()
        let rows = state.selectedRows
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
        gridView.selectionIndexPaths = Set(state.selectedRows.map { IndexPath(item: $0, section: 0) })
        isSyncingSelection = false
    }

    private func scrollToTop() {
        if !columns.isHidden {
            // The overlay table header occupies the clip view's top inset.
            // Forcing y=0 after scrollRowToVisible hides the first row.
            let clip = listScrollView.contentView
            var bounds = clip.bounds
            bounds.origin = NSPoint(x: 0, y: -max(clip.contentInsets.top, tableView.headerView?.frame.height ?? 0))
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            listScrollView.reflectScrolledClipView(clip)
        }
        if !gridScrollView.isHidden {
            gridScrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
            gridScrollView.reflectScrolledClipView(gridScrollView.contentView)
        }
    }

    func focusCurrentRepresentation() {
        guard isViewLoaded else { return }
        if state.viewMode != .grid {
            view.window?.makeFirstResponder(tableView)
        } else {
            view.window?.makeFirstResponder(gridView)
        }
    }

    func selectEntry(at index: Int) {
        guard isViewLoaded, state.entries.indices.contains(index) else { return }
        isSyncingSelection = true
        if state.viewMode != .grid {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            tableView.scrollRowToVisible(index)
        } else {
            let path = IndexPath(item: index, section: 0)
            gridView.selectionIndexPaths = [path]
            gridView.scrollToItems(at: [path], scrollPosition: .centeredVertically)
        }
        isSyncingSelection = false
        state.select(rows: IndexSet(integer: index))
        if state.viewMode == .columns { columns.update(state, delegate: delegate, refresh: false) }
        updateStatus()
        syncPreview()
        delegate?.filePaneDidChangeSelection(self)
    }

    // MARK: - Path / banner / status

    private func updatePathControl() {
        let items: [NSPathControlItem] = state.segments.enumerated().map { index, segment in
            let item = NSPathControlItem()
            let active = isActivePane && (view.window?.isKeyWindow ?? true)
            let color = active ? FilemanTheme.current.accent : FilemanTheme.current.secondary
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
        updateBranch()
    }

    private func updateBranch() {
        branchLabel.stringValue = state.git?.label ?? ""
        branchLabel.toolTip = state.git?.root
        branchLabel.isHidden = branchLabel.stringValue.isEmpty
    }

    func updateGit() {
        guard isViewLoaded else { return }
        updateBranch()
        if isRenaming { return }
        if state.viewMode != .grid {
            let range = tableView.rows(in: tableView.visibleRect)
            let column = tableView.column(withIdentifier: .init("name"))
            if column >= 0, range.length > 0 {
                tableView.reloadData(forRowIndexes: IndexSet(integersIn: range.location..<NSMaxRange(range)),
                                     columnIndexes: [column])
            }
        } else {
            for case let item as FileGridItem in gridView.visibleItems() {
                guard let index = gridView.indexPath(for: item)?.item, state.entries.indices.contains(index) else { continue }
                (item.view as? FileGridItemView)?.configure(entry: state.displayEntry(index))
            }
        }
    }

    private func segmentIcon(for segment: PathSegment, index: Int) -> NSImage? {
        if index == 0, state.deviceType != .local {
            return Symbol.image(Self.deviceSymbol(for: state.deviceType), pointSize: 12)
        }
        if segment.isArchiveRoot {
            return ThemeAssets.shared.symbol(.zip) ?? PanePathIcons.archive
        }
        if index == 0 {
            if state.deviceType == .local {
                return ThemeAssets.shared.symbol(.drive) ?? PanePathIcons.volume
            }
        }
        if segment.isInsideArchive {
            return ThemeAssets.shared.symbol(.folder) ?? PanePathIcons.folder
        }
        if state.deviceType == .local && index == 0 {
            return ThemeAssets.shared.symbol(.drive) ?? PanePathIcons.volume
        }
        return ThemeAssets.shared.symbol(.folder) ?? PanePathIcons.folder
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
        let selected = state.selectedRows.count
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
        if state.viewMode != .grid {
            state.select(rows: tableView.selectedRowIndexes)
        } else {
            state.select(rows: IndexSet(gridView.selectionIndexPaths.map(\.item)))
        }
        if state.viewMode == .columns { columns.update(state, delegate: delegate, refresh: false) }
        updateStatus()
        delegate?.filePaneDidRequestFocus(self)
        syncPreview()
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
            state.select(rows: IndexSet(integer: row))
            updateStatus()
            delegate?.filePane(self, didRequestOpen: entry)
        } else {
            openSelectedEntry()
        }
    }

    private func locate(_ event: NSEvent) -> Bool {
        guard !state.isLoading && !isRenaming else { return false }
        return locator.handle(event, entries: state.entries) { [weak self] index in
            self?.selectEntry(at: index)
        }
    }

    func stopPreview() {
        locator.clear()
        sidePreview.clear()
    }

    func syncPreview() {
        guard isViewLoaded else { return }
        previewWidth.constant = state.inlinePreview ? state.previewWidth : 0
        sidePreview.isHidden = !state.inlinePreview
        guard state.inlinePreview, let delegate else { sidePreview.clear(); return }
        sidePreview.show(state: state, core: delegate.core)
    }

    func updateGridSize() {
        guard isViewLoaded, gridIconSize != state.iconPoints else { return }
        gridIconSize = state.iconPoints
        applyGridMetrics()
    }

    private func handleMagnify(_ delta: CGFloat) {
        let candidate = min(128, max(40, gridIconSize + delta * 190))
        guard abs(candidate - gridIconSize) > 0.5 else { return }
        state.iconPoints = candidate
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
        state.viewMode != .grid ? state.entries.count : 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn, state.entries.indices.contains(row) else { return nil }
        let entry = state.displayEntry(row)
        let columnID = column.identifier.rawValue
        if columnID == "name" {
            let identifier = NSUserInterfaceItemIdentifier("cell.name")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? FileRowCellView)
                ?? FileRowCellView(mode: .name, identifier: identifier)
            cell.configureName(entry: entry, provider: iconProvider, thumbnail: delegate?.mediaThumbnails.request(entry, in: state))
            return cell
        }
        let mode: FileRowCellView.Mode
        switch columnID {
        case "size": mode = .size
        case "modified": mode = .modified
        case "permissions": mode = .permissions
        default: mode = .kind
        }
        let identifier = NSUserInterfaceItemIdentifier("cell.\(columnID)")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? FileRowCellView)
            ?? FileRowCellView(mode: mode, identifier: identifier)
        cell.configureMeta(entry: entry)
        return cell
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
        state.viewMode == .grid ? state.entries.count : 0
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        itemForRepresentedObjectAt indexPath: IndexPath
    ) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: FileGridItem.identifier, for: indexPath)
        guard let gridItem = item as? FileGridItem, state.entries.indices.contains(indexPath.item) else {
            return item
        }
        let entry = state.displayEntry(indexPath.item)
        gridItem.configure(entry: entry, provider: iconProvider, iconSize: gridIconSize,
                           thumbnail: delegate?.mediaThumbnails.request(entry, in: state),
                           local: !state.isArchive && state.deviceType == .local && delegate?.canPerform(.refresh) == true)
        return gridItem
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                        forRepresentedObjectAt indexPath: IndexPath) {
        (item as? FileGridItem)?.cancelIconLoad()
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

extension FilePaneViewController: NSTextFieldDelegate {
    private func contextMenu(at index: Int) -> NSMenu? {
        focusCurrentRepresentation()
        if state.entries.indices.contains(index) {
            if !state.selectedRows.contains(index) { selectEntry(at: index) }
            state.select(rows: state.selectedRows, primary: index)
        } else {
            tableView.deselectAll(nil)
            gridView.deselectAll(nil)
            handleSelectionChanged()
        }
        let menu = NSMenu()
        let groups: [[FileCommand]] = [
            [.open, .openDefault, .openFolderTab, .openSplitTab, .preview, .analyzeText, .editText, .forceHex, .info, .reveal],
            [.pictures, .recursivePictures, .archiveTree],
            [.newFolder, .newFile, .fromClipboard, .symlink, .rename, .batchRename, .duplicate, .alias, .permissions, .favorite, .pinFolder],
            [.cut, .copy, .copyPath, .paste, .moveHere, .copyToOther, .moveToOther],
            [.compare, .checksum, .compareChecksum, .findDuplicates, .searchNames, .searchContent, .analyzeSpace], [.compress, .browseAPK, .extract, .installAPK, .installHAP, .editImage, .convertImage, .convertVideo], [.deviceScreenshot, .deviceLog], [.trash, .delete], [.invert, .inlinePreview, .refresh, .hidden, .copyFolder, .revealFolder, .terminal]
        ]
        for group in groups {
            let enabled = group.filter { delegate?.canPerform($0) == true }
            guard !enabled.isEmpty else { continue }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for command in enabled {
                let item = command.item()
                if command == .copyPath {
                    let sub = NSMenu()
                    for variant in [FileCommand.copyPath, .copyURI, .copyName, .copyRelative]
                        where delegate?.canPerform(variant) == true {
                        sub.addItem(variant.item())
                    }
                    item.action = nil
                    item.submenu = sub
                }
                menu.addItem(item)
                if command == .open, !state.isArchive, state.deviceType == .local { addOpenWith(to: menu) }
            }
        }
        if !state.isArchive, !state.selectedRows.isEmpty, delegate?.canPerform(.copyPath) == true {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            addTags(to: menu)
            addDestinations(to: menu)
        }
        return menu.items.isEmpty ? nil : menu
    }

    func beginRename(_ entry: FileEntry, commit: @escaping (String) -> Void) -> Bool {
        guard let window = view.window, let row = state.primaryRow, state.entries[row].path == entry.path else { return false }
        let anchor: NSTextField?
        if state.viewMode != .grid {
            tableView.scrollRowToVisible(row)
            anchor = (tableView.view(atColumn: 0, row: row, makeIfNecessary: true) as? FileRowCellView)?.labelField
        } else {
            let index = IndexPath(item: row, section: 0)
            gridView.scrollToItems(at: [index], scrollPosition: .nearestVerticalEdge)
            anchor = (gridView.item(at: index)?.view as? FileGridItemView)?.labelField
        }
        guard let anchor else { return false }
        let rect = anchor.convert(anchor.bounds, to: view)
        let field = NSTextField(string: entry.name)
        field.font = anchor.font
        field.frame = NSRect(x: rect.minX - 3, y: rect.midY - 11,
                             width: max(60, min(max(rect.width + 8, 190), view.bounds.maxX - rect.minX)), height: 22)
        field.delegate = self
        field.isAutomaticTextCompletionEnabled = false
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        view.addSubview(field)
        inlineEditor = field
        commitName = commit
        window.makeFirstResponder(field)
        let stem = entry.isDirectory ? entry.name : (entry.name as NSString).deletingPathExtension
        (field.currentEditor() as? NSTextView)?.setSelectedRange(NSRange(location: 0, length: stem.utf16.count))
        return true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)): finishRename(save: false)
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)): finishRename(save: true)
        default: return false
        }
        focusCurrentRepresentation()
        return true
    }

    func controlTextDidEndEditing(_ obj: Notification) { finishRename(save: true) }

    private func finishRename(save: Bool) {
        guard let field = inlineEditor else { return }
        let name = field.currentEditor()?.string ?? field.stringValue
        let commit = commitName
        inlineEditor = nil
        commitName = nil
        field.delegate = nil
        field.removeFromSuperview()
        if save { commit?(name) }
    }

    private func writer(_ index: Int) -> NSPasteboardWriting? {
        guard state.entries.indices.contains(index) else { return nil }
        if state.isArchive || state.deviceType != .local {
            return delegate?.promisedItem(state.entries[index], in: state)
        }
        guard delegate?.canPerform(.copy) == true else { return nil }
        return NSURL(fileURLWithPath: state.entries.path(at: index))
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        writer(row)
    }

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        writer(indexPath.item)
    }

    private func dropTarget(_ index: Int?) -> String? {
        guard !state.isArchive, !state.isLoading, state.loadError == nil else { return nil }
        if let index, state.entries.indices.contains(index) {
            let entry = state.entries[index]
            if entry.isDirectory { return entry.path }
        }
        return state.path
    }

    private func operation(_ info: NSDraggingInfo, folderIndex: Int?) -> NSDragOperation {
        guard let path = dropTarget(folderIndex) else { return [] }
        return delegate?.operation(for: FileDrop(info), deviceID: state.deviceId, path: path) ?? []
    }

    private func accept(_ info: NSDraggingInfo, folderIndex: Int?) -> Bool {
        guard let path = dropTarget(folderIndex) else { return false }
        return delegate?.accept(FileDrop(info), deviceID: state.deviceId, path: path,
                                selectIn: path == state.path ? state : nil) == true
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        if dropOperation != .on || !state.entries.indices.contains(row) || !state.entries[row].isDirectory {
            tableView.setDropRow(-1, dropOperation: .on)
        }
        return operation(info, folderIndex: dropOperation == .on ? row : nil)
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        accept(info, folderIndex: dropOperation == .on ? row : nil)
    }

    func collectionView(_ collectionView: NSCollectionView, validateDrop info: NSDraggingInfo,
                        proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        operation(info, folderIndex: proposedDropOperation.pointee == .on ? (proposedDropIndexPath.pointee as IndexPath).item : nil)
    }

    func collectionView(_ collectionView: NSCollectionView, acceptDrop info: NSDraggingInfo,
                        indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        accept(info, folderIndex: dropOperation == .on ? indexPath.item : nil)
    }
}
