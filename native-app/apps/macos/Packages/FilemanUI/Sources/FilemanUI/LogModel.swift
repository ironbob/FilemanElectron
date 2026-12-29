import AppKit
import FilemanCoreFFI
import FilemanHost
import Observation

@MainActor @Observable
final class LogModel {
    static func accepts(_ entry: FileEntry) -> Bool {
        entry.kind == .file && FileKindRegistry.resolve(entry.name)?.kind == "text"
    }

    let library: LogLibrary
    let large: Bool
    let clipboard: SystemPasteboardService
    weak var grid: LogGrid?
    var editOriginal: (() -> Void)?
    var query = "" { didSet { schedule() } }
    var invert = false { didSet { schedule() } }
    var expanded = false { didSet { schedule() } }
    var radius = 3 { didSet { schedule() } }
    var selected = IndexSet()
    var initialRow: Int?
    private(set) var result: LogAnalysis?
    private(set) var applied = ""
    private(set) var colorID: UUID?
    private(set) var colors: LogColors?
    private(set) var revision = 0
    private(set) var busy = true
    private(set) var writing = false
    private(set) var issue: String?
    var notice: String?
    var editor = false
    var levels = false
    var editingID: UUID?
    var draft = LogScheme(name: "", rules: [])
    var colorNavigation = false
    private(set) var deviceID: String?
    private var loading: Task<Void, Never>?
    private var filtering: Task<Void, Never>?
    private var navigating: Task<Void, Never>?
    private var operation: Task<Void, Never>?

    init(deviceID: String, library: LogLibrary, clipboard: SystemPasteboardService) {
        self.library = library
        self.clipboard = clipboard
        self.deviceID = deviceID
        large = false
        if let active = library.activeID { activate(active) }
        refreshDeviceLog()
    }

    func refreshDeviceLog() {
        guard let deviceID, !writing else { return }
        loading?.cancel()
        filtering?.cancel()
        navigating?.cancel()
        busy = true
        issue = nil
        notice = nil
        loading = Task { [weak self] in
            do {
                let snapshot = try await LogAnalysis.deviceSnapshot(deviceID)
                guard let self, !Task.isCancelled else { return }
                self.filtering?.cancel()
                self.navigating?.cancel()
                self.selected = []
                self.result = snapshot
                self.applied = ""
                self.revision += 1
                self.busy = false
                self.issue = nil
                if !self.query.isEmpty || self.invert { self.schedule(immediate: true) }
            } catch {
                guard let self, !Task.isCancelled else { return }
                switch error as? CoreError {
                case .io("LOG_CAPTURE_EMPTY"): self.issue = logLabel("deviceEmpty")
                case .deviceOffline: self.issue = L10n.t("native.devices.offline")
                default: self.issue = logLabel("deviceFailed")
                }
                self.busy = false
            }
        }
    }

    init(url: URL, size: UInt64, library: LogLibrary, clipboard: SystemPasteboardService, line: Int? = nil) {
        initialRow = line.map { max(0, $0 - 1) }
        self.library = library
        self.clipboard = clipboard
        large = size > 100_000_000
        if let active = library.activeID { activate(active) }
        loading = Task { [weak self] in
            do {
                let doc = try await LogAnalysis.open(url)
                guard !Task.isCancelled, let self else { return }
                self.result = doc
                self.busy = false
                if !self.query.isEmpty { self.schedule(immediate: true) }
            } catch {
                guard !Task.isCancelled else { return }
                if case CoreError.fileTooLarge = error { self?.issue = logLabel("sizeLimit") }
                else { self?.issue = inspectionError(error) }
                self?.busy = false
            }
        }
    }

    func close() {
        loading?.cancel()
        filtering?.cancel()
        navigating?.cancel()
        operation?.cancel()
        grid?.stop()
        result = nil
    }

    func schedule(immediate: Bool = false) {
        filtering?.cancel()
        navigating?.cancel()
        guard let result else { return }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let levels = library.levels, invert = invert, radius = expanded ? radius : 0
        busy = true
        notice = nil
        filtering = Task { [weak self] in
            defer { if !Task.isCancelled { self?.busy = false } }
            do {
                if !immediate && !query.isEmpty { try await Task.sleep(for: .milliseconds(240)) }
                let filtered = try await result.filter(query, levels: levels, invert: invert, context: radius)
                guard let self, !Task.isCancelled else { return }
                self.issue = nil
                self.selected = []
                self.applied = query
                self.result = filtered
                self.library.record(query)
            } catch {
                guard !Task.isCancelled else { return }
                if case CoreError.io(let detail) = error { self?.issue = detail }
                else { self?.issue = inspectionError(error) }
            }
        }
    }

    func setColors(_ palette: LogColors?) {
        navigating?.cancel()
        colors = palette
        revision += 1
    }

    func activate(_ id: UUID?) {
        do {
            let scheme = library.item(id)
            setColors(try scheme.map { try LogColors(json: $0.scheme.json()) })
            colorID = scheme?.id
            library.remember(colorID)
            colorNavigation = false
            notice = nil
        } catch { notice = inspectionError(error) }
    }

    func edit(copy: Bool = false, new: Bool = false) {
        editingID = new || copy ? nil : colorID
        draft = (!new ? library.item(colorID)?.scheme : nil)
            ?? LogScheme(name: L10n.t("native.logs.new"), rules: [LogRule()])
        if copy { draft.name += " " + L10n.t("native.structured.copy") }
        editor = true
    }

    func jump(_ backwards: Bool) {
        navigating?.cancel()
        guard let result else { return }
        let start = (backwards ? selected.first : selected.last) ?? -1
        let palette = colorNavigation || applied.isEmpty ? colors : nil
        notice = nil
        navigating = Task { [weak self] in
            do {
                let row = try await result.jump(from: start, backwards: backwards, colors: palette)
                guard let self, !Task.isCancelled else { return }
                if let row { self.grid?.focus(row) }
                else { self.notice = L10n.t("native.logs.none") }
            } catch { if !Task.isCancelled { self?.notice = inspectionError(error) } }
        }
    }

    func output(selection: Bool, to destination: URL? = nil) {
        guard !writing, let result, result.count > 0, !selection || !selected.isEmpty else { return }
        let rows = selection ? selected : nil
        writing = true
        notice = nil
        operation = Task { [weak self] in
            defer { if !Task.isCancelled { self?.writing = false } }
            do {
                let text = try await result.output(rows, to: destination)
                guard !Task.isCancelled else { return }
                if destination == nil { self?.clipboard.copyString(text) }
                self?.notice = L10n.t(destination == nil ? "native.structured.copied" : "native.logs.exported")
            } catch {
                guard !Task.isCancelled else { return }
                if case CoreError.fileTooLarge = error { self?.notice = L10n.t("native.logs.copyLimit") }
                else { self?.notice = inspectionError(error) }
            }
        }
    }

    func savePanel(scheme: LogScheme? = nil, selection: Bool = false) {
        guard let window = grid?.window else { return }
        let panel = NSSavePanel()
        if scheme != nil {
            panel.nameFieldStringValue = "Colors.json"
        } else if deviceID != nil {
            let stamp = Date.now.ISO8601Format().replacingOccurrences(of: ":", with: "-")
            panel.nameFieldStringValue = "Device-\(stamp).log"
        } else {
            panel.nameFieldStringValue = "Filtered.txt"
        }
        panel.message = L10n.t("native.logs.exclusive")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            if let scheme {
                Task {
                    do {
                        try await scheme.export(to: url)
                        self.notice = L10n.t("native.logs.exported")
                    } catch { self.notice = inspectionError(error) }
                }
            } else { self.output(selection: selection, to: url) }
        }
    }

    func importPanel() {
        guard let window = grid?.window else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            Task {
                do { self.activate(try self.library.save(await LogScheme.read(url))) }
                catch { self.notice = inspectionError(error) }
            }
        }
    }
}
