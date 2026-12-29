import FilemanCoreFFI
import Foundation

/// Restore paths and presentation state. Credentials and live transports are never serialized.
struct WindowSession: Codable {
    struct Pane: Codable {
        let path: String
        let deviceID: String?
        let type: DeviceType?
        let back: [NavigationLocation]?
        let forward: [NavigationLocation]?
        let view: PaneViewMode
        let sort: SortSpec
        let iconPoints: CGFloat?
        let inlinePreview: Bool?
        let recursiveSearch: Bool?
        let previewWidth: CGFloat?

        @MainActor init(_ state: PaneState) {
            path = state.path
            deviceID = state.deviceId
            type = state.deviceType
            back = Array(state.backStack.suffix(100))
            forward = Array(state.forwardStack.suffix(100))
            view = state.viewMode
            sort = state.sort
            inlinePreview = state.inlinePreview
            recursiveSearch = state.recursiveSearch
            previewWidth = state.previewWidth
            iconPoints = state.iconPoints
        }
    }

    struct Tab: Codable {
        let left: Pane
        let right: Pane
        let side: PaneSide
        let dual: Bool
        let stacked: Bool
        let pinned: Bool?
        let alias: String?
    }

    let tabs: [Tab]
    let index: Int

    @MainActor init?(tabs: [TabSession], index: Int) {
        let regular = tabs.filter { $0.tool == nil }
        guard !regular.isEmpty else { return nil }
        self.index = regular.firstIndex { $0 === tabs[index] } ?? 0
        self.tabs = regular.map {
            Tab(left: Pane($0.left), right: Pane($0.right), side: $0.activeSide,
                dual: $0.rightPaneVisible, stacked: $0.stacked, pinned: $0.pinned, alias: $0.alias)
        }
    }
}
