import AppKit
import FilemanCoreFFI
import SwiftUI

private struct FolderInputIssue: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
enum FolderDestination {
    static func resolve(_ raw: String, deviceID: String, from current: String? = nil,
                        core: FilemanCoreClient) async throws -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { throw FolderInputIssue(message: L10n.t("filePane.goToDialog.emptyPath")) }
        if deviceID == "local", path.hasPrefix("~") { path = (path as NSString).expandingTildeInPath }
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        guard path.hasPrefix("/") else { throw FolderInputIssue(message: L10n.t("filePane.goToDialog.needAbsolutePath")) }
        let parts = path.components(separatedBy: "::")
        if parts.count > 1 {
            guard parts.count == 2, let current, current.hasPrefix(parts[0] + "::"),
                  !parts[1].split(separator: "/").contains("..") else {
                throw FolderInputIssue(message: L10n.t("filePane.goToDialog.needFilesystemPath"))
            }
        }
        let directory: Bool
        do {
            if parts.count > 1 {
                _ = try await core.listDirectory(deviceId: deviceID, path: path, sort: .init(), query: nil, showHidden: true)
                directory = true
            } else {
                directory = try await core.isDirectory(deviceId: deviceID, path: path)
            }
        } catch {
            throw FolderInputIssue(message: L10n.t("filePane.goToDialog.notFound", ["path": path]))
        }
        guard directory else { throw FolderInputIssue(message: L10n.t("filePane.goToDialog.notFolder")) }
        return path
    }
}

private struct GoToFolderForm: View {
    @State var path: String
    let origin: NavigationLocation
    let device: String
    let core: FilemanCoreClient
    let done: (String?) -> Void
    @FocusState private var focused: Bool
    @State private var issue: String?
    @State private var request: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("filePane.goToDialog.desc", ["device": device]))
            TextField("/", text: $path).focused($focused).onSubmit { submit() }
                .onChange(of: path) { _, _ in cancelRequest() }
            if let issue { Text(issue).foregroundStyle(.red).lineLimit(3).truncationMode(.middle) }
            HStack {
                if request != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.t("native.file.cancel")) { cancelRequest(); done(nil) }.keyboardShortcut(.cancelAction)
                Button(L10n.t("filePane.goToDialog.go")) { submit() }
                    .disabled(request != nil).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 480).onAppear { focused = true }.onDisappear { cancelRequest() }
    }

    private func cancelRequest() {
        request?.cancel()
        request = nil
        issue = nil
    }

    private func submit() {
        guard request == nil else { return }
        let input = path
        request = Task { @MainActor in
            do {
                let result = try await FolderDestination.resolve(input, deviceID: origin.deviceId, from: origin.path, core: core)
                guard !Task.isCancelled else { return }
                done(result)
            } catch {
                guard !Task.isCancelled else { return }
                request = nil
                issue = error.localizedDescription
                focused = true
            }
        }
    }
}

extension WorkspaceViewController {
    func presentGoTo(in state: PaneState) {
        guard let parent = view.window, parent.attachedSheet == nil else { return }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = L10n.t("filePane.goToDialog.title")
        sheet.isReleasedWhenClosed = false
        let origin = state.currentLocation
        let form = GoToFolderForm(path: origin.path, origin: origin, device: state.deviceName, core: core) {
            [weak self, weak sheet, weak parent] path in
            guard let sheet, let parent else { return }
            parent.endSheet(sheet)
            guard let self, self.activeState === state, state.currentLocation == origin else { return }
            if let path {
                self.navigate(state: state, to: .init(deviceId: origin.deviceId, path: path, title: nil, sidebarID: nil),
                              recordHistory: true)
            }
            self.focusActivePaneNow()
        }
        sheet.contentViewController = NSHostingController(rootView: form)
        parent.beginSheet(sheet)
    }
}

@MainActor
final class InlinePathField: NSTextField, NSTextFieldDelegate {
    var submit: ((String) -> Void)?
    var dismiss: ((Bool) -> Void)?
    var showIssue: ((String?) -> Void)?
    var request: Task<Void, Never>?

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)): dismiss?(true)
        case #selector(NSResponder.insertNewline(_:)): submit?(stringValue)
        default: return false
        }
        return true
    }

    func controlTextDidEndEditing(_ obj: Notification) { dismiss?(false) }

    func controlTextDidChange(_ obj: Notification) {
        request?.cancel()
        request = nil
        showIssue?(nil)
    }
}
