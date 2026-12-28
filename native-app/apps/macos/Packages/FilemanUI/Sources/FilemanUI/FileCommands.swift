import AppKit
import FilemanCoreFFI
import FilemanHost
import QuickLookUI

public enum FileCommand: String, CaseIterable {
    case editText, openFolderTab, openSplitTab, openDefault, forceHex, invert, alias, pinFolder, pictures, recursivePictures, archiveTree
    case open, preview, inlinePreview, iconsSmall, iconsMedium, iconsLarge, iconsHuge, analyzeText, deviceLog, deviceScreenshot, terminal, revealFolder, copyFolder, reveal, info, newFolder, newFile, rename, batchRename, duplicate, copy, cut, fromClipboard, paste, moveHere
    case copyToOther, moveToOther, trash, delete, refresh, hidden, goTo, copyPath
    case copyURI, copyName, copyRelative, favorite, symlink, permissions, compress, extract, browseAPK, installAPK, installHAP, editImage, convertImage, convertVideo, checksum, compareChecksum, findDuplicates, searchNames, searchContent, analyzeSpace, compare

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
        guard !launchConfig.useMock, !hasOverlay else { return false }
        let state = activeState
        let caps = state.capabilities
        let count = state.selectedRows.count
        let other = state.side == .left ? activeTab.right : activeTab.left
        let writable = caps.canWrite && state.loadError == nil && !state.isLoading &&
            canWrite(to: state.deviceId, path: state.path)
        if command == .invert { return !state.entries.isEmpty }
        if command == .inlinePreview || command.gridPoints != nil { return true }
        if state.isArchive {
            switch command {
            case .goTo, .hidden, .refresh: return true
            case .open, .copyName, .copyPath: return count > 0
            case .preview, .analyzeText, .forceHex: return state.primarySelection?.kind == .file
            default: return false
            }
        }
        if state.deviceType != .local {
            if state.isLoading || state.loadError != nil { return [.hidden, .refresh, .goTo].contains(command) }
            switch command {
            case .reveal: return false
            case .preview, .analyzeText, .forceHex: return state.primarySelection?.kind == .file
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
                (LogModel.accepts(file) || StructuredModel.accepts(file) || file.size == 0 || file.fileExtension == nil)
        case .invert: return !state.entries.isEmpty
        case .archiveTree:
            return count == 1 && state.deviceType == .local && caps.canArchive &&
                ["zip", "7z", "rar", "apk", "hap"].contains(state.primarySelection?.fileExtension?.lowercased() ?? "")
        case .openDefault: return count == 1 && state.deviceType == .local && state.primarySelection?.kind == .file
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
        case .searchNames:
            return caps.canList && !state.isLoading && state.loadError == nil
        case .searchContent:
            return state.deviceType != .ios && caps.canGrepContent && caps.canList && caps.canRead &&
                !state.isLoading && state.loadError == nil
        case .findDuplicates:
            return state.deviceType != .ios && caps.canRead && caps.canList && !state.isLoading && state.loadError == nil &&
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
                ["zip", "7z", "rar", "apk", "hap"].contains(state.primarySelection?.fileExtension?.lowercased() ?? "")
        case .newFolder: return writable && caps.canMkdir
        case .newFile: return writable
        case .copyPath, .copyName: return count > 0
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
            if command == .moveHere || files.cut {
                return files.device == state.deviceId ? caps.canMove : source.capabilities.canMoveFrom && caps.canMoveTo
            }
            return caps.canCopyTo && source.capabilities.canCopyFrom
        case .copyToOther: return otherReady && count > 0 && caps.canCopyFrom && other.capabilities.canCopyTo
        case .moveToOther: return writable && otherReady && count > 0 &&
            (other.deviceId == state.deviceId ? caps.canMove : caps.canMoveFrom && other.capabilities.canMoveTo)
        case .trash:
            return count > 0 && writable && caps.canRecycle && (state.deviceType == .local ||
                state.selectedPaths.allSatisfy { !$0.split(separator: "/").contains(".fileman-recycle-bin") && canWrite(to: state.deviceId, path: $0) })
        case .delete: return count > 0 && writable && caps.canDelete
        }
    }

    func run(_ command: FileCommand) {
        if command == .rename && canPerform(.batchRename) { run(.batchRename); return }
        guard canPerform(command) else { NSSound.beep(); return }
        let state = activeState
        lazy var paths = state.selectedPaths
        let other = state.side == .left ? activeTab.right : activeTab.left
        let board = clipboard
        switch command {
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
            ask(command, value: state.path) { [weak self] value in
                let path = state.deviceType == .local ? (value as NSString).expandingTildeInPath : value
                guard let self, path.hasPrefix("/") else { NSSound.beep(); return }
                self.navigate(state: state, to: .init(deviceId: state.deviceId, path: state.deviceType == .local ? (path as NSString).standardizingPath : path,
                                                      title: nil, sidebarID: nil), recordHistory: true)
            }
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
            if let path = paths.first { board.open(URL(fileURLWithPath: path)) }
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
        case .copyFolder: board.copyString(state.path)
        case .revealFolder: NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: state.path)])
        case .terminal: openTerminal(at: state.path)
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
        case .preview: preview()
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
        case .copy, .cut: board.putFiles(paths, device: state.deviceId, cut: command == .cut)
        case .compare: beginComparison()
        case .analyzeSpace:
            analyzeSpace(.init(deviceID: state.deviceId, path: state.primarySelection?.path ?? state.path),
                         deviceName: state.deviceName)
        case .searchNames:
            if let live = core as? LiveFilemanCore {
                let path = state.selectedRows.count == 1 && state.primarySelection?.kind == .dir
                    ? state.primarySelection?.path ?? state.path : state.path
                openTool(NameSearch(core: live, root: .init(deviceID: state.deviceId, path: path), hidden: showHidden))
            }
        case .searchContent:
            if let live = core as? LiveFilemanCore {
                let path = state.selectedRows.count == 1 && state.primarySelection?.kind == .dir
                    ? state.primarySelection?.path ?? state.path : state.path
                openTool(ContentSearchModel(core: live, root: .init(deviceID: state.deviceId, path: path),
                                            deviceName: state.deviceName))
            }
        case .findDuplicates:
            if let live = core as? LiveFilemanCore {
                let path = state.primarySelection?.path ?? state.path
                let tool = DuplicateModel(core: live, root: .init(deviceID: state.deviceId, path: path),
                                          deviceName: state.deviceName, taskCenter: taskCenter)
                openTool(tool)
                tool.start()
            }
        case .checksum, .compareChecksum: showChecksums(compare: command == .compareChecksum)
        case .browseAPK:
            if let entry = state.primarySelection { accessArchive(entry, in: state, extract: false) }
        case .installAPK, .installHAP: offerInstallation(state.selectedEntries, in: state, browseIfUnavailable: false)
        case .editImage:
            if let entry = state.primarySelection { openPicture(entry) }
        case .convertImage: showPictureExport(paths.map { URL(fileURLWithPath: $0) })
        case .convertVideo: showVideoConversion(in: state)
        case .compress: compress(paths, in: state)
        case .extract:
            if let entry = state.primarySelection { accessArchive(entry, in: state, extract: true) }
        case .newFile, .newFolder:
            let dir = state.path
            let operation: FileOperationType = command == .newFolder ? .mkdir : .touch
            ask(command, value: L10n.t(command == .newFolder ? "native.file.folderName" : "native.file.fileName")) { [weak self] name in
                self?.submit(.init(operation, deviceID: state.deviceId, destination: dir, name: name), selectIn: state)
            }
        case .batchRename: renameBatch(paths, in: state)
        case .rename:
            guard let entry = state.primarySelection else { return }
            let commit: (String) -> Void = { [weak self] name in
                guard !name.isEmpty, name != entry.name else { return }
                self?.submit(.init(.rename, deviceID: state.deviceId, paths: [entry.path], name: name), selectIn: state)
            }
            if pane(for: state)?.beginRename(entry, commit: commit) != true {
                ask(command, value: entry.name, completion: commit)
            }
        case .trash, .delete:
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
                if [.copy, .move].contains(request.operation), request.conflict == .rename,
                   let live = core as? LiveFilemanCore, self.bootstrap.devices.contains(where: {
                       ($0.id == request.deviceID || $0.id == request.targetDeviceID) &&
                           [.android, .ohos, .ios].contains($0.deviceType)
                   }) {
                    let review = try await live.reviewTransfer(request)
                    let strategy = try await self.chooseConflictStrategy(review, targetID: request.targetDeviceID)
                    result = try await review.commit(strategy)
                } else {
                    result = try await core.perform(request)
                }
                if let moveRevision, result.task.status == .completed, result.destinations.count == request.paths.count {
                    self.clipboard.finishMove(moveRevision)
                }
                if [.move, .rename, .batchRename, .restore, .delete, .recycle].contains(request.operation) {
                    NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
                }
                if let state, state.currentLocation == location, !result.destinations.isEmpty {
                    state.selectAfterRefresh(result.destinations)
                }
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
                        state.path = current.rootPath
                        state.segments = []
                        state.replaceEntries([], reset: true)
                        state.totalCount = 0
                        state.didInitialLoad = false
                    }
                    state.deviceName = current?.name ?? state.deviceName
                    state.capabilities = current?.capabilities ?? DeviceCapabilities()
                    if current?.status != .connected {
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
            guard state.deviceType != .local, !state.isLoading, state.loadError == nil,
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

    private func preview(asText: Bool = false, asHex: Bool = false) {
        let needsCache = activeState.isArchive || activeState.deviceType != .local
        let entries = needsCache ? DirectoryRows(activeState.entries.filter { $0.kind == .file }) : activeState.entries
        guard let selected = activeState.primarySelection,
              let index = needsCache ? entries.firstIndex(where: { $0.path == selected.path }) : activeState.primaryRow
        else { return }
        let viewer = NativeQuickLook(entries: entries, index: index)
        viewer.forceText = asText
        viewer.forceHex = asHex
        viewer.library = logLibrary
        viewer.clipboard = clipboard
        viewer.inspectionCore = core as? LiveFilemanCore
        viewer.previewDevice = activeState.deviceId
        viewer.inArchive = activeState.isArchive
        viewer.allowOriginalSave = !activeState.isArchive && activeState.capabilities.canRename && activeState.capabilities.canWrite &&
            canWrite(to: activeState.deviceId, path: activeState.path)
        if needsCache {
            viewer.previewCore = core
        }
        viewer.onError = { [weak self] error in
            self?.closeOverlay()
            self?.showFailure(error)
        }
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
        presentOverlay(viewer, title: selected.name, subtitle: activeState.path)
        viewer.start()
    }
}

@MainActor
private final class NativeQuickLook: NSViewController, OverlayLifecycle {
    private let entries: DirectoryRows
    private var index: Int
    private var previewView: QLPreviewView!
    private var keyMonitor: Any?
    var onDismiss: (() -> Void)?
    var onChange: ((Int) -> Void)?
    var onError: ((Error) -> Void)?
    var previewCore: FilemanCoreClient?
    var previewDevice = "local"
    var inspectionCore: LiveFilemanCore?
    var inArchive = false
    private var document: DocumentPreview?
    private var hex: HexPreview?
    var forceText = false
    var forceHex = false
    var deviceLog: String?
    var library: LogLibrary?
    var clipboard: SystemPasteboardService?
    private var logs: LogPane?
    private var structured: StructuredPane?
    var allowOriginalSave = false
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
        preview.pinEdges(to: root)
        self.previewView = preview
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
    func start() {
        updateItem()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.view.window else { return event }
            if event.window?.attachedSheet != nil { return event }
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
               event.charactersIgnoringModifiers == "e",
               self.logs != nil || self.structured != nil || self.document != nil,
               let edit = self.editOriginal {
                edit()
                return nil
            }
            if self.document != nil || self.hex != nil {
                if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                   event.charactersIgnoringModifiers == "f" {
                    self.document?.focusSearch()
                    self.hex?.focusSearch()
                    return nil
                }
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
            if self.structured?.model.draft != nil { return event }
            if self.hex != nil || self.structured != nil, event.window?.firstResponder is NSTextView, event.keyCode != 53 { return event }
            switch event.keyCode {
            case 49, 53: self.dismissPreview()
            case 125, 126:
                guard !self.entries.isEmpty else { return event }
                self.index = min(self.entries.count - 1, max(0, self.index + (event.keyCode == 125 ? 1 : -1)))
                self.updateItem()
                self.onChange?(self.index)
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
        pane.pinEdges(to: view)
        view.window?.makeFirstResponder(pane)
    }

    private func showLog(_ url: URL, size: UInt64) {
        showLog(LogModel(url: url, size: size, library: library ?? .shared, clipboard: clipboard ?? .shared))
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
            SourceEditor.present(file, in: window) { [weak self] in self?.updateItem() }
        }
    }

    private func showLog(_ model: LogModel) {
        model.editOriginal = editOriginal
        let pane = LogPane(model: model)
        logs = pane
        previewView.isHidden = true
        pane.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pane, positioned: .above, relativeTo: previewView)
        pane.pinEdges(to: view)
    }

    private func showDocument(_ url: URL, ext: String) {
        let pane = DocumentPreview(url: url, ext: ext, editOriginal: editOriginal)
        document = pane
        previewView.isHidden = true
        pane.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pane, positioned: .above, relativeTo: previewView)
        pane.pinEdges(to: view)
    }

    private func showStructured(_ url: URL, name: String, writable: Bool) {
        let pane = StructuredPane(url: url, name: name, writable: writable)
        pane.model.editOriginal = editOriginal
        structured = pane
        previewView.isHidden = true
        pane.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pane, positioned: .above, relativeTo: previewView)
        pane.pinEdges(to: view)
    }

    private func updateItem() {
        releaseItem()
        if let deviceLog {
            showLog(LogModel(deviceID: deviceLog, library: library ?? .shared, clipboard: clipboard ?? .shared))
            return
        }
        let entry = entries[index]
        let path = entry.path
        let ext = (entry.fileExtension ?? (path as NSString).pathExtension).lowercased()
        let rich = !forceHex && !forceText && entry.kind == .file && (ext == "pdf" || (DocumentPreview.markdown.contains(ext) && entry.size <= 4_194_304))
        if rich && previewCore == nil {
            showDocument(URL(fileURLWithPath: path), ext: ext)
            return
        }
        let structuredFile = !forceHex && !forceText && StructuredModel.accepts(entry) && inspectionCore != nil
        let text = !forceHex && entry.kind == .file && (forceText || (!structuredFile && LogModel.accepts(entry)))
        let binary = (forceHex && entry.kind == .file) || (!text && HexWindowStore.accepts(entry))
        if text && previewCore == nil {
            showLog(URL(fileURLWithPath: path), size: entry.size)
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
                    self.showLog(resolved.localPath, size: entry.size)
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

    private func releaseItem() {
        generation += 1
        document?.close()
        document?.removeFromSuperview()
        document = nil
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
        releaseItem()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        previewView.close()
    }
    override func viewWillDisappear() {
        super.viewWillDisappear()
        if keyMonitor != nil { overlayWillClose() }
    }
}
