import AppKit
import FilemanCoreFFI
import SwiftUI

extension WorkspaceViewController {
    func renameBatch(_ paths: [String], in state: PaneState, from gallery: PictureModel? = nil) {
        guard let core = core as? LiveFilemanCore, let window = view.window else { return }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = L10n.t("native.file.batchRename")
        sheet.isReleasedWhenClosed = false
        let deviceID = gallery == nil ? state.deviceId : "local"
        let form = BatchRenameView(core: core, deviceID: deviceID, paths: paths) { [weak self, weak sheet] names in
            if let sheet { sheet.sheetParent?.endSheet(sheet) }
            guard let self, let names else { return }
            if let gallery, self.activeTab.tool === gallery { self.returnFromTool() }
            self.submit(.init(.batchRename, deviceID: deviceID, paths: paths, renameNames: names), selectIn: gallery == nil ? state : nil)
        }
        sheet.contentViewController = NSHostingController(rootView: form)
        window.beginSheet(sheet)
    }

    var canUndoFiles: Bool {
        (!hasOverlay || activeTab.tool is DuplicateModel) && (core as? LiveFilemanCore)?.canUndo == true
    }

    func undoFiles(taskID: String? = nil) {
        guard canUndoFiles, let core = core as? LiveFilemanCore else { return }
        taskCenter.submit { [weak self] in
            defer { NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil) }
            do {
                if let taskID { _ = try await core.undoTask(taskID) }
                else { _ = try await core.undoLast() }
                (self?.activeTab.tool as? DuplicateModel)?.start()
            }
            catch CoreError.cancelled { return }
            catch { self?.showFailure(error) }
        }
    }
}

private struct BatchRenameView: View {
    private struct Rule: Equatable {
        var prefix = ""
        var find = ""
        var replacement = ""
        var numbered = false
        var start = "1"
        var step = "1"
        var padding = "3"

        var valid: Bool {
            !numbered || (Int64(start) != nil && Int64(step) != nil && (0...18).contains(Int(padding) ?? -1))
        }
    }
    let core: LiveFilemanCore
    let deviceID: String
    let paths: [String]
    let finish: ([String]?) -> Void
    @State private var rule = Rule()
    @State private var checked: Rule?
    @State private var preview: [RenamePreview] = []
    @State private var error: String?

    private var canSubmit: Bool {
        rule.valid && rule == checked && preview.count == paths.count &&
            !preview.contains(where: { $0.conflict }) &&
            preview.contains { $0.name != ($0.source as NSString).lastPathComponent }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("native.file.batchRename")).font(.headline)
            HStack {
                TextField(L10n.t("native.rename.prefix"), text: $rule.prefix)
                TextField(L10n.t("native.rename.find"), text: $rule.find)
                TextField(L10n.t("native.rename.replace"), text: $rule.replacement)
            }
            HStack {
                Toggle(L10n.t("native.rename.number"), isOn: $rule.numbered)
                Group {
                    Text(L10n.t("native.rename.start"))
                    TextField("", text: $rule.start)
                    Text(L10n.t("native.rename.step"))
                    TextField("", text: $rule.step)
                    Text(L10n.t("native.rename.padding"))
                    TextField("", text: $rule.padding)
                }.disabled(!rule.numbered)
            }
            Table(preview) {
                TableColumn(L10n.t("native.rename.before")) { row in
                    Text((row.source as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                }
                TableColumn(L10n.t("native.rename.after")) { row in
                    HStack {
                        if row.conflict { Image(systemName: "exclamationmark.triangle") }
                        Text(row.name).lineLimit(1).truncationMode(.middle)
                    }.foregroundStyle(row.conflict ? Color.red : Color.primary)
                }
            }
            HStack {
                if !rule.valid { Text(L10n.t("native.rename.numeric")).foregroundStyle(.red) }
                else if let error { Text(error).foregroundStyle(.red) }
                else if preview.contains(where: { $0.conflict }) {
                    Text(L10n.t("native.rename.collision")).foregroundStyle(.red)
                } else if checked != rule { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.t("native.file.cancel")) { finish(nil) }.keyboardShortcut(.cancelAction)
                Button(L10n.t("native.file.rename")) { finish(preview.map(\.name)) }
                    .keyboardShortcut(.defaultAction).disabled(!canSubmit)
            }
        }
        .padding(20).frame(width: 590, height: 412)
        .themePanel()
        .task(id: rule) {
            let input = rule
            checked = nil
            error = nil
            guard input.valid else { preview = []; return }
            do {
                try await Task.sleep(for: .milliseconds(130))
                let results = try await core.previewRename(
                    paths: paths, deviceID: deviceID, prefix: input.prefix, find: input.find, replace: input.replacement,
                    start: input.numbered ? Int64(input.start) : nil, step: Int64(input.step) ?? 1,
                    padding: UInt8(input.padding) ?? 0)
                try Task.checkCancellation()
                preview = results
                checked = input
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
