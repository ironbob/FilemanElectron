import AppKit
import SwiftUI
import FilemanCoreFFI

extension LiveWorkspaceVerification {
    static func verifyVideo(_ controller: MainWindowController) async throws {
        let red = MockFilemanCore.redMovie
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let original = state.currentLocation
        let root = URL(fileURLWithPath: state.path).appending(path: "Video fixture")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let input = root.appending(path: "原片.MOV")
        try red.write(to: input)
        try red.write(to: root.appending(path: "ignore.mts"))
        workspace.navigate(state: state, to: .init(deviceId: "local", path: root.path, title: nil, sidebarID: nil),
                           recordHistory: false)
        try await eventually("Video fixture") { !state.isLoading && state.entries.count == 2 }
        state.select(rows: IndexSet(integersIn: 0..<2))
        guard !workspace.canPerform(.convertVideo) else { throw Failure("Mixed video selection") }
        state.select(rows: state.entries.indexes(matching: [input.path]))
        guard workspace.canPerform(.convertVideo) else { throw Failure("Video command disabled") }
        workspace.run(.convertVideo)
        guard let sheet = controller.window?.attachedSheet,
              let host = sheet.contentViewController as? NSHostingController<VideoSheet> else {
            throw Failure("Video settings")
        }
        try await recordInspection(host.view, "Video")
        host.rootView.done(VideoOptions(), nil)
        let out = root.appending(path: "原片.mp4")
        try await eventually("Video conversion and directory refresh") {
            workspace.taskCenter.completedTasks.contains {
                $0.opType == .videoConvert && $0.status == .completed && $0.progress.currentPercent == 100 &&
                    $0.progress.items.first?.targetPath == out.path
            } && !state.isLoading && state.entries.contains { $0.path == out.path }
        }
        let bytes = try Data(contentsOf: out)
        guard try Data(contentsOf: input) == red, bytes.range(of: Data("avc1".utf8)) != nil,
              bytes.range(of: Data("mp4a".utf8)) == nil,
              let header = bytes.range(of: Data("moov".utf8)), let video = bytes.range(of: Data("mdat".utf8)),
              header.lowerBound < video.lowerBound else { throw Failure("Silent MP4 or faststart") }
        // Exercise the same open request as a file-list double-click. The ready
        // callback also fires on timeout, so require actual video output instead.
        for file in [out, input] {
            guard let pane = workspace.pane(for: state),
                  let entry = state.entries.first(where: { $0.path == file.path }) else {
                throw Failure("Video playback fixture")
            }
            workspace.filePane(pane, didRequestOpen: entry)
            try await eventually("Video output \(file.lastPathComponent)") {
                workspace.view.layoutSubtreeIfNeeded()
                return workspace.children.contains { ($0 as? MediaPlayerViewController)?.hasVideoOutput == true }
            }
            if file == out {
                guard let player = workspace.children.compactMap({ $0 as? MediaPlayerViewController }).first else {
                    throw Failure("Missing video player")
                }
                try await verifyPlayerThemes(player)
            }
            workspace.closeOverlay()
            guard !workspace.hasOverlay else { throw Failure("Close video player") }
        }
        print("FILEMAN_VIDEO_PLAYBACK_PASS MP4 MOV open close reopen")
        workspace.navigate(state: state, to: original, recordHistory: false)
        try await eventually("Return after video") { state.currentLocation == original && !state.isLoading }
        print("FILEMAN_VIDEO_UI_PASS selection sheet silent H.264 faststart refresh")
    }

    private static func verifyPlayerThemes(_ player: MediaPlayerViewController) async throws {
        let appearance = AppearanceManager.shared
        let original = appearance.theme.mode
        defer { appearance.install(original, notify: true) }
        let panels = player.view.subviews.compactMap { $0 as? PlayerGlass }
        guard let info = previewPart(player.view, NSButton.self, id: "playerInfo"), info.action != nil,
              info.bounds.width >= 30, panels.count == 4, let controls = panels.max(by: { $0.frame.width < $1.frame.width })?.contentView,
              let canvas = previewPart(player.view, MPVCanvasView.self) else { throw Failure("Video controls") }
        for mode in AppearanceMode.allCases {
            appearance.install(mode, notify: true)
            player.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(120))
            let theme = appearance.theme
            guard player.hasVideoOutput, canvas.metalLayer?.backgroundColor == theme.videoMatte.cgColor,
                  panels.allSatisfy({ panel in
                      panel.appearance?.name == mode.nsAppearance?.name &&
                      panel.contentView?.layer?.borderWidth == (theme.themed ? 1 : 0)
                  }) else { throw Failure("Video appearance \(mode.rawValue)") }
            try await recordInspection(controls, "Player-" + mode.rawValue)
        }
        print("FILEMAN_VIDEO_THEMES_PASS system light dark magic mech fox")
    }
}
