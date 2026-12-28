import FilemanCoreFFI
import Foundation

/// Only local paths and presentation preferences are persisted. Directory
/// contents and metadata are reloaded, and no searches or selections are saved.
struct WindowSession: Codable {
    struct Pane: Codable {
        let path: String
        let view: PaneViewMode
        let sort: SortSpec
        let iconPoints: CGFloat?
        let inlinePreview: Bool?
        let previewWidth: CGFloat?

        @MainActor init(_ state: PaneState) {
            path = state.path
            view = state.viewMode
            sort = state.sort
            inlinePreview = state.inlinePreview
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
        let local = tabs.filter {
            $0.tool == nil && $0.left.deviceType == .local && $0.right.deviceType == .local
        }
        guard !local.isEmpty else { return nil }
        self.index = local.firstIndex { $0 === tabs[index] } ?? 0
        self.tabs = local.map {
            Tab(left: Pane($0.left), right: Pane($0.right), side: $0.activeSide,
                dual: $0.rightPaneVisible, stacked: $0.stacked, pinned: $0.pinned, alias: $0.alias)
        }
    }
}
