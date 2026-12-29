import AppKit
import SwiftUI
import FilemanCoreFFI

@MainActor @Observable
final class ComparisonViewer {
    enum Mode { case text, image, metadata }
    private let core: LiveFilemanCore
    var pair: ComparisonPair
    var reversed = false
    var kind: Mode { Self.mode(pair) }
    var notice: String?
    var draft: ComparisonDraft?
    var backup: URL?
    var backupDevice = "local"
    var useMonaco = true
    var writable: (ToolFile) -> Bool = { $0.deviceID == "local" }

    func canEdit(right: Bool) -> Bool {
        guard let a = pair.left, let b = pair.right, a.file != b.file,
              !stale, worker == nil, draft == nil else { return false }
        return writable((right ? b : a).file)
    }
    var didSave: (() -> Void)?

    func canAdopt(toRight: Bool) -> Bool {
        guard let a = pair.left, let b = pair.right, a.file != b.file,
              !stale, worker == nil, draft == nil, text?.blocks.indices.contains(current) == true else { return false }
        return canEdit(right: toRight)
    }

    func adopt(toRight: Bool) {
        guard canAdopt(toRight: toRight), let text else { return }
        notice = nil
        worker = Task { [pair,current,encodings] in
            do {
                let patch = try await ComparisonPatch.prepare(core: core, pair: pair, text: text, block: current,
                                                              toRight: toRight, encoding: encodings[toRight ? 1 : 0],
                                                              sourceEncoding: encodings[toRight ? 0 : 1])
                guard !Task.isCancelled else { return }
                draft = ComparisonDraft(patch, toRight: toRight)
            } catch {
                guard !Task.isCancelled else { return }
                notice = inspectionError(error)
            }
            worker = nil
        }
    }

    func editSide(right: Bool, merge: Bool) {
        guard let text, let a = pair.left, let b = pair.right, worker == nil, !stale,
              canEdit(right: right), a.file != b.file else { return }
        var base: URL?
        if merge {
            let panel = NSOpenPanel()
            panel.message = cmp("ancestor")
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let url = panel.url else { return }
            base = url
        }
        notice = nil
        worker = Task { [pair,encodings,base] in
            defer { if !Task.isCancelled { worker = nil } }
            do {
                let proposed: String
                if let base { proposed = try await text.merge(base: base) }
                else { proposed = (right ? text.right : text.left).joined(separator: "\n") }
                let patch = try await ComparisonPatch.prepare(core: core, pair: pair, text: text, block: 0,
                    toRight: right, encoding: encodings[right ? 1 : 0], replacement: proposed,
                    sourceEncoding: encodings[right ? 0 : 1])
                guard !Task.isCancelled else { return }
                let editor = ComparisonDraft(patch, toRight: right)
                editor.title = cmp(merge ? "merge" : (right ? "editRight" : "editLeft"))
                editor.merge = merge
                editor.changed = !patch.previous.utf8.elementsEqual(proposed.utf8)
                if merge, proposed.contains("<<<<<<< FILEMAN LEFT") {
                    editor.issue = cmp("conflicts")
                    editor.editor.setSelectedRange((proposed as NSString).range(of: "<<<<<<< FILEMAN LEFT"))
                }
                draft = editor
            } catch { if !Task.isCancelled { notice = inspectionError(error) } }
        }
    }

    func saveDraft() {
        guard let draft, !draft.saving, draft.changed else { return }
        if draft.merge && ["<<<<<<< FILEMAN LEFT", "||||||| FILEMAN BASE", ">>>>>>> FILEMAN RIGHT"].contains(where: { draft.editor.string.contains($0) }) {
            draft.issue = cmp("conflicts")
            return
        }
        draft.saving = true
        draft.issue = nil
        let value = draft.editor.string
        Task {
            do {
                let path = try await draft.patch.save(value)
                guard self.draft === draft else { return }
                self.draft = nil
                backupDevice = draft.patch.deviceID
                backup = path
                NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
                didSave?()
                load()
            } catch {
                draft.saving = false
                draft.issue = inspectionError(error)
            }
        }
    }
    var worker: Task<Void, Never>?
    var text: TextComparison?
    var pictures: ComparisonPictures?
    var current = 0
    var projection = DiffProjection()
    var inline = false { didSet { reproject() } }
    var contextOnly = false { didSet { reproject() } }
    var ignoreCase = false { didSet { if ignoreCase != oldValue { load() } } }
    var encodings = [ComparisonEncoding.automatic, .automatic] {
        didSet { if encodings != oldValue && !swapping { load() } }
    }
    private var swapping = false
    var query = "" { didSet { if query != oldValue { search() } } }
    var hits = [Int]()
    var hitIndex = 0
    var hitRow: Int? { hits.indices.contains(hitIndex) ? hits[hitIndex] : nil }
    private var searchTask: Task<Void, Never>?

    func find(_ delta: Int) {
        guard !hits.isEmpty else { return }
        hitIndex = (hitIndex + delta + hits.count) % hits.count
    }

    private func reproject() {
        projection = DiffProjection(text, inline: inline, contextOnly: contextOnly)
        search()
    }

    private func search() {
        searchTask?.cancel()
        hits = []
        hitIndex = 0
        guard !query.isEmpty, let text else { return }
        searchTask = Task { [weak self, projection, query] in
            do {
                try await Task.sleep(for: .milliseconds(120))
                let result = try await projection.matches(query, in: text)
                try Task.checkCancellation()
                self?.hits = result
            } catch { return }
        }
    }
    var wrap = false
    var whitespace = false
    var trim = false { didSet { if trim != oldValue { load() } } }
    var result: ComparisonStatus?
    var invalidated: ((String) -> Void)?
    var stale = false
    private(set) var version = UUID()

    func checkFreshness() async {
        guard !stale, worker == nil, draft == nil else { return }
        let request = version
        do {
            let run = try core.beginTool()
            for item in [pair.left, pair.right].compactMap({ $0 }) {
                guard try await run.inspectForComparison(item.file) == item else { throw CoreError.io(cmp("changed")) }
            }
        } catch {
            guard !Task.isCancelled, version == request, worker == nil else { return }
            stale = true
            result = nil
            let detail = inspectionError(error) + " · " + cmp("retry")
            notice = detail
            invalidated?(detail)
        }
    }
    var progress = ""

    init(core: LiveFilemanCore, pair: ComparisonPair) {
        self.core = core
        self.pair = pair
    }

    static func mode(_ pair: ComparisonPair) -> Mode {
        let kinds = [pair.left, pair.right].compactMap { $0 }.map { FileKindRegistry.resolve($0.name)?.kind ?? "unknown" }
        if kinds.allSatisfy({ $0 == "image" }) { return .image }
        if kinds.allSatisfy({ $0 == "text" || $0 == "unknown" }) { return .text }
        return .metadata
    }

    func cancel() {
        version = UUID()
        if draft?.saving != true { draft = nil }
        searchTask?.cancel()
        worker?.cancel()
        worker = nil
        pictures?.cancel()
        progress = ""
    }

    func swap() {
        reversed.toggle()
        swapping = true
        encodings.swapAt(0, 1)
        swapping = false
        pair = .init(left: pair.right, right: pair.left, status: pair.status)
        load()
    }

    func step(_ delta: Int) {
        guard let count = text?.blocks.count, count > 0 else { return }
        current = (current + delta + count) % count
    }

    func verify() {
        guard let a = pair.left, let b = pair.right, worker == nil, !stale else { return }
        notice = nil
        result = nil
        worker = Task {
            do {
                let equal = try await core.beginTool().verifyPair(a,b) { [weak self] value in
                    Task { @MainActor in
                        if self?.worker != nil {
                            self?.progress = "\(value.index + 1)/2  " + Format.bytes(value.completed) + " / " + Format.bytes(value.total)
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                result = equal ? .equal : .different
            } catch {
                guard !Task.isCancelled else { return }
                notice = inspectionError(error)
            }
            worker = nil
            progress = ""
        }
    }

    func load() {
        cancel()
        stale = false
        result = nil
        notice = nil
        current = 0
        text = nil
        projection = DiffProjection()
        pictures = nil
        hits = []
        worker = Task { [pair,trim,ignoreCase,encodings] in
            do {
                let run = try core.beginTool()
                @MainActor func updated(_ item: ComparisonItem?) async throws -> ComparisonItem? {
                    guard let item else { return nil }
                    let fresh = try await run.inspectForComparison(item.file)
                    guard fresh.kind == .file else { throw CoreError.io(cmp("changed")) }
                    return fresh
                }
                let a = try await updated(pair.left)
                let b = try await updated(pair.right)
                try Task.checkCancellation()
                if a != pair.left || b != pair.right { invalidated?(cmp("changed")) }
                self.pair = .init(left: a, right: b, status: pair.status)
                switch kind {
                case .text:
                    let comparison = try await Self.compare(core, a, b, trim, ignoreCase, encodings)
                    try Task.checkCancellation()
                    text = comparison
                    reproject()
                case .image:
                    let images = try await Self.decode(core,a,b)
                    try Task.checkCancellation()
                    pictures = ComparisonPictures(images.0, images.1)
                case .metadata: break
                }
                if let a, try await run.inspectForComparison(a.file) != a { throw CoreError.io(cmp("changed")) }
            } catch {
                guard !Task.isCancelled else { return }
                notice = inspectionError(error)
                pictures = nil
                text = nil
            }
            if !Task.isCancelled { worker = nil }
        }
    }

    @concurrent private static func compare(_ core: LiveFilemanCore, _ a: ComparisonItem?, _ b: ComparisonItem?,
                                            _ trim: Bool, _ ignoreCase: Bool,
                                            _ encodings: [ComparisonEncoding]) async throws -> TextComparison {
        func string(_ item: ComparisonItem?, _ encoding: ComparisonEncoding) async throws -> String {
            guard let item else { return "" }
            let data = try await core.comparisonData(item, limit: 10 * 1024 * 1024)
            return try TextComparison.decode(data, as: encoding)
        }
        let left = try await string(a, encodings[0])
        let right = try await string(b, encodings[1])
        try Task.checkCancellation()
        return try TextComparison(left: left, right: right, trim: trim, ignoreCase: ignoreCase)
    }

    @concurrent private static func decode(_ core: LiveFilemanCore, _ a: ComparisonItem?, _ b: ComparisonItem?) async throws
        -> (CompareBitmap, CompareBitmap) {
        func picture(_ item: ComparisonItem?) async throws -> CompareBitmap {
            guard let item else { return try CompareBitmap(blank: true) }
            let data = try await core.comparisonData(item, limit: 64 * 1024 * 1024)
            try Task.checkCancellation()
            return try CompareBitmap(data: data)
        }
        return try await (picture(a), picture(b))
    }
}
