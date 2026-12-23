import AppKit
import FilemanCoreFFI
import FilemanHost
import FilemanUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let launchConfig = LaunchConfiguration.current
    private var environment: FilemanEnvironment!
    private var bootstrap: WorkspaceBootstrap?
    private var mainWindowController: MainWindowController?
    private var settingsWindowController: SettingsWindowController?
    private var isRebuildingForLanguage = false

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
                let bootstrap = try await self.environment.prepare()
                self.bootstrap = bootstrap
                self.openMainWindow(bootstrap: bootstrap, launchConfig: self.launchConfig)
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

    private func openMainWindow(bootstrap: WorkspaceBootstrap, launchConfig: LaunchConfiguration) {
        let controller = environment.makeMainWindowController(bootstrap: bootstrap, launchConfig: launchConfig)
        controller.onOpenSettings = { [weak self] in
            self?.showSettingsAction(nil)
        }
        mainWindowController = controller
        controller.showMainWindow()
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
        guard !isRebuildingForLanguage, let bootstrap, let environment else { return }
        isRebuildingForLanguage = true
        defer { isRebuildingForLanguage = false }

        buildMainMenu()
        settingsWindowController?.refreshTitle()

        let previous = mainWindowController
        let inspectorWasCollapsed = previous?.isInspectorCollapsed ?? false
        let previousFrame = previous?.window?.frame

        var config = LaunchConfiguration(arguments: ["Fileman"])
        config.inspectorOpen = !inspectorWasCollapsed
        let replacement = environment.makeMainWindowController(bootstrap: bootstrap, launchConfig: config)
        replacement.onOpenSettings = { [weak self] in
            self?.showSettingsAction(nil)
        }
        mainWindowController = replacement
        previous?.close()
        if let previousFrame, let newWindow = replacement.window {
            newWindow.setFrame(previousFrame, display: false)
        }
        replacement.showMainWindow()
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
        fileMenu.addItem(menuItem(L10n.t("native.menu.newTab"), #selector(MainWindowController.newTabAction(_:)), key: "t"))
        fileMenu.addItem(menuItem(L10n.t("native.menu.closeTab"), #selector(MainWindowController.closeTabAction(_:)), key: "w"))
        fileMenu.addItem(.separator())
        fileMenu.addItem(menuItem(L10n.t("native.menu.closeWindow"), #selector(NSWindow.performClose(_:)), key: "w", modifiers: [.command, .shift]))
        fileMenu.addItem(.separator())
        let copyPath = menuItem(L10n.t("native.menu.copyPath"), #selector(MainWindowController.copySelectedPathAction(_:)), key: "c", modifiers: [.command, .option])
        fileMenu.addItem(copyPath)

        // Edit menu
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: L10n.t("native.menu.edit"))
        editMenuItem.submenu = editMenu
        editMenu.addItem(menuItem(L10n.t("native.menu.undo"), Selector(("undo:")), key: "z"))
        editMenu.addItem(menuItem(L10n.t("native.menu.redo"), Selector(("redo:")), key: "z", modifiers: [.command, .shift]))
        editMenu.addItem(.separator())
        editMenu.addItem(menuItem(L10n.t("native.menu.cut"), Selector(("cut:")), key: "x"))
        editMenu.addItem(menuItem(L10n.t("native.menu.copy"), Selector(("copy:")), key: "c"))
        editMenu.addItem(menuItem(L10n.t("native.menu.paste"), Selector(("paste:")), key: "v"))
        editMenu.addItem(menuItem(L10n.t("native.menu.selectAll"), Selector(("selectAll:")), key: "a"))

        // View menu
        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: L10n.t("native.menu.view"))
        viewMenuItem.submenu = viewMenu
        viewMenu.addItem(menuItem(L10n.t("native.menu.list"), #selector(MainWindowController.showListAction(_:)), key: "1"))
        viewMenu.addItem(menuItem(L10n.t("native.menu.grid"), #selector(MainWindowController.showGridAction(_:)), key: "2"))
        viewMenu.addItem(.separator())
        viewMenu.addItem(menuItem(L10n.t("native.menu.dualPane"), #selector(MainWindowController.toggleDualPaneAction(_:)), key: "d"))
        viewMenu.addItem(menuItem(L10n.t("native.menu.inspector"), #selector(MainWindowController.toggleTaskDrawerAction(_:)), key: "i", modifiers: [.command, .option]))
        viewMenu.addItem(menuItem(L10n.t("native.menu.sidebar"), #selector(NSSplitViewController.toggleSidebar(_:)), key: "s", modifiers: [.command, .option]))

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
        goMenu.addItem(menuItem(L10n.t("native.menu.quickJump"), #selector(MainWindowController.showQuickJumpAction(_:)), key: "k"))
        goMenu.addItem(menuItem(L10n.t("native.menu.search"), #selector(MainWindowController.focusSearchAction(_:)), key: "f"))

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

        // Window menu
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: L10n.t("native.menu.window"))
        windowMenuItem.submenu = windowMenu
        windowMenu.addItem(menuItem(L10n.t("native.menu.minimize"), Selector(("performMiniaturize:")), key: "m"))
        windowMenu.addItem(menuItem(L10n.t("native.menu.zoom"), Selector(("performZoom:")), key: ""))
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
