import AppKit
import FilemanCoreFFI
import FilemanHost
import FilemanUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let launchConfig = LaunchConfiguration.current
    private var environment: FilemanEnvironment!
    private var bootstrap: WorkspaceBootstrap?
    private var windows: [MainWindowController] = []
    private var mainWindowController: MainWindowController? {
        windows.first { $0.window?.isMainWindow == true } ?? windows.last
    }
    private var settingsWindowController: SettingsWindowController?
    private var isRebuildingForLanguage = false
    private var discovery: Task<Void, Never>?
    private var recovery: Task<Void, Never>?
    private var didWake = false

    @objc private func workspaceDidWake(_ notification: Notification) {
        didWake = true
    }

    // MARK: - Lifecycle

    func applicationWillFinishLaunching(_ notification: Notification) {
        launchConfig.applyEnvironment()
        buildMainMenu()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(languageDidChange),
            name: .filemanLanguageDidChange,
            object: nil
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        environment = FilemanEnvironment(launchConfig: launchConfig)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                var bootstrap = try await self.environment.prepare()
                if let live = self.environment.core as? LiveFilemanCore,
                   await ElectronImport.present(live, automatic: true) {
                    bootstrap = try await live.workspace()
                    buildMainMenu()
                }
                self.bootstrap = bootstrap
                var config = self.launchConfig
                if self.restoreLastWindow {
                    config.windowSession = UserDefaults.standard.data(forKey: SettingsKeys.savedWindow)
                }
                self.openMainWindow(bootstrap: bootstrap, launchConfig: config)
                if !config.useMock { openImportedTabs(bootstrap) }
                if let live = self.environment.core as? LiveFilemanCore {
                    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceDidWake(_:)),
                        name: NSWorkspace.didWakeNotification, object: nil)
                    self.recovery = Task { [weak self] in
                        while !Task.isCancelled {
                            do { try await Task.sleep(for: .seconds(4)) } catch { return }
                            guard let self else { return }
                            let wake = self.didWake
                            self.didWake = false
                            if (try? await live.recoverConnections(wake: wake)) == true {
                                NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
                            }
                        }
                    }
                    self.discovery = Task {
                        while !Task.isCancelled {
                            let detected = (try? await live.refreshUSB()) == true
                            let connected = await RememberedPhones.connectAvailable(live)
                            if detected || connected {
                                NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
                            }
                            try? await Task.sleep(for: .seconds(4))
                        }
                    }
                }
                NSApp.activate()
            } catch {
                let alert = NSAlert()
                alert.messageText = "Fileman"
                alert.informativeText = error.localizedDescription
                alert.runModal()
                NSApp.terminate(nil)
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        environment?.hostBridge.setActive(true)
    }

    func applicationDidResignActive(_ notification: Notification) {
        environment?.hostBridge.setActive(false)
    }

    private func allowExit() -> Bool {
        guard environment?.taskCenter.hasUnfinishedFileOperations == true else { return true }
        let alert = NSAlert()
        alert.messageText = L10n.t("native.tasks.busy")
        alert.informativeText = L10n.t("native.tasks.waitBeforeClosing")
        alert.runModal()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        allowExit() && windows.allSatisfy({ $0.confirmPictureChanges() }) ? .terminateNow : .terminateCancel
    }

    private var restoreLastWindow: Bool {
        !launchConfig.useMock && launchConfig.initialDirectory == nil && UserDefaults.standard.bool(forKey: SettingsKeys.restoreTabs)
    }

    private func saveWindow(_ controller: MainWindowController?) {
        guard restoreLastWindow, let data = controller?.session else { return }
        UserDefaults.standard.set(data, forKey: SettingsKeys.savedWindow)
    }

    func applicationWillTerminate(_ notification: Notification) {
        saveWindow(mainWindowController)
        discovery?.cancel()
        recovery?.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        environment?.taskCenter.stop()
        environment?.core.shutdown()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            if mainWindowController == nil, let bootstrap {
                openMainWindow(bootstrap: bootstrap, launchConfig: launchConfig)
            } else {
                mainWindowController?.showMainWindow()
            }
        }
        return true
    }

    // MARK: - Windows

    @discardableResult
    private func openMainWindow(bootstrap: WorkspaceBootstrap, launchConfig: LaunchConfiguration) -> MainWindowController {
        let controller = environment.makeMainWindowController(bootstrap: bootstrap, launchConfig: launchConfig)
        controller.onOpenSettings = { [weak self] in
            self?.showSettingsAction(nil)
        }
        controller.createTabWindow = { [weak self] current in
            guard let self else { return nil }
            return self.openMainWindow(bootstrap: current, launchConfig: self.launchConfig)
        }
        controller.canClose = { [weak self] in
            guard let self, self.windows.count == 1 else { return true }
            return self.allowExit()
        }
        controller.onClosed = { [weak self, weak controller] in
            if self?.windows.count == 1 { self?.saveWindow(controller) }
            self?.windows.removeAll { $0 === controller }
        }
        windows.append(controller)
        if let previous = windows.dropLast().last?.window {
            controller.window?.cascadeTopLeft(from: NSPoint(x: previous.frame.minX + 24, y: previous.frame.maxY - 24))
        }
        controller.showMainWindow()
        return controller
    }

    @objc private func newWindowAction(_ sender: Any?) {
        guard let bootstrap else { return }
        let origin = mainWindowController?.currentFolder
        var config = launchConfig
        config.windowSession = nil
        guard let live = environment.core as? LiveFilemanCore else {
            var initial = bootstrap
            if let origin { initial.defaultLeft = origin }
            openMainWindow(bootstrap: initial, launchConfig: config)
            return
        }
        Task {
            let current = (try? await live.workspace()) ?? bootstrap
            self.bootstrap = current
            var initial = current
            if let origin, current.devices.contains(where: { $0.id == origin.deviceId }) {
                initial.defaultLeft = origin
            }
            openMainWindow(bootstrap: initial, launchConfig: config)
        }
    }

    private func openImportedTabs(_ bootstrap: WorkspaceBootstrap) {
        let key = "fileman.pendingLegacyTabs"
        guard let data = UserDefaults.standard.data(forKey: key) else { return }
        var config = launchConfig
        config.windowSession = data
        openMainWindow(bootstrap: bootstrap, launchConfig: config)
        UserDefaults.standard.removeObject(forKey: key)
    }

    @objc private func importLegacy(_ sender: Any?) {
        guard let live = environment?.core as? LiveFilemanCore else { return }
        Task {
            if await ElectronImport.present(live, automatic: false) {
                if let updated = try? await live.workspace() {
                    bootstrap = updated
                    openImportedTabs(updated)
                }
                buildMainMenu()
            }
        }
    }

    @objc private func showSettingsAction(_ sender: Any?) {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController()
        }
        guard let settingsWindow = settingsWindowController?.window else { return }
        settingsWindow.center()
        settingsWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc private func languageDidChange() {
        guard !isRebuildingForLanguage, let bootstrap else { return }
        isRebuildingForLanguage = true
        defer { isRebuildingForLanguage = false }

        buildMainMenu()
        settingsWindowController?.refreshTitle()

        let existing = windows
        for previous in existing {
            guard previous.window?.attachedSheet == nil, previous.confirmPictureChanges() else { continue }
            var config = LaunchConfiguration(arguments: launchConfig.useMock ? ["Fileman", "--mock"] : ["Fileman"])
            config.windowSession = previous.session
            config.inspectorOpen = !previous.isInspectorCollapsed
            openMainWindow(bootstrap: bootstrap, launchConfig: config)
            if let frame = previous.window?.frame { windows.last?.window?.setFrame(frame, display: true) }
            previous.close()
        }
    }

    // MARK: - Main menu

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        // Application menu
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu

        appMenu.addItem(menuItem(L10n.t("native.menu.about"), #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp))
        appMenu.addItem(.separator())
        if !launchConfig.useMock {
            appMenu.addItem(menuItem(L10n.t("native.migrate.menu"), #selector(importLegacy(_:)), target: self))
        }
        appMenu.addItem(menuItem(L10n.t("native.menu.settings"), #selector(showSettingsAction(_:)), key: ",", target: self))
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem(L10n.t("native.menu.hide"), #selector(NSApplication.hide(_:)), key: "h", target: NSApp))
        appMenu.addItem(menuItem(L10n.t("native.menu.hideOthers"), #selector(NSApplication.hideOtherApplications(_:)), key: "h", modifiers: [.command, .option], target: NSApp))
        appMenu.addItem(menuItem(L10n.t("native.menu.showAll"), #selector(NSApplication.unhideAllApplications(_:)), target: NSApp))
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem(L10n.t("native.menu.quit"), #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))

        // File menu
        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: L10n.t("native.menu.file"))
        fileMenuItem.submenu = fileMenu
        fileMenu.addItem(menuItem(L10n.t("native.file.newWindow"), #selector(newWindowAction(_:)), key: "n", target: self))
        if !launchConfig.useMock {
            fileMenu.addItem(menuItem(L10n.t("native.devices.manage"), #selector(MainWindowController.manageDevices(_:)),
                                      key: "k", modifiers: [.command, .shift]))
        }
        fileMenu.addItem(menuItem(L10n.t("native.menu.newTab"), #selector(MainWindowController.newTabAction(_:)), key: "t"))
        fileMenu.addItem(menuItem(L10n.t("native.menu.closeTab"), #selector(MainWindowController.closeTabAction(_:)), key: "w"))
        fileMenu.addItem(.separator())
        fileMenu.addItem(menuItem(L10n.t("native.menu.closeWindow"), #selector(NSWindow.performClose(_:)), key: "w", modifiers: [.command, .shift]))
        fileMenu.addItem(.separator())
        let copyPath = menuItem(L10n.t("native.menu.copyPath"), #selector(MainWindowController.copySelectedPathAction(_:)), key: "c", modifiers: [.command, .option])
        fileMenu.addItem(copyPath)
        if !launchConfig.useMock {
            fileMenu.addItem(.separator())
            fileMenu.addItem(FileCommand.open.item(key: "o"))
            for command in [FileCommand.openDefault, .openFolderTab, .openSplitTab, .preview, .forceHex, .archiveTree,
                            .pictures, .recursivePictures, .alias, .pinFolder] { fileMenu.addItem(command.item()) }
            fileMenu.addItem(FileCommand.analyzeText.item())
            fileMenu.addItem(FileCommand.editText.item(key: "e"))
            fileMenu.addItem(FileCommand.deviceScreenshot.item())
            fileMenu.addItem(FileCommand.deviceLog.item())
            fileMenu.addItem(FileCommand.reveal.item())
            fileMenu.addItem(FileCommand.info.item(key: "i"))
            fileMenu.addItem(.separator())
            fileMenu.addItem(FileCommand.newFolder.item(key: "n", modifiers: [.command, .shift]))
            fileMenu.addItem(FileCommand.copyFolder.item())
            fileMenu.addItem(FileCommand.revealFolder.item())
            fileMenu.addItem(FileCommand.terminal.item())
            fileMenu.addItem(FileCommand.fromClipboard.item())
            fileMenu.addItem(FileCommand.newFile.item(key: "n", modifiers: [.command, .option]))
            fileMenu.addItem(FileCommand.symlink.item())
            fileMenu.addItem(FileCommand.permissions.item())
            fileMenu.addItem(FileCommand.favorite.item(key: "d", modifiers: [.command, .option]))
            fileMenu.addItem(FileCommand.rename.item())
            fileMenu.addItem(FileCommand.batchRename.item(key: "r", modifiers: [.command, .shift]))
            fileMenu.addItem(FileCommand.duplicate.item(key: "d"))
            fileMenu.addItem(FileCommand.compare.item(key: "d", modifiers: [.command, .shift]))
            fileMenu.addItem(menuItem(L10n.t("native.cmp.recent"), #selector(MainWindowController.showComparisonHistory(_:)), key: ""))
            fileMenu.addItem(FileCommand.checksum.item())
            fileMenu.addItem(FileCommand.compareChecksum.item())
            fileMenu.addItem(FileCommand.findDuplicates.item())
            fileMenu.addItem(FileCommand.analyzeSpace.item())
            fileMenu.addItem(FileCommand.recursiveSearch.item())
            fileMenu.addItem(FileCommand.searchNames.item(key: "f", modifiers: [.command, .option]))
            fileMenu.addItem(FileCommand.searchContent.item(key: "f", modifiers: [.command, .shift]))
            fileMenu.addItem(FileCommand.compress.item())
            fileMenu.addItem(FileCommand.extract.item())
            fileMenu.addItem(FileCommand.editImage.item())
            fileMenu.addItem(FileCommand.convertImage.item())
            fileMenu.addItem(FileCommand.convertVideo.item())
            fileMenu.addItem(FileCommand.installAPK.item())
            fileMenu.addItem(FileCommand.installHAP.item())
            fileMenu.addItem(FileCommand.copyToOther.item())
            fileMenu.addItem(FileCommand.moveToOther.item())
            fileMenu.addItem(.separator())
            fileMenu.addItem(FileCommand.trash.item(key: "\u{8}"))
            fileMenu.addItem(FileCommand.delete.item(key: "\u{8}", modifiers: [.command, .option]))
        }

        // Edit menu
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: L10n.t("native.menu.edit"))
        editMenuItem.submenu = editMenu
        editMenu.addItem(menuItem(L10n.t("native.menu.undo"), #selector(MainWindowController.undoFiles(_:)), key: "z"))
        editMenu.addItem(menuItem(L10n.t("native.menu.redo"), Selector(("redo:")), key: "z", modifiers: [.command, .shift]))
        editMenu.addItem(.separator())
        editMenu.addItem(menuItem(L10n.t("native.menu.cut"), #selector(NSText.cut(_:)), key: "x"))
        editMenu.addItem(menuItem(L10n.t("native.menu.copy"), #selector(NSText.copy(_:)), key: "c"))
        editMenu.addItem(menuItem(L10n.t("native.menu.paste"), #selector(NSText.paste(_:)), key: "v"))
        if !launchConfig.useMock {
            editMenu.addItem(FileCommand.invert.item(key: "a", modifiers: [.command, .option]))
            editMenu.addItem(FileCommand.moveHere.item(key: "v", modifiers: [.command, .option]))
        }
        editMenu.addItem(menuItem(L10n.t("native.menu.selectAll"), #selector(NSStandardKeyBindingResponding.selectAll(_:)), key: "a"))

        // View menu
        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: L10n.t("native.menu.view"))
        viewMenuItem.submenu = viewMenu
        viewMenu.addItem(menuItem(L10n.t("native.menu.list"), #selector(MainWindowController.showListAction(_:)), key: "1", modifiers: [.command, .option]))
        viewMenu.addItem(menuItem(L10n.t("native.menu.grid"), #selector(MainWindowController.showGridAction(_:)), key: "2", modifiers: [.command, .option]))
        viewMenu.addItem(menuItem(L10n.t("filePane.view.columns"), #selector(MainWindowController.showColumnsAction(_:)), key: "3", modifiers: [.command, .option]))
        viewMenu.addItem(.separator())
        let reloadComparison = menuItem(L10n.t("native.cmp.reload"), #selector(MainWindowController.reloadComparison(_:)),
                                        key: "\u{F708}", modifiers: [])
        reloadComparison.isHidden = true
        reloadComparison.allowsKeyEquivalentWhenHidden = true
        viewMenu.addItem(reloadComparison)
        viewMenu.addItem(menuItem(L10n.t("native.cmp.previousChange"), #selector(MainWindowController.previousChange(_:)), key: "\u{F70A}", modifiers: [.shift]))
        viewMenu.addItem(menuItem(L10n.t("native.cmp.nextChange"), #selector(MainWindowController.nextChange(_:)), key: "\u{F70A}", modifiers: []))
        viewMenu.addItem(menuItem(L10n.t("native.menu.horizontalSplit"), #selector(MainWindowController.toggleHorizontalSplitAction(_:)), key: "d", modifiers: [.command, .option, .shift]))
        viewMenu.addItem(menuItem(L10n.t("native.menu.dualPane"), #selector(MainWindowController.toggleDualPaneAction(_:)), key: "d", modifiers: [.command, .control]))
        viewMenu.addItem(menuItem(L10n.t("native.menu.inspector"), #selector(MainWindowController.toggleTaskDrawerAction(_:)), key: "i", modifiers: [.command, .option]))
        viewMenu.addItem(menuItem(L10n.t("native.menu.sidebar"), #selector(NSSplitViewController.toggleSidebar(_:)), key: "s", modifiers: [.command, .option]))

        if !launchConfig.useMock {
            viewMenu.addItem(.separator())
            viewMenu.addItem(FileCommand.inlinePreview.item(key: "p", modifiers: [.command, .option]))
            let sizes = NSMenu()
            for command in [FileCommand.iconsSmall, .iconsMedium, .iconsLarge, .iconsHuge] { sizes.addItem(command.item()) }
            viewMenu.addItem(withTitle: L10n.t("native.file.iconSize"), action: nil, keyEquivalent: "").submenu = sizes
            viewMenu.addItem(FileCommand.refresh.item(key: "r"))
            viewMenu.addItem(FileCommand.hidden.item(key: ".", modifiers: [.command, .shift]))
        }

        // Go menu
        let goMenuItem = NSMenuItem()
        mainMenu.addItem(goMenuItem)
        let goMenu = NSMenu(title: L10n.t("native.menu.go"))
        goMenuItem.submenu = goMenu
        goMenu.addItem(menuItem(L10n.t("native.menu.back"), #selector(MainWindowController.goBackAction(_:)), key: "["))
        goMenu.addItem(menuItem(L10n.t("native.menu.forward"), #selector(MainWindowController.goForwardAction(_:)), key: "]"))
        let upKey = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        goMenu.addItem(menuItem(L10n.t("native.menu.parent"), #selector(MainWindowController.goToEnclosingFolderAction(_:)), key: upKey))
        goMenu.addItem(.separator())
        goMenu.addItem(menuItem(L10n.t("native.menu.nextTab"), #selector(MainWindowController.cycleTabAction(_:)), key: "\t", modifiers: [.control]))
        for (tag, key, label) in [(-1, "[", "native.menu.previousTab"), (0, "]", "native.menu.nextTab")] {
            let item = menuItem(L10n.t(label), #selector(MainWindowController.chooseTabAction(_:)),
                                key: key, modifiers: [.command, .shift])
            item.tag = tag
            goMenu.addItem(item)
        }
        for digit in 1...9 {
            let item = menuItem(L10n.t("tabs.overviewButton"), #selector(MainWindowController.chooseTabAction(_:)), key: String(digit))
            item.tag = digit
            item.isHidden = true
            item.allowsKeyEquivalentWhenHidden = true
            goMenu.addItem(item)
        }
        let tasks = menuItem(L10n.t("native.menu.inspector"), #selector(MainWindowController.toggleTaskDrawerAction(_:)),
                             key: "t", modifiers: [.command, .shift])
        tasks.isHidden = true
        tasks.allowsKeyEquivalentWhenHidden = true
        goMenu.addItem(tasks)
        goMenu.addItem(menuItem(L10n.t("native.palette.title"), #selector(MainWindowController.showQuickJumpAction(_:)),
                                key: "p", modifiers: [.command, .shift]))
        let quickJump = menuItem(L10n.t("native.menu.quickJump"), #selector(MainWindowController.showQuickJumpAction(_:)), key: "p")
        quickJump.isHidden = true
        quickJump.allowsKeyEquivalentWhenHidden = true
        goMenu.addItem(quickJump)
        goMenu.addItem(menuItem(L10n.t("native.menu.quickJump"), #selector(MainWindowController.showQuickJumpAction(_:)), key: "k"))
        if !launchConfig.useMock { goMenu.addItem(FileCommand.goTo.item(key: "g", modifiers: [.command, .shift])) }
        goMenu.addItem(menuItem(L10n.t("native.menu.search"), #selector(MainWindowController.focusSearchAction(_:)), key: "f"))

        if launchConfig.useMock {
            // POC menu
            let pocMenuItem = NSMenuItem()
            mainMenu.addItem(pocMenuItem)
            let pocMenu = NSMenu(title: L10n.t("native.menu.poc"))
            pocMenuItem.submenu = pocMenu
            pocMenu.addItem(menuItem(L10n.t("native.menu.openMediaPOC"), #selector(MainWindowController.openMediaPOCAction(_:)), key: "m", modifiers: [.command, .shift]))
            pocMenu.addItem(menuItem(L10n.t("native.menu.openLogPOC"), #selector(MainWindowController.openLogPOCAction(_:)), key: "l", modifiers: [.command, .shift]))
            pocMenu.addItem(menuItem(L10n.t("native.menu.selectStress"), #selector(MainWindowController.openStressPOCAction(_:)), key: "0", modifiers: [.command, .shift]))
            pocMenu.addItem(.separator())
            pocMenu.addItem(menuItem(L10n.t("native.menu.closePreview"), #selector(MainWindowController.returnToFilePanesAction(_:)), key: "b", modifiers: [.command, .shift]))
        }

        // Window menu
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: L10n.t("native.menu.window"))
        windowMenuItem.submenu = windowMenu
        windowMenu.addItem(menuItem(L10n.t("native.menu.minimize"), #selector(NSWindow.performMiniaturize(_:)), key: "m"))
        windowMenu.addItem(menuItem(L10n.t("native.menu.zoom"), #selector(NSWindow.performZoom(_:)), key: ""))
        windowMenu.addItem(.separator())
        windowMenu.addItem(menuItem(L10n.t("native.menu.bringAllToFront"), #selector(NSApplication.arrangeInFront(_:)), target: NSApp))
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    private func menuItem(
        _ title: String,
        _ action: Selector?,
        key: String = "",
        modifiers: NSEvent.ModifierFlags = [.command],
        target: AnyObject? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty {
            item.keyEquivalentModifierMask = modifiers
        }
        item.target = target
        return item
    }
}
