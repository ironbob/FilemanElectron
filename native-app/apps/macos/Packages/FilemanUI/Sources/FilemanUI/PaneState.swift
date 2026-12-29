import FilemanCoreFFI
import Foundation
import AppKit

enum PaneSide: String, Codable, Sendable {
    case left, right
}

enum PaneViewMode: String, Codable, Sendable {
    case list, grid, columns
}

struct NavigationLocation: Sendable, Hashable, Codable {
    var deviceId: String
    var path: String
    var title: String?
    var sidebarID: String?
}

enum PaneLoadError: Equatable {
    case offline(deviceName: String)
    case pairing(deviceName: String)
    case failed(message: String)
}

/// UI-side session snapshot for a single file pane. Business data (entries,
/// sorting, segments) is always produced by `FilemanCoreClient`; this object only
/// keeps view state such as selection, history stacks and view mode.
@MainActor
final class PaneState {
    var packagePreviews = [String: PackagePreview]()
    var activePackagePreview: PackagePreview? {
        packagePreviews.first(where: { path.hasPrefix($0.key) })?.value
    }
    let side: PaneSide
    var deviceId: String
    var path: String
    var title: String
    var segments: [PathSegment] = []
    private(set) var entries: DirectoryRows = []
    var totalCount: Int = 0
    var sort = SortSpec()
    var query = ""
    var recursiveSearch = false
    var skippedDirectories = 0
    var searchTask: Task<Void, Never>?
    var isCollection: Bool {
        !query.isEmpty && !path.contains("::") && (recursiveSearch || query.lowercased().hasPrefix("tag:"))
    }
    func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
    }
    var viewMode: PaneViewMode = .list
    var iconPoints: CGFloat = 64
    var previewWidth: CGFloat = 360
    var inlinePreview = false
    private(set) var selectedRows = IndexSet()
    private(set) var primaryRow: Int?
    private(set) var firstSelectedRow: Int?
    private var pendingSelection: [String]?
    var hasPendingSelection: Bool { pendingSelection != nil }
    var scrollOrigin: NSPoint?
    var rangeAnchor: Int?
    var revealRow: Int?
    var backStack: [NavigationLocation] = []
    var forwardStack: [NavigationLocation] = []
    var isLoading = false
    var loadError: PaneLoadError?
    var loadGeneration = 0
    var git: RepositoryStatus?
    var gitTask: Task<Void, Never>?

    func displayEntry(_ index: Int) -> FileEntry {
        var entry = entries[index]
        if let git, !isCollection { entry.gitStatus = git.entries[entry.name] }
        return entry
    }
    var deviceName: String = ""
    var deviceType: DeviceType = .local
    var capabilities: DeviceCapabilities = .local
    var sidebarID: String?
    var didInitialLoad = false

    init(side: PaneSide, location: PaneLocation, deviceName: String, deviceType: DeviceType, capabilities: DeviceCapabilities, sidebarID: String? = nil) {
        self.side = side
        self.deviceId = location.deviceId
        self.path = location.path
        self.title = location.title ?? (location.path as NSString).lastPathComponent
        self.deviceName = deviceName
        self.deviceType = deviceType
        self.capabilities = capabilities
        self.sidebarID = sidebarID
    }

    var isArchive: Bool { segments.contains(where: \.isArchiveRoot) }
    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    var currentLocation: NavigationLocation {
        NavigationLocation(deviceId: deviceId, path: path, title: title, sidebarID: sidebarID)
    }

    // Keep AppKit's range-based selection while the snapshot is stable.
    // Resolve paths only when an operation or a directory refresh needs them.
    var selectedPaths: [String] {
        selectedRows.map { entries.path(at: $0) }
    }

    func select(rows: IndexSet, primary: Int? = nil) {
        pendingSelection = nil
        revealRow = nil
        selectedRows = rows.intersection(IndexSet(integersIn: entries.indices))
        if selectedRows.count > 2 { firstSelectedRow = nil }
        else if firstSelectedRow.map(selectedRows.contains) != true { firstSelectedRow = selectedRows.first }
        primaryRow = primary.flatMap { selectedRows.contains($0) ? $0 : nil } ?? selectedRows.first
        if selectedRows.isEmpty || selectedRows.count == 1 { rangeAnchor = primaryRow }
    }

    func selectAfterRefresh(_ paths: [String]) {
        pendingSelection = paths
    }

    func replaceEntries(_ rows: DirectoryRows, reset: Bool = false) {
        guard !reset, !rows.isEmpty, pendingSelection != nil || !selectedRows.isEmpty else {
            entries = rows
            select(rows: [])
            return
        }
        var reveal = pendingSelection != nil
        let anchorPath = rangeAnchor.flatMap { entries.indices.contains($0) ? entries.path(at: $0) : nil }
        let firstPath = firstSelectedRow.map { entries.path(at: $0) }
        var indexes = rows.indexes(matching: Set(pendingSelection ?? selectedPaths))
        if reveal && indexes.isEmpty {
            // Newly arrived items may be hidden by the current search or dotfile filter.
            reveal = false
            indexes = rows.indexes(matching: Set(selectedPaths))
        }
        let primaryPath = reveal ? pendingSelection?.first : primaryRow.map { entries.path(at: $0) }
        entries = rows
        let primary = primaryPath.flatMap { path in indexes.first { rows.path(at: $0) == path } }
        firstSelectedRow = firstPath.flatMap { path in indexes.first { rows.path(at: $0) == path } }
        select(rows: indexes, primary: primary)
        rangeAnchor = reveal ? primaryRow : anchorPath.flatMap { path in indexes.first { rows.path(at: $0) == path } } ?? primaryRow
        if reveal { revealRow = primaryRow }
    }

    var selectedEntries: [FileEntry] {
        selectedRows.map { entries[$0] }
    }

    var primarySelection: FileEntry? {
        primaryRow.map { entries[$0] }
    }

    func displayTitle() -> String {
        if !title.isEmpty { return title }
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? deviceName : last
    }
}

@MainActor
protocol WorkspaceTool: AnyObject {
    var title: String { get }
    var root: ToolFile { get }
    func controller(in workspace: WorkspaceViewController) -> NSViewController
    func close()
}

@MainActor
final class TabSession {
    var tool: (any WorkspaceTool)?
    let id = UUID()
    let left: PaneState
    var right: PaneState
    var originID: UUID?
    var activeSide: PaneSide = .left
    var rightPaneVisible = true
    var stacked = false
    var pinned = false
    var alias: String?

    init(left: PaneState, right: PaneState) {
        self.left = left
        self.right = right
    }

    func cancelSearches() {
        left.cancelSearch()
        right.cancelSearch()
    }

    var activeState: PaneState {
        activeSide == .left ? left : right
    }

    var title: String {
        alias ?? tool?.title ?? activeState.displayTitle()
    }
}
