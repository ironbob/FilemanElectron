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
        guard let searchItem = item("search") as? NSSearchToolbarItem,
              let leftPane = workspace.pane(for: left), let rightPane = workspace.pane(for: right),
              let first = workspace.activeTab.pairedFolders,
              let leftHeader = previewPart(leftPane.view, FolderHeaderView.self),
              let rightHeader = previewPart(rightPane.view, FolderHeaderView.self),
              leftHeader.focused, !rightHeader.focused,
              first.side == .left, first.title == left.displayTitle() + " / " + right.displayTitle(),
              searchItem.searchField.placeholderAttributedString?.string.contains(left.displayTitle()) == true else {
            throw Failure("Initial dual-pane scope")
        }
        let font = NSFont.systemFont(ofSize: 12)
        for name in ["压缩包预览.html", "界面设计规范.md", String(repeating: "资料", count: 20) + ".mov"] {
            let value = FileGridItemView.displayName(name, width: 84, font: font)
            guard value.hasSuffix("." + (name as NSString).pathExtension),
                  value.split(separator: "\n").count <= 2 else { throw Failure("Grid filename " + value) }
        }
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
        guard let second = workspace.activeTab.pairedFolders, second.title == first.title, second.side == .right,
              !leftHeader.focused, rightHeader.focused,
              searchItem.searchField.placeholderAttributedString?.string.contains(right.displayTitle()) == true,
              searchItem.searchField.toolTip == right.path else { throw Failure("Right pane scope") }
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
        workspace.toggleDualPane()
        guard workspace.activeTab.pairedFolders == nil, !leftPane.dualVisible, !leftHeader.focused,
              searchItem.searchField.placeholderAttributedString?.string == L10n.t("native.search.placeholder") else {
            throw Failure("Single pane focus")
        }
        print("FILEMAN_FOCUS_PASS stable dual title, scoped search, header and single pane")
        print("FILEMAN_TOOLBAR_PASS navigation refresh create clipboard active-folder search overlay sort")
    }
}
