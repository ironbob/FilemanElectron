import AppKit
import FilemanCoreFFI
import FilemanHost

extension LiveWorkspaceVerification {
    static func verifyFolderToolbar(_ controller: MainWindowController) async throws {
        let workspace = controller.workspaceViewController
        let left = workspace.activeTab.left
        let right = workspace.activeTab.right
        guard let window = controller.window, let toolbar = window.toolbar,
              let frame = window.contentView?.superview else { throw Failure("Toolbar window") }
        func item(_ name: String) -> NSToolbarItem? {
            toolbar.items.first { $0.itemIdentifier.rawValue == "Fileman." + name }
        }
        guard let nav = item("navGroup") as? NSToolbarItemGroup, nav.subitems.count == 3,
              let refresh = item("refreshFolder"), let create = item("createItem") as? NSMenuToolbarItem,
              let more = item("folderActions") as? NSMenuToolbarItem,
              let sort = item("sortMenu") as? NSMenuToolbarItem else { throw Failure("Folder toolbar items") }
        let board = NSPasteboard.withUniqueName()
        let previous = workspace.clipboard
        workspace.clipboard = SystemPasteboardService(pasteboard: board)
        defer { workspace.clipboard = previous; board.releaseGlobally() }
        func commands(_ menu: NSMenu) -> [String] {
            menu.delegate?.menuNeedsUpdate?(menu)
            return menu.items.compactMap { $0.representedObject as? String }
        }
        func perform(_ command: FileCommand, in menu: NSMenu) throws {
            menu.delegate?.menuNeedsUpdate?(menu)
            guard let i = menu.items.firstIndex(where: { ($0.representedObject as? String) == command.rawValue }),
                  menu.items[i].isEnabled else { throw Failure("Disabled toolbar action \(command.rawValue)") }
            menu.performActionForItem(at: i)
        }
        window.setContentSize(UITuning.windowMinSize)
        frame.layoutSubtreeIfNeeded()
        guard create.isEnabled, more.isEnabled, refresh.isEnabled, nav.subitems[2].isEnabled,
              commands(create.menu) == ["newFolder", "newFile", "fromClipboard"],
              create.menu.items.last?.isEnabled == false,
              commands(more.menu).contains("terminal"), commands(sort.menu).isEmpty, !sort.menu.items.isEmpty else {
            throw Failure("Initial folder menu \(create.menu.items) \(more.menu.items)")
        }
        try await recordInspection(frame, "FolderToolbar")
        workspace.pane(for: left)?.selectEntry(at: 0)
        try perform(.copyFolder, in: more.menu)
        guard workspace.clipboard.string() == left.path, left.selectedRows.count == 1 else { throw Failure("Left path") }
        workspace.switchActivePane()
        try perform(.copyFolder, in: more.menu)
        guard workspace.clipboard.string() == right.path else { throw Failure("Right path") }
        for command in [FileCommand.newFolder, .newFile, .fromClipboard] {
            try perform(command, in: create.menu)
            guard let sheet = window.attachedSheet, sheet.title == L10n.t("native.file." + command.rawValue) else {
                throw Failure("Create sheet \(command)")
            }
            window.endSheet(sheet)
            try await eventually("Dismiss create sheet") { window.attachedSheet == nil }
        }
        let folder = URL(fileURLWithPath: right.path).appending(path: "Child")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let generation = left.loadGeneration
        guard let action = refresh.action, NSApp.sendAction(action, to: refresh.target, from: refresh) else {
            throw Failure("Refresh action")
        }
        try await eventually("Right refresh") { !right.isLoading && right.entries.first?.path == folder.path }
        guard left.loadGeneration == generation else { throw Failure("Refreshed inactive pane") }
        workspace.pane(for: right)?.selectEntry(at: 0)
        try perform(.searchNames, in: more.menu)
        guard let search = workspace.activeTab.tool as? NameSearch, search.root.path == right.path,
              !more.isEnabled, !create.isEnabled, !refresh.isEnabled else { throw Failure("Folder search target") }
        workspace.returnFromTool()
        try await eventually("Restore panes") { !right.isLoading && workspace.activeState === right && more.isEnabled }
        workspace.open(entry: right.entries[0])
        try await eventually("Nested folder") { !right.isLoading && right.path == folder.path }
        nav.selectedIndex = 2
        guard let up = nav.action, NSApp.sendAction(up, to: nav.target, from: nav) else { throw Failure("Up action") }
        try await eventually("Parent folder") {
            !right.isLoading && right.path == folder.deletingLastPathComponent().path && right.primarySelection?.path == folder.path
        }
        print("FILEMAN_TOOLBAR_PASS navigation refresh create clipboard active-folder search overlay sort")
    }
}
