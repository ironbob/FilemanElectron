import AppKit
import FilemanCoreFFI
import FilemanHost

extension WorkspaceViewController {
    func pasteSelection(move: Bool) {
        let state = activeState
        guard let files = clipboard.selection else { return }
        let moving = move || files.cut
        if let names = files.archiveNames {
            if !moving {
                copyMembers(files.paths, names: names, lease: files.archiveLease,
                            device: state.deviceId, directory: state.path, selectIn: state)
            }
            return
        }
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

    func copyMembers(_ paths: [String], names: [String], lease: (any Sendable)?,
                     device: String, directory: String, selectIn state: PaneState?) {
        guard let live = core as? LiveFilemanCore, paths.count == names.count,
              canWrite(to: device, path: directory) else { return }
        let location = state?.currentLocation
        taskCenter.submit { [weak self] in
            var arrived = [String]()
            var skipped = 0
            defer {
                // Downloaded package previews may outlive their originating tab.
                withExtendedLifetime(lease) {}
                if let state, state.currentLocation == location, !arrived.isEmpty { state.selectAfterRefresh(arrived) }
                self?.refreshVisible()
                if skipped > 0 { self?.onMessage?(L10n.t("tasks.result.skipped", ["count": String(skipped)])) }
            }
            do {
                for (path, name) in zip(paths, names) {
                    guard !Task.isCancelled else { return }
                    let target = (directory as NSString).appendingPathComponent(name)
                    if (try? await live.isDirectory(deviceId: device, path: target)) != nil {
                        skipped += 1
                        continue
                    }
                    let outputs = try await live.copyArchiveMember(path, targetDeviceID: device, directory: directory)
                    arrived.append(contentsOf: outputs)
                }
            } catch CoreError.cancelled { return }
            catch { self?.showFailure(error) }
        }
    }

    func createFromClipboard() {
        let revision = clipboard.revision
        guard let (data, image) = clipboard.payload(), revision == clipboard.revision else {
            NSSound.beep()
            return
        }
        presentCreateItem(.fromClipboard, payload: .init(revision: revision, data: data, image: image))
    }
}
