import AppKit
import FilemanCoreFFI
import SwiftUI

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
                        Text("7z").tag("7z")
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
    func compress(_ paths: [String], in state: PaneState) {
        guard let parent = view.window, !paths.isEmpty else { return }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = L10n.t("native.file.compress")
        sheet.isReleasedWhenClosed = false
        let folder = state.path
        let name = paths.count == 1 ? ((paths[0] as NSString).lastPathComponent as NSString).deletingPathExtension :
            L10n.t("native.file.archiveName")
        let form = ArchiveSheet(options: ArchiveOptions(stem: name)) { [weak self, weak sheet] options in
            if let sheet { sheet.sheetParent?.endSheet(sheet) }
            guard let self, let options, state.path == folder else { return }
            self.submit(.init(.archive, paths: paths, destination: folder, name: options.filename,
                              archivePassword: options.password.isEmpty ? nil : options.password), selectIn: state)
        }
        sheet.contentViewController = NSHostingController(rootView: form)
        parent.beginSheet(sheet)
    }

    func accessArchive(_ entry: FileEntry, in state: PaneState, extract: Bool, tree: Bool = false) {
        guard let live = core as? LiveFilemanCore else { return }
        let location = state.currentLocation
        Task { @MainActor [weak self] in
            var password: String?
            while !Task.isCancelled {
                do {
                    try await live.prepareArchive(entry.path, password: password)
                    guard let self, !self.isClosed, self.activeState === state, state.currentLocation == location else { return }
                    if extract {
                        self.submit(.init(.archive, paths: [entry.path], destination: state.path), selectIn: state)
                    } else {
                        let path = try live.archiveRoot(entry.path)
                        if tree {
                            self.openTool(FolderContents(root: .init(path: path), title: entry.name))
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
