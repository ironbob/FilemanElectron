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
    func applyColor(_ color: FileColorTag?, device: String, paths: [String])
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
    func filePaneDidRequestSwitchPane(_ pane: FilePaneViewController) -> Bool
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

/// Only divide the space the split view has already allocated. A preferred
/// preview width must never become a minimum width for the pane or window.
private final class PaneBodyView: NSView {
    let content = NSView()
    let preview = SidePreview()
    var previewWidth: CGFloat = 0 {
        didSet { if previewWidth != oldValue { needsLayout = true } }
    }

    override func layout() {
        super.layout()
        let limit = min(floor(bounds.width * 0.55), max(140, bounds.width - 230))
        let width = min(previewWidth, limit)
        let frames = bounds.divided(atDistance: width, from: .maxXEdge)
        content.frame = frames.remainder
        preview.frame = frames.slice
    }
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

    // Keep the source directory alive for the lifetime of a folder drag. No
    // promise is materialized when the tab bar is the drop destination.
    private(set) var draggedFolder: (entry: FileEntry, source: PaneState, device: String)?
    private(set) var draggedTransfer: PaneTransfer?

    var dualVisible = false {
        didSet { if oldValue != dualVisible { updateFocusAppearance() } }
    }
    var isActivePane = false {
        didSet {
            if oldValue != isActivePane { updateFocusAppearance() }
        }
    }

    private let iconProvider: SystemIconProvider

    private let activeIndicator = PaneIndicatorView()
    private let bannerView = PaneBannerView()
    private var bannerHeightConstraint: NSLayoutConstraint?
    private let paneBody = PaneBodyView()
    private var contentContainer: NSView { paneBody.content }
    private var sidePreview: SidePreview { paneBody.preview }
    private let locator = NameLocator()

    private let listScrollView = NSScrollView()
    private(set) lazy var columns = ColumnBrowser(current: listScrollView, icons: iconProvider)
    private let tableView = PaneTableView()
    var isRenaming: Bool { inlineEditor != nil }
    private var inlineEditor: NSTextField?
    private var renamingPath: String?
    private var commitName: ((String) -> Void)?
    private let gridScrollView = NSScrollView()
    private let gridView = PaneCollectionView()
    private let flowLayout = NSCollectionViewFlowLayout()

    private let statusBar = PaneStatusBarView()
    let pathControl = FilePathControl()
    private let pathButton = NSButton()
    private var pathEditor: InlinePathField?
    private var editingLocation: NavigationLocation?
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
        activeIndicator.isActive = isActivePane && dualVisible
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

        paneBody.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(paneBody)
        paneBody.addSubview(contentContainer)
        paneBody.addSubview(sidePreview)
        sidePreview.resize = { [weak self] width in
            guard let self else { return }
            self.state.previewWidth = min(900, max(140, width))
            self.paneBody.previewWidth = self.state.previewWidth
        }
        sidePreview.dismiss = { [weak self] in
            self?.state.inlinePreview = false
            self?.syncPreview()
        }
        tableView.locate = { [weak self] in self?.locate($0) ?? false }
        gridView.locate = tableView.locate
        tableView.navigateSelection = { [weak self] in self?.navigateSelection($0) ?? false }
        gridView.navigateSelection = tableView.navigateSelection
        tableView.pointerSelection = { [weak self] in self?.beginSelection(at: $0, event: $1) ?? false }
        gridView.pointerSelection = tableView.pointerSelection
        locator.changed = { [weak self] in self?.updateLocationHighlights() }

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

            paneBody.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            paneBody.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            paneBody.topAnchor.constraint(equalTo: bannerView.bottomAnchor),
            paneBody.bottomAnchor.constraint(equalTo: statusBar.topAnchor),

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
            table.usesAlternatingRowBackgroundColors = false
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
                decorateGridItem(item, entry: entry)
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
        statsLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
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
        branchLabel.setContentHuggingPriority(.required, for: .horizontal)
        branchLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        statusBar.addSubview(branchLabel)
        pathButton.translatesAutoresizingMaskIntoConstraints = false
        pathButton.isBordered = false
        pathButton.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: L10n.t("filePane.goToDialog.title"))
        pathButton.toolTip = L10n.t("filePane.goToDialog.title")
        pathButton.target = self
        pathButton.action = #selector(editPath)
        statusBar.addSubview(pathButton)
        statusBar.addSubview(pathControl)
        statusBar.addSubview(statsLabel)
        NSLayoutConstraint.activate([
            pathControl.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 6),
            pathControl.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            pathControl.trailingAnchor.constraint(equalTo: pathButton.leadingAnchor, constant: -4),
            pathButton.widthAnchor.constraint(equalToConstant: 20),
            pathButton.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            pathButton.trailingAnchor.constraint(equalTo: branchLabel.leadingAnchor, constant: -4),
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
        listScrollView.hasHorizontalScroller = false
        listScrollView.autohidesScrollers = true
        listScrollView.borderType = .noBorder
        listScrollView.automaticallyAdjustsContentInsets = true

        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        // NSTableView can compute row offsets directly when the delegate
        // does not implement heightOfRow for every item in the directory.
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = UITuning.paneRowHeight
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.usesAlternatingRowBackgroundColors = false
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
        tableView.headerView = FolderHeaderView()
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(tableDoubleClicked(_:))
        tableView.setAccessibilityLabel(L10n.t("native.pane.selectHint"))

        addColumn(identifier: "name", titleKey: "fileList.columns.name", width: 124, minWidth: 1, maxWidth: 10_000, alignment: .left)
        let sizeWidth = ceil((Format.bytes(1023) as NSString).size(withAttributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        ]).width) + 18
        addColumn(identifier: "size", titleKey: "fileList.columns.size", width: max(82, sizeWidth),
                  minWidth: sizeWidth, maxWidth: 112, alignment: .center)
        addColumn(identifier: "modified", titleKey: "fileList.columns.dateModified", width: 90, minWidth: 84, maxWidth: 170, alignment: .left)
        addColumn(identifier: "kind", titleKey: "fileList.columns.kind", width: 78, minWidth: 56, maxWidth: 140, alignment: .left)

        addColumn(identifier: "permissions", titleKey: "native.info.mode", width: 94, minWidth: 84, maxWidth: 134, alignment: .left)
        NotificationCenter.default.addObserver(self, selector: #selector(fitListColumns),
                                               name: .filemanPermissionsChanged, object: nil)
        listScrollView.documentView = tableView
        listScrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(fitListColumns),
                                               name: NSView.frameDidChangeNotification, object: listScrollView.contentView)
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
            guard let self else { return false }
            return self.delegate?.filePaneDidRequestSwitchPane(self) == true
        }
        tableView.onOpen = { [weak self] in
            self?.openSelectedEntry()
        }
        tableView.onInteraction = { [weak self] in
            guard let self else { return }
            self.delegate?.filePaneDidRequestFocus(self)
        }
    }

    func tableViewColumnDidResize(_ notification: Notification) {
        guard !fittingColumns, NSApp.currentEvent?.type == .leftMouseDragged,
              let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn else { return }
        if column.identifier.rawValue == "name" {
            // Dragging the first divider trades width with the adjacent
            // columns while keeping the table inside the clip view.
            guard let old = notification.userInfo?["NSOldWidth"] as? CGFloat else { return }
            var remaining = old - column.width
            fittingColumns = true
            for other in tableView.tableColumns.dropFirst() where !other.isHidden {
                let next = min(other.maxWidth, max(other.minWidth, other.width + remaining))
                remaining -= next - other.width
                other.width = next
                if abs(remaining) < 0.5 { break }
            }
            fittingColumns = false
        } else {
            UserDefaults.standard.set(Double(column.width), forKey: "fileman.column." + column.identifier.rawValue)
        }
        fitListColumns()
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
        column.minWidth = minWidth
        column.maxWidth = maxWidth
        let saved = CGFloat(UserDefaults.standard.double(forKey: "fileman.column." + identifier))
        column.width = saved > 0 ? min(maxWidth, max(minWidth, saved)) : width
        column.resizingMask = [.userResizingMask]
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
        flowLayout.itemSize = NSSize(width: 112, height: 118)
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
            guard let self else { return false }
            return self.delegate?.filePaneDidRequestSwitchPane(self) == true
        }
        gridView.onDoubleClick = { [weak self] row in
            self?.openClickedRow(row)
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
        if let editingLocation, state !== newState || editingLocation != newState.currentLocation {
            closePathEditor(focus: false)
        }
        if inlineEditor != nil, state !== newState || newState.primarySelection?.path != renamingPath {
            finishRename(save: false)
        }
        if state !== newState || !resetScroll { saveScroll() }
        state = newState
        reloadFromState(resetScroll: resetScroll)
    }

    func saveScroll() {
        guard isViewLoaded, state.didInitialLoad, !state.entries.isEmpty, state.loadError == nil else { return }
        let scroll = state.viewMode == .grid ? gridScrollView : listScrollView
        guard !scroll.isHidden, scroll.contentView.bounds.height > 0 else { return }
        state.scrollOrigin = scroll.contentView.bounds.origin
    }

    func reloadFromState(resetScroll: Bool) {
        guard isViewLoaded else { return }
        tableView.endMarquee()
        locator.clear()
        updateGridSize()
        syncPreview()
        syncSortIndicators()
        applyViewModeFromState()
        reloadCurrentContent()
        updatePathControl()
        updateBanner()
        updateStatus()
        updateLoadingAndEmpty()
        if resetScroll { state.scrollOrigin = nil }
        if let origin = state.scrollOrigin {
            let scroll = state.viewMode == .grid ? gridScrollView : listScrollView
            scroll.documentView?.layoutSubtreeIfNeeded()
            let clip = scroll.contentView
            let bounds = NSRect(origin: origin, size: clip.bounds.size)
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scroll.reflectScrolledClipView(clip)
            state.scrollOrigin = nil
        } else if resetScroll {
            scrollToTop()
        }
        if let index = state.revealRow, state.entries.indices.contains(index) {
            state.revealRow = nil
            reveal(index)
        } else if resetScroll && state.viewMode == .columns, let row = state.primaryRow {
            tableView.scrollRowToVisible(row)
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

    private var fittingColumns = false

    @objc private func fitListColumns() {
        guard !fittingColumns else { return }
        let split = parent as? DualPaneViewController
        let other = split.map { $0.leftPane === self ? $0.rightPane : $0.leftPane }
        // A centered divider can give one table a spare point. Use the same
        // breakpoint for both and give any extra space to the filename.
        var commonWidth: CGFloat?
        if let other, split?.isRightVisible == true, state.viewMode == .list, other.state.viewMode == .list,
           abs(listScrollView.frame.width - other.listScrollView.frame.width) <= 1 {
            commonWidth = min(listScrollView.contentSize.width, other.listScrollView.contentSize.width)
        }
        applyColumnWidths(commonWidth: commonWidth)
        other?.applyColumnWidths(commonWidth: commonWidth)
    }

    private func applyColumnWidths(commonWidth: CGFloat?) {
        let width = listScrollView.contentView.bounds.width
        guard !fittingColumns, width > 0, let name = tableView.tableColumns.first else { return }
        fittingColumns = true
        defer { fittingColumns = false }

        // Full-width tables add a leading and trailing inset outside the
        // columns' declared widths. Measure them, including in single-column mode.
        let columns = tableView.tableColumns
        let margins = columns.enumerated().reduce(CGFloat.zero) { sum, pair in
            guard !pair.element.isHidden else { return sum }
            return sum + tableView.rect(ofColumn: pair.offset).width - pair.element.width
        }
        var available = width - margins
        let extra = max(0, width - (commonWidth ?? width))
        let permissions = UserDefaults.standard.bool(forKey: "fileman.showPermissions")
        // Keep the filename readable. A requested permission column takes
        // priority over dates and kinds when previewing or working side by side.
        for key in ["size", "permissions", "modified", "kind"] {
            guard let column = tableView.tableColumn(withIdentifier: .init(key)) else { continue }
            let visible = state.viewMode == .list && (key != "permissions" || permissions)
                && available - extra - column.width >= 132
            if column.isHidden == visible { column.isHidden = !visible }
            if visible { available -= column.width }
        }
        let target = max(name.minWidth, available)
        if name.width != target { name.width = target }
    }

    private func applyViewModeFromState() {
        columns.isHidden = state.viewMode == .grid
        gridScrollView.isHidden = !columns.isHidden
        let browsing = state.viewMode == .columns
        let name = tableView.tableColumns[0]
        name.title = browsing ? state.displayTitle() : L10n.t("fileList.columns.name")
        fitListColumns()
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

    private func reveal(_ index: Int) {
        if state.viewMode == .grid {
            gridView.layoutSubtreeIfNeeded()
            gridView.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .nearestVerticalEdge)
        } else {
            tableView.scrollRowToVisible(index)
        }
    }

    func selectEntry(at index: Int) {
        applySelection(IndexSet(integer: index), focus: index, anchor: index)
    }

    private func applySelection(_ rows: IndexSet, focus: Int, anchor: Int) {
        guard isViewLoaded, state.entries.indices.contains(focus) else { return }
        isSyncingSelection = true
        if state.viewMode == .grid {
            gridView.selectionIndexPaths = Set(rows.map { IndexPath(item: $0, section: 0) })
        } else {
            tableView.selectRowIndexes(rows, byExtendingSelection: false)
        }
        isSyncingSelection = false
        state.select(rows: rows, primary: focus)
        state.rangeAnchor = anchor
        reveal(focus)
        if state.viewMode == .columns { columns.update(state, delegate: delegate, refresh: false) }
        updateStatus()
        syncPreview()
        delegate?.filePaneDidChangeSelection(self)
    }

    private func beginSelection(at index: Int?, event: NSEvent) -> Bool {
        locator.clear()
        guard let index, state.entries.indices.contains(index) else { return false }
        let flags = event.modifierFlags
        guard flags.contains(.shift), !flags.contains(.control), event.clickCount == 1 else {
            state.rangeAnchor = index
            return false
        }
        let anchor = state.rangeAnchor ?? state.primaryRow ?? index
        var range = IndexSet(integersIn: min(anchor, index)...max(anchor, index))
        if flags.contains(.command) { range.formUnion(state.selectedRows) }
        focusCurrentRepresentation()
        applySelection(range, focus: index, anchor: anchor)
        return true
    }

    private func navigateSelection(_ event: NSEvent) -> Bool {
        let key = event.keyCode
        guard [115, 119, 123, 124, 125, 126].contains(key),
              event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
              !state.entries.isEmpty, !isRenaming else { return false }
        locator.clear()
        let extend = event.modifierFlags.contains(.shift)
        let last = state.entries.count - 1
        let current = state.primaryRow ?? 0
        let grid = state.viewMode == .grid
        let spacing = flowLayout.minimumInteritemSpacing
        let usable = gridView.bounds.width - flowLayout.sectionInset.left - flowLayout.sectionInset.right
        let step = grid ? max(1, Int((usable + spacing) / (flowLayout.itemSize.width + spacing))) : 1
        let next: Int
        if state.primaryRow == nil && !extend {
            next = key == 119 || key == 126 ? last : 0
        } else {
            switch key {
            case 115: next = 0
            case 119: next = last
            case 125: next = min(last, current + step)
            case 126: next = max(0, current - step)
            case 123 where extend || grid: next = !extend && current % step == 0 ? current : max(0, current - 1)
            case 124 where extend || grid: next = min(last, current + 1)
            default: return true
            }
        }
        if !extend, state.primaryRow == next, key != 115 && key != 119 { return true }
        if extend {
            let anchor = state.rangeAnchor ?? current
            applySelection(IndexSet(integersIn: min(anchor, next)...max(anchor, next)), focus: next, anchor: anchor)
        } else {
            selectEntry(at: next)
        }
        return true
    }

    // MARK: - Path / banner / status

    private func updatePathControl() {
        let items: [NSPathControlItem] = state.segments.enumerated().map { index, segment in
            let item = NSPathControlItem()
            let active = isActivePane && (view.window?.isKeyWindow ?? true)
            let current = index == state.segments.count - 1
            let theme = FilemanTheme.current
            let color = current ? (active ? theme.accent : theme.ink) : theme.secondary
            let font = NSFont.systemFont(ofSize: 12, weight: current && isActivePane ? .semibold : .regular)
            item.attributedTitle = NSAttributedString(
                string: segment.label,
                attributes: [.font: font, .foregroundColor: color]
            )
            item.image = segmentIcon(for: segment, index: index)
            return item
        }
        pathControl.toolTip = state.path
        pathControl.display(items)
        updateBranch()
    }

    private func updateBranch() {
        branchLabel.stringValue = state.git?.label ?? ""
        branchLabel.toolTip = state.git?.root
        branchLabel.isHidden = pathEditor != nil || branchLabel.stringValue.isEmpty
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

    @objc func editPath() {
        guard let delegate, let window = view.window, pathEditor == nil else { return }
        delegate.filePaneDidRequestFocus(self)
        let location = state.currentLocation
        let core = delegate.core
        let input = InlinePathField()
        pathEditor = input
        editingLocation = location
        input.translatesAutoresizingMaskIntoConstraints = false
        input.delegate = input
        input.stringValue = location.path
        input.controlSize = .small
        input.cell?.usesSingleLineMode = true
        input.cell?.isScrollable = true
        input.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        input.dismiss = { [weak self] focus in self?.closePathEditor(focus: focus) }
        input.showIssue = { [weak self, weak input] message in
            input?.textColor = message == nil ? .labelColor : .systemRed
            input?.toolTip = message
            self?.statsLabel.isHidden = message == nil
            self?.statsLabel.stringValue = message ?? ""
            self?.statsLabel.toolTip = message
            self?.statsLabel.textColor = .systemRed
        }
        input.submit = { [weak self, weak input] raw in
            guard let self, let input, input.request == nil else { return }
            if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.closePathEditor(focus: true)
                self.delegate?.run(.refresh)
                return
            }
            input.request = Task { [weak self, weak input] in
                do {
                    let path = try await FolderDestination.resolve(raw, deviceID: location.deviceId, from: location.path, core: core)
                    guard !Task.isCancelled, let self, let input, self.pathEditor === input,
                          self.state.currentLocation == location else { return }
                    self.closePathEditor(focus: true)
                    self.delegate?.filePane(self, didRequestNavigateTo: .init(deviceId: location.deviceId, path: path,
                        title: nil, sidebarID: nil), recordHistory: true)
                } catch {
                    guard !Task.isCancelled, let input else { return }
                    input.request = nil
                    input.showIssue?(error.localizedDescription)
                    input.selectText(nil)
                }
            }
        }
        for item in [pathControl, pathButton, branchLabel, statsLabel] as [NSView] { item.isHidden = true }
        statusBar.addSubview(input)
        let limit = statsLabel.widthAnchor.constraint(lessThanOrEqualTo: statusBar.widthAnchor, multiplier: 0.4)
        limit.identifier = "pathIssueLimit"
        statsLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        NSLayoutConstraint.activate([
            input.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 6),
            input.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            input.trailingAnchor.constraint(equalTo: statsLabel.leadingAnchor, constant: -6), limit
        ])
        input.showIssue?(nil)
        window.makeFirstResponder(input)
        input.selectText(nil)
    }

    private func closePathEditor(focus: Bool) {
        guard let input = pathEditor else { return }
        pathEditor = nil
        editingLocation = nil
        input.delegate = nil
        input.request?.cancel()
        input.removeFromSuperview()
        statusBar.constraints.first { $0.identifier == "pathIssueLimit" }?.isActive = false
        statsLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        for item in [pathControl, pathButton, branchLabel, statsLabel] as [NSView] { item.isHidden = false }
        branchLabel.isHidden = branchLabel.stringValue.isEmpty
        updateStatus()
        if focus { focusCurrentRepresentation() }
    }

    @objc private func pathItemClicked(_ sender: FilePathControl) {
        guard let clicked = sender.clickedPathItem,
              let item = sender.pathItems.firstIndex(where: { $0 === clicked }) else { return }
        if let index = sender.segmentIndex(for: item) {
            guard state.segments.indices.contains(index) else { return }
            delegate?.filePane(self, didRequestNavigateToSegment: state.segments[index])
        } else {
            let menu = NSMenu()
            for segment in state.segments.prefix(sender.hiddenCount).reversed() {
                let entry = menu.addItem(withTitle: segment.label, action: #selector(openAncestor(_:)), keyEquivalent: "")
                entry.target = self
                entry.representedObject = segment
                entry.toolTip = segment.fullPath
            }
            menu.popUp(positioning: nil, at: .zero, in: sender)
        }
    }

    @objc private func openAncestor(_ item: NSMenuItem) {
        guard let segment = item.representedObject as? PathSegment else { return }
        delegate?.filePane(self, didRequestNavigateToSegment: segment)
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
                text: state.isCollection
                    ? L10n.t("native.search.collection", ["query": state.query, "count": String(state.skippedDirectories)])
                    : L10n.t("native.pane.searchBanner", ["query": state.query]),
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
        guard pathEditor == nil else { return }
        let total = state.entries.count
        let selected = state.selectedRows.count
        let compact: String
        let accessibility: String
        if let locating = locator.status {
            compact = locating
            accessibility = locating
        } else if selected == 0 {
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
        statsLabel.textColor = FilemanTheme.current.secondary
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
        activeIndicator.isActive = isActivePane && dualVisible
        (tableView.headerView as? FolderHeaderView)?.focused = activeIndicator.isActive
        BrowserMotion.fade(pathControl)
        for case let item as FileGridItem in gridView.visibleItems() {
            (item.view as? FileGridItemView)?.paneActive = isActivePane
        }
        updatePathControl()
        updateStatus()
    }

    // MARK: - Selection & actions

    private func handleSelectionChanged() {
        let rows = state.viewMode == .grid ? IndexSet(gridView.selectionIndexPaths.map(\.item)) : tableView.selectedRowIndexes
        let anchor = state.rangeAnchor.flatMap { rows.contains($0) ? $0 : nil }
        state.select(rows: rows, primary: anchor ?? state.primaryRow)
        if anchor == nil { state.rangeAnchor = state.primaryRow }
        if state.viewMode == .columns { columns.update(state, delegate: delegate, refresh: false) }
        updateStatus()
        delegate?.filePaneDidRequestFocus(self)
        syncPreview()
        delegate?.filePaneDidChangeSelection(self)
    }

    func previewOrigin(in container: NSView) -> NSPoint? {
        guard let row = state.primaryRow else { return nil }
        if state.viewMode == .grid {
            guard let item = gridView.item(at: IndexPath(item: row, section: 0)) else { return nil }
            return item.view.convert(NSPoint(x: item.view.bounds.midX, y: item.view.bounds.midY), to: container)
        }
        guard row < tableView.numberOfRows else { return nil }
        let rect = tableView.rect(ofRow: row)
        guard rect.intersects(tableView.visibleRect) else { return nil }
        return tableView.convert(NSPoint(x: rect.minX + 24, y: rect.midY), to: container)
    }

    private func openSelectedEntry() {
        if let entry = state.primarySelection ?? state.selectedEntries.first {
            delegate?.filePane(self, didRequestOpen: entry)
        }
    }

    @objc private func tableDoubleClicked(_ sender: Any?) {
        openClickedRow(tableView.clickedRow)
    }

    private func openClickedRow(_ row: Int) {
        guard state.entries.indices.contains(row) else { return }
        let entry = state.entries[row]
        if state.selectedRows.contains(row) {
            state.select(rows: state.selectedRows, primary: row)
        } else {
            selectEntry(at: row)
        }
        delegate?.filePane(self, didRequestOpen: entry)
    }

    private func updateLocationHighlights() {
        guard isViewLoaded else { return }
        updateStatus()
        if state.viewMode == .grid {
            for case let item as FileGridItem in gridView.visibleItems() {
                guard let index = gridView.indexPath(for: item)?.item, let cell = item.view as? FileGridItemView else { continue }
                locator.highlight(cell.labelField, at: index)
            }
        } else {
            let column = tableView.column(withIdentifier: .init("name"))
            let rows = tableView.rows(in: tableView.visibleRect)
            guard column >= 0, rows.length > 0 else { return }
            for row in rows.location..<NSMaxRange(rows) {
                if let cell = tableView.view(atColumn: column, row: row, makeIfNecessary: false) as? FileRowCellView {
                    locator.highlight(cell.labelField, at: row)
                }
            }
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
        paneBody.previewWidth = state.inlinePreview ? state.previewWidth : 0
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
        let height = (gridIconSize + 54).rounded()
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
            cell.toolTip = state.isCollection ? entry.path : nil
            cell.configureName(entry: entry, provider: iconProvider, thumbnail: delegate?.mediaThumbnails.request(entry, in: state))
            locator.highlight(cell.labelField, at: row)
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

    private func decorateGridItem(_ item: FileGridItem, entry: FileEntry) {
        guard let cell = item.view as? FileGridItemView else { return }
        cell.paneActive = isActivePane
        let workspace = delegate as? WorkspaceViewController
        let favorite = entry.kind == .dir && workspace?.bootstrap.sections.contains { section in
            section.entries.contains { $0.id.hasPrefix("pinned.") && $0.deviceId == state.deviceId && $0.path == entry.path }
        } == true
        cell.showFavorite(favorite)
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
        decorateGridItem(gridItem, entry: entry)
        gridItem.configure(entry: entry, provider: iconProvider, iconSize: gridIconSize,
                           thumbnail: delegate?.mediaThumbnails.request(entry, in: state),
                           local: !state.isArchive && state.deviceType == .local && delegate?.canPerform(.refresh) == true)
        if let cell = gridItem.view as? FileGridItemView { locator.highlight(cell.labelField, at: indexPath.item) }
        gridItem.view.toolTip = state.isCollection ? entry.path : entry.name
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
    private struct MenuSelection {
        let device: String
        let directory: String
        let paths: [String]
        let target: FileEntry?
        let other: String?
        let side: PaneSide
    }

    private enum Compression { case zip, sevenZip }

    private struct MenuAction {
        let selection: MenuSelection
        let command: FileCommand
        var compression: Compression? = nil
    }

    private func contextMenu(at index: Int) -> NSMenu? {
        guard let workspace = delegate as? WorkspaceViewController else { return nil }
        workspace.filePaneDidRequestFocus(self)
        focusCurrentRepresentation()
        let background = !state.entries.indices.contains(index)
        if background {
            tableView.deselectAll(nil)
            gridView.deselectAll(nil)
            handleSelectionChanged()
        } else {
            if !state.selectedRows.contains(index) { selectEntry(at: index) }
            state.select(rows: state.selectedRows, primary: index)
            syncPreview()
        }
        let other = state.side == .left ? workspace.activeTab.right : workspace.activeTab.left
        let snapshot = MenuSelection(device: state.deviceId, directory: state.path, paths: state.selectedPaths,
            target: state.primarySelection,
            other: workspace.activeTab.rightPaneVisible && other.deviceId == state.deviceId ? other.path : nil,
            side: state.side)
        let menu = NSMenu()
        let groups: [[FileCommand]] = background ? [
            [.refresh, .invert],
            [.newFolder, .newFile, .fromClipboard, .symlink, .paste, .moveHere],
            [.favorite, .hidden, .goTo, .inlinePreview],
            [.findDuplicates, .searchNames, .searchContent, .analyzeSpace, .recursiveSearch],
            [.revealFolder, .terminal, .copyPath],
            [.deviceScreenshot, .deviceLog]
        ] : [
            [.open, .openDefault, .openFolderTab, .openSplitTab, .preview, .showParent],
            [.pictures, .recursivePictures, .analyzeText, .editText, .forceHex],
            [.info, .rename, .batchRename, .duplicate, .alias, .permissions, .pinFolder],
            [.cut, .copy, .copyPath, .copyToOther, .moveToOther],
            [.compare, .checksum, .compareChecksum, .findDuplicates, .searchNames, .searchContent, .analyzeSpace],
            [.compress, .archiveTree, .browseArchive, .browseAPK, .extract, .installAPK, .installHAP,
             .editImage, .convertImage, .convertVideo],
            [.reveal, .terminal],
            [.trash, .delete]
        ]
        var grouped = Set<FileCommand>()
        if let target = snapshot.target, snapshot.paths.count == 1, state.deviceType == .local,
           FileKindRegistry.resolve(target.name)?.kind == "zip", workspace.canPerform(.archiveTree) {
            let zip = NSMenu()
            let choices: [(FileCommand, String)] = [(.browseArchive, "browseZip"), (.browseAPK, "browseZip"),
                (.archiveTree, "treePreviewZip"), (.extract, "extractZip"), (.forceHex, "openAsHex")]
            for (command, key) in choices where workspace.canPerform(command) {
                let child = menuItem(command, selection: snapshot)
                child.title = L10n.t("fileList.menu." + key)
                if command == .browseArchive || command == .browseAPK {
                    child.keyEquivalent = "o"
                    child.keyEquivalentModifierMask = .command
                }
                zip.addItem(child)
                grouped.insert(command)
            }
            menu.addItem(withTitle: L10n.t("fileList.menu.zipMenu"), action: nil, keyEquivalent: "").submenu = zip
            if !["apk", "hap"].contains(target.fileExtension?.lowercased() ?? "") { grouped.insert(.open) }
        }
        for group in groups {
            let enabled = group.filter { !grouped.contains($0) && ($0 == .copyPath || workspace.canPerform($0)) }
            guard !enabled.isEmpty else { continue }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for command in enabled where !grouped.contains(command) {
                if command == .invert {
                    menu.addItem(withTitle: L10n.t("native.menu.selectAll"),
                                 action: #selector(NSStandardKeyBindingResponding.selectAll(_:)), keyEquivalent: "a")
                }
                let item = menuItem(command, selection: snapshot)
                switch command {
                case .pictures:
                    let sub = NSMenu()
                    for variant in [FileCommand.pictures, .recursivePictures] where workspace.canPerform(variant) {
                        let child = menuItem(variant, selection: snapshot)
                        child.title = L10n.t(variant == .pictures ? "fileList.menu.previewImages" : "fileList.menu.previewImagesRecursive")
                        sub.addItem(child)
                        grouped.insert(variant)
                    }
                    item.action = nil
                    item.title = L10n.t("fileList.menu.images")
                    item.submenu = sub
                case .compress:
                    item.title = snapshot.paths.count == 1
                        ? L10n.t("fileList.menu.archiveItem", ["name": snapshot.target?.name ?? ""])
                        : L10n.t("fileList.menu.archiveMulti", ["count": String(snapshot.paths.count)])
                    if state.deviceType == .local, (workspace.core as? LiveFilemanCore)?.supportsSevenZip == true {
                        let sub = NSMenu()
                        for variant in [Compression.zip, .sevenZip] {
                            let child = menuItem(.compress, selection: snapshot)
                            child.title = L10n.t(variant == .zip ? "fileList.menu.compressZip" : "fileList.menu.compress7z")
                            child.representedObject = MenuAction(selection: snapshot, command: .compress, compression: variant)
                            sub.addItem(child)
                        }
                        item.action = nil
                        item.submenu = sub
                    } else {
                        item.representedObject = MenuAction(selection: snapshot, command: .compress, compression: .zip)
                    }
                case .copyPath:
                    let sub = NSMenu()
                    let variants: [(FileCommand, String)] = [(.copyPath, "Posix"), (.copyURI, "Uri"),
                                                            (.copyRelative, "Relative"), (.copyName, "Name")]
                    for (variant, suffix) in variants where variant != .copyRelative || snapshot.other != nil {
                        let child = menuItem(variant, selection: snapshot)
                        child.title = L10n.t("fileList.menu.copyPath" + suffix)
                        sub.addItem(child)
                    }
                    item.action = nil
                    item.keyEquivalent = ""
                    item.title = L10n.t("fileList.menu.copyPath")
                    item.submenu = sub
                case .hidden:
                    item.title = L10n.t(workspace.showHidden ? "fileList.menu.hideHidden" : "fileList.menu.showHidden")
                case .favorite:
                    if workspace.isFavorite { item.title = L10n.t("native.file.unpin") }
                case .preview: item.title = L10n.t("fileList.menu.quickLook")
                case .inlinePreview: item.state = state.inlinePreview ? .on : .off
                case .recursiveSearch: item.state = state.recursiveSearch ? .on : .off
                case .fromClipboard:
                    item.title = L10n.t(workspace.clipboard.containsImage ? "fileList.menu.newFromClipboardImage" :
                                         "fileList.menu.newFromClipboardText")
                default: break
                }
                menu.addItem(item)
            }
        }
        if !state.isArchive, !background {
            menu.addItem(.separator())
            addTags(to: menu)
            addDestinations(to: menu)
        }
        if state.deviceType == .local && !state.isArchive { addOpenWith(to: menu) }
        return menu.items.isEmpty ? nil : menu
    }

    private func menuItem(_ command: FileCommand, selection: MenuSelection) -> NSMenuItem {
        let keys: [FileCommand: (String, NSEvent.ModifierFlags)] = [
            .open: ("o", .command), .preview: (" ", []), .info: ("i", .command),
            .newFolder: ("n", [.shift, .command]), .goTo: ("g", [.shift, .command]),
            .refresh: ("r", .command), .invert: ("a", [.command, .option]), .hidden: (".", [.shift, .command]),
            .copy: ("c", .command), .cut: ("x", .command), .paste: ("v", .command),
            .moveHere: ("v", [.command, .option]), .duplicate: ("d", .command),
            .copyPath: ("c", [.command, .option]), .batchRename: ("r", [.shift, .command]),
            .trash: ("\u{8}", .command), .compare: ("d", [.shift, .command])
        ]
        let item = command.item(key: keys[command]?.0 ?? "", modifiers: keys[command]?.1 ?? [])
        item.target = self
        item.action = #selector(runMenuItem(_:))
        item.representedObject = MenuAction(selection: selection, command: command)
        return item
    }

    @objc private func runMenuItem(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? MenuAction,
              let workspace = delegate as? WorkspaceViewController else { return }
        let saved = action.selection
        let paths = saved.paths.isEmpty ? [saved.directory] : saved.paths
        let target = saved.target?.path ?? saved.directory
        switch action.command {
        case .copyPath: workspace.clipboard.copyString(paths.joined(separator: "\n"))
        case .copyName: workspace.clipboard.copyString(saved.target?.name ?? (saved.directory as NSString).lastPathComponent)
        case .copyURI:
            workspace.clipboard.copyString(paths.map { URL(fileURLWithPath: $0, isDirectory: false).absoluteString }.joined(separator: "\n"))
        case .copyRelative:
            if let other = saved.other, let value = workspace.core.metadata?.relativePaths(from: other, paths: [target]).first {
                workspace.clipboard.copyString(value)
            }
        case .reveal: NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: target)])
        default:
            guard !workspace.hasOverlay, state.side == saved.side, state.deviceId == saved.device,
                  state.path == saved.directory, workspace.pane(for: state) === self else { return }
            workspace.filePaneDidRequestFocus(self)
            if !saved.paths.isEmpty {
                let indexes = state.entries.indexes(matching: Set(saved.paths))
                guard indexes.count == saved.paths.count,
                      let primary = indexes.first(where: { state.entries.path(at: $0) == target }) else { return }
                if state.selectedRows != indexes || state.primaryRow != primary {
                    applySelection(indexes, focus: primary, anchor: primary)
                }
            }
            if let compression = action.compression {
                guard workspace.canPerform(.compress) else { return }
                switch compression {
                case .zip: workspace.compressZip(saved.paths, in: state)
                case .sevenZip: workspace.compress(saved.paths, in: state, sevenZip: true)
                }
            } else {
                workspace.run(action.command)
            }
        }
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
        renamingPath = entry.path
        commitName = commit
        window.makeFirstResponder(field)
        let stem = entry.isDirectory ? entry.name : (entry.name as NSString).deletingPathExtension
        (field.currentEditor() as? NSTextView)?.setSelectedRange(NSRange(location: 0, length: stem.utf16.count))
        return true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === inlineEditor, !textView.hasMarkedText() else { return false }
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
        renamingPath = nil
        commitName = nil
        field.delegate = nil
        field.removeFromSuperview()
        if save { commit?(name) }
    }

    private func updateDrag(_ indexes: IndexSet) {
        let rows = indexes.intersection(IndexSet(integersIn: state.entries.indices))
        if state.isArchive {
            let members = rows.map { state.entries[$0] }.filter(\.canPromiseFile)
            draggedTransfer = members.isEmpty ? nil : PaneTransfer(device: state.deviceId, paths: members.map(\.path),
                archiveNames: members.map(\.name), archiveLease: state.activePackagePreview)
        } else {
            let paths = rows.compactMap { index -> String? in
                if state.deviceType != .local {
                    guard state.capabilities.canCopyFrom, state.entries[index].canPromiseFile else { return nil }
                }
                return state.entries.path(at: index)
            }
            draggedTransfer = paths.isEmpty ? nil : PaneTransfer(device: state.deviceId, paths: paths)
        }
        if rows.count == 1, let index = rows.first, state.entries[index].kind == .dir {
            draggedFolder = (state.entries[index], state, state.deviceId)
        } else if draggedFolder != nil {
            draggedFolder = nil
        }
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   willBeginAt screenPoint: NSPoint, forRowIndexes rows: IndexSet) {
        updateDrag(rows)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   endedAt screenPoint: NSPoint, operation: NSDragOperation) { updateDrag([]) }

    func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                        willBeginAt screenPoint: NSPoint, forItemsAt indexPaths: Set<IndexPath>) {
        updateDrag(IndexSet(indexPaths.map(\.item)))
    }

    func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                        endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) { updateDrag([]) }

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
