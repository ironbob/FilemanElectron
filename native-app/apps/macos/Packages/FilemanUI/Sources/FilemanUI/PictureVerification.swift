import AppKit
import FilemanCoreFFI
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

extension LiveWorkspaceVerification {
    static func verifyPictures(_ controller: MainWindowController) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let original = state.currentLocation
        let root = URL(fileURLWithPath: state.path).appending(path: "Pictures")
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let first = root.appending(path: "风景 A.png")
        let second = root.appending(path: "风景 B.png")
        let text = root.appending(path: "readme.txt")
        let pixels = try pictureFixture()
        try pixels.write(to: first)
        try pixels.write(to: second)
        try Data().write(to: text)
        try await verifyEncoding(first)
        workspace.navigate(state: state, to: .init(deviceId: "local", path: root.path, title: nil, sidebarID: nil), recordHistory: false)
        try await eventually("Pictures") { state.entries.count == 3 && !state.isLoading }
        state.select(rows: [0, 1, 2])
        guard !workspace.canPerform(.editImage), !workspace.canPerform(.convertImage) else { throw Failure("Mixed pictures") }
        state.select(rows: state.entries.indexes(matching: [first.path]))
        guard workspace.canPerform(.editImage), let entry = state.primarySelection else { throw Failure("Image selection") }
        workspace.open(entry: entry)
        guard let model = workspace.activeTab.tool as? PictureModel, model.urls.count == 2 else {
            throw Failure("Gallery did not open")
        }
        try await eventually("Picture loading") { !model.loading && previewPart(workspace.view, PictureDrawingView.self) != nil }
        guard let canvas = previewPart(workspace.view, PictureDrawingView.self), let source = model.source else {
            throw Failure("No picture canvas")
        }
        workspace.view.layoutSubtreeIfNeeded()
        func gesture(_ x: CGFloat, _ y: CGFloat, _ dx: CGFloat, _ dy: CGFloat) {
            canvas.begin(at: CGPoint(x: x, y: y).applying(canvas.mapping))
            let end = CGPoint(x: x + dx, y: y + dy).applying(canvas.mapping)
            canvas.drag(to: end)
            canvas.finish(at: end)
        }
        model.choose(.crop)
        model.ratio = 1
        gesture(10, 10, 160, 100)
        guard let box = model.candidate, abs(box.width - box.height) <= 1 else { throw Failure("Aspect lock") }
        model.escape()
        guard !model.dirty, model.tool == .pan else { throw Failure("Crop escape") }
        model.choose(.rect)
        model.ink.fill = .solid
        gesture(20, 32, 80, 64)
        guard model.draft.marks.count == 1, model.dirty, !model.authorizeChange(.alertSecondButtonReturn),
              model.authorizeChange(.alertThirdButtonReturn) else { throw Failure("Annotation guard") }
        model.choose(.select)
        gesture(50, 60, 12, 8)
        guard let moved = model.draft.marks.first, abs(moved.bounds.minX - 32) < 1 else { throw Failure("Move annotation") }
        gesture(moved.bounds.maxX, moved.bounds.maxY, 10, 6)
        guard let scaled = model.draft.marks.first, abs(scaled.bounds.width - 90) < 1 else { throw Failure("Resize annotation") }
        model.duplicate()
        model.removeSelection()
        model.undo()
        guard model.draft.marks.count == 2 else { throw Failure("Undo annotation") }
        model.undo(true)
        model.choose(.arrow)
        gesture(210, 148, -80, -64)
        model.choose(.ellipse)
        model.ink.fill = .both
        gesture(160, 28, 118, 60)
        model.choose(.freehand)
        gesture(30, 138, 54, 25)
        model.update(PictureMark(tool: .text, points: [.init(x: 203, y: 155)], ink: .init(rgb: 0xffffff), text: "中文 123"))
        guard model.draft.marks.count == 5 else { throw Failure("Missing annotation tools") }
        guard !L10n.t("preview.editToolbar.selectedCount", ["n": "1", "count": "1"]).contains(" | ") else {
            throw Failure("Image selection plural")
        }
        try await recordInspection(workspace.view, "PictureTools")
        let savedDraft = model.draft
        let initial = workspace.activeTabIndex
        workspace.cycleTab()
        workspace.activateTab(index: initial)
        guard model.dirty, model.draft == savedDraft else { throw Failure("Switch lost edits") }
        model.save()
        guard let host = controller.window?.attachedSheet?.contentViewController as? NSHostingController<PictureSheet> else {
            throw Failure("Image save sheet")
        }
        let settings = host.rootView.settings
        guard !settings.expanded, settings.options.name == "风景 A_edited", !settings.options.replace, settings.canReplace else {
            throw Failure("Save defaults")
        }
        settings.expanded = true
        settings.options.name = "标注"
        try await eventually("Estimate image") { settings.estimated != nil || settings.estimateFailed }
        guard let estimate = settings.estimated else { throw Failure("Encoding estimate") }
        try await recordInspection(host.view, "PictureSave")
        settings.accept()
        let output = root.appending(path: "标注.png")
        try await eventually("Save drawing") { !model.saving && !model.loading && !model.dirty && model.notice?.path == output.path }
        let data = try Data(contentsOf: output)
        let bitmap = try CompareBitmap(data: data)
        let red = (65 * bitmap.width + 60) * 4
        guard try Data(contentsOf: first) == pixels, data.count == estimate, bitmap.bytes[red] > 220, bitmap.bytes[red+1] < 90,
              bitmap.width == source.bitmap.width, bitmap.height == source.bitmap.height else { throw Failure("PNG annotation pixels") }
        var whiteText = false
        for y in 150..<190 {
            for x in 200..<312 {
                let p = (y * bitmap.width + x) * 4
                if bitmap.bytes[p] > 220 && bitmap.bytes[p+1] > 220 && bitmap.bytes[p+2] > 220 { whiteText = true }
            }
        }
        guard whiteText else { throw Failure("Text not rasterized at the expected position") }
        model.step(model.index == 0 ? 1 : -1)
        try await eventually("Next picture") { !model.loading && model.source?.url.path == second.path }
        workspace.returnFromTool()
        try await eventually("Close picture") { !workspace.hasOverlay && !state.isLoading && state.entries.count == 4 }
        state.select(rows: state.entries.indexes(matching: [first.path, second.path]))
        guard workspace.canPerform(.convertImage) else { throw Failure("Batch convert command") }
        workspace.run(.convertImage)
        guard let batch = controller.window?.attachedSheet?.contentViewController as? NSHostingController<PictureSheet> else {
            throw Failure("Conversion dialog")
        }
        let config = batch.rootView.settings
        config.options.format = .webp
        config.options.resize = true
        config.options.maxEdge = 120
        try await recordInspection(batch.view, "PictureBatch")
        config.accept()
        try await eventually("Convert pictures") {
            !state.isLoading && !workspace.taskCenter.hasUnfinishedFileOperations && state.entries.count == 6 &&
                workspace.taskCenter.completedTasks.contains { $0.opType == .imageConvert && $0.status == .completed &&
                    $0.progress.items.count == 2 && $0.progress.currentPercent == 100 }
        }
        for file in ["风景 A_converted.webp", "风景 B_converted.webp"] {
            let image = try PictureSource(root.appending(path: file))
            guard image.bitmap.width == 120, image.bitmap.height == 72, image.actualType == UTType.webP.identifier else {
                throw Failure("WebP result")
            }
        }
        state.select(rows: state.entries.indexes(matching: [first.path]))
        workspace.run(.editImage)
        guard let replacement = workspace.activeTab.tool as? PictureModel else { throw Failure("Reopen picture") }
        try await eventually("Replacement preview") { replacement.source != nil }
        replacement.rotate(1)
        replacement.save()
        guard let parent = controller.window?.attachedSheet,
              let form = parent.contentViewController as? NSHostingController<PictureSheet> else {
            throw Failure("Replacement settings")
        }
        let proposal = form.rootView.settings
        proposal.options.replace = true
        proposal.accept()
        try await eventually("Second confirmation") { parent.attachedSheet != nil }
        guard let firstPrompt = parent.attachedSheet else { throw Failure("No overwrite alert") }
        parent.endSheet(firstPrompt, returnCode: .alertFirstButtonReturn)
        try await eventually("Cancel replacement") { parent.attachedSheet == nil }
        guard replacement.dirty, try Data(contentsOf: first) == pixels else { throw Failure("Cancel changed original") }
        proposal.accept()
        try await eventually("Replacement prompt") { parent.attachedSheet != nil }
        guard let prompt = parent.attachedSheet else { throw Failure("Missing confirmation") }
        parent.endSheet(prompt, returnCode: .alertSecondButtonReturn)
        try await eventually("Replace edited file") {
            !replacement.saving && !replacement.loading && replacement.source?.bitmap.width == 216
        }
        let backup = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first { $0.pathExtension == "bak" }
        guard let backup, try Data(contentsOf: backup) == pixels, try PictureSource(first).bitmap.height == 360 else {
            throw Failure("Backup or rotation missing")
        }
        workspace.returnFromTool()
        try await eventually("Close saved image") { !workspace.hasOverlay && !state.isLoading }
        print("FILEMAN_PICTURE_REPLACE_PASS confirm cancel original backup rotation")
        workspace.navigate(state: state, to: original, recordHistory: false)
        try await eventually("Leave gallery") { state.currentLocation == original && !state.isLoading }
        print("FILEMAN_PICTURE_UI_PASS gallery edit select move resize undo redo guard text estimate save batch WebP")
    }
}

extension LiveWorkspaceVerification {
    private static func pictureFixture() throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 360, pixelsHigh: 216, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 1440,
            bitsPerPixel: 32), let p = bitmap.bitmapData else { throw Failure("Picture sample") }
        for y in 0..<216 {
            for x in 0..<360 {
                let i = (y * 360 + x) * 4
                p[i] = x < 180 ? 12 : 66
                p[i+1] = UInt8(y + 20)
                p[i+2] = 165
                p[i+3] = 255
                if x < 12 && y < 12 {
                    p[i] = 64; p[i+1] = 32; p[i+2] = 0; p[i+3] = 128
                }
            }
        }
        guard let data = bitmap.retagging(with: .sRGB)?.representation(using: .png, properties: [:]) else {
            throw Failure("Encoding sample")
        }
        return data
    }

    private static func verifyEncoding(_ url: URL) async throws {
        let source = try await PictureSource.load(url)
        var draft = PictureDraft(crop: source.bounds)
        for format in [PictureFormat.jpg, .png, .webp, .heic] {
            let options = PictureExport(format: format)
            let data = try options.encode(source, draft: draft)
            let fixture = url.deletingLastPathComponent().appending(path: "thumbnail.\(format.rawValue)")
            try data.write(to: fixture, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: fixture) }
            let handle = PreviewFileHandle(localPath: fixture, isTempCache: false, size: UInt64(data.count))
            guard let thumb = await handle.thumbnail(movie: false), thumb.width == 208, abs(thumb.height - 125) <= 1
            else { throw Failure("Photo thumbnail \(format)") }
            let decoded = try CompareBitmap(data: data)
            guard decoded.width == 360, decoded.height == 216 else { throw Failure("Export size \(format)") }
            let p = (4 * 360 + 4) * 4
            if format == .png || format == .webp {
                guard abs(Int(decoded.bytes[p+3]) - 128) < 4, abs(Int(decoded.bytes[p]) - 64) < 15 else {
                    throw Failure("Alpha \(format) \(decoded.bytes[p]) \(decoded.bytes[p+3])")
                }
            }
            if format == .jpg && decoded.bytes[p] < 165 { throw Failure("JPEG matte") }
        }
        draft.crop = CGRect(x: 80, y: 20, width: 200, height: 140)
        draft.turns = 1
        let turned = try CompareBitmap(data: PictureExport(format: .png).encode(source, draft: draft))
        guard turned.width == 140, turned.height == 200, turned.bytes[1] > 170,
              turned.bytes[139 * 4 + 1] < 52, turned.bytes[0] < 24 else { throw Failure("Clockwise crop") }
        let result = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(result, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Failure("JPEG EXIF writer")
        }
        CGImageDestinationAddImage(dest, source.bitmap, [kCGImagePropertyOrientation: 6] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw Failure("EXIF finalize") }
        let exif = url.deletingLastPathComponent().appending(path: "oriented.jpg")
        try (result as Data).write(to: exif)
        defer { try? FileManager.default.removeItem(at: exif) }
        let corrected = try await PictureSource.load(exif)
        guard corrected.bounds.width == 216, corrected.bounds.height == 360 else { throw Failure("EXIF orientation") }
        print("FILEMAN_PICTURE_RENDER_PASS JPEG PNG HEIC WebP alpha crop rotate EXIF")
    }
}
