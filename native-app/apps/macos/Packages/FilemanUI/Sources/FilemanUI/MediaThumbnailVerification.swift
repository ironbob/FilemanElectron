import AppKit
import FilemanCoreFFI

extension LiveWorkspaceVerification {
    static func verifyLocalThumbnails(_ controller: MainWindowController) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let original = state.currentLocation
        let mode = state.viewMode
        let root = URL(fileURLWithPath: state.path).appending(path: "MediaTest")
        let album = root.appending(path: "Album")
        let fm = FileManager.default
        try fm.createDirectory(at: album, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try MockFilemanCore.greenPhoto.write(to: root.appending(path: "Photo.PNG"))
        try MockFilemanCore.redMovie.write(to: root.appending(path: "Clip.mov"))
        try MockFilemanCore.greenPhoto.write(to: album.appending(path: "Child.png"))
        guard let sample = Bundle.main.url(forResource: "coastline-4k-hevc", withExtension: "mkv") else {
            throw Failure("Missing video sample")
        }
        try fm.copyItem(at: sample, to: root.appending(path: "Sample.mkv"))
        if let directory = ProcessInfo.processInfo.environment["FILEMAN_MEDIA_FIXTURES"] {
            for ext in ["mp4", "webm", "avi"] {
                let name = "movie." + ext
                let url = URL(fileURLWithPath: directory).appending(path: name)
                let frame = await VideoThumbnail.frame(url)
                guard frame?.width == 208, frame?.height == 156 else { throw Failure("Decode " + name) }
                let data = try Data(contentsOf: url)
                guard await VideoThumbnail.firstFrame(Data(data.prefix(256 * 1024))) != nil else {
                    throw Failure("Streamed " + name)
                }
            }
            print("FILEMAN_EXTRA_THUMB_PASS MP4 WebM AVI")
        }
        workspace.setViewMode(.list)
        workspace.navigate(state: state, to: .init(deviceId: "local", path: root.path, title: nil, sidebarID: nil),
                           recordHistory: false)
        try await eventually("Local media folder") { !state.isLoading && state.entries.count == 4 }
        guard let pane = workspace.pane(for: state), let table = table(in: pane.view),
              let grid = grid(in: pane.view),
              let photo = state.entries.firstIndex(where: { $0.name == "Photo.PNG" }),
              let video = state.entries.firstIndex(where: { $0.name == "Clip.mov" }),
              let mkv = state.entries.firstIndex(where: { $0.name == "Sample.mkv" }),
              let folder = state.entries.firstIndex(where: { $0.name == "Album" })
        else { throw Failure("Local media entries") }

        func image(_ list: NSTableView, _ row: Int) -> NSImage? {
            (list.view(atColumn: 0, row: row, makeIfNecessary: true) as? FileRowCellView)?.imageView?.image
        }
        func tile(_ row: Int) -> NSImage? {
            (grid.item(at: IndexPath(item: row, section: 0))?.view as? FileGridItemView)?.iconImageView.image
        }
        let green = NSSize(width: 16, height: 12)
        let red = NSSize(width: 8, height: 8)
        let wide = NSSize(width: 208, height: 117)
        pane.view.layoutSubtreeIfNeeded()
        try await eventually("Local list PNG and MOV") {
            image(table, photo)?.size == green && image(table, video)?.size == red
        }
        try await eventually("Local HEVC MKV frame") { image(table, mkv)?.size == wide }
        let info = FileInfoWindow(entry: state.entries[mkv],
                                  thumbnail: workspace.mediaThumbnails.request(state.entries[mkv], in: state))
        guard let content = info.window?.contentView,
              let preview = previewPart(content, NSImageView.self, id: "infoThumbnail")
        else { throw Failure("Info thumbnail") }
        try await eventually("Info video frame") { preview.image?.size == wide }
        try await eventually("MKV metadata in file information") {
            info.mediaFields.contains { $0.0 == "videoCodec" && $0.1.contains("HEVC") }
        }
        try await recordInspection(content, "MediaInfo")
        info.close()
        workspace.setViewMode(.grid)
        pane.view.layoutSubtreeIfNeeded()
        grid.layoutSubtreeIfNeeded()
        try await eventually("Local grid PNG, MOV and MKV") {
            tile(photo)?.size == green && tile(video)?.size == red && tile(mkv)?.size == wide
        }
        workspace.setViewMode(.columns)
        pane.selectEntry(at: folder)
        let child = pane.columns.child.table
        try await eventually("Local neighboring column thumbnail") {
            child.numberOfRows == 1 && image(child, 0)?.size == green
        }
        workspace.setViewMode(mode)
        workspace.navigate(state: state, to: original, recordHistory: false)
        try await eventually("Leave media folder") { !state.isLoading && state.currentLocation == original }
        print("FILEMAN_LOCAL_THUMB_PASS PNG MOV HEVC MKV list grid columns info")
    }
}
