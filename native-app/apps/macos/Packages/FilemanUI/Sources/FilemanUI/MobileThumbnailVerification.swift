import AppKit
import FilemanCoreFFI
import FilemanHost

extension LiveWorkspaceVerification {
    static func verifyMobileThumbnails(_ workspace: WorkspaceViewController, fixture: URL) async throws {
        let state = workspace.activeState
        let mode = state.viewMode
        let album = fixture.appending(path: "album")
        let photo = album.appending(path: "相片.png")
        let movie = album.appending(path: "短片.mov")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: false)
        defer {
            workspace.setViewMode(mode)
            try? FileManager.default.removeItem(at: album)
        }
        // A 16x12 green PNG, an 8x8 red movie and a malformed image.
        try MockFilemanCore.greenPhoto.write(to: photo)
        try MockFilemanCore.redMovie.write(to: movie)
        try Data("invalid".utf8).write(to: album.appending(path: "broken.png"))
        workspace.setViewMode(.list)
        workspace.navigate(state: state, to: .init(deviceId: state.deviceId, path: "/sdcard/album",
                                                  title: nil, sidebarID: nil), recordHistory: false)
        try await eventually("Mobile album") { !state.isLoading && state.entries.count == 3 }
        guard let pane = workspace.pane(for: state), let table = table(in: pane.view),
              let picture = state.entries.firstIndex(where: { $0.name == photo.lastPathComponent }),
              let video = state.entries.firstIndex(where: { $0.name == movie.lastPathComponent }),
              let broken = state.entries.firstIndex(where: { $0.name == "broken.png" })
        else { throw Failure("Mobile media entries") }
        pane.view.layoutSubtreeIfNeeded()
        func cell(_ row: Int) -> FileRowCellView? {
            table.view(atColumn: 0, row: row, makeIfNecessary: true) as? FileRowCellView
        }
        guard let a = cell(picture), let b = cell(video), let c = cell(broken) else { throw Failure("Mobile cells") }
        try await eventually("Photo and video list thumbnails") {
            a.imageView?.image?.size == NSSize(width: 16, height: 12) &&
            b.imageView?.image?.size == NSSize(width: 8, height: 8)
        }
        let first = a.imageView?.image
        let second = b.imageView?.image
        let provider = workspace.mobileThumbnails
        guard let invalid = provider.request(state.entries[broken], in: state),
              await invalid() == nil, c.imageView?.image != nil else { throw Failure("Thumbnail fallback") }
        // Remove the sources. Only unchanged keys may reuse the rendered images.
        try FileManager.default.removeItem(at: photo)
        try FileManager.default.removeItem(at: movie)
        var changed = state.entries[picture]
        changed.modifiedTime.addTimeInterval(1)
        guard let miss = provider.request(changed, in: state), await miss() == nil else { throw Failure("Stale photo") }
        workspace.setViewMode(.grid)
        pane.view.layoutSubtreeIfNeeded()
        guard let grid = grid(in: pane.view) else { throw Failure("Album grid") }
        grid.layoutSubtreeIfNeeded()
        func image(_ index: Int) -> NSImage? {
            (grid.item(at: IndexPath(item: index, section: 0))?.view as? FileGridItemView)?.iconImageView.image
        }
        try await eventually("Cached grid thumbnails") { image(picture) === first && image(video) === second }
        let reused = FileRowCellView(mode: .name, identifier: .init("reuse"))
        let icons = SystemIconProvider()
        let original = state.entries[picture]
        reused.configureName(entry: original, provider: icons, thumbnail: {
            try? await Task.sleep(for: .seconds(1))
            return first
        })
        await Task.yield()
        reused.prepareForReuse()
        reused.configureName(entry: state.entries[video], provider: icons, thumbnail: { second })
        try await eventually("Reused row") { reused.imageView?.image === second }
        print("FILEMAN_MOBILE_THUMB_PASS Android image movie list grid cache stale corrupt reuse")
    }
}
