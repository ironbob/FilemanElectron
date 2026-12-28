import AppKit
import FilemanCoreFFI
import FilemanHost

extension WorkspaceViewController {
    func pasteSelection(move: Bool) {
        let state = activeState
        guard let files = clipboard.selection else { return }
        let moving = move || files.cut
        let location = state.currentLocation
        if moving, files.device == state.deviceId,
           files.paths.allSatisfy({ ($0 as NSString).deletingLastPathComponent == state.path }) { return }
        let request = FileRequest(moving ? .move : .copy, deviceID: files.device, targetDeviceID: state.deviceId,
                                  paths: files.paths, destination: state.path)
        guard moving && files.device != state.deviceId else {
            submit(request, selectIn: state, moveRevision: moving ? files.revision : nil)
            return
        }
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("native.devices.move", ["count": String(files.paths.count), "name": state.deviceName])
        alert.informativeText = L10n.t(files.device == "local" ? "native.devices.trashSource" : "native.devices.deleteSource")
        alert.addButton(withTitle: L10n.t("native.file.cancel"))
        alert.addButton(withTitle: L10n.t("native.file.moveHere")).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn, state.currentLocation == location,
                  self.clipboard.revision == files.revision else { return }
            self.submit(request, selectIn: state, moveRevision: files.revision)
        }
    }

    func createFromClipboard() {
        let state = activeState
        let location = state.currentLocation
        let revision = clipboard.revision
        guard let window = view.window, let live = core as? LiveFilemanCore,
              let (data, image) = clipboard.payload(), revision == clipboard.revision else {
            NSSound.beep()
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.t("native.file.fromClipboard")
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        let stamp = date.string(from: Date())
        let name = NSTextField(string: image == nil ? "Clipboard-\(stamp).txt" : "Screenshot-\(stamp).png")
        name.frame = NSRect(x: 0, y: 0, width: 360, height: 25)
        let size = Format.bytes(UInt64(data.count))
        if let image {
            alert.icon = image
            let rep = image.representations.first
            alert.informativeText = "\(rep?.pixelsWide ?? 0) × \(rep?.pixelsHigh ?? 0) · \(size)"
        } else {
            alert.informativeText = size + "\n" + String(String(decoding: data.prefix(800), as: UTF8.self).prefix(200))
        }
        alert.accessoryView = name
        alert.window.initialFirstResponder = name
        alert.addButton(withTitle: L10n.t("native.file.confirm"))
        alert.addButton(withTitle: L10n.t("native.file.cancel"))
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer == .alertFirstButtonReturn, state.currentLocation == location else { return }
            guard self.clipboard.revision == revision else {
                self.showFailure(CoreError.io(L10n.t("native.file.staleBoard")))
                return
            }
            let filename = name.stringValue
            let device = state.deviceId
            let directory = state.path
            Task {
                do {
                    let path = try await live.createClipboardFile(device: device, directory: directory, name: filename, data: data)
                    if state.currentLocation == location { state.selectAfterRefresh([path]) }
                    self.refreshVisible()
                } catch { self.showFailure(error) }
            }
        }
        name.selectText(nil)
    }
}
