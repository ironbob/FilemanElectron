import AppKit
import FilemanCoreFFI
import FilemanHost
import SwiftUI

extension LiveWorkspaceVerification {
    static func logPane(_ workspace: WorkspaceViewController) async throws -> LogPane {
        try await eventually("Log document and table") {
            workspace.view.layoutSubtreeIfNeeded()
            guard let pane = previewPart(workspace.view, LogPane.self) else { return false }
            return pane.model.result != nil && pane.model.grid != nil
        }
        guard let pane = previewPart(workspace.view, LogPane.self) else { throw Failure("Log pane") }
        return pane
    }

    static func verifyLogs(_ controller: MainWindowController, defaults: UserDefaults) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let dir = URL(fileURLWithPath: state.path)
        let file = dir.appending(path: "transfer.log")
        let source = (1...40).map { i in
            let text = ["INFO   Session established at 192.0.2.1", "DEBUG  Reading folder /Archive",
                        "WARN   Connection timed out after 5 s", "INFO   Retrying transfer",
                        "ERROR  Server unavailable", "ALERT  Scheduling background sync",
                        "INFO   Waiting for connection", "DEBUG  Queued job #\(i)"]
            return "2026-12-28 09:15:" + String(format: "%02d", i) + "  " + text[(i - 1) % text.count]
        }.joined(separator: "\n")
        let bytes = Data(source.utf8)
        try bytes.write(to: file, options: .withoutOverwriting)
        let board = NSPasteboard.withUniqueName()
        let original = workspace.clipboard
        workspace.clipboard = SystemPasteboardService(pasteboard: board)
        defer { workspace.clipboard = original; board.releaseGlobally() }
        workspace.refreshVisible()
        try await eventually("Log visible") { !state.isLoading && state.entries.contains { $0.path == file.path } }
        guard let entry = state.entries.first(where: { $0.path == file.path }) else { throw Failure("Log fixture") }
        workspace.open(entry: entry)
        let pane = try await logPane(workspace)
        let model = pane.model
        let library = model.library
        guard model.result?.total == 40, let preset = library.presets.first, library.presets.count == 2,
              let table = previewPart(pane, NSTableView.self, id: "logTable") else { throw Failure("Log table") }
        for saved in library.presets { _ = try LogColors(json: saved.scheme.json()) }
        model.activate(preset.id)
        model.radius = 1
        model.expanded = true
        model.query = "co(discarded)"
        model.query = "level(error,warn)"
        try await eventually("Log context") {
            pane.layoutSubtreeIfNeeded()
            return !model.busy && model.result?.hits == 10 && table.numberOfRows == 25
        }
        try await eventually("Log colors") {
            let cell = table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? NSTextField
            guard let value = cell?.attributedStringValue, value.string.contains("WARN") else { return false }
            return value.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil
        }
        library.toggle(model.applied)
        try await recordInspection(pane, "Log")
        model.jump(false)
        try await eventually("Next log") { model.selected == [1] }
        model.output(selection: true)
        try await eventually("Copy log") { !model.writing }
        guard workspace.clipboard.string()?.hasPrefix("3\t2026") == true else { throw Failure("Copy selection") }
        model.jump(true)
        try await eventually("Wrap log") { model.selected == [23] }
        model.selected = []
        table.deselectAll(nil)
        let previous = model.result
        model.query = "co(error"
        try await eventually("Invalid log") { !model.busy && model.issue?.contains("@") == true }
        guard model.result === previous else { throw Failure("Invalid filter cleared result") }
        model.query = "co(no-match)"
        try await eventually("Zero hits") { !model.busy && model.result?.hits == 0 }
        model.query = "level(error)"
        model.expanded = false
        model.invert = true
        try await eventually("Invert results") { !model.busy && model.result?.hits == 35 }
        library.updateLevels(["error": "alert"])
        try await eventually("Extended levels") { !model.busy && model.result?.hits == 30 }
        model.query = ""
        try await eventually("Clear filter") { !model.busy && model.result?.count == 40 }
        guard model.colorID == preset.id else { throw Failure("Lost palette") }
        library.remove(preset.id)
        do {
            try library.save(preset.scheme, replacing: preset.id)
            throw Failure("Editable preset")
        } catch CoreError.readOnlyPath { }
        let saved = try library.save(preset.scheme)
        model.activate(saved)
        model.draft = preset.scheme
        model.draft.rules.append(.init(matchType: "regex", value: "["))
        let (preview, issues) = try await model.draft.preview()
        guard issues.count == 1, preview != nil else { throw Failure("Invalid scheme preview") }
        if ProcessInfo.processInfo.environment["FILEMAN_INSPECTION_SHOTS"] != nil {
            let form = NSHostingView(rootView: LogSchemeEditor(model: model))
            form.frame.size = form.fittingSize
            pane.addSubview(form)
            defer { form.removeFromSuperview() }
            try await Task.sleep(for: .milliseconds(300))
            try await recordInspection(form, "LogColors")
        }
        let json = dir.appending(path: "LogColors.json")
        try await preset.scheme.export(to: json)
        let imported = try library.save(await LogScheme.read(json))
        guard library.item(saved)?.scheme.name != library.item(imported)?.scheme.name else { throw Failure("Duplicate import") }
        do {
            _ = try await LogScheme.read(file)
            throw Failure("Invalid import")
        } catch CoreError.io { }
        library.remove(saved)
        try await eventually("Remove palette") { model.colors == nil && model.colorID == nil }
        let reopened = LogLibrary(defaults: defaults)
        guard reopened.data.schemes.count == 1, reopened.data.history.first == "level(error)",
              reopened.data.favorites == ["level(error,warn)"], reopened.levels["error"]?.last == "alert"
        else { throw Failure("Log preferences") }
        let exported = dir.appending(path: "LogExport.txt")
        model.output(selection: false, to: exported)
        try await eventually("Log export") { !model.writing }
        guard try Data(contentsOf: file) == bytes, try String(contentsOf: exported, encoding: .utf8)
            .split(separator: "\n").count == 40 else { throw Failure("Log export integrity") }
        workspace.closeOverlay()
        workspace.refreshVisible()
        try await eventually("Raw text command") { !state.isLoading && state.entries.contains { $0.path == json.path } }
        guard let row = state.entries.firstIndex(where: { $0.path == json.path }) else { throw Failure("Colors file") }
        workspace.pane(for: state)?.selectEntry(at: row)
        controller.fileCommand(FileCommand.analyzeText.item())
        let raw = try await logPane(workspace).model
        guard raw.result?.count == 1, raw.query.isEmpty, raw.colorID == nil else { throw Failure("Retained log state") }
        workspace.closeOverlay()
        for url in [json, file, exported] { try FileManager.default.removeItem(at: url) }
        workspace.refreshVisible()
        try await eventually("Log cleanup") { !state.isLoading && !state.entries.contains { $0.path == file.path } }
        print("FILEMAN_LOG_UI_PASS preview context history presets colors selection export readonly")
    }

    static func benchmarkLogs(_ controller: MainWindowController) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let file = URL(fileURLWithPath: state.path).appending(path: "100MB.log")
        let line = "2026-12-28 10:30:20 ERROR " + String(repeating: "x", count: 73) + "\n"
        guard line.utf8.count == 100 else { throw Failure("100 byte line") }
        let block = Data(String(repeating: line, count: 1000).utf8)
        try Data().write(to: file, options: .withoutOverwriting)
        let out = try FileHandle(forWritingTo: file)
        for _ in 0..<1000 { try out.write(contentsOf: block) }
        try out.close()
        workspace.refreshVisible()
        try await eventually("Log benchmark file") {
            !state.isLoading && state.entries.contains { $0.path == file.path && $0.size == 100_000_000 }
        }
        guard let entry = state.entries.first(where: { $0.path == file.path }) else { throw Failure("Large log") }
        print("FILEMAN_LOG_BENCH before=\(memory())")
        let start = ContinuousClock.now
        workspace.open(entry: entry)
        let pane = try await logPane(workspace)
        let model = pane.model
        let opened = ContinuousClock.now
        model.activate(model.library.presets.first?.id)
        model.query = "level(error) and not co(debug)"
        model.schedule(immediate: true)
        try await eventually("Log benchmark results") {
            pane.layoutSubtreeIfNeeded()
            return !model.busy && model.result?.hits == 1_000_000 &&
                previewPart(pane, NSTableView.self, id: "logTable")?.numberOfRows == 1_000_000
        }
        let filtered = ContinuousClock.now
        guard let table = previewPart(pane, NSTableView.self, id: "logTable") else { throw Failure("Large log table") }
        for row in [499_999, 25, 999_999] {
            model.grid?.focus(row)
            try await eventually("Log benchmark scroll") {
                table.layoutSubtreeIfNeeded()
                let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTextField
                return cell?.stringValue.contains("\(row + 1)  ◆") == true && table.rows(in: table.visibleRect).contains(row)
            }
        }
        print("FILEMAN_LOG_BENCH_PASS bytes=100000000 rows=1000000 open=\(opened-start) filter=\(filtered-opened) jumps=\(ContinuousClock.now-filtered) \(memory())")
        workspace.closeOverlay()
    }
}
