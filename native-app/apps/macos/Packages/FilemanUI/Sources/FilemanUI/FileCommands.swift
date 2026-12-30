import AppKit
import FilemanCoreFFI
import FilemanHost
import QuickLookUI
import SwiftUI

public enum FileCommand: String, CaseIterable {
    case recursiveSearch, showParent, editText, openFolderTab, openSplitTab, openDefault, forceHex, invert, alias, pinFolder, pictures, recursivePictures, archiveTree
    case open, preview, inlinePreview, iconsSmall, iconsMedium, iconsLarge, iconsHuge, analyzeText, deviceLog, deviceScreenshot, terminal, revealFolder, copyFolder, reveal, info, newFolder, newFile, rename, batchRename, duplicate, copy, cut, fromClipboard, paste, moveHere
    case copyToOther, moveToOther, trash, delete, refresh, hidden, goTo, copyPath
    case copyURI, copyName, copyRelative, favorite, symlink, permissions, compress, extract, browseArchive, browseAPK, installAPK, installHAP, editImage, convertImage, convertVideo, checksum, compareChecksum, findDuplicates, searchNames, searchContent, analyzeSpace, compare

    var gridPoints: CGFloat? {
        switch self {
        case .iconsSmall: 40
        case .iconsMedium: 64
        case .iconsLarge: 96
        case .iconsHuge: 128
        default: nil
        }
    }

    @MainActor public func item(key: String = "", modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = NSMenuItem(title: L10n.t("native.file." + rawValue),
                              action: #selector(MainWindowController.fileCommand(_:)), keyEquivalent: key)
        item.representedObject = rawValue
        item.keyEquivalentModifierMask = modifiers
        return item
    }
}

extension WorkspaceViewController {
    func canPerform(_ command: FileCommand) -> Bool {
        canPerform(command, inCurrentFolder: false)
    }

    func canPerform(_ command: FileCommand, inCurrentFolder: Bool) -> Bool {
        guard !launchConfig.useMock, !hasOverlay else { return false }
        let state = activeState
        let caps = state.capabilities
        let count = inCurrentFolder ? 0 : state.selectedRows.count
        let other = state.side == .left ? activeTab.right : activeTab.left
        let writable = caps.canWrite && state.loadError == nil && !state.isLoading &&
            canWrite(to: state.deviceId, path: state.path)
        if command == .recursiveSearch { return !state.isArchive && !state.path.contains("::") && caps.canList }
        if state.isCollection && count > 0 {
            switch command {
            case .batchRename, .compress, .duplicate:
                guard state.selectedPaths.allSatisfy({ ($0 as NSString).deletingLastPathComponent == state.path }) else { return false }
            case .rename, .trash, .delete, .moveToOther, .cut, .editText, .editImage, .extract:
                let selected = Set(state.selectedPaths)
                for path in selected {
                    guard canWrite(to: state.deviceId, path: path) else { return false }
                    var parent = (path as NSString).deletingLastPathComponent
                    while !parent.isEmpty && parent != "/" {
                        if selected.contains(parent) { return false }
                        parent = (parent as NSString).deletingLastPathComponent
                    }
                }
            default: break
            }
        }
        if command == .invert { return !state.entries.isEmpty }
        if command == .inlinePreview || command.gridPoints != nil { return true }
        if state.isArchive {
            switch command {
            case .goTo, .hidden, .refresh: return true
            case .copy, .copyToOther:
                guard count > 0, state.deviceType == .local,
                      !state.isLoading, state.loadError == nil, state.selectedEntries.allSatisfy(\.canPromiseFile)
                else { return false }
                return command == .copy || (activeTab.rightPaneVisible && other.capabilities.canCopyTo &&
                    !other.isArchive && !other.isLoading && other.loadError == nil &&
                    canWrite(to: other.deviceId, path: other.path))
            case .favorite: return state.deviceType == .local && state.activePackagePreview == nil && !state.isLoading
            case .pinFolder: return state.deviceType == .local && state.activePackagePreview == nil &&
                count == 1 && state.primarySelection?.kind == .dir
            case .openFolderTab, .openSplitTab: return count == 1 && state.primarySelection?.kind == .dir
            case .archiveTree: return count == 1 && state.primarySelection?.canBrowseArchive == true
            case .open, .copyName: return count > 0
            case .copyPath, .copyFolder: return !state.path.isEmpty
            case .preview: return state.primarySelection != nil
            case .analyzeText, .forceHex: return state.primarySelection?.kind == .file
            default: return false
            }
        }
        if state.deviceType != .local {
            if state.isLoading || state.loadError != nil { return [.hidden, .refresh, .goTo].contains(command) }
            switch command {
            case .reveal: return false
            case .preview: return state.primarySelection != nil
            case .analyzeText, .forceHex: return state.primarySelection?.kind == .file
            case .open: return count > 0 && state.primarySelection?.kind != .symlink
            default: break
            }
        }
        let otherReady = activeTab.rightPaneVisible && !other.isArchive && other.loadError == nil && !other.isLoading &&
            (other.path != state.path || other.deviceId != state.deviceId) && canWrite(to: other.deviceId, path: other.path)
        switch command {
        case .inlinePreview, .iconsSmall, .iconsMedium, .iconsLarge, .iconsHuge, .goTo, .refresh, .hidden: return true
        case .editText:
            guard count == 1, writable, caps.canRename, let file = state.primarySelection else { return false }
            return file.kind == .file && file.size <= 10 * 1024 * 1024 &&
                (LogModel.accepts(file) || StructuredModel.accepts(file) || file.size == 0 || FileKindRegistry.resolve(file.name) == nil)
        case .invert: return !state.entries.isEmpty
        case .archiveTree:
            return count == 1 && caps.canRead && state.primarySelection?.canBrowseArchive == true
        case .browseArchive:
            return count == 1 && state.deviceType == .local && caps.canRead &&
                state.primarySelection?.canBrowseArchive == true && !["apk", "hap"].contains(state.primarySelection?.fileExtension?.lowercased() ?? "")
        case .openDefault: return state.deviceType == .local && state.loadError == nil
        case .openFolderTab, .openSplitTab, .pictures, .recursivePictures, .pinFolder:
            return count == 1 && state.primarySelection?.kind == .dir && caps.canList
        case .forceHex: return count == 1 && caps.canRead && state.primarySelection?.kind == .file
        case .alias: return count == 1 && writable && caps.canSymlink
        case .copyFolder: return !state.path.isEmpty
        case .terminal, .revealFolder: return state.deviceType == .local && state.loadError == nil
        case .compare: return comparisonSelection() != nil
        case .analyzeSpace:
            return caps.canList && caps.canRead && !state.isLoading && state.loadError == nil &&
                (count == 0 || (count == 1 && state.primarySelection?.kind == .dir))
        case .recursiveSearch: return caps.canList
        case .showParent: return state.isCollection && count == 1 && caps.canList
        case .searchNames:
            return caps.canList && !state.isLoading && state.loadError == nil
        case .searchContent:
            return state.deviceType != .ios && caps.canGrepContent && caps.canList && caps.canRead &&
                !state.isLoading && state.loadError == nil
        case .findDuplicates:
            return caps.canRead && caps.canList && !state.isLoading && state.loadError == nil &&
                (count == 0 || (count == 1 && state.primarySelection?.kind == .dir))
        case .checksum, .compareChecksum: return checksumSelection(compare: command == .compareChecksum) != nil
        case .browseAPK, .installAPK, .installHAP:
            guard caps.canRead, !state.isLoading, state.loadError == nil, count > 0 else { return false }
            if command == .browseAPK {
                return count == 1 && state.deviceType == .local && state.primarySelection?.kind == .file &&
                    ["apk", "hap"].contains(state.primarySelection?.fileExtension?.lowercased() ?? "")
            }
            let ext = command == .installHAP ? "hap" : "apk"
            guard state.selectedEntries.allSatisfy({ $0.kind == .file && $0.fileExtension?.lowercased() == ext })
            else { return false }
            if command == .installHAP { return state.deviceType == .ohos || state.deviceType == .local }
            return state.deviceType == .android || (state.deviceType == .local && bootstrap.devices.contains {
                $0.deviceType == .android && ($0.status == .connected || $0.pairingStatus == .paired)
            })
        case .editImage, .convertImage:
            return state.deviceType == .local && !state.isLoading && state.loadError == nil && caps.canRead &&
                count > 0 && state.selectedEntries.allSatisfy(Self.isEditablePicture)
        case .convertVideo:
            return state.deviceType == .local && !state.isLoading && state.loadError == nil && caps.canRead &&
                count > 0 && state.selectedEntries.allSatisfy {
                    $0.kind == .file && FileKindRegistry.resolve($0.name)?.kind == "video"
                }
        case .compress: return count > 0 && writable && caps.canArchive
        case .extract:
            return count == 1 && writable && caps.canArchive && state.primarySelection?.kind == .file &&
                (state.deviceType == .local ? state.primarySelection?.canBrowseArchive == true : state.primarySelection?.fileExtension?.lowercased() == "zip")
        case .newFolder: return writable && caps.canMkdir
        case .newFile: return writable
        case .copyPath: return !state.path.isEmpty
        case .copyName: return count > 0
        case .copyURI: return count > 0 && state.deviceType == .local
        case .copyRelative: return count > 0 && activeTab.rightPaneVisible && other.deviceId == state.deviceId
        case .favorite: return !state.isLoading && state.loadError == nil
        case .symlink: return writable && caps.canSymlink
        case .permissions:
            return count == 1 && writable && caps.canChmod && state.primarySelection?.mode != nil &&
                state.primarySelection?.kind != .symlink && canWrite(to: state.deviceId, path: state.primarySelection?.path ?? state.path)
        case .deviceScreenshot: return canCaptureScreen(state.deviceId)
        case .deviceLog: return canShowDeviceLog(state.deviceId)
        case .analyzeText: return state.primarySelection?.kind == .file && caps.canRead
        case .info: return count > 0 && caps.canRead
        case .open, .preview, .reveal: return count > 0 && caps.canRead
        case .batchRename: return count > 1 && writable && caps.canRename
        case .rename: return count == 1 && writable && caps.canRename
        case .duplicate: return count > 0 && writable && caps.canCopy
        case .copy: return count > 0 && caps.canCopyFrom
        case .cut: return count > 0 && writable && (caps.canMove || caps.canMoveFrom) &&
            state.selectedPaths.allSatisfy { canWrite(to: state.deviceId, path: $0) }
        case .fromClipboard: return writable && clipboard.canCreateFile
        case .paste, .moveHere:
            guard writable, let files = clipboard.selection,
                  let source = bootstrap.devices.first(where: { $0.id == files.device && $0.status == .connected }) else { return false }
            let moving = command == .moveHere || files.cut
            if files.archiveNames != nil { return !moving && caps.canCopyTo }
            guard PaneTransfer(device: files.device, paths: files.paths)
                .allows(destination: state.path, on: state.deviceId, moving: moving) else { return false }
            if moving {
                return files.device == state.deviceId ? caps.canMove : source.capabilities.canMoveFrom && caps.canMoveTo
            }
            return caps.canCopyTo && source.capabilities.canCopyFrom
        case .copyToOther, .moveToOther:
            guard otherReady && count > 0, PaneTransfer(device: state.deviceId, paths: state.selectedPaths)
                .allows(destination: other.path, on: other.deviceId, moving: command == .moveToOther) else { return false }
            if command == .copyToOther { return caps.canCopyFrom && other.capabilities.canCopyTo }
            return writable && (other.deviceId == state.deviceId ? caps.canMove : caps.canMoveFrom && other.capabilities.canMoveTo)
        case .trash:
            return count > 0 && writable && caps.canRecycle && (state.deviceType == .local ||
                state.selectedPaths.allSatisfy { !$0.split(separator: "/").contains(".fileman-recycle-bin") && canWrite(to: state.deviceId, path: $0) })
        case .delete: return count > 0 && writable && caps.canDelete
        }
    }

    func run(_ command: FileCommand) {
        run(command, inCurrentFolder: false)
    }

    func run(_ command: FileCommand, inCurrentFolder: Bool) {
        if command == .rename && canPerform(.batchRename) { run(.batchRename); return }
        guard canPerform(command, inCurrentFolder: inCurrentFolder) else { NSSound.beep(); return }
        let state = activeState
        // The toolbar targets the visible directory without clearing the user's selection.
        lazy var selected = inCurrentFolder ? nil : state.primarySelection
        lazy var folderPath = state.selectedRows.count == 1 && selected?.kind == .dir
            ? selected?.path ?? state.path : state.path
        lazy var paths = state.selectedPaths
        let other = state.side == .left ? activeTab.right : activeTab.left
        let board = clipboard
        switch command {
        case .recursiveSearch: toggleRecursiveSearch()
        case .showParent:
            if let entry = state.primarySelection {
                revealToolFile(.init(deviceID: state.deviceId, path: entry.path))
            }
        case .inlinePreview:
            state.inlinePreview.toggle()
            pane(for: state)?.syncPreview()
        case .iconsSmall, .iconsMedium, .iconsLarge, .iconsHuge:
            state.iconPoints = command.gridPoints ?? 64
            setViewMode(.grid)
            pane(for: state)?.updateGridSize()
        case .refresh: loadState(state, clearEntries: false, resetScroll: false)
        case .hidden:
            showHidden.toggle()
            UserDefaults.standard.set(showHidden, forKey: "fileman.showHidden")
            NotificationCenter.default.post(name: .filemanHiddenChanged, object: nil)
            refreshVisible()
        case .goTo:
            presentGoTo(in: state)
        case .editText:
            if let window = view.window, let path = paths.first {
                SourceEditor.present(.init(deviceID: state.deviceId, path: path), in: window) { [weak self] in
                    self?.refreshVisible()
                }
            }
        case .invert:
            let all = IndexSet(integersIn: state.entries.indices)
            state.select(rows: all.subtracting(state.selectedRows))
            pane(for: state)?.reloadFromState(resetScroll: false)
            if let pane = pane(for: state) { filePaneDidChangeSelection(pane) }
        case .archiveTree:
            if let entry = state.primarySelection { accessArchive(entry, in: state, extract: false, tree: true) }
        case .openDefault:
            board.open(URL(fileURLWithPath: state.primarySelection?.path ?? state.path))
        case .forceHex: preview(asHex: true)
        case .pictures, .recursivePictures:
            if let entry = state.primarySelection {
                openTool(FolderContents(root: .init(deviceID: state.deviceId, path: entry.path),
                                        recursive: command == .recursivePictures, hidden: showHidden))
            }
        case .openFolderTab, .openSplitTab:
            guard let folder = state.primarySelection else { return }
            openSidebarTab(.init(id: "folder." + folder.path, kind: .favorite, title: folder.name,
                                 deviceId: state.deviceId, path: folder.path), split: command == .openSplitTab)
        case .pinFolder:
            guard let folder = state.primarySelection else { return }
            let device = state.deviceId
            changeMetadata { try await $0.setFavorite(deviceID: device, path: folder.path, enabled: true) }
        case .alias:
            guard let file = state.primarySelection else { return }
            let dir = state.path
            let device = state.deviceId
            let name = L10n.t("native.file.aliasName", ["name": file.name])
            changeMetadata {
                try await $0.symlink(deviceID: device, directory: dir, name: name, target: file.path)
                if state.deviceId == device, state.path == dir {
                    state.selectAfterRefresh([(dir as NSString).appendingPathComponent(name)])
                }
            }
        case .copyFolder:
            board.copyString(state.path)
            pane(for: state)?.pathControl.confirmCopy()
        case .revealFolder: NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: state.path)])
        case .terminal:
            let directory = selected.map { $0.isDirectory ? $0.path : ($0.path as NSString).deletingLastPathComponent }
            openTerminal(at: directory ?? state.path)
        case .copyPath: copySelectedPaths()
        case .copyURI: board.copyString(paths.map { URL(fileURLWithPath: $0, isDirectory: false).absoluteString }.joined(separator: "\n"))
        case .copyName: board.copyString(state.selectedEntries.map(\.name).joined(separator: "\n"))
        case .copyRelative:
            if let metadata = core.metadata {
                board.copyString(metadata.relativePaths(from: other.path, paths: paths).joined(separator: "\n"))
            }
        case .favorite:
            let path = state.path
            let enabled = !isFavorite
            let device = state.deviceId
            changeMetadata { try await $0.setFavorite(deviceID: device, path: path, enabled: enabled) }
        case .symlink: createLink()
        case .permissions: editPermissions()
        case .open:
            if let entry = state.primarySelection { open(entry: entry) }
        case .preview: preview(quick: true)
        case .deviceScreenshot: showDeviceScreen(state.deviceId)
        case .deviceLog: showDeviceLog(state.deviceId)
        case .analyzeText: preview(asText: true)
        case .reveal: NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
        case .info:
            if state.selectedRows.count > 1, let live = core as? LiveFilemanCore {
                let key = "selection." + UUID().uuidString
                let info = FileInfoWindow(entries: state.selectedEntries, directory: state.path,
                                          device: state.deviceId, deviceName: state.deviceName, core: live)
                info.onClose = { [weak self] in self?.infoWindows[key] = nil }
                infoWindows[key] = info
                info.showWindow(nil)
            } else if let entry = state.primarySelection { showInfo(entry, device: state.deviceId) }
        case .copy, .cut:
            board.putFiles(paths, device: state.deviceId, cut: command == .cut,
                           archiveNames: state.isArchive ? state.selectedEntries.map(\.name) : nil,
                           archiveLease: state.activePackagePreview)
        case .compare: beginComparison()
        case .analyzeSpace:
            analyzeSpace(.init(deviceID: state.deviceId, path: folderPath),
                         deviceName: state.deviceName)
        case .searchNames:
            if let live = core as? LiveFilemanCore {
                openTool(NameSearch(core: live, root: .init(deviceID: state.deviceId, path: folderPath), hidden: showHidden))
            }
        case .searchContent:
            if let live = core as? LiveFilemanCore {
                openTool(ContentSearchModel(core: live, root: .init(deviceID: state.deviceId, path: folderPath),
                                            deviceName: state.deviceName))
            }
        case .findDuplicates:
            if let live = core as? LiveFilemanCore {
                let tool = DuplicateModel(core: live, root: .init(deviceID: state.deviceId, path: folderPath),
                                          deviceName: state.deviceName, taskCenter: taskCenter)
                openTool(tool)
                tool.start()
            }
        case .checksum, .compareChecksum: showChecksums(compare: command == .compareChecksum)
        case .browseAPK, .browseArchive:
            if let entry = state.primarySelection { accessArchive(entry, in: state, extract: false, newTab: true) }
        case .installAPK, .installHAP: offerInstallation(state.selectedEntries, in: state, browseIfUnavailable: false)
        case .editImage:
            if let entry = state.primarySelection { openPicture(entry) }
        case .convertImage: showPictureExport(paths.map { URL(fileURLWithPath: $0) })
        case .convertVideo: showVideoConversion(in: state)
        case .compress: compress(paths, in: state)
        case .extract:
            if let entry = state.primarySelection { accessArchive(entry, in: state, extract: true) }
        case .newFile, .newFolder:
            presentCreateItem(command)
        case .batchRename: renameBatch(paths, in: state)
        case .rename:
            guard let entry = state.primarySelection else { return }
            let location = state.currentLocation
            let commit: (String) -> Void = { [weak self] value in
                let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, name != entry.name, state.currentLocation == location else { return }
                self?.submit(.init(.rename, deviceID: location.deviceId, paths: [entry.path], name: name), selectIn: state)
            }
            if pane(for: state)?.beginRename(entry, commit: commit) != true {
                ask(command, value: entry.name, completion: commit)
            }
        case .trash, .delete:
            if command == .trash && state.deviceType == .local && UserDefaults.standard.object(forKey: "fileman.confirmTrash") as? Bool == false {
                submit(.init(.recycle, deviceID: state.deviceId, paths: paths))
                return
            }
            guard let window = view.window else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.t(command == .trash ? "native.file.confirmTrash" : "native.file.confirmDelete",
                                       ["count": String(paths.count)])
            alert.informativeText = paths.prefix(5).joined(separator: "\n") + (paths.count > 5 ? "\n…" : "")
            alert.addButton(withTitle: L10n.t("native.file.cancel"))
            alert.addButton(withTitle: L10n.t("native.file." + command.rawValue)).hasDestructiveAction = true
            if command == .trash && state.deviceType != .local {
                alert.informativeText = L10n.t("native.file.recycleHint") + "\n\n" + alert.informativeText
            }
            let request = FileRequest(command == .trash ? .recycle : .delete, deviceID: state.deviceId, paths: paths)
            alert.beginSheetModal(for: window) { [weak self] result in
                if result == .alertSecondButtonReturn { self?.submit(request) }
            }
        case .duplicate:
            submit(.init(.copy, deviceID: state.deviceId, paths: paths, destination: state.path), selectIn: state)
        case .copyToOther, .moveToOther:
            if state.isArchive {
                copyMembers(paths, names: state.selectedEntries.map(\.name), lease: state.activePackagePreview,
                            device: other.deviceId, directory: other.path, selectIn: other)
                return
            }
            let request = FileRequest(command == .copyToOther ? .copy : .move, deviceID: state.deviceId,
                                      targetDeviceID: other.deviceId, paths: paths, destination: other.path)
            if command == .moveToOther && state.deviceId != other.deviceId {
                guard let window = view.window else { return }
                let alert = NSAlert()
                alert.messageText = L10n.t("native.devices.move", ["count": String(paths.count), "name": other.deviceName])
                alert.informativeText = L10n.t(state.deviceType == .local ? "native.devices.trashSource" : "native.devices.deleteSource")
                alert.addButton(withTitle: L10n.t("native.file.cancel"))
                alert.addButton(withTitle: L10n.t("native.file.moveToOther")).hasDestructiveAction = true
                let original = other.currentLocation
                let source = state.currentLocation
                alert.beginSheetModal(for: window) { [weak self] response in
                    guard response == .alertSecondButtonReturn, other.currentLocation == original,
                          state.currentLocation == source else { return }
                    self?.submit(request, selectIn: other)
                }
            } else { submit(request, selectIn: other) }
        case .paste, .moveHere: pasteSelection(move: command == .moveHere)
        case .fromClipboard: createFromClipboard()
        }
    }

    func submit(_ request: FileRequest, selectIn state: PaneState? = nil, moveRevision: Int? = nil) {
        let location = state?.currentLocation
        taskCenter.submit { [weak self, core] in
            defer { self?.refreshVisible() }
            do {
                guard let self, !self.isClosed else { return }
                let result: FileResult
                let transfer = request.operation == .copy || request.operation == .move
                let duplicate = request.operation == .copy && request.deviceID == request.targetDeviceID &&
                    request.paths.allSatisfy { ($0 as NSString).deletingLastPathComponent == request.destination }
                if transfer && !duplicate && request.conflict == .rename &&
                    request.deviceID == "local" && request.targetDeviceID == "local" {
                    let local = FileRequest(request.operation, paths: request.paths, destination: request.destination,
                                            conflict: .skip)
                    if moveRevision != nil, let live = core as? LiveFilemanCore {
                        result = try await live.perform(local, returningPartialMoves: true)
                    } else {
                        result = try await core.perform(local)
                    }
                } else if transfer, !duplicate, request.conflict == .rename, let live = core as? LiveFilemanCore,
                          request.deviceID != "local" || request.targetDeviceID != "local" {
                    let review = try await live.reviewTransfer(request)
                    let strategy = try await self.chooseConflictStrategy(review, targetID: request.targetDeviceID)
                    result = try await review.commit(strategy, returningPartialMoves: moveRevision != nil)
                } else {
                    result = try await core.perform(request)
                }
                if let moveRevision, request.operation == .move {
                    let moved = Set(result.task.progress.items.filter { $0.status == "completed" }.map(\.sourcePath))
                    let remaining = result.destinations.count == request.paths.count
                        ? [] : request.paths.filter { !moved.contains($0) }
                    if remaining.count < request.paths.count {
                        self.clipboard.finishMove(moveRevision, remaining: remaining)
                    }
                }
                if [.move, .rename, .batchRename, .restore, .delete, .recycle].contains(request.operation) {
                    NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
                }
                guard result.task.status == .completed, let state, state.currentLocation == location else { return }
                let arrived = transfer ? result.destinations.filter {
                    ($0 as NSString).deletingLastPathComponent == state.path && state.deviceId == request.targetDeviceID
                } : result.destinations
                if !arrived.isEmpty { state.selectAfterRefresh(arrived) }
            } catch CoreError.cancelled {
                return
            } catch { self?.showFailure(error) }
        }
    }

    func refreshVisible() {
        guard !showingTool else { return }
        let tab = activeTab
        for state in tab.rightPaneVisible ? [tab.left, tab.right] : [tab.left] {
            loadState(state, clearEntries: false, resetScroll: false)
        }
    }

    @objc func refreshMetadata() {
        guard let metadata = core.metadata else { return }
        Task { [weak self] in
            guard let workspace = try? await metadata.workspace(), let self, !self.isClosed else { return }
            let previous = self.bootstrap.devices
            self.bootstrap = workspace
            for tab in self.tabs {
                for state in [tab.left, tab.right] where state.deviceId != "local" {
                    let current = workspace.devices.first { $0.id == state.deviceId }
                    if let current, let old = previous.first(where: { $0.id == current.id }),
                       old.config != current.config || old.rootPath != current.rootPath {
                        state.cancelSearch()
                        state.loadGeneration += 1
                        state.isLoading = false
                        state.query = ""
                        state.path = current.rootPath
                        state.segments = []
                        state.replaceEntries([], reset: true)
                        state.totalCount = 0
                        state.didInitialLoad = false
                    }
                    state.deviceType = current?.deviceType ?? state.deviceType
                    state.deviceName = current?.name ?? state.deviceName
                    state.capabilities = current?.capabilities ?? DeviceCapabilities()
                    if current?.status != .connected {
                        state.cancelSearch()
                        state.loadGeneration += 1
                        state.isLoading = false
                        state.loadError = current?.pairingStatus == .unpaired ?
                            .pairing(deviceName: state.deviceName) : .offline(deviceName: state.deviceName)
                        state.replaceEntries([], reset: true)
                        state.totalCount = 0
                        state.didInitialLoad = false
                    }
                }
            }
            self.onSidebarRefresh?(workspace.sections)
            self.refreshVisible()
        }
    }

    @objc func observeVisibleDirectories() {
        guard !isClosed, !showingTool, let metadata = core.metadata,
              (UserDefaults.standard.object(forKey: SettingsKeys.autoRefresh) as? Bool) ?? true else {
            remoteRefresh?.cancel()
            remoteRefresh = nil
            directoryObservers.removeAll()
            return
        }
        let tab = activeTab
        let visible = tab.rightPaneVisible ? [tab.left, tab.right] : [tab.left]
        let connected = Set(bootstrap.devices.filter { $0.status == .connected }.map(\.id))
        if !visible.contains(where: { $0.deviceType != .local && connected.contains($0.deviceId) }) {
            remoteRefresh?.cancel()
            remoteRefresh = nil
        } else if remoteRefresh == nil {
            remoteRefresh = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { break }
                    guard let self else { break }
                    guard NSApp.isActive, self.view.window?.isVisible == true, !self.hasOverlay,
                          self.view.window?.attachedSheet == nil else { continue }
                    self.refreshRemotePanes()
                }
            }
        }
        var paths = Set(visible.filter { $0.deviceType == .local && $0.loadError == nil && !$0.segments.contains(where: \.isArchiveRoot) }.map(\.path))
        for pane in visible {
            if let git = pane.git {
                paths.insert(git.root)
                paths.insert(git.metadataPath)
            }
        }
        directoryObservers = directoryObservers.filter { paths.contains($0.key) }
        for path in paths where directoryObservers[path] == nil {
            directoryObservers[path] = metadata.observe(deviceID: "local", path: path) { [weak self] in
                self?.queueRefresh(path)
            }
        }
    }

    func refreshRemotePanes() {
        let tab = activeTab
        for state in tab.rightPaneVisible ? [tab.left, tab.right] : [tab.left] {
            guard state.deviceType != .local, !state.isCollection, !state.isLoading, state.loadError == nil,
                  pane(for: state)?.isRenaming != true else { continue }
            loadState(state, clearEntries: false, resetScroll: false, backgroundRefresh: true)
        }
    }

    private func queueRefresh(_ path: String) {
        guard !isClosed, refreshTasks[path] == nil else { return }
        refreshTasks[path] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self else { return }
            self.refreshTasks[path] = nil
            guard self.directoryObservers[path] != nil else { return }
            let tab = self.activeTab
            for state in tab.rightPaneVisible ? [tab.left, tab.right] : [tab.left] where state.deviceType == .local {
                guard state.path == path else {
                    if let git = state.git, path == git.root || path == git.metadataPath || path.hasPrefix(git.root + "/") {
                        self.refreshGit(state, invalidate: true)
                    }
                    continue
                }
                if state.isLoading || self.pane(for: state)?.isRenaming == true {
                    self.queueRefresh(path)
                    continue
                }
                self.loadState(state, clearEntries: false, resetScroll: false, backgroundRefresh: true)
            }
        }
    }

    func showFailure(_ error: Error) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("native.file.failed")
        switch error as? CoreError {
        case .io(let message), .protocolError(let message), .permissionDenied(let message): alert.informativeText = message
        case .notFound(let path): alert.informativeText = path
        case .deviceOffline: alert.informativeText = L10n.t("native.devices.offline")
        case .pairingRequired(let id):
            let ios = bootstrap.devices.contains { $0.deviceType == .ios && ($0.id == id || $0.config?.host == id) }
            alert.informativeText = L10n.t(ios ? "native.devices.iosHint" : "native.devices.adbHint")
        case .readOnlyPath(let path): alert.informativeText = L10n.t("native.devices.readOnly") + " " + path
        default: alert.informativeText = error.localizedDescription
        }
        alert.beginSheetModal(for: window)
    }

    private func ask(_ command: FileCommand, value: String, completion: @escaping (String) -> Void) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = L10n.t("native.file." + command.rawValue)
        let input = NSTextField(string: value)
        input.frame = NSRect(x: 0, y: 0, width: 340, height: 25)
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.addButton(withTitle: L10n.t("native.file.confirm"))
        alert.addButton(withTitle: L10n.t("native.file.cancel"))
        alert.beginSheetModal(for: window) { result in
            if result == .alertFirstButtonReturn && !input.stringValue.isEmpty { completion(input.stringValue) }
        }
        input.selectText(nil)
    }

    func openTerminal(at path: String) {
        let system = NSWorkspace.shared
        guard let app = system.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            showFailure(CoreError.io("Terminal.app"))
            return
        }
        system.open([URL(fileURLWithPath: path, isDirectory: true)], withApplicationAt: app, configuration: .init()) {
            [weak self] _, error in
            if let error { Task { @MainActor in self?.showFailure(error) } }
        }
    }

    func showInfo(_ entry: FileEntry, device: String = "local") {
        let key = device == "local" ? entry.path : device + ":" + entry.path
        if let existing = infoWindows[key] {
            existing.showWindow(nil)
            return
        }
        let type = device == "local" ? DeviceType.local : bootstrap.devices.first { $0.id == device }?.deviceType
        let request = type.flatMap { mediaThumbnails.request(entry, device: device, type: $0) }
        let info = FileInfoWindow(entry: entry, device: device, core: core as? LiveFilemanCore, thumbnail: request)
        info.onClose = { [weak self] in self?.infoWindows[key] = nil }
        infoWindows[key] = info
        info.showWindow(nil)
    }

    func canShowDeviceLog(_ id: String) -> Bool {
        !isClosed && !hasOverlay && !showingTool && !launchConfig.useMock && bootstrap.devices.contains {
            $0.id == id && $0.status == .connected && [.android, .ohos].contains($0.deviceType)
        }
    }

    func showDeviceLog(_ id: String) {
        guard canShowDeviceLog(id), let device = bootstrap.devices.first(where: { $0.id == id }) else { return }
        let viewer = NativeQuickLook(entries: [], index: 0)
        viewer.deviceLog = id
        viewer.library = logLibrary
        viewer.clipboard = clipboard
        viewer.onDismiss = { [weak self] in self?.closeOverlay() }
        presentOverlay(viewer, title: L10n.t("native.file.deviceLog"), subtitle: device.name)
        viewer.start()
    }

    func preview(asText: Bool = false, asHex: Bool = false, quick: Bool = false) {
        let needsCache = activeState.isArchive || activeState.deviceType != .local
        guard let selected = activeState.primarySelection, let index = activeState.primaryRow else { return }
        if !quick {
            if selected.canBrowseArchive && !asText && !asHex {
                accessArchive(selected, in: activeState, extract: false, tree: true)
                return
            }
            openFilePreview(selected, device: activeState.deviceId, packages: activeState.packagePreviews,
                            text: asText, hex: asHex)
            return
        }
        let entries = activeState.entries
        let viewer = NativeQuickLook(entries: entries, index: index)
        viewer.quickCore = core
        viewer.onFullPreview = { [weak self, weak state = activeState] entry in
            guard let self, let state, self.activeState === state,
                  let row = state.entries.indexes(matching: [entry.path]).first else { return }
            self.closeOverlay()
            self.pane(for: state)?.selectEntry(at: row)
            let kind = FileKindRegistry.resolve(entry.name)?.kind
            if kind == "audio" || kind == "video" || (kind == "image" && state.deviceType == .local && !state.isArchive) {
                self.open(entry: entry)
            } else {
                self.preview()
            }
        }
        viewer.previewDevice = activeState.deviceId
        viewer.inArchive = activeState.isArchive
        if needsCache { viewer.previewCore = core }
        viewer.onDismiss = { [weak self] in self?.closeOverlay() }
        viewer.onChange = { [weak self] index in
            guard let self else { return }
            self.updateOverlayTitle(entries[index].name)
            let current = self.activeState.entries
            let path = entries[index].path
            if current.indices.contains(index), current[index].path == path {
                self.pane(for: self.activeState)?.selectEntry(at: index)
            } else if let selection = current.indexes(matching: [path]).first {
                self.pane(for: self.activeState)?.selectEntry(at: selection)
            }
        }
        let origin = pane(for: activeState)?.previewOrigin(in: view)
        presentOverlay(viewer, title: selected.name, subtitle: activeState.path)
        viewer.start()
        if let origin, BrowserMotion.enabled {
            let preview = viewer.view
            preview.wantsLayer = true
            preview.superview?.layoutSubtreeIfNeeded()
            let point = preview.convert(origin, from: view)
            let dx = point.x - preview.bounds.midX
            let dy = (point.y - preview.bounds.midY) * (preview.isFlipped ? -1 : 1)
            BrowserMotion.animate(preview, property: "transform.translation.x", from: dx * 0.12, to: 0, duration: 0.2)
            BrowserMotion.animate(preview, property: "transform.translation.y", from: dy * 0.12, to: 0, duration: 0.2)
            BrowserMotion.animate(preview, property: "transform.scale", from: 0.88, to: 1, duration: 0.2)
            BrowserMotion.animate(preview, property: "opacity", from: 0.1, to: 1, duration: 0.14)
        }
    }

    func openFilePreview(_ entry: FileEntry, device: String, packages: [String: PackagePreview] = [:],
                         text: Bool = false, hex: Bool = false, hit: ContentHit? = nil) {
        let key = ToolFile(deviceID: device, path: entry.path)
        for (index, tab) in tabs.enumerated() {
            guard let session = tab.tool as? FilePreviewTab, session.root == key else { continue }
            if tab !== activeTab { tab.originID = activeTab.id }
            activateTab(index: index)
            session.changeMode(text: text, hex: hex, hit: hit)
            return
        }
        openTool(FilePreviewTab(entry: entry, file: key, packages: packages, text: text, hex: hex, hit: hit))
    }
}

@MainActor
private final class FilePreviewTab: WorkspaceTool {
    let root: ToolFile
    let title: String
    // An archive opened from a device may outlive the pane that acquired its cache lease.
    private let packages: [String: PackagePreview]
    private let viewer: NativeQuickLook
    private weak var workspace: WorkspaceViewController?

    init(entry: FileEntry, file: ToolFile, packages: [String: PackagePreview], text: Bool, hex: Bool, hit: ContentHit?) {
        root = file
        title = entry.name
        self.packages = packages
        viewer = NativeQuickLook(entries: DirectoryRows([entry]), index: 0)
        viewer.isPreviewTab = true
        viewer.forceText = text
        viewer.forceHex = hex
        viewer.initialHit = hit
        viewer.previewDevice = file.deviceID
        viewer.inArchive = file.path.contains("::")
    }

    func controller(in workspace: WorkspaceViewController) -> NSViewController {
        self.workspace = workspace
        viewer.library = workspace.logLibrary
        viewer.clipboard = workspace.clipboard
        viewer.inspectionCore = workspace.core as? LiveFilemanCore
        if root.deviceID != "local" || viewer.inArchive { viewer.previewCore = workspace.core }
        viewer.canSaveEntry = { [weak workspace, root] path in
            guard let workspace, let caps = workspace.bootstrap.devices.first(where: { $0.id == root.deviceID })?.capabilities,
                  caps.canWrite && caps.canRename else { return false }
            return workspace.canWrite(to: root.deviceID, path: path)
        }
        viewer.onDismiss = { [weak self] in
            guard let self, let workspace = self.workspace, workspace.activeTab.tool === self else { return }
            workspace.closeActiveTab()
        }
        viewer.onError = { [weak viewer = self.viewer] error in viewer?.showPreviewError(error) }
        viewer.onArchive = { [weak self] entry in self?.openDetected(entry, media: false) }
        viewer.onMedia = { [weak self] entry in self?.openDetected(entry, media: true) }
        return viewer
    }

    private func openDetected(_ entry: FileEntry, media: Bool) {
        guard let workspace, workspace.activeTab.tool === self,
              let origin = workspace.activeTab.originID,
              let browser = workspace.tabs.first(where: { $0.id == origin }),
              browser.tool == nil, browser.activeState.deviceId == root.deviceID,
              browser.activeState.entries.contains(where: { $0.path == entry.path }) else {
            viewer.showSystemPreview(entry)
            return
        }
        workspace.closeActiveTab()
        if let i = workspace.tabs.firstIndex(where: { $0 === browser }) { workspace.activateTab(index: i) }
        if media { workspace.openMedia(deviceId: root.deviceID, path: entry.path, title: entry.name) }
        else { workspace.accessArchive(entry, in: browser.activeState, extract: false, tree: true) }
    }

    func changeMode(text: Bool, hex: Bool, hit: ContentHit?) {
        guard text || hex || hit != nil else { return }
        viewer.changeMode(text: text, hex: hex, hit: hit)
    }

    func close() {
        workspace = nil
        viewer.dispose()
    }
}

@MainActor
private final class NativeQuickLook: NSViewController, OverlayLifecycle {
    private let entries: DirectoryRows
    private var index: Int
    private var previewView: QLPreviewView!
    var quickCore: FilemanCoreClient?
    private var quick: Bool { quickCore != nil }
    var isPreviewTab = false
    var initialHit: ContentHit?
    private var didStart = false
    private var disposed = false
    var onFullPreview: ((FileEntry) -> Void)?
    private var quickHeader: NSHostingView<QuickLookHeader>?
    private var fallback: NSView?
    private var fetching: Task<Void, Never>?
    private var keyMonitor: Any?
    var onDismiss: (() -> Void)?
    var onChange: ((Int) -> Void)?
    var onError: ((Error) -> Void)?
    var previewCore: FilemanCoreClient?
    var previewDevice = "local"
    var onArchive: ((FileEntry) -> Void)?
    var onMedia: ((FileEntry) -> Void)?
    private var sniffing: Task<Void, Never>?
    private var imagePane: NSImageView?
    var inspectionCore: LiveFilemanCore?
    var inArchive = false
    private var document: DocumentPreview?
    private var hex: HexPreview?
    var forceText = false
    var forceHex = false
    var deviceLog: String?
    var library: LogLibrary?
    var clipboard: SystemPasteboardService?
    private var sourcePane: NSView?
    private var logs: LogPane?
    private var structured: StructuredPane?
    var canSaveEntry: ((String) -> Bool)?
    private var allowOriginalSave: Bool {
        entries.indices.contains(index) && canSaveEntry?(entries[index].path) == true
    }
    private var handle: PreviewFileHandle?
    private var generation = 0

    init(entries: DirectoryRows, index: Int) {
        self.entries = entries
        self.index = index
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView()
        let preview = QLPreviewView(frame: .zero, style: .normal)!
        preview.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(preview)
        self.previewView = preview
        if quick {
            let header = NSHostingView(rootView: makeHeader())
            header.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(header)
            quickHeader = header
            NSLayoutConstraint.activate([
                header.topAnchor.constraint(equalTo: root.topAnchor),
                header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                preview.topAnchor.constraint(equalTo: header.bottomAnchor),
                preview.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                preview.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                preview.bottomAnchor.constraint(equalTo: root.bottomAnchor)
            ])
            view = root
            return
        }
        preview.pinEdges(to: root)
        let close = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L10n.t("native.menu.closePreview"))!,
                             target: self, action: #selector(dismissPreview))
        close.bezelStyle = .circular
        close.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(close)
        NSLayoutConstraint.activate([close.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
                                     close.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12)])
        view = root
    }

    @objc private func dismissPreview() { onDismiss?() }
    override func viewDidAppear() {
        super.viewDidAppear()
        if isPreviewTab { start() }
    }

    func changeMode(text: Bool, hex: Bool, hit: ContentHit?) {
        guard text != forceText || hex != forceHex || hit != initialHit else { return }
        forceText = text
        forceHex = hex
        initialHit = hit
        if didStart && !disposed { updateItem() }
    }

    func showPreviewError(_ error: Error) {
        guard !disposed, entries.indices.contains(index) else { return }
        showFallback(entries[index], error: error.localizedDescription)
    }

    func showSystemPreview(_ entry: FileEntry) {
        if let handle { previewView.previewItem = handle.localPath as NSURL }
        else if previewCore == nil { previewView.previewItem = URL(fileURLWithPath: entry.path) as NSURL }
        else { showFallback(entry) }
    }

    func start() {
        guard !disposed, !didStart else { return }
        didStart = true
        updateItem()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.view.window, event.window === window else { return event }
            if event.window?.attachedSheet != nil { return event }
            if self.quick {
                let plain = event.modifierFlags.intersection([.command, .shift, .control, .option]).isEmpty
                switch event.keyCode {
                case 53: self.dismissPreview()
                case 49 where plain: self.dismissPreview()
                case 125: self.step(1)
                case 126: self.step(-1)
                case 124 where self.fallback != nil: self.step(1)
                case 123 where self.fallback != nil: self.step(-1)
                default: return event
                }
                return nil
            }
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
               event.charactersIgnoringModifiers == "e",
               self.logs != nil || self.structured != nil || self.document != nil || self.sourcePane != nil,
               let edit = self.editOriginal {
                edit()
                return nil
            }
            if SourceEditor.containsFocus(event.window?.firstResponder) { return event }
            if event.keyCode == 3, event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
               self.sourcePane != nil || self.structured?.model.showSource == true,
               SourceEditor.find(in: self.view) { return nil }
            if self.document != nil || self.hex != nil {
                if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                   event.charactersIgnoringModifiers == "f" {
                    self.document?.focusSearch()
                    self.hex?.focusSearch()
                    return nil
                }
                if self.hex?.shortcut(event) == true { return nil }
                if event.window?.firstResponder is NSTextView, event.keyCode != 53 { return event }
                if self.hex != nil && [125,126].contains(event.keyCode) { return event }
            }
            if let logs = self.logs {
                if event.window?.attachedSheet != nil || logs.model.editor || logs.model.levels { return event }
                if event.window?.firstResponder is NSTextView, event.keyCode != 53 { return event }
                if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                   event.charactersIgnoringModifiers == "c", !logs.model.selected.isEmpty {
                    logs.model.output(selection: true)
                    return nil
                }
                if event.window?.firstResponder is NSTableView, [125, 126].contains(event.keyCode) { return event }
            }
            if self.isPreviewTab && event.keyCode != 53 { return event }
            if self.structured?.model.draft != nil { return event }
            if self.hex != nil || self.structured != nil, event.window?.firstResponder is NSTextView, event.keyCode != 53 { return event }
            switch event.keyCode {
            case 53: self.dismissPreview()
            case 49 where event.modifierFlags.intersection([.command, .shift, .control, .option]).isEmpty:
                self.dismissPreview()
            case 125, 126:
                guard !self.entries.isEmpty else { return event }
                self.step(event.keyCode == 125 ? 1 : -1)
            default: return event
            }
            return nil
        }
    }
    private func showHex(_ live: LiveFilemanCore, file: ToolFile, size: UInt64) {
        let pane = HexPreview(core: live, file: file, size: size, writable: allowOriginalSave && !inArchive)
        hex = pane
        previewView.isHidden = true
        pane.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pane, positioned: .above, relativeTo: previewView)
        pane.pinEdges(to: previewView)
        view.window?.makeFirstResponder(pane)
    }

    private func showText(_ url: URL, size reportedSize: UInt64) {
        // A search match can be opened before its context reader has obtained the file size.
        let size: UInt64
        if reportedSize == 0, initialHit != nil, let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            size = UInt64(max(0, bytes))
        } else { size = reportedSize }
        let current = generation
        let entry = entries[index]
        let analyze = { [weak self] in
            guard let self, self.generation == current, self.logs == nil else { return }
            self.sourcePane?.removeFromSuperview()
            self.sourcePane = nil
            self.showLog(LogModel(url: url, size: size, library: self.library ?? .shared,
                                  clipboard: self.clipboard ?? .shared, line: self.initialHit?.line))
        }
        if size > 10 * 1024 * 1024 || (initialHit == nil && (forceText ||
            ["log", "logcat", "ips"].contains(entry.fileExtension?.lowercased() ?? ""))) {
            analyze()
            return
        }
        let pane = NSHostingView(rootView: TextSourcePreview(file: url, original: previewCore == nil, name: entry.name, edit: editOriginal,
            analyze: analyze, close: { [weak self] in self?.dismissPreview() }, hit: initialHit))
        sourcePane = pane
        previewView.isHidden = true
        pane.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pane, positioned: .above, relativeTo: previewView)
        pane.pinEdges(to: previewView)
    }

    private var editOriginal: (() -> Void)? {
        guard allowOriginalSave, !inArchive, entries.indices.contains(index) else { return nil }
        let entry = entries[index]
        guard entry.kind == .file, entry.size <= 10 * 1024 * 1024,
              (entry.path as NSString).pathExtension.lowercased() != "pdf" else { return nil }
        let file = ToolFile(deviceID: previewDevice, path: entry.path)
        return { [weak self] in
            guard let self, let window = self.view.window, self.structured?.model.draft == nil,
                  self.structured?.model.saving != true else { return }
            SourceEditor.present(file, in: window, hit: self.initialHit) { [weak self] in self?.updateItem() }
        }
    }

    private func showLog(_ model: LogModel) {
        model.editOriginal = editOriginal
        let pane = LogPane(model: model)
        logs = pane
        previewView.isHidden = true
        pane.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pane, positioned: .above, relativeTo: previewView)
        pane.pinEdges(to: previewView)
    }

    private func showDocument(_ url: URL, ext: String) {
        let pane = DocumentPreview(url: url, ext: ext, editOriginal: editOriginal)
        pane.closePreview = onDismiss
        document = pane
        previewView.isHidden = true
        pane.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pane, positioned: .above, relativeTo: previewView)
        pane.pinEdges(to: previewView)
    }

    private func showStructured(_ url: URL, name: String, writable: Bool) {
        let pane = StructuredPane(url: url, name: name, writable: writable)
        pane.model.editOriginal = editOriginal
        pane.model.closePreview = onDismiss
        structured = pane
        previewView.isHidden = true
        pane.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pane, positioned: .above, relativeTo: previewView)
        pane.pinEdges(to: previewView)
    }

    private func step(_ delta: Int) {
        let next = index + delta
        guard entries.indices.contains(next) else { return }
        index = next
        onChange?(index)
        updateItem()
    }

    private func makeHeader() -> QuickLookHeader {
        QuickLookHeader(entry: entries[index], index: index, total: entries.count,
                        step: { [weak self] in self?.step($0) },
                        full: { [weak self] in self?.openCurrent() },
                        close: { [weak self] in self?.dismissPreview() })
    }

    private func openCurrent() {
        guard entries.indices.contains(index), entries[index].kind == .file else { return }
        onFullPreview?(entries[index])
    }

    private func showFallback(_ entry: FileEntry, error: String? = nil) {
        var folder: QuickLookFolderSize?
        if entry.kind == .dir, let quickCore, error == nil {
            let size = QuickLookFolderSize()
            folder = size
            let root = ToolFile(deviceID: previewDevice, path: entry.path)
            fetching = Task { [inArchive] in
                await size.measure(root, core: quickCore, inArchive: inArchive)
            }
        }
        let pane = NSHostingView(rootView: QuickLookFallback(entry: entry, error: error, folder: folder,
            local: previewDevice == "local" && !inArchive, system: { [weak self] in
                guard let self else { return }
                self.fetching?.cancel()
                self.fetching = nil
                self.fallback?.removeFromSuperview()
                self.fallback = nil
                self.previewView.isHidden = false
                self.previewView.previewItem = URL(fileURLWithPath: entry.path) as NSURL
            }))
        pane.translatesAutoresizingMaskIntoConstraints = false
        fallback = pane
        previewView.isHidden = true
        view.addSubview(pane, positioned: .above, relativeTo: previewView)
        pane.pinEdges(to: previewView)
    }

    private func showQuickItem(_ entry: FileEntry) {
        quickHeader?.rootView = makeHeader()
        guard entry.kind == .file, let kind = FileKindRegistry.resolve(entry.name)?.kind,
              ["image", "text", "video"].contains(kind) else {
            showFallback(entry)
            return
        }
        let current = generation
        fetching = Task { [weak self, core = previewCore, device = previewDevice] in
            do {
                let url: URL
                if let core {
                    let resolved = try await core.resolvePreviewFile(deviceId: device, path: entry.path)
                    guard !Task.isCancelled, self?.generation == current else {
                        await core.releasePreviewFile(resolved)
                        return
                    }
                    self?.handle = resolved
                    url = resolved.localPath
                } else {
                    url = URL(fileURLWithPath: entry.path)
                }
                guard let self, !Task.isCancelled, self.generation == current else { return }
                if kind == "text", entry.size <= 10 * 1024 * 1024 {
                    let reader = SourceReader(name: entry.name, input: .file(url, original: core == nil),
                                              close: { [weak self] in self?.dismissPreview() }) {
                        ProgressView().task { @MainActor [weak self] in
                            guard let self, self.generation == current else { return }
                            self.sourcePane?.removeFromSuperview()
                            self.sourcePane = nil
                            self.previewView.isHidden = false
                            self.previewView.previewItem = url as NSURL
                        }
                    }
                    let pane = NSHostingView(rootView: reader)
                    self.sourcePane = pane
                    self.previewView.isHidden = true
                    pane.translatesAutoresizingMaskIntoConstraints = false
                    self.view.addSubview(pane, positioned: .above, relativeTo: self.previewView)
                    pane.pinEdges(to: self.previewView)
                } else {
                    self.previewView.previewItem = url as NSURL
                }
            } catch {
                if !Task.isCancelled, self?.generation == current { self?.showFallback(entry, error: error.localizedDescription) }
            }
        }
    }

    private func updateItem() {
        guard !disposed else { return }
        releaseItem()
        if let deviceLog {
            showLog(LogModel(deviceID: deviceLog, library: library ?? .shared, clipboard: clipboard ?? .shared))
            return
        }
        let entry = entries[index]
        if quick { showQuickItem(entry); return }
        let path = entry.path
        let ext = (entry.fileExtension ?? (path as NSString).pathExtension).lowercased()
        if entry.kind == .file && !forceHex && !forceText && initialHit == nil {
            if entry.canBrowseArchive, onArchive != nil {
                onArchive?(entry)
                return
            }
            if FileKindRegistry.resolve(entry.name) == nil, let live = inspectionCore {
                sniff(entry, live: live)
                return
            }
        }
        let rich = initialHit == nil && !forceHex && !forceText && entry.kind == .file && (ext == "pdf" || (DocumentPreview.markdown.contains(ext) && entry.size <= 4_194_304))
        if rich && previewCore == nil {
            showDocument(URL(fileURLWithPath: path), ext: ext)
            return
        }
        let structuredFile = initialHit == nil && !forceHex && !forceText && StructuredModel.accepts(entry) && inspectionCore != nil
        let text = !forceHex && entry.kind == .file && (initialHit != nil || forceText || (!structuredFile && LogModel.accepts(entry)))
        let binary = (forceHex && entry.kind == .file) || (!text && (HexWindowStore.accepts(entry) || FileKindRegistry.resolve(entry.name)?.kind == "hex"))
        if text && previewCore == nil {
            showText(URL(fileURLWithPath: path), size: entry.size)
            return
        }
        if structuredFile && previewCore == nil {
            showStructured(URL(fileURLWithPath: path), name: entry.name, writable: allowOriginalSave)
            return
        }
        if binary, !inArchive, let live = inspectionCore {
            showHex(live, file: .init(deviceID: previewDevice, path: path), size: entry.size)
            return
        }
        guard let core = previewCore else {
            previewView.previewItem = URL(fileURLWithPath: path) as NSURL
            return
        }
        let current = generation
        let device = previewDevice
        Task { [weak self] in
            do {
                let resolved = try await core.resolvePreviewFile(deviceId: device, path: path)
                guard let self, self.generation == current else {
                    await core.releasePreviewFile(resolved)
                    return
                }
                self.handle = resolved
                if rich {
                    self.showDocument(resolved.localPath, ext: ext)
                } else if binary, let live = self.inspectionCore {
                    self.showHex(live, file: .init(path: resolved.localPath.path), size: entry.size)
                } else if text {
                    self.showText(resolved.localPath, size: entry.size)
                } else if structuredFile {
                    self.showStructured(resolved.localPath, name: entry.name, writable: false)
                } else {
                    self.previewView.previewItem = resolved.localPath as NSURL
                }
            } catch {
                if self?.generation == current { self?.onError?(error) }
            }
        }
    }

    private func sniff(_ entry: FileEntry, live: LiveFilemanCore) {
        let current = generation
        let source = ToolFile(deviceID: previewDevice, path: entry.path)
        let useCache = inArchive
        let core = previewCore
        sniffing = Task { [weak self] in
            do {
                var url = URL(fileURLWithPath: source.path)
                if useCache, let core {
                    let handle = try await core.resolvePreviewFile(deviceId: source.deviceID, path: source.path)
                    guard self?.generation == current else { await core.releasePreviewFile(handle); return }
                    self?.handle = handle
                    url = handle.localPath
                }
                let file = useCache ? ToolFile(path: url.path) : source
                var bytes = Data()
                if entry.size > 0 {
                    let run = try live.beginTool()
                    bytes = try await run.readChunk(file: file, size: entry.size, offset: 0,
                                                     length: UInt32(min(8192, entry.size))).data
                }
                guard self?.generation == current else { return }
                let kind = PreviewSignature.detect(bytes)
                switch kind {
                case .archive: self?.onArchive?(entry); return
                case .media: self?.onMedia?(entry); return
                case .binary:
                    self?.showHex(live, file: file, size: entry.size)
                    return
                default: break
                }
                if let core, !useCache {
                    let handle = try await core.resolvePreviewFile(deviceId: source.deviceID, path: source.path)
                    guard self?.generation == current else { await core.releasePreviewFile(handle); return }
                    self?.handle = handle
                    url = handle.localPath
                }
                guard let self else { return }
                switch kind {
                case .text: self.showText(url, size: entry.size)
                case .pdf: self.showDocument(url, ext: "pdf")
                case .image:
                    guard let image = NSImage(contentsOf: url) else { self.previewView.previewItem = url as NSURL; return }
                    let pane = NSImageView(image: image)
                    pane.imageScaling = .scaleProportionallyUpOrDown
                    pane.translatesAutoresizingMaskIntoConstraints = false
                    self.previewView.isHidden = true
                    self.view.addSubview(pane, positioned: .above, relativeTo: self.previewView)
                    pane.pinEdges(to: self.view)
                    self.imagePane = pane
                default: break
                }
            } catch {
                if self?.generation == current { self?.onError?(error) }
            }
        }
    }

    private func releaseItem() {
        fetching?.cancel()
        fetching = nil
        fallback?.removeFromSuperview()
        fallback = nil
        sniffing?.cancel()
        sniffing = nil
        imagePane?.removeFromSuperview()
        imagePane = nil
        generation += 1
        document?.close()
        document?.removeFromSuperview()
        document = nil
        sourcePane?.removeFromSuperview()
        sourcePane = nil
        logs?.model.close()
        logs?.removeFromSuperview()
        logs = nil
        structured?.model.close()
        structured?.removeFromSuperview()
        structured = nil
        hex?.close()
        hex?.removeFromSuperview()
        hex = nil
        previewView.isHidden = false
        previewView.previewItem = nil
        if let core = previewCore, let handle {
            self.handle = nil
            Task { await core.releasePreviewFile(handle) }
        }
    }

    func overlayWillClose() {
        if !isPreviewTab { dispose() }
    }

    func dispose() {
        guard !disposed else { return }
        disposed = true
        guard isViewLoaded else { return }
        releaseItem()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        previewView.close()
    }
    override func viewWillDisappear() {
        super.viewWillDisappear()
        if keyMonitor != nil { overlayWillClose() }
    }
}
