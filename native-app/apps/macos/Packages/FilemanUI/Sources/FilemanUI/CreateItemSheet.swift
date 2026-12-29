import AppKit
import FilemanCoreFFI
import SwiftUI

struct ClipboardFile {
    let revision: Int
    let data: Data
    let image: NSImage?

    var suggestedName: String {
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        let stamp = date.string(from: Date())
        return image == nil ? "Clipboard-\(stamp).txt" : "Screenshot-\(stamp).png"
    }
}

private struct CreateNameField: NSViewRepresentable {
    @Binding var name: String
    let folder: Bool
    let submit: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTextField {
        let input = NSTextField(string: name)
        input.cell?.usesSingleLineMode = true
        input.cell?.isScrollable = true
        input.isAutomaticTextCompletionEnabled = false
        input.delegate = context.coordinator
        input.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stem = folder ? name : (name as NSString).deletingPathExtension
        DispatchQueue.main.async { [weak input] in
            guard let input, let window = input.window else { return }
            window.makeFirstResponder(input)
            input.currentEditor()?.selectedRange = NSRange(location: 0, length: stem.utf16.count)
        }
        return input
    }

    func updateNSView(_ input: NSTextField, context: Context) {
        context.coordinator.owner = self
        let restoreFocus = !input.isEnabled && context.environment.isEnabled
        input.isEnabled = context.environment.isEnabled
        if restoreFocus {
            DispatchQueue.main.async { [weak input] in
                guard let input, input.isEnabled, let window = input.window, window.sheetParent != nil else { return }
                window.makeFirstResponder(input)
            }
        }
        if input.stringValue != name && input.currentEditor() == nil { input.stringValue = name }
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: CreateNameField
        init(_ owner: CreateNameField) { self.owner = owner }
        func controlTextDidChange(_ obj: Notification) {
            if let input = obj.object as? NSTextField { owner.name = input.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if command == #selector(NSResponder.cancelOperation(_:)) {
                owner.cancel()
                return true
            }
            guard command == #selector(NSResponder.insertNewline(_:)) else { return false }
            owner.name = textView.string
            owner.submit()
            return true
        }
    }
}

private struct CreateItemSheet: View {
    @State var name: String
    let directory: String
    let folder: Bool
    let payload: ClipboardFile?
    let create: @MainActor (String) async -> String?
    let close: () -> Void
    @State private var busy = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("filePane.createDialog.createdInLabel")).foregroundStyle(.secondary)
            Text(directory).lineLimit(1).truncationMode(.middle).help(directory)
            if let payload {
                if let image = payload.image {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 138)
                    if let rep = image.representations.first {
                        Text("\(rep.pixelsWide) × \(rep.pixelsHigh) · " + Format.bytes(UInt64(payload.data.count))).font(.caption)
                    }
                } else {
                    Text(String(String(decoding: payload.data.prefix(1200), as: UTF8.self).prefix(250)))
                        .lineLimit(5).font(.body.monospaced()).textSelection(.enabled)
                    Text(Format.bytes(UInt64(payload.data.count))).font(.caption).foregroundStyle(.secondary)
                }
            }
            CreateNameField(name: $name, folder: folder, submit: submit, cancel: { if !busy { close() } })
                .frame(height: 24).onChange(of: name) { _, _ in issue = nil }
            if let issue { Text(issue).foregroundStyle(.red).lineLimit(4).textSelection(.enabled) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.t("native.file.cancel"), action: close).keyboardShortcut(.cancelAction)
                Button(L10n.t("filePane.createDialog.create"), action: submit)
                    .keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width: 440).disabled(busy)
    }

    private func submit() {
        guard !busy else { return }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != ".", value != "..", !value.contains("/"),
              !value.contains("::"), !value.contains("\0") else {
            issue = L10n.t("filePane.createDialog.invalidName")
            return
        }
        busy = true
        issue = nil
        Task { @MainActor in
            issue = await create(value)
            busy = false
            if issue == nil { close() }
        }
    }
}

extension WorkspaceViewController {
    func presentCreateItem(_ command: FileCommand, payload: ClipboardFile? = nil) {
        guard let window = view.window, window.attachedSheet == nil else { return }
        let state = activeState
        let location = state.currentLocation
        let folder = command == .newFolder
        let name = payload?.suggestedName ?? L10n.t(folder ? "native.file.folderName" : "native.file.fileName")
        let sheet = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = L10n.t("native.file." + command.rawValue)
        sheet.isReleasedWhenClosed = false
        let form = CreateItemSheet(name: name, directory: location.path, folder: folder, payload: payload,
            create: { [weak self] value in
                guard let self, !self.isClosed else { return L10n.t("filePane.createDialog.createFailed") }
                let target = (location.path as NSString).appendingPathComponent(value)
                if (try? await self.core.isDirectory(deviceId: location.deviceId, path: target)) != nil {
                    return L10n.t("filePane.createDialog.nameExists")
                }
                guard self.activeState === state, state.currentLocation == location, !self.isClosed,
                      self.canWrite(to: location.deviceId, path: target) else {
                    return L10n.t("filePane.createDialog.createFailed")
                }
                if let payload {
                    guard payload.revision == self.clipboard.revision, let live = self.core as? LiveFilemanCore else {
                        return L10n.t("native.file.staleBoard")
                    }
                    do {
                        let path = try await live.createClipboardFile(device: location.deviceId, directory: location.path,
                                                                      name: value, data: payload.data)
                        if state.currentLocation == location { state.selectAfterRefresh([path]) }
                        self.refreshVisible()
                        self.onMessage?(L10n.t("tasks.toast.clipboardFileCreated", ["name": value]))
                    } catch { return inspectionError(error) }
                } else {
                    let request = FileRequest(folder ? .mkdir : .touch, deviceID: location.deviceId,
                                              destination: location.path, name: value)
                    guard let live = self.core as? LiveFilemanCore else {
                        return L10n.t("filePane.createDialog.createFailed")
                    }
                    do {
                        let completion = try await live.enqueueCreation(request)
                        self.taskCenter.submit { [weak self] in
                            defer { self?.refreshVisible() }
                            do {
                                let result = try await completion()
                                if state.currentLocation == location, !result.destinations.isEmpty {
                                    state.selectAfterRefresh(result.destinations)
                                }
                            } catch CoreError.cancelled { return }
                            catch { self?.showFailure(error) }
                        }
                    } catch { return inspectionError(error) }
                }
                return nil
            }, close: { [weak sheet, weak self] in
                guard let sheet else { return }
                sheet.sheetParent?.endSheet(sheet)
                self?.focusActivePaneNow()
            })
        sheet.contentViewController = NSHostingController(rootView: form)
        window.beginSheet(sheet)
    }
}
