import AppKit
import FilemanCoreFFI

extension LiveWorkspaceVerification {
    static func verifyGitAndPalette(_ controller: MainWindowController) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let original = state.currentLocation
        let mode = state.viewMode
        let repo = URL(fileURLWithPath: state.path).appending(path: "Git fixture")
        let git = repo.appending(path: ".git")
        let fm = FileManager.default
        // A minimal unborn repository. Neither the app nor the verification
        // command stages or commits any user files.
        for part in ["refs/heads", "objects"] {
            try fm.createDirectory(at: git.appending(path: part), withIntermediateDirectories: true)
        }
        let head = git.appending(path: "HEAD")
        try Data("ref: refs/heads/main\n".utf8).write(to: head, options: .withoutOverwriting)
        try Data("test".utf8).write(to: repo.appending(path: "Example.swift"), options: .withoutOverwriting)
        let commands = controller.makeQuickJumpCommands()
        guard commands.count >= 10,
              QuickJumpCommand.ranked(commands + commands, query: "分栏").map(\.id) == ["columns"],
              QuickJumpCommand.ranked(commands, query: "grd").first?.id == "grid",
              QuickJumpCommand.ranked(commands, query: "").count == commands.count,
              let prefix = PaletteMatch.score("ab", in: "abc"),
              let scattered = PaletteMatch.score("ab", in: "a long b"), prefix > scattered
        else { throw Failure("Command ranking") }
        let panel = QuickJumpContentController(core: workspace.core)
        panel.commands = commands
        _ = panel.view
        var closed = 0
        panel.onCancel = { closed += 1; panel.close() }
        panel.onNavigate = { workspace.navigateQuickJump($0) }
        let editor = NSTextView()
        func key(_ command: Selector) throws {
            guard panel.control(panel.searchField, textView: editor, doCommandBy: command) else {
                throw Failure("Panel failed to consume \(command)")
            }
        }
        panel.refreshResults(query: "")
        try key(#selector(NSResponder.moveDown(_:)))
        try key(#selector(NSResponder.moveUp(_:)))
        try key(#selector(NSResponder.cancelOperation(_:)))
        panel.refreshResults(query: "grd")
        try key(#selector(NSResponder.insertNewline(_:)))
        try await eventually("Grid command") { state.viewMode == .grid }
        panel.refreshResults(query: "list")
        guard panel.selectedID == "command.list" else { throw Failure("List command") }
        panel.refreshResults(query: repo.path)
        guard panel.selectedID == "place.direct" else { throw Failure("Typed path did not replace command") }
        try key(#selector(NSResponder.insertNewline(_:)))
        try await eventually("Git branch and untracked") {
            workspace.view.layoutSubtreeIfNeeded()
            return state.path == repo.path && !state.isLoading && state.git?.branch == "main" &&
                state.git?.entries["Example.swift"] == .untracked
        }
        guard closed == 3, let pane = workspace.pane(for: state) else { throw Failure("Command close \(closed)") }
        guard pane.branchLabel.stringValue.contains("main"), pane.branchLabel.toolTip == state.git?.root,
              let path = pane.branchLabel.toolTip,
              try URL(fileURLWithPath: path).resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier?.isEqual(
                repo.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier) == true
        else { throw Failure("Git branch or path \(pane.branchLabel.stringValue)") }
        guard let grid = previewPart(pane.view, NSCollectionView.self) else { throw Failure("Git grid") }
        try await eventually("Git grid badge") {
            pane.view.layoutSubtreeIfNeeded()
            return (grid.item(at: IndexPath(item: 0, section: 0))?.view as? FileGridItemView)?.gitLabel.stringValue == "U"
        }
        workspace.setViewMode(.list)
        pane.view.layoutSubtreeIfNeeded()
        guard let table = previewPart(pane.view, PaneTableView.self),
              let cell = table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? FileRowCellView,
              cell.gitLabel.stringValue == "U", cell.labelField.stringValue == "Example.swift"
        else { throw Failure("Git list badge") }
        try await recordInspection(pane.view, "GitList")
        if let header = table.headerView, let clip = table.enclosingScrollView?.contentView {
            let first = table.convert(table.rect(ofRow: 0), to: pane.view)
            let title = header.convert(header.bounds, to: pane.view)
            if first.intersection(title).height > 1 {
                throw Failure("Overlapping Git row: \(first), header \(title), clip \(clip.bounds), inset \(clip.contentInsets.top)")
            }
        }
        try Data("ref: refs/heads/topic\n".utf8).write(to: head, options: .atomic)
        try await eventually("Watch Git HEAD") { state.git?.branch == "topic" }
        try Data("Example.swift\n".utf8).write(to: repo.appending(path: ".gitignore"))
        try await eventually("Watch Git ignored file") {
            !state.isLoading && state.git?.entries["Example.swift"] == nil && state.git?.entries[".gitignore"] == .untracked
        }
        guard !fm.fileExists(atPath: git.appending(path: "index").path),
              await RepositoryStatus.load(deviceID: "remote", path: repo.path, invalidate: false) == nil
        else { throw Failure("Git local-only") }
        let folder = repo.appending(path: "Sources")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("nested".utf8).write(to: folder.appending(path: "Nested.swift"))
        try fm.createSymbolicLink(atPath: repo.appending(path: "Link").path, withDestinationPath: "Example.swift")
        workspace.refreshVisible()
        try await eventually("Link appears") {
            !state.isLoading && state.entries.count == 3 && state.git?.entries["Link"] == .untracked
        }
        guard let link = state.entries.firstIndex(where: { $0.name == "Link" }),
              let dir = state.entries.firstIndex(where: { $0.name == "Sources" }) else { throw Failure("Column setup") }
        func row(_ index: Int) -> FileRowCellView? {
            table.view(atColumn: 0, row: index, makeIfNecessary: true) as? FileRowCellView
        }
        func hasLink() -> Bool {
            row(link)?.gitLabel.stringValue == "↗ U" && row(link)?.labelField.toolTip?.hasSuffix(" → Example.swift") == true
        }
        guard hasLink() else { throw Failure("List symlink and Git") }
        controller.showGridAction(nil)
        try await eventually("Grid symlink and Git") {
            pane.view.layoutSubtreeIfNeeded()
            let item = grid.item(at: IndexPath(item: link, section: 0))?.view as? FileGridItemView
            return item?.gitLabel.stringValue == "U" && item?.labelField.stringValue == "↗ Link" &&
                item?.labelField.toolTip?.hasSuffix(" → Example.swift") == true
        }
        panel.refreshResults(query: "分栏")
        try key(#selector(NSResponder.insertNewline(_:)))
        try await eventually("Columns command") { state.viewMode == .columns && pane.columns.parent.table.selectedRow >= 0 }
        pane.view.layoutSubtreeIfNeeded()
        guard table.tableColumns.dropFirst().allSatisfy(\.isHidden), hasLink() else { throw Failure("Column badges") }
        pane.selectEntry(at: dir)
        let child = pane.columns.child.table
        try await eventually("Child preview") {
            pane.view.layoutSubtreeIfNeeded()
            return child.numberOfRows == 1 && child.bounds.width > 0 &&
                (child.view(atColumn: 0, row: 0, makeIfNecessary: true) as? FileRowCellView)?.gitLabel.stringValue == "U"
        }
        try await recordInspection(pane.view, "Columns")
        child.selectRowIndexes([0], byExtendingSelection: false)
        guard child.sendAction(child.action, to: child.target) else { throw Failure("Column action") }
        try await eventually("Promote column") {
            state.path == folder.path && !state.isLoading && state.primarySelection?.name == "Nested.swift"
        }
        guard table.onColumnArrow?(false) == true else { throw Failure("Column left") }
        try await eventually("Select previous folder") {
            state.path == repo.path && !state.isLoading && state.primarySelection?.name == "Sources"
        }
        guard table.onColumnArrow?(true) == true else { throw Failure("Column right") }
        try await eventually("Column down") { !state.isLoading && state.path == folder.path }
        if let sample = ProcessInfo.processInfo.environment["FILEMAN_TEST_GIT_REPO"] {
            workspace.navigate(state: state, to: .init(deviceId: "local", path: sample, title: nil, sidebarID: nil),
                               recordHistory: false)
            for style: PaneViewMode in [.columns, .list, .grid] {
                workspace.setViewMode(style)
                try await eventually("Clean, modified, untracked \(style)") {
                    pane.view.layoutSubtreeIfNeeded()
                    guard !state.isLoading, state.entries.count == 3, state.git?.entries["modified.txt"] == .modified else { return false }
                    for (name, expected) in [("modified.txt", "M"), ("new.txt", "U"), ("clean.txt", "")] {
                        guard let i = state.entries.firstIndex(where: { $0.name == name }) else { return false }
                        let label = style == .grid ?
                            (grid.item(at: IndexPath(item: i, section: 0))?.view as? FileGridItemView)?.gitLabel : row(i)?.gitLabel
                        if label?.stringValue != expected || label?.isHidden != expected.isEmpty { return false }
                    }
                    return true
                }
            }
            print("FILEMAN_GIT_VIEWS_PASS clean modified untracked list grid columns")
        }
        controller.showListAction(nil)
        guard table.tableColumns.filter({ !$0.isHidden }).map({ $0.identifier.rawValue }) == expectedListColumns,
              pane.columns.child.path == nil,
              pane.columns.parent.path == nil else { throw Failure("Column reset") }
        print("FILEMAN_COLUMNS_PASS palette link target Git parent child promote arrows reset")
        workspace.navigate(state: state, to: original, recordHistory: false)
        workspace.setViewMode(mode)
        try await eventually("Git cleared") { !state.isLoading && state.git == nil && pane.branchLabel.isHidden }
        try fm.removeItem(at: repo)
        workspace.refreshVisible()
        try await eventually("Git cleanup") { !state.isLoading && !state.entries.contains { $0.path == repo.path } }
        print("FILEMAN_GIT_PALETTE_UI_PASS local grid list untracked branch watch ignored fuzzy path command keys")
    }
}
