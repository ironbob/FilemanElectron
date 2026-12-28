import AppKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import FilemanCoreFFI

extension LiveWorkspaceVerification {
    private static func picture(_ width: Int, difference: UInt8 = 0) throws -> Data {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 64,
            bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,
            bytesPerRow:width*4,bitsPerPixel:32), let p = rep.bitmapData else { throw Failure("Bitmap") }
        for y in 0..<64 {
            for x in 0..<width {
                let i = (y * width + x)*4
                let changed = x >= 24 && x < 48 && y >= 16 && y < 48
                p[i] = changed ? 90 + difference : 45
                p[i+1] = UInt8(90+y)
                p[i+2] = 180
                p[i+3] = 255
                if x == 1 && y == 1 {
                    p[i] = 0; p[i+1] = 0; p[i+2] = 0; p[i+3] = 255 - difference
                }
            }
        }
        guard let data = rep.retagging(with: .sRGB)?.representation(using:.png,properties:[:]) else { throw Failure("PNG") }
        return data
    }

    static func verifyComparison(_ controller: MainWindowController) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let original = workspace.activeTab
        let base = URL(fileURLWithPath:state.path)
        let left = base.appending(path:"Release 2")
        let right = base.appending(path:"Release 1")
        let fm = FileManager.default
        for dir in [left,right] {
            try fm.createDirectory(at:dir.appending(path:"Resources"),withIntermediateDirectories:true)
            try Data("ok".utf8).write(to:dir.appending(path:"Resources/test.txt"))
            try Data("ok".utf8).write(to:dir.appending(path:"readme.md"))
            let v = dir == left ? "2" : "1"
            let data = Data("import Foundation\n\nlet version = \(v)\nlet release = true\n\nprint(\"Revision \(v)\")\n".utf8)
            let file = dir.appending(path:"Config.swift")
            try data.write(to:file)
            try fm.setAttributes([.modificationDate:Date(timeIntervalSince1970:1767225600)],ofItemAtPath:file.path)
        }
        try picture(96).write(to:left.appending(path:"Artwork.png"))
        try picture(100,difference:20).write(to:right.appending(path:"Artwork.png"))
        let notes = left.appending(path:"Notes.txt")
        try Data("release notes".utf8).write(to:notes)
        workspace.refreshVisible()
        try await eventually("comparison selection") {
            !state.isLoading && state.entries.contains { $0.path == right.path } && state.entries.contains { $0.path == left.path }
        }
        guard let a = state.entries.firstIndex(where: { $0.path == left.path }),
              let b = state.entries.firstIndex(where: { $0.path == right.path }) else { throw Failure("Fixtures") }
        state.select(rows: [a])
        state.select(rows: [a,b])
        let item = FileCommand.compare.item()
        guard controller.validateMenuItem(item), workspace.comparisonSelection()?.0.file.path == left.path,
              controller.makeQuickJumpCommands().contains(where: { $0.id == "compare" }) else { throw Failure("Compare command") }
        controller.fileCommand(item)
        try await eventually("compare tab") { workspace.activeTab.tool is ComparisonModel }
        guard let model = workspace.activeTab.tool as? ComparisonModel else { throw Failure("Folder compare") }
        try await eventually("folder rows") {
            workspace.view.layoutSubtreeIfNeeded()
            return !model.busy && previewPart(workspace.view,NSTableView.self,id:"comparisonTable")?.numberOfRows == 5
        }
        guard let folder = model.visible.first(where: \.directory), folder.children == nil, folder.status == .unscanned,
              let file = model.visible.first(where: { $0.name == "Config.swift" }), file.status == .unverified,
              let readme = model.visible.first(where: { $0.name == "readme.md" }),
              let artwork = model.visible.first(where: { $0.name == "Artwork.png" }) else { throw Failure("Quick compare") }
        model.open(folder)
        try await eventually("lazy expansion") { !model.busy && folder.children?.count == 1 && model.visible.count == 6 }
        model.open(folder)
        guard model.visible.count == 5 && folder.children?.count == 1 else { throw Failure("Collapse") }
        let options = ComparisonFilters(name: "tes", extensions: ".TXT,Swift", minimum: "2", maximum: "2",
                                        from: Date().addingTimeInterval(-86400), through: Date())
        let preset = ComparisonPreset(status: .all, fields: options)
        let encoded = try JSONEncoder().encode(["text": preset])
        guard let restored = try JSONDecoder().decode([String: ComparisonPreset].self, from: encoded)["text"],
              restored == preset, restored.fields.valid, !ComparisonFilters(minimum: "-1").valid,
              !ComparisonFilters(minimum: "5", maximum: "4").valid else { throw Failure("Filter presets") }
        model.selection = [file.id]
        model.applyFilters(restored)
        guard model.visible.map(\.name) == ["Resources","test.txt"], model.hidden == 4, model.selection.isEmpty,
              model.scannedPairs().count == 4 else { throw Failure("Matching hidden children \(model.visible.map(\.name))") }
        model.selection = [folder.id]
        guard model.plan(toRight: true).isEmpty else { throw Failure("Filtered folder copy") }
        let editor = NSHostingView(rootView: ComparisonFilterEditor(model: model))
        editor.frame.size = editor.fittingSize
        try await recordInspection(editor, "FilterEditor")
        model.applyFilters(.init(status: .all, fields: .init(name: "config", extensions: "swift", minimum: "5",
                                                               from: Date(timeIntervalSince1970: 1767139200),
                                                               through: Date(timeIntervalSince1970: 1767312000))))
        guard model.visible.map(\.name) == ["Config.swift"] else { throw Failure("Modified filter") }
        try await recordInspection(workspace.view, "Filtered")
        model.verify(model.scannedPairs())
        try await eventually("Scanned verification") { !model.busy }
        guard folder.children?.first?.status == .equal, !folder.expanded,
              readme.status == .equal, file.status == .different, artwork.status == .different,
              model.visible.map(\.name) == ["Config.swift"] else { throw Failure("Verify collapsed filtered tree") }
        model.clearFilters()
        guard model.visible.count == 5, model.hidden == 0 else { throw Failure("Reset filters") }
        print("FILEMAN_COMPARE_FILTER_PASS scanned collapsed hidden size dates name extension preset safe-copy")
        model.verify([file,readme])
        try await eventually("verify content") { !model.busy }
        guard file.status == .different, readme.status == .equal else { throw Failure("Content states") }
        model.selection = [readme.id]
        model.filter = .differences
        guard model.hidden >= 2 && model.selection.isEmpty else { throw Failure("Filter hid active selection") }
        model.filter = .all
        model.selection = [file.id]
        try await recordInspection(workspace.view,"Compare")
        model.open(file)
        try await eventually("view diff") { model.fileView?.text?.blocks.count == 2 }
        guard let viewer = model.fileView, viewer.projection.starts == [2,5] else { throw Failure("Aligned rows") }
        let lines = (0..<22).map { "row \($0)" }.joined(separator: "\n")
        let delta = try TextComparison(left: lines, right: lines.replacingOccurrences(of: "row 10", with: "changed"), trim: false)
        let nearby = DiffProjection(delta, contextOnly: true)
        guard nearby.rows.map(\.a) == Array(7...13), nearby.starts == [3],
              try await nearby.matches("CHANGED", in: delta) == [3] else { throw Failure("Context line mapping") }
        viewer.contextOnly = true
        viewer.query = "LET"
        try await eventually("Find text") { viewer.hits == [2,3] && viewer.hitRow == 2 }
        viewer.find(-1)
        guard viewer.hitRow == 3 else { throw Failure("Previous match") }
        viewer.find(1)
        guard viewer.hitRow == 2 else { throw Failure("Next match") }
        try await recordInspection(workspace.view, "CompareFind")
        viewer.query = ""
        viewer.contextOnly = false
        viewer.ignoreCase = true
        try await eventually("Case folding") { viewer.worker == nil && viewer.text?.blocks.count == 2 }
        viewer.encodings[0] = .utf8
        try await eventually("Manual encoding") { viewer.worker == nil && viewer.text?.blocks.count == 2 }
        controller.nextChange(nil)
        guard viewer.current == 1 else { throw Failure("F7") }
        controller.previousChange(nil)
        try await recordInspection(workspace.view,"Diff")
        viewer.inline = true
        viewer.wrap = true
        viewer.whitespace = true
        guard viewer.projection.starts == [2,6] else { throw Failure("Inline rows") }
        if ProcessInfo.processInfo.environment["FILEMAN_INSPECTION_SHOTS"] != nil {
            let appearance = workspace.view.appearance
            workspace.view.appearance = NSAppearance(named:.darkAqua)
            try await recordInspection(workspace.view, "InlineDark")
            workspace.view.appearance = appearance
        }
        viewer.swap()
        try await eventually("exchange text") { viewer.worker == nil && viewer.text?.left[2] == "let version = 1" }
        guard viewer.encodings == [.automatic, .utf8] else { throw Failure("Encoding order") }
        print("FILEMAN_COMPARE_TEXT_PASS folded query navigation context encoding swap")
        try Data("changed after preview".utf8).write(to:right.appending(path:"Config.swift"))
        await viewer.checkFreshness()
        guard viewer.stale, viewer.text != nil, file.status == .failed else { throw Failure("Outdated text") }
        model.back()
        guard model.selection == [file.id] && model.visible.count == 5 else { throw Failure("Restore compare parent") }
        model.open(artwork)
        try await eventually("load pictures") { model.fileView?.pictures != nil }
        guard let pictures = model.fileView?.pictures else { throw Failure("Image compare") }
        pictures.layout = .slide
        pictures.layout = .blend
        pictures.layout = .difference
        try await eventually("pixel difference") { pictures.mask != nil }
        guard pictures.mask?.count == 24*32+1+4*64, pictures.mask?.total == 100*64 else {
            throw Failure("Image delta \(pictures.mask?.count ?? -1)")
        }
        pictures.zoom = 5
        try await recordInspection(workspace.view,"Pixels")
        pictures.tolerance = 20
        try await eventually("tolerance") { pictures.mask?.count == 4*64 }
        try await verifyAlignment(pictures, in: workspace)
        func provider(_ url: URL) -> NSItemProvider {
            let item = NSItemProvider()
            let data = url.dataRepresentation
            item.registerDataRepresentation(forTypeIdentifier: NSPasteboard.PasteboardType.fileURL.rawValue,
                                            visibility: .all) { complete in
                complete(data, nil)
                return nil
            }
            return item
        }
        guard model.receive([provider(notes)], onLeft: true) else { throw Failure("Image drop") }
        try await eventually("Reject text on image") { !model.busy && model.fileView?.notice != nil }
        guard model.fileView?.pictures === pictures, model.fileView?.pair.left?.name == "Artwork.png" else {
            throw Failure("Incompatible drag lost viewer")
        }
        let replacement = base.appending(path: "Extra.png")
        try picture(70).write(to: replacement)
        defer { try? fm.removeItem(at: replacement) }
        guard model.receive([provider(replacement)], onLeft: true) else { throw Failure("Picture replacement") }
        try await eventually("Replace nested image") {
            !model.busy && model.fileView?.pair.left?.name == "Extra.png" && model.fileView?.pictures != nil
        }
        model.back()
        guard artwork.pair.left?.name == "Artwork.png" else { throw Failure("Drop mutated parent tree") }
        model.scan([model.tree], mode:.all)
        model.cancel()
        guard !model.running else { throw Failure("Scan cancellation") }
        model.scan([model.tree], mode:.all)
        try await eventually("scan all") { !model.busy && model.total == 6 }
        guard let source = model.visible.first(where: { $0.name == "Notes.txt" }) else { throw Failure("Copy source") }
        model.selection = [source.id]
        let plan = model.plan(toRight:true)
        guard plan.count == 1, model.plan(toRight:false).isEmpty else { throw Failure("Copy direction") }
        model.submitCopy(plan,strategy:.rename)
        try await eventually("copy and refresh") {
            !model.busy && model.visible.contains { $0.name == "Notes.txt" && $0.pair.right != nil }
        }
        guard try Data(contentsOf:notes) == Data(contentsOf:right.appending(path:"Notes.txt")) else { throw Failure("Copied content") }
        guard let destination = model.visible.first(where: { $0.name == "Notes.txt" }) else { throw Failure("Target") }
        model.selection = [destination.id]
        let skip = model.plan(toRight:true)
        guard skip.first?.target != nil else { throw Failure("Expected conflict") }
        model.submitCopy(skip, strategy:.skip)
        try await eventually("skip existing") { !model.busy }
        let both = model.plan(toRight:true)
        model.submitCopy(both, strategy:.rename)
        try await eventually("keep both") { !model.busy && model.visible.contains { $0.name == "Notes 2.txt" } }
        let alt = base.appending(path: "Alternate")
        try fm.createDirectory(at: alt, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: alt) }
        try Data("other".utf8).write(to: alt.appending(path: "alternative.txt"))
        guard !model.receive([provider(notes),provider(alt)], onLeft:false),
              model.receive([provider(notes)], onLeft:false) else { throw Failure("Drop type test") }
        try await eventually("Folder kind rejected") { !model.busy && model.message != nil }
        guard model.right.file.path == right.path, !model.visible.isEmpty,
              model.receive([provider(alt)], onLeft:false) else { throw Failure("Directory drop") }
        try await eventually("Change right") {
            !model.busy && model.right.file.path == alt.path && model.visible.contains { $0.name == "alternative.txt" }
        }
        guard model.receive([provider(right)], onLeft:false) else { throw Failure("Restore right") }
        try await eventually("Restore sources") { !model.busy && model.right.file.path == right.path }
        print("FILEMAN_COMPARE_DROP_PASS folder picture parent retained mismatch multiple")
        model.swap()
        try await eventually("swap folders") { !model.busy && model.left.file.path == right.path }
        try fm.removeItem(at:right)
        model.reload()
        try await eventually("retain on failed refresh") { !model.busy && model.tree.status == .failed }
        guard !model.visible.isEmpty && model.message != nil else { throw Failure("Lost comparison") }
        workspace.closeActiveTab()
        try await eventually("Return before restore") { workspace.activeTab === original && !state.isLoading }
        let history = workspace.comparisonHistory
        guard history.recent.count == 3, history.recent.first?.left.path == right.path,
              let index = history.recent.firstIndex(where: { $0.right.path == alt.path }),
              controller.makeQuickJumpCommands().contains(where: { $0.id == "compare.recent" })
        else { throw Failure("Recent order or duplicate") }
        try Data("new".utf8).write(to: alt.appending(path:"after-close.txt"))
        controller.showComparisonHistory(nil)
        try await eventually("History sheet") { controller.window?.attachedSheet != nil }
        guard let sheet = controller.window?.attachedSheet, let content = sheet.contentView,
              let picker = previewPart(content, NSPopUpButton.self), picker.numberOfItems == 3 else {
            throw Failure("Recent chooser")
        }
        picker.selectItem(at: index)
        try await recordInspection(content, "CompareHistory")
        controller.window?.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        try await eventually("Reopen current files") {
            guard let next = workspace.activeTab.tool as? ComparisonModel, next !== model else { return false }
            return !next.busy && next.left.file.path == left.path && next.right.file.path == alt.path &&
                next.visible.contains { $0.name == "after-close.txt" && $0.status == .onlyRight }
        }
        guard history.recent.first?.right.path == alt.path, history.recent.count == 3 else { throw Failure("Recent restore") }
        workspace.closeActiveTab()
        history.enabled = false
        history.record(model.left, model.right)
        guard history.recent.isEmpty else { throw Failure("Recent disabled") }
        history.enabled = true
        guard history.recent.isEmpty else { throw Failure("Recent cleared") }
        print("FILEMAN_COMPARE_HISTORY_PASS menu recent restore refresh dedup disable")
        try fm.removeItem(at:left)
        workspace.refreshVisible()
        try await eventually("compare close") { workspace.activeTab === original && !state.isLoading && !state.entries.contains { $0.path == left.path } }
        try await verifyComparisonEditor(workspace: workspace, base: base)
        print("FILEMAN_COMPARE_UI_PASS selection lazy filter cancel verify text F7 inline images tolerance copy stale close")
    }
}

extension LiveWorkspaceVerification {
    static func verifyAlignment(_ pictures: ComparisonPictures, in workspace: WorkspaceViewController) async throws {
        let flat = try CompareBitmap(data: MockFilemanCore.greenPhoto)
        for sign in [-1, 1] {
            let delta = try flat.difference(flat, tolerance: 0, alignment: .init(dx: 2*sign, dy: -sign))
            guard delta.count == 76, delta.total == 230, delta.image.width == 18 && delta.image.height == 13 else {
                throw Failure("Shifted union")
            }
        }
        let outside = try flat.difference(flat, tolerance: 0, alignment: .init(dx: -16, dy: 13))
        guard outside.total == 384, outside.count == outside.total else { throw Failure("Non-overlapping rectangles") }
        let ninety = ImageAlignment(turns: 1)
        let rotation = try flat.difference(flat, tolerance: 0, alignment: ninety)
        guard rotation.total == 240, rotation.count == 96,
              ninety.originalPixel(x: 0, y: 0, width: 16, height: 12) == 176,
              ninety.originalPixel(x: 11, y: 15, width: 16, height: 12) == 15 else { throw Failure("Rotated union") }
        let source = pictures.a
        for turns in 0...3 {
            let transform = ImageAlignment(turns: turns, mirrorX: true, mirrorY: true)
            let canvas = ImageCanvas(source, source, transform)
            let mapped = (0..<canvas.rightHeight).flatMap { y in
                (0..<canvas.rightWidth).map { x in
                    transform.originalPixel(x: x, y: y, width: source.width, height: source.height)
                }
            }
            guard Set(mapped) == Set(0..<source.width*source.height) else { throw Failure("Mirror pixel mapping") }
        }
        let identical = try source.difference(source, tolerance: 0, alignment: .init(turns: 2, mirrorX: true, mirrorY: true))
        guard identical.count == 0 else { throw Failure("Rotation and flips") }
        let bytes = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Failure("Photo fixture")
        }
        let properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Test", kCGImagePropertyTIFFModel: "Camera"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:11:03 12:00:00"],
            kCGImagePropertyOrientation: 1
        ]
        CGImageDestinationAddImage(dest, flat.image, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw Failure("Photo metadata output") }
        let jpeg = try CompareBitmap(data: bytes as Data)
        guard jpeg.metadata[.captured] == "2026:11:03 12:00:00", jpeg.metadata[.camera] == "Test Camera",
              jpeg.metadata[.orientation] == "1", jpeg.metadata[.color] != nil else { throw Failure("EXIF fields \(jpeg.metadata)") }
        let meta = ComparisonPictures(jpeg, flat)
        let panel = NSHostingView(rootView: VStack {
            AlignmentControls(pictures: meta)
            PhotoComparison(pictures: meta)
        }.frame(width: 760).padding().background(Color(nsColor: .windowBackgroundColor)))
        panel.frame.size = panel.fittingSize
        try await recordInspection(panel, "CompareEXIF")
        pictures.alignment = ImageAlignment(dx: 10, dy: -4, turns: 1, mirrorX: true)
        try await eventually("Pixel calibration") {
            pictures.mask?.image.width == 96 && pictures.mask?.image.height == 100 && pictures.mask?.total == 8448
        }
        try await recordInspection(workspace.view, "Calibrated")
        pictures.layout = .blend
        pictures.alignment.mirrorY = true
        try await recordInspection(workspace.view, "Transformed")
        pictures.layout = .difference
        pictures.alignment = .init()
        try await eventually("Calibration reset") { pictures.mask?.count == 4*64 && pictures.mask?.total == 6400 }
        print("FILEMAN_COMPARE_IMAGE_PASS offset union rotation flips reset EXIF")
    }
}
