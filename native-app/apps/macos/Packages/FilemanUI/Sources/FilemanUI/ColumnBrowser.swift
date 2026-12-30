import AppKit
import FilemanCoreFFI
import FilemanHost

/// Keep the working table as the sole owner of the command selection. Picking
/// a row in either neighboring directory promotes it to the working table.
@MainActor
final class ColumnBrowser: NSView {
    let parent: DirectoryColumn
    let child: DirectoryColumn
    private let current: NSScrollView
    private let left = NSBox()
    private let right = NSBox()

    init(current: NSScrollView, icons: SystemIconProvider) {
        self.current = current
        parent = DirectoryColumn(icons: icons)
        child = DirectoryColumn(icons: icons)
        super.init(frame: .zero)
        addSubview(current)
        for divider in [left, right] {
            divider.boxType = .separator
            addSubview(divider)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ state: PaneState, delegate: FilePaneDelegate?, refresh: Bool) {
        let enabled = state.viewMode == .columns && !state.isLoading && state.loadError == nil
        let previous = enabled && state.segments.last?.isArchiveRoot != true ? state.segments.dropLast().last : nil
        let selected = enabled && state.selectedRows.count == 1 ? state.primarySelection : nil
        let folder = selected?.isDirectory == true ? selected : nil
        parent.show(path: previous?.fullPath, title: previous?.label, highlighting: state.path,
                    state: state, delegate: delegate, refresh: refresh)
        child.show(path: folder?.path, title: folder?.name, highlighting: nil,
                   state: state, delegate: delegate, refresh: refresh)
        for column in [parent, child] {
            if column.path == nil { column.scroll.removeFromSuperview() }
            else if column.scroll.superview == nil { addSubview(column.scroll) }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let hasChild = child.path != nil
        let hasParent = parent.path != nil && (!hasChild || bounds.width >= 540)
        let side = min(260, floor(bounds.width * (hasChild && hasParent ? 0.32 : 0.46)))
        let start = hasParent ? side + 1 : 0
        let end = bounds.width - (hasChild ? side + 1 : 0)
        parent.scroll.isHidden = !hasParent
        left.isHidden = !hasParent
        right.isHidden = !hasChild
        let height = bounds.height
        if hasParent {
            parent.scroll.frame = NSRect(x: 0, y: 0, width: side, height: height)
            left.frame = NSRect(x: side, y: 0, width: 1, height: height)
        }
        if hasChild {
            right.frame = NSRect(x: end, y: 0, width: 1, height: height)
            child.scroll.frame = NSRect(x: end + 1, y: 0, width: side, height: height)
        }
        current.frame = NSRect(x: start, y: 0, width: max(0, end - start), height: height)
    }
}

@MainActor
final class DirectoryColumn: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let scroll = NSScrollView()
    let table = NSTableView()
    private let icons: SystemIconProvider
    private weak var source: PaneState?
    private weak var thumbnails: MediaThumbnails?
    private let column = NSTableColumn(identifier: .init("directory"))
    private var task: Task<Void, Never>?
    private var git: RepositoryStatus?
    private var entries: DirectoryRows = []
    private(set) var path: String?
    var enter: ((String, FileEntry?) -> Void)?

    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        (rowView.view(atColumn: 0) as? FileRowCellView)?.cancelIconLoad()
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        ThemeRowView()
    }

    init(icons: SystemIconProvider) {
        self.icons = icons
        super.init()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        column.minWidth = 50
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.style = .fullWidth
        table.rowSizeStyle = .custom
        table.rowHeight = UITuning.paneRowHeight
        table.intercellSpacing = .zero
        table.usesAlternatingRowBackgroundColors = false
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(picked)
        scroll.documentView = table
    }

    func show(path: String?, title: String?, highlighting: String?, state: PaneState,
              delegate: FilePaneDelegate?, refresh: Bool) {
        guard self.path != path || (refresh && path != nil) else { return }
        task?.cancel()
        self.path = path
        source = state
        thumbnails = delegate?.mediaThumbnails
        entries = []
        git = nil
        table.deselectAll(nil)
        table.reloadData()
        guard let path, let delegate else { return }
        let core = delegate.core
        let device = state.deviceId
        let hidden = delegate.showHidden
        let sort = state.sort
        let local = state.deviceType == .local && !state.isArchive && core is LiveFilemanCore
        let name = title ?? path
        table.setAccessibilityLabel(name)
        column.title = name + " …"
        column.headerToolTip = path
        task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(90))
                let listing = try await core.listDirectory(deviceId: device, path: path, sort: sort,
                                                           query: nil, showHidden: hidden)
                guard !Task.isCancelled, let self else { return }
                entries = listing.entries
                column.title = entries.isEmpty ? name + " · " + L10n.t("native.pane.empty") : name
                table.reloadData()
                if let highlighting, let index = entries.indexes(matching: [highlighting]).first {
                    table.selectRowIndexes([index], byExtendingSelection: false)
                    table.scrollRowToVisible(index)
                } else if !entries.isEmpty {
                    table.scrollRowToVisible(0)
                }
                guard local else { return }
                let status = await RepositoryStatus.load(deviceID: device, path: path, invalidate: refresh)
                guard !Task.isCancelled, let status else { return }
                git = status
                table.reloadData()
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.column.title = name + " · " + L10n.t("native.pane.loadFailed")
                self.column.headerToolTip = error.localizedDescription
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        var entry = entries[row]
        if let git { entry.gitStatus = git.entries[entry.name] }
        let id = NSUserInterfaceItemIdentifier("neighbor")
        let cell = table.makeView(withIdentifier: id, owner: self) as? FileRowCellView
            ?? FileRowCellView(mode: .name, identifier: id)
        let request = source.flatMap { thumbnails?.request(entry, in: $0) }
        cell.configureName(entry: entry, provider: icons, thumbnail: request)
        return cell
    }

    @objc private func picked() {
        guard let path, entries.indices.contains(table.selectedRow) else { return }
        enter?(path, entries[table.selectedRow])
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        if let path { enter?(path, nil) }
    }
}
