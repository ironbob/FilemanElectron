import AppKit
import QuickLookUI
import AVFAudio
import FilemanCoreFFI
import FilemanHost

extension LiveWorkspaceVerification {
    static func verifyBrowser(_ controller: MainWindowController) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let strip = workspace.tabStrip
        guard let window = controller.window, let frame = window.contentView?.superview,
              let add = previewPart(strip, NSButton.self, id: "newPathTab"),
              let path = workspace.pane(for: state)?.pathControl else { throw Failure("Browser controls") }
        frame.layoutSubtreeIfNeeded()
        let top = strip.convert(strip.bounds, to: nil)
        guard strip.window === window, !strip.isHidden, top.height == UITuning.tabStripHeight,
              top.maxY == frame.bounds.maxY, top.minY > window.contentLayoutRect.maxY,
              strip.bounds.contains(add.frame), add.frame.width >= 30 else {
            throw Failure("Top tabs \(top), add \(add.frame), window \(frame.bounds)")
        }
        let count = workspace.tabs.count
        add.performClick(nil)
        guard workspace.tabs.count == count + 1 else { throw Failure("Add tab") }
        workspace.closeActiveTab()
        try await eventually("Original tab") { workspace.activeState === state && !state.isLoading }
        frame.layoutSubtreeIfNeeded()
        let board = NSPasteboard.withUniqueName()
        let previous = workspace.clipboard
        workspace.clipboard = SystemPasteboardService(pasteboard: board)
        defer { workspace.clipboard = previous; board.releaseGlobally() }
        guard let cell = path.cell as? NSPathCell, let last = cell.pathComponentCells.last else {
            throw Failure("Breadcrumb missing")
        }
        for item in cell.pathComponentCells {
            let rect = cell.rect(of: item, withFrame: path.bounds, in: path)
            guard let menu = path.copyMenu(at: .init(x: rect.midX, y: rect.midY)),
                  let expected = menu.items.first?.representedObject as? String else { throw Failure("Path menu") }
            menu.performActionForItem(at: 0)
            guard workspace.clipboard.string() == expected,
                  item !== last || expected == state.path else { throw Failure("Copy breadcrumb") }
        }
        print("FILEMAN_BROWSER_PASS top add-tab breadcrumb")
        let root = URL(fileURLWithPath: state.path)
        let album = root.appending(path: "旅行手记")
        let folder = album.appending(path: "海岸")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try MockFilemanCore.greenPhoto.write(to: folder.appending(path: "封面.png"))
        try MockFilemanCore.redMovie.write(to: folder.appending(path: "日落.mov"))
        try Data("F I L E M A N\n".utf8).write(to: album.appending(path: "行程.md"))
        try Data("Notes".utf8).write(to: root.appending(path: "说明.txt"))
        workspace.submit(.init(.archive, paths: [album.path, root.appending(path: "说明.txt").path],
                               destination: state.path, name: "海边日记.zip"), selectIn: state)
        try await eventually("Archive fixture") {
            !state.isLoading && state.entries.contains { $0.name == "海边日记.zip" }
        }
        guard let zip = state.entries.first(where: { $0.name == "海边日记.zip" }) else { throw Failure("ZIP") }
        guard let pane = workspace.pane(for: state) else { throw Failure("Missing pane") }
        workspace.filePane(pane, didRequestOpen: zip)
        try await eventually("ZIP tree tab") { workspace.activeTab.tool is FolderContents }
        guard let tree = workspace.activeTab.tool as? FolderContents else { throw Failure("Tree") }
        try await eventually("Read archive") { !tree.running }
        guard let albumRow = tree.rows.first(where: { $0.entry.name == "旅行手记" }) else {
            throw Failure("ZIP root \(tree.message) \(tree.rows.map(\.id))")
        }
        let size = QuickLookFolderSize()
        await size.measure(.init(path: albumRow.id), core: workspace.core, inArchive: true)
        let bytes = MockFilemanCore.greenPhoto.count + MockFilemanCore.redMovie.count + "F I L E M A N\n".utf8.count
        guard size.totals == .init(bytes: UInt64(bytes), files: 3, folders: 1), size.warning == nil else {
            throw Failure("ZIP folder size \(String(describing: size.totals))")
        }
        tree.toggle(albumRow)
        try await eventually("Open folder") { !tree.running }
        guard let coast = tree.rows.first(where: { $0.entry.name == "海岸" && $0.depth == 1 }) else {
            throw Failure("ZIP children \(tree.message) \(tree.rows.map(\.id))")
        }
        tree.toggle(coast)
        try await eventually("Open nested folder") { !tree.running }
        guard let photo = tree.rows.first(where: { $0.entry.name == "封面.png" && $0.depth == 2 }) else {
            throw Failure("Nested photo")
        }
        let file = try await workspace.core.resolvePreviewFile(deviceId: "local", path: photo.id)
        let fields = await MediaMetadata.read(file.localPath, name: photo.entry.name)
        await workspace.core.releasePreviewFile(file)
        guard fields.contains(where: { $0 == ("dimensions", "16 × 12") }) else { throw Failure("Photo metadata") }
        tree.collapseAll()
        tree.query = " 封面 "
        tree.indexArchive(expanding: false)
        try await eventually("Tree search") { !tree.running && tree.indexed }
        guard tree.visibleRows.map(\.depth) == [0, 1, 2], tree.visibleRows.last?.id == photo.id else {
            throw Failure("Search ancestors")
        }
        tree.expandAll()
        guard tree.rows.count == 6 else { throw Failure("Expand \(tree.rows.map(\.id))") }
        tree.selected = photo.id
        try await eventually("ZIP photo in Quick Look") {
            workspace.view.layoutSubtreeIfNeeded()
            return previewPart(workspace.view, QLPreviewView.self)?.previewItem != nil
        }
        tree.selected = coast.id
        frame.layoutSubtreeIfNeeded()
        try await recordInspection(frame, "Browser")
        tree.toggle(albumRow)
        guard tree.rows.count == 2 else { throw Failure("Collapse") }
        workspace.returnFromTool()
        print("FILEMAN_ZIP_TREE_PASS nested preview filter ancestors expand collapse")
        guard let sample = Bundle.main.url(forResource: "coastline-4k-hevc", withExtension: "mkv") else {
            throw Failure("No media fixture")
        }
        let data = await MediaMetadata.read(sample, name: sample.lastPathComponent)
        guard data.contains(where: { $0 == ("dimensions", "3840 × 2160") }),
              data.contains(where: { $0.0 == "videoCodec" && $0.1.contains("HEVC") }),
              data.contains(where: { $0.0 == "audioCodec" && $0.1.contains("AAC") }),
              data.contains(where: { $0.0 == "sampleRate" }) else { throw Failure("Media \(data)") }
        let clip = folder.appending(path: "日落.mov")
        let mov = await MediaMetadata.read(clip, name: clip.lastPathComponent)
        guard mov.contains(where: { $0 == ("dimensions", "8 × 8") }) else { throw Failure("MOV \(mov)") }
        let wav = root.appending(path: "sample.wav")
        do {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2),
                  let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410) else {
                throw Failure("Silent audio fixture")
            }
            audio.frameLength = 4410
            for channel in 0..<2 {
                audio.floatChannelData?[channel].update(repeating: 0, count: 4410)
            }
            try AVAudioFile(forWriting: wav, settings: format.settings).write(from: audio)
        }
        let audio = await MediaMetadata.read(wav, name: wav.lastPathComponent)
        guard audio.contains(where: { $0 == ("channels", "2") }),
              audio.contains(where: { $0 == ("sampleRate", "44100 Hz") }) else { throw Failure("WAV media \(audio)") }
        print("FILEMAN_METADATA_PASS PNG HEVC MKV AAC MOV WAV")
    }
}
