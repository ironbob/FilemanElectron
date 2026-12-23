import FilemanCoreFFI
import Foundation

enum PaneSide: Sendable {
    case left, right
}

enum PaneViewMode: String, Sendable {
    case list, grid
}

struct NavigationLocation: Sendable, Hashable {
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
    let side: PaneSide
    var deviceId: String
    var path: String
    var title: String
    var segments: [PathSegment] = []
    var entries: [FileEntry] = []
    var totalCount: Int = 0
    var sort = SortSpec()
    var query = ""
    var viewMode: PaneViewMode = .list
    var selectedPaths: Set<String> = []
    var primarySelectedPath: String?
    var backStack: [NavigationLocation] = []
    var forwardStack: [NavigationLocation] = []
    var isLoading = false
    var loadError: PaneLoadError?
    var loadGeneration = 0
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

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    var currentLocation: NavigationLocation {
        NavigationLocation(deviceId: deviceId, path: path, title: title, sidebarID: sidebarID)
    }

    var selectedEntries: [FileEntry] {
        guard !selectedPaths.isEmpty else { return [] }
        return entries.filter { selectedPaths.contains($0.path) }
    }

    var primarySelection: FileEntry? {
        guard let primarySelectedPath else { return nil }
        return entries.first { $0.path == primarySelectedPath } ?? selectedEntries.first
    }

    func displayTitle() -> String {
        if !title.isEmpty { return title }
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? deviceName : last
    }
}

@MainActor
final class TabSession {
    let id = UUID()
    let left: PaneState
    let right: PaneState
    var activeSide: PaneSide = .left
    var rightPaneVisible = true

    init(left: PaneState, right: PaneState) {
        self.left = left
        self.right = right
    }

    var activeState: PaneState {
        activeSide == .left ? left : right
    }

    var title: String {
        activeState.displayTitle()
    }
}
