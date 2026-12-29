import AppKit
import FilemanCoreFFI
import SwiftUI

extension FileEntry {
    @MainActor var canBrowseArchive: Bool {
        kind == .file && (FileKindRegistry.resolve(name)?.kind == "zip" ||
            ["zip", "7z", "rar", "apk", "hap"].contains(fileExtension?.lowercased() ?? ""))
    }
}

struct ArchiveOptions {
    var stem: String
    var format = "zip"
    var password = ""
    var confirmation = ""

    var filename: String {
        let name = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = (name as NSString).pathExtension.lowercased()
        return (["zip", "7z"].contains(ext) ? (name as NSString).deletingPathExtension : name) + "." + format
    }

    var passwordSupported: Bool {
        if format == "zip" {
            return password.utf8.count <= 99 && password.utf8.allSatisfy { (32...126).contains($0) }
        }
        return !password.contains(where: { $0.isNewline }) && password.utf8.count <= 1024
    }

    var valid: Bool {
        let name = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        return !["", ".", ".."].contains(name) && !name.contains("/") && !name.contains("::") &&
            !name.contains(where: { $0.isNewline }) && password == confirmation && passwordSupported
    }
}

private struct ArchiveSheet: View {
    @State var options: ArchiveOptions
    let allowSevenZip: Bool
    let done: (ArchiveOptions?) -> Void
    @FocusState private var editingName: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField(L10n.t("native.archive.name"), text: $options.stem)
                        .focused($editingName)
                    Picker(L10n.t("native.archive.format"), selection: $options.format) {
                        Text("ZIP").tag("zip")
                        if allowSevenZip { Text("7z").tag("7z") }
                    }.pickerStyle(.segmented)
                } footer: {
                    Text(options.filename).lineLimit(1).truncationMode(.middle)
                }
                Section {
                    SecureField(L10n.t("native.archive.password"), text: $options.password)
                    SecureField(L10n.t("native.archive.repeat"), text: $options.confirmation)
                } footer: {
                    if !options.passwordSupported {
                        Text(L10n.t(options.format == "zip" ? "native.archive.zipLimit" : "native.archive.sevenLimit"))
                            .foregroundStyle(.red)
                    } else if options.password != options.confirmation && !options.confirmation.isEmpty {
                        Text(L10n.t("native.archive.mismatch")).foregroundStyle(.red)
                    } else {
                        Text(L10n.t(options.format == "7z" ? "native.archive.sevenHint" : "native.archive.zipHint"))
                    }
                }
            }.formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button(L10n.t("native.file.cancel")) { done(nil) }.keyboardShortcut(.cancelAction)
                Button(L10n.t("native.archive.create")) { done(options) }
                    .keyboardShortcut(.defaultAction).disabled(!options.valid)
            }.padding(14)
        }
        .frame(width: 445, height: 364)
        .themePanel()
        .onAppear { editingName = true }
    }
}

extension WorkspaceViewController {
    private func archiveStem(_ paths: [String]) -> String {
        guard paths.count == 1, let first = paths.first else { return "Archive" }
        return ((first as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    func compressZip(_ paths: [String], in state: PaneState) {
        guard !paths.isEmpty, canPerform(.compress) else { return }
        submit(.init(.archive, deviceID: state.deviceId, paths: paths, destination: state.path,
                     name: archiveStem(paths) + ".zip"), selectIn: state)
    }

    func compress(_ paths: [String], in state: PaneState, sevenZip: Bool = false) {
        guard let parent = view.window, !paths.isEmpty else { return }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = L10n.t("native.file.compress")
        sheet.isReleasedWhenClosed = false
        let folder = state.path
        let device = state.deviceId
        let allowSevenZip = device == "local" && (core as? LiveFilemanCore)?.supportsSevenZip == true
        let options = ArchiveOptions(stem: archiveStem(paths), format: sevenZip && allowSevenZip ? "7z" : "zip")
        let form = ArchiveSheet(options: options, allowSevenZip: allowSevenZip) { [weak self, weak sheet] options in
            if let sheet { sheet.sheetParent?.endSheet(sheet) }
            guard let self, let options, state.deviceId == device, state.path == folder else { return }
            self.submit(.init(.archive, deviceID: device, paths: paths, destination: folder, name: options.filename,
                              archivePassword: options.password.isEmpty ? nil : options.password), selectIn: state)
        }
        sheet.contentViewController = NSHostingController(rootView: form)
        parent.beginSheet(sheet)
    }

    func accessArchive(_ entry: FileEntry, in state: PaneState, extract: Bool, tree: Bool = false,
                       newTab: Bool = false) {
        guard let live = core as? LiveFilemanCore else { return }
        let location = state.currentLocation
        let device = state.deviceId
        let cached = state.isArchive || device != "local" || entry.path.contains("::")
        Task { @MainActor [weak self] in
            if extract && device != "local" {
                guard let self, let window = self.view.window, window.attachedSheet == nil else { return }
                let alert = NSAlert()
                alert.messageText = L10n.t("native.file.extract")
                alert.informativeText = entry.name
                let input = NSSecureTextField(frame: .init(x: 0, y: 0, width: 305, height: 26))
                input.placeholderString = L10n.t("native.archive.optionalKey")
                alert.accessoryView = input
                alert.addButton(withTitle: L10n.t("native.file.confirm"))
                alert.addButton(withTitle: L10n.t("native.file.cancel"))
                guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn,
                      self.activeState === state, state.currentLocation == location else { return }
                self.submit(.init(.archive, deviceID: device, paths: [entry.path], destination: state.path,
                                  archivePassword: input.stringValue.isEmpty ? nil : input.stringValue), selectIn: state)
                input.stringValue = ""
                return
            }
            var handle: PreviewFileHandle?
            defer { if let handle { Task { await live.releasePreviewFile(handle) } } }
            var password: String?
            while !Task.isCancelled {
                do {
                    if cached && handle == nil {
                        handle = try await live.resolvePreviewFile(deviceId: device, path: entry.path)
                    }
                    let source = handle?.localPath.path ?? entry.path
                    try await live.prepareArchive(source, password: password)
                    guard let self, !self.isClosed, self.activeState === state, state.currentLocation == location else { return }
                    if extract {
                        self.submit(.init(.archive, paths: [entry.path], destination: state.path), selectIn: state)
                    } else {
                        let path = try live.archiveRoot(source)
                        if tree || cached {
                            let tool = FolderContents(root: .init(path: path), title: entry.name)
                            tool.archiveHandle = handle
                            handle = nil
                            self.openTool(tool)
                            return
                        }
                        if newTab {
                            self.openSidebarTab(.init(id: "archive." + path, kind: .favorite,
                                                     title: entry.name, deviceId: "local", path: path), split: false)
                            return
                        }
                        self.navigate(state: state, to: .init(deviceId: "local", path: path, title: entry.name,
                                                              sidebarID: nil), recordHistory: true)
                    }
                    return
                } catch CoreError.authRequired {
                    guard let self, !self.isClosed, self.activeState === state, state.currentLocation == location,
                          let window = self.view.window, window.attachedSheet == nil else { return }
                    let alert = NSAlert()
                    alert.messageText = L10n.t(password == nil ? "native.archive.unlock" : "native.archive.retry")
                    alert.informativeText = entry.name
                    let input = NSSecureTextField(frame: .init(x: 0, y: 0, width: 305, height: 26))
                    input.placeholderString = L10n.t("native.archive.key")
                    alert.accessoryView = input
                    alert.window.initialFirstResponder = input
                    alert.addButton(withTitle: L10n.t("native.file.confirm"))
                    alert.addButton(withTitle: L10n.t("native.file.cancel"))
                    guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return }
                    password = input.stringValue.isEmpty ? nil : input.stringValue
                    input.stringValue = ""
                } catch {
                    if let self, !self.isClosed, state.currentLocation == location { self.showFailure(error) }
                    return
                }
            }
        }
    }
}
