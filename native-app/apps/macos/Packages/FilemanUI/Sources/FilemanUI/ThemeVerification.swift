import AppKit
import FilemanCoreFFI

extension LiveWorkspaceVerification {
    private static func captureWindow(_ window: NSWindow, in folder: String, name: String) async throws {
        try await Task.sleep(for: .milliseconds(360))
        let path = URL(fileURLWithPath: folder).appending(path: "theme-" + name + ".png").path
        guard !FileManager.default.fileExists(atPath: path) else { throw Failure("Screenshot exists") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-l", String(window.windowNumber), "-x", "-o", path]
        try process.run()
        while process.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        guard process.terminationStatus == 0 else { throw Failure("Screenshot " + name) }
    }

    /// Exercise the actual AppKit/SwiftUI hierarchy in a non-activating process.
    /// This path uses mock files and does not persist the selected appearance.
    public static func verifyThemes() async throws {
        let config = LaunchConfiguration(arguments: ["Fileman", "--mock", "--tabs", "2"])
        let env = FilemanEnvironment(launchConfig: config)
        let bootstrap = try await env.prepare()
        defer { env.taskCenter.stop(); env.core.shutdown() }
        let controller = env.makeMainWindowController(bootstrap: bootstrap, launchConfig: config)
        let appearance = AppearanceManager.shared
        defer { controller.close(); appearance.applyCurrent() }
        guard let window = controller.window, let root = window.contentView else { throw Failure("Theme window") }
        let workspace = controller.workspaceViewController
        let tab = workspace.activeTab
        window.setContentSize(.init(width: 1480, height: 910))
        let capture = ProcessInfo.processInfo.environment["FILEMAN_THEME_SHOTS"]
        if capture != nil {
            window.ignoresMouseEvents = true
            window.orderBack(nil)
        }
        root.layoutSubtreeIfNeeded()
        try await eventually("theme workspace") { tab.left.didInitialLoad && tab.right.didInitialLoad }
        guard let left = workspace.pane(for: tab.left), let right = workspace.pane(for: tab.right),
              tab.left.entries.count > 3 else { throw Failure("Theme panes") }
        tab.left.viewMode = .list
        left.reloadFromState(resetScroll: true)
        tab.right.viewMode = .grid
        tab.right.iconPoints = 82
        right.reloadFromState(resetScroll: true)
        left.selectEntry(at: 3)
        let selection = tab.left.selectedPaths
        guard !selection.isEmpty else { throw Failure("Theme selection") }
        let original = appearance.current
        for mode in [AppearanceMode.light, .magic, .fox, .mech, .dark, .system] {
            let flag = LaunchConfiguration(arguments: ["Fileman", "--appearance", mode.rawValue])
            guard flag.appearance == mode else { throw Failure("Theme argument") }
            appearance.install(mode, notify: true)
            root.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let assets = ThemeAssets.shared
            let illustrated = [.magic, .mech, .fox].contains(mode)
            guard let sidebar = previewPart(root, NSOutlineView.self)?.enclosingScrollView,
                  let container = sidebar.superview,
                  illustrated ? sidebar.frame.height < container.bounds.height : sidebar.frame.height == container.bounds.height
            else { throw Failure("Sidebar artwork space for \(mode.rawValue)") }
            guard let side = container as? ThemeSurface, let center = workspace.view as? ThemeSurface,
                  let list = table(in: left.view), let collection = grid(in: right.view),
                  list.backgroundColor.alphaComponent == 0,
                  collection.backgroundColors.allSatisfy({ $0.alphaComponent == 0 }),
                  window.alphaValue == 1, window.titlebarAppearsTransparent else {
                throw Failure("Opaque browser layers or faded content for \(mode.rawValue)")
            }
            for surface in [side, center] {
                guard let blur = surface.subviews.first as? NSVisualEffectView,
                      blur.frame == surface.bounds, blur.blendingMode == .behindWindow,
                      blur.isHidden == ThemeSurface.needsSolidBackground else {
                    throw Failure("Window material for \(mode.rawValue)")
                }
            }
            guard assets.sample(mode) != nil, appearance.current == original, appearance.theme.mode == mode,
                  tab.left.selectedPaths == selection, tab.right.viewMode == .grid,
                  tab.id == workspace.activeTab.id, workspace.tabs.count == 2,
                  (assets.backdrop() != nil) == illustrated,
                  ThemeFile.allCases.allSatisfy({
                      (assets.file($0) != nil) == (mode != .system) &&
                      (assets.file($0, grid: true) != nil) == (mode != .system)
                  }), ThemeSymbol.allCases.allSatisfy({ (assets.symbol($0) != nil) == (mode != .system) })
            else { throw Failure("Assets or state for \(mode.rawValue)") }
            guard let gallery = grid(in: right.view),
                  let photo = tab.right.entries.firstIndex(where: { $0.fileExtension == "png" }),
                  let video = tab.right.entries.firstIndex(where: { $0.fileExtension == "mkv" })
            else { throw Failure("Theme gallery") }
            try await eventually("Themed gallery thumbnails") {
                @MainActor func size(_ row: Int) -> NSSize? {
                    let item = gallery.item(at: IndexPath(item: row, section: 0))
                    return (item?.view as? FileGridItemView)?.iconImageView.image?.size
                }
                return size(photo)?.width == 208 && size(video) == NSSize(width: 208, height: 117)
            }
            if let capture { try await captureWindow(window, in: capture, name: mode.rawValue) }
            if mode == .magic, let capture {
                let settings = SettingsWindowController()
                guard let panel = settings.window else { throw Failure("Theme chooser") }
                panel.ignoresMouseEvents = true
                panel.orderBack(nil)
                defer { settings.close() }
                try await captureWindow(panel, in: capture, name: "settings")
            }
            if mode == .fox {
                window.setContentSize(UITuning.windowMinSize)
                root.layoutSubtreeIfNeeded()
                if let capture { try await captureWindow(window, in: capture, name: "compact") }
                window.setContentSize(.init(width: 1480, height: 910))
            }
        }
        print("FILEMAN_THEMES_PASS light magic fox mech dark system tabs list grid selection icons")
    }
}
