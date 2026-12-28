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
        workspace.navigate(state: state, to: original, recordHistory: false)
        try await eventually("Return after video") { state.currentLocation == original && !state.isLoading }
        print("FILEMAN_VIDEO_UI_PASS selection sheet silent H.264 faststart refresh")
    }
}
