import AppKit
import FilemanCoreFFI

extension LiveWorkspaceVerification {
    static func verifyComparisonEditor(workspace: WorkspaceViewController, base: URL) async throws {
        guard let core = workspace.core as? LiveFilemanCore else { throw Failure("Edit core") }
        let folder = base.appending(path: "Edit fixture")
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let left = folder.appending(path: "source.txt"), right = folder.appending(path: "target.txt")
        let contents = "hi\n原文🙂\nkept\nleft\n"
        let bom = Data([0xff, 0xfe])
        let before = bom + "hi\r\n旧值\r\nkept\r\nright\r\n".data(using: .utf16LittleEndian)!
        try Data(contents.utf8).write(to: left)
        try before.write(to: right)
        let run = try core.beginTool()
        let a = try await run.inspectForComparison(.init(path: left.path))
        let b = try await run.inspectForComparison(.init(path: right.path))
        let model = ComparisonModel(core: core, left: .init(file:a.file, deviceName:"Mac", type:.local, kind:.file),
            right: .init(file:b.file,deviceName:"Mac",type:.local,kind:.file), first:a, second:b, caseSensitive:true)
        let original = workspace.activeTab
        workspace.openTool(model)
        model.reload()
        try await eventually("Text patch open") { model.fileView?.text?.blocks.count == 2 && model.fileView?.worker == nil }
        guard let viewer = model.fileView else { throw Failure("Edit viewer") }
        viewer.adopt(toRight:true)
        try await eventually("Prepare patch") { viewer.worker == nil }
        guard let draft = viewer.draft else { throw Failure("No draft \(viewer.notice ?? "")") }
        try await eventually("Present edit") { draft.editor.window != nil }
        let proposed = "hi\n原文🙂\nkept\nright\n"
        guard draft.editor.string == proposed, draft.undo.canUndo, try Data(contentsOf:right) == before else {
            throw Failure("Adopt selected hunk \(draft.editor.string) undo=\(draft.undo.canUndo)")
        }
        try await recordInspection(draft.editor.enclosingScrollView ?? draft.scroll, "Patch")
        draft.undo.undo()
        guard draft.editor.string == draft.patch.previous && !draft.changed else { throw Failure("Undo hunk") }
        draft.undo.redo()
        guard draft.editor.string == proposed && draft.changed else { throw Failure("Redo hunk") }
        draft.editor.insertText("编辑", replacementRange:NSRange(location:0,length:2))
        viewer.saveDraft()
        try await eventually("Save text patch") { (viewer.draft == nil && viewer.worker == nil) || draft.issue != nil }
        guard let backup = viewer.backup, try Data(contentsOf:backup) == before,
              try Data(contentsOf:right) == bom + "编辑\r\n原文🙂\r\nkept\r\nright\r\n".data(using: .utf16LittleEndian)!,
              try Data(contentsOf:left) == Data(contents.utf8) else { throw Failure("Patch bytes \(draft.issue ?? "")") }
        try await eventually("Edit dismissed") { workspace.view.window?.attachedSheet == nil }
        viewer.adopt(toRight:false)
        try await eventually("Reverse patch") { viewer.worker == nil }
        guard let other = viewer.draft else { throw Failure("Reverse patch not opened \(viewer.notice ?? "")") }
        try await eventually("Reverse edit visible") { other.editor.window != nil }
        let fresh = Data("external edit".utf8)
        try fresh.write(to:left, options:.atomic)
        viewer.saveDraft()
        try await eventually("Reject stale save") { !other.saving && other.issue != nil }
        guard try Data(contentsOf:left) == fresh,
              try fm.contentsOfDirectory(atPath:folder.path).filter({ $0.hasSuffix(".bak") }).count == 1 else {
            throw Failure("Unexpected overwrite")
        }
        viewer.draft = nil
        try await eventually("Edit cancel") { workspace.view.window?.attachedSheet == nil }
        workspace.closeActiveTab()
        try await eventually("Return from edit") { workspace.activeTab === original && !workspace.activeState.isLoading }
        print("FILEMAN_COMPARE_PATCH_PASS hunk undo redo edit UTF16 BOM CRLF backup stale cancel")
    }
}
