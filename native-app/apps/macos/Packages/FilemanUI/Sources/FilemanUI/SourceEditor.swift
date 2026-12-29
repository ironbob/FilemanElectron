import AppKit
import FilemanCoreFFI
import FilemanHost
import SwiftUI
import WebKit

@MainActor
enum SourceEditor {
    @discardableResult static func find(in container: NSView) -> Bool {
        if let editor = container as? EditorWebView {
            editor.window?.makeFirstResponder(editor)
            editor.evaluateJavaScript("window.fileman?.command('find')", completionHandler: nil)
            return true
        }
        return container.subviews.contains { find(in: $0) }
    }

    static func containsFocus(_ responder: NSResponder?) -> Bool {
        var next = responder as? NSView
        while let view = next {
            if view is EditorWebView { return true }
            next = view.superview
        }
        return false
    }

    static func present(_ file: ToolFile, in window: NSWindow, hit: ContentHit? = nil, saved: @escaping () -> Void) {
        guard window.attachedSheet == nil else { return }
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        panel.title = (file.path as NSString).lastPathComponent
        panel.isReleasedWhenClosed = false
        panel.contentViewController = NSHostingController(rootView: SourceSheet(model: SourceBuffer(file, hit: hit) {
            [weak panel] changed in
            if let panel { panel.sheetParent?.endSheet(panel) }
            if changed {
                NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
                saved()
            }
        }))
        panel.setContentSize(NSSize(width: max(720, window.frame.width * 0.85), height: max(430, window.frame.height * 0.78)))
        window.beginSheet(panel) { [weak panel] _ in panel?.contentViewController = nil }
    }
}

/// Only the native side owns the destination and the original file identity.
private struct SourceDocument: Sendable {
    static let limit = 10 * 1024 * 1024
    let draft: ByteDraft
    let encoding: String.Encoding
    let prefix: Data
    let text: String
    let lineEnding: String
    var encodingName: String {
        if encoding == .utf16LittleEndian { return "UTF-16 LE" }
        if encoding == .utf16BigEndian { return "UTF-16 BE" }
        return prefix.isEmpty ? "UTF-8" : "UTF-8 BOM"
    }

    @concurrent static func load(_ file: ToolFile) async throws -> Self {
        let draft = try await ByteDraft.load(file)
        let bytes = draft.original
        guard bytes.count <= limit else { throw CoreError.fileTooLarge(maxBytes: UInt64(limit)) }
        let encoding: String.Encoding
        let skip: Int
        if bytes.starts(with: [0xff, 0xfe]) { encoding = .utf16LittleEndian; skip = 2 }
        else if bytes.starts(with: [0xfe, 0xff]) { encoding = .utf16BigEndian; skip = 2 }
        else { encoding = .utf8; skip = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0 }
        let payload = bytes.dropFirst(skip)
        guard let text = String(data: payload, encoding: encoding), !text.utf8.contains(0),
              text.data(using: encoding) == payload else {
            throw CoreError.unsupportedCapability("UTF-8 / UTF-16 BOM")
        }
        let first = text.first { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
        return Self(draft: draft, encoding: encoding, prefix: bytes.prefix(skip), text: text,
                    lineEnding: first.map { String($0) } ?? "\n")
    }

    // Monaco returns LF. Carry over the source's line separators, including
    // mixed line endings, using its first separator for additional lines.
    @concurrent func save(_ value: String) async throws -> Bool {
        var output = value
        if text.utf8.contains(13) {
            let input = text as NSString
            var start = 0
            output = ""
            output.reserveCapacity(value.utf8.count)
            var cursor = value.startIndex
            while let end = value[cursor...].firstIndex(of: "\n") {
                output += value[cursor..<end]
                var separator = lineEnding
                if start < input.length {
                    var next = 0
                    var contentEnd = 0
                    input.getLineStart(nil, end: &next, contentsEnd: &contentEnd,
                                       for: NSRange(location: start, length: 0))
                    if next > contentEnd {
                        let token = input.substring(with: NSRange(location: contentEnd, length: next - contentEnd))
                        if token == "\r\n" || token == "\r" || token == "\n" { separator = token }
                    }
                    start = next
                }
                output += separator
                cursor = value.index(after: end)
            }
            output += value[cursor...]
        }
        guard let data = output.data(using: encoding), prefix.count + data.count <= Self.limit else {
            throw CoreError.fileTooLarge(maxBytes: UInt64(Self.limit))
        }
        let bytes = prefix + data
        guard bytes != draft.original else { return false }
        _ = try await draft.commit(bytes)
        return true
    }
}

@MainActor @Observable
private final class SourceBuffer: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let file: ToolFile
    let hit: ContentHit?
    let preview: ReaderInput?
    let finish: (Bool) -> Void
    private let page = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Monaco")
    @ObservationIgnored weak var browser: WKWebView?
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var document: SourceDocument?
    private var navigated = false
    var loading = true
    var ready = false
    var saving = false
    var changed = false
    var confirm = false
    var issue = ""

    init(_ file: ToolFile, hit: ContentHit? = nil, preview: ReaderInput? = nil, finish: @escaping (Bool) -> Void) {
        self.file = file
        self.hit = hit
        self.preview = preview
        self.finish = finish
        super.init()
    }

    func attach(_ view: WKWebView) {
        browser = view
        view.navigationDelegate = self
        view.configuration.userContentController.add(self, name: "filemanEditor")
        guard let page else {
            Task { self.failed() }
            return
        }
        view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    }

    func detach(_ view: WKWebView) {
        reader?.cancel()
        reader = nil
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "filemanEditor")
        view.stopLoading()
        view.evaluateJavaScript("window.fileman?.dispose()", completionHandler: nil)
        browser = nil
        document = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard !navigated, action.targetFrame?.isMainFrame == true,
              let page, action.request.url?.standardizedFileURL == page.standardizedFileURL else { return .cancel }
        navigated = true
        return .allow
    }

    private var labels: [String: String] {
        ["locale": L10n.language == .zhHans ? "zh-CN" : "en", "syntax": L10n.t("native.source.syntax"),
         "wrap": L10n.t("native.source.wrap"), "numbers": L10n.t("native.source.lines"),
         "minimap": L10n.t("native.source.map"), "diff": L10n.t("native.source.diff"),
         "copy": L10n.t("native.file.copy"), "exportFull": L10n.t(preview?.partial == true ? "native.source.exportLoaded" : "native.source.exportFull"),
         "exportSelection": L10n.t("native.source.exportSelection"),
         "goto": L10n.t("native.source.go"), "find": L10n.t("native.doc.find"),
         "replace": L10n.t("native.source.replace"), "line": L10n.t("native.source.line"),
         "column": L10n.t("native.source.column"), "undo": cmp("undoEdit"), "redo": cmp("redoEdit")]
    }

    @ObservationIgnored private var paletteMode: AppearanceMode?

    func updatePalette(_ theme: FilemanTheme) {
        guard ready, let browser, paletteMode != theme.mode else { return }
        paletteMode = theme.mode
        let palette = theme.editorPalette
        browser.callAsyncJavaScript("window.fileman.setPalette(palette)", arguments: ["palette": palette],
                                    in: nil, in: .page, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === browser, webView.url?.standardizedFileURL == page?.standardizedFileURL else { failed(); return }
        reader = Task { [weak self, weak webView, file, preview, hit] in
            do {
                let text: String
                let encoding: String
                if let preview {
                    text = try await preview.load()
                    encoding = L10n.t("native.source.readOnly")
                } else {
                    let snapshot = try await SourceDocument.load(file)
                    self?.document = snapshot
                    text = snapshot.text
                    encoding = snapshot.encodingName
                }
                guard let self, let webView, !Task.isCancelled, webView === self.browser else { return }
                var location: [String: Any] = [:]
                if let hit {
                    location = ["line": hit.line, "column": hit.column, "length": hit.length,
                                "expected": (hit.text as NSString).substring(with: hit.highlight)]
                }
                let arguments: [String: Any] = ["text": text, "filename": (file.path as NSString).lastPathComponent,
                    "encoding": encoding, "labels": self.labels, "readOnly": preview != nil, "location": location]
                webView.callAsyncJavaScript("window.fileman.openDocument(text, filename, encoding, labels, readOnly, location); return true",
                                            arguments: arguments, in: nil, in: .page) { [weak self, weak webView] result in
                    guard let self, let webView, webView === self.browser else { return }
                    guard case .success = result else { self.failed(hit == nil ? nil : L10n.t("native.grep.stale")); return }
                    self.loading = false
                    self.ready = true
                    self.updatePalette(.current)
                    if preview == nil { webView.window?.makeFirstResponder(webView) }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.failed(inspectionError(error))
            }
        }
    }

    private func failed(_ message: String? = nil) {
        reader?.cancel()
        ready = false
        loading = false
        issue = message ?? L10n.t("native.source.unavailable")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed(L10n.t("native.source.interrupted")) }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let browser, message.webView === browser, message.frameInfo.isMainFrame,
              browser.url?.standardizedFileURL == page?.standardizedFileURL,
              let action = message.body as? String else { return }
        if ["copy", "exportFull", "exportSelection"].contains(action) {
            output(action)
            return
        }
        guard preview == nil || action == "cancel" else { return }
        switch action {
        case "changed": changed = true
        case "clean": changed = false
        case "save": save()
        case "cancel": cancel()
        default: break
        }
    }

    private func report(_ message: String) {
        browser?.callAsyncJavaScript("window.fileman.notify(text)", arguments: ["text": message],
                                     in: nil, in: .page, completionHandler: nil)
    }

    private func output(_ kind: String) {
        guard ready, !saving, let browser, let window = browser.window, window.attachedSheet == nil else { return }
        browser.callAsyncJavaScript("return window.fileman.output(kind)", arguments: ["kind": kind],
                                    in: nil, in: .page) { [weak self, weak browser, weak window] result in
            guard let self, let browser, browser === self.browser, let window, window.attachedSheet == nil else { return }
            guard case let .success(value) = result, let text = value as? String, !text.isEmpty else { return }
            if kind == "copy" {
                SystemPasteboardService.shared.copyString(text)
                self.report(L10n.t("native.structured.copied"))
                return
            }
            let panel = NSSavePanel()
            let name = (self.file.path as NSString).lastPathComponent as NSString
            let ext = name.pathExtension.isEmpty ? "txt" : name.pathExtension
            let suffix = kind == "exportSelection" ? ".selection" : (self.preview?.partial == true ? ".partial" : ".copy")
            let stem = name.deletingPathExtension + suffix
            let folder: URL?
            if case .file(let url, true)? = self.preview {
                folder = url.deletingLastPathComponent()
            } else if self.preview == nil && self.file.deviceID == "local" {
                folder = URL(fileURLWithPath: self.file.path).deletingLastPathComponent()
            } else {
                folder = nil
            }
            var filename = stem + "." + ext
            if let folder, !folder.path.hasPrefix(NSTemporaryDirectory()) {
                panel.directoryURL = folder
                var number = 2
                while FileManager.default.fileExists(atPath: folder.appendingPathComponent(filename).path) {
                    filename = "\(stem).\(number).\(ext)"
                    number += 1
                }
            }
            panel.nameFieldStringValue = filename
            panel.message = L10n.t("native.logs.exclusive")
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                do {
                    try Data(text.utf8).write(to: url, options: .withoutOverwriting)
                    self?.report(L10n.t("native.logs.exported"))
                    NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
                } catch { self?.report(error.localizedDescription) }
            }
        }
    }

    func cancel() {
        guard !saving else { return }
        if changed { confirm = true } else { finish(false) }
    }

    func save() {
        guard preview == nil, ready, changed, !saving, !confirm, let browser, let document else { return }
        saving = true
        issue = ""
        browser.callAsyncJavaScript("return window.fileman.snapshot()", arguments: [:], in: nil, in: .page) {
            [weak self, weak browser] result in
            guard let self, let browser, browser === self.browser else { return }
            guard case let .success(raw) = result, let content = raw as? String else {
                self.saving = false
                self.issue = L10n.t("native.source.readFailed")
                browser.evaluateJavaScript("window.fileman?.unlock()", completionHandler: nil)
                return
            }
            Task {
                do {
                    let saved = try await document.save(content)
                    self.finish(saved)
                } catch {
                    self.issue = inspectionError(error)
                    self.saving = false
                    browser.evaluateJavaScript("window.fileman?.unlock()", completionHandler: nil)
                }
            }
        }
    }
}

private final class EditorWebView: WKWebView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let action: String
        switch (modifiers, event.keyCode) {
        case (.command, 3): action = "find"
        case (.command, 37): action = "goto"
        case (.command, 24), ([.command, .shift], 24): action = "larger"
        case (.command, 27): action = "smaller"
        case (.command, 29): action = "resetSize"
        case ([.command, .option], 3): action = "replace"
        case (.command, 6): action = "undo"
        case ([.command, .shift], 6): action = "redo"
        case (.command, 1): action = "save"
        case (.command, 13): action = "cancel"
        default: return super.performKeyEquivalent(with: event)
        }
        callAsyncJavaScript("window.fileman?.command(action)", arguments: ["action": action],
                            in: nil, in: .page, completionHandler: nil)
        return true
    }
}

private struct MonacoView: NSViewRepresentable {
    @ObservedObject private var appearance = AppearanceManager.shared
    let buffer: SourceBuffer
    func makeCoordinator() -> SourceBuffer { buffer }
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = EditorWebView(frame: .zero, configuration: config)
        view.allowsBackForwardNavigationGestures = false
        view.allowsLinkPreview = false
        buffer.attach(view)
        return view
    }
    func updateNSView(_ nsView: WKWebView, context: Context) {
        buffer.updatePalette(appearance.theme)
    }
    static func dismantleNSView(_ view: WKWebView, coordinator: SourceBuffer) { coordinator.detach(view) }
}

private struct SourceSheet: View {
    @Bindable var model: SourceBuffer

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                MonacoView(buffer: model)
                if model.loading { ProgressView() }
            }
            if !model.issue.isEmpty {
                Text(model.issue).foregroundStyle(.red).textSelection(.enabled).padding(10)
            }
            HStack {
                if model.saving { ProgressView().controlSize(.small) }
                Text(cmp("backupHint")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Button(L10n.t("native.file.cancel")) { model.cancel() }.disabled(model.saving)
                    .keyboardShortcut("w", modifiers: .command)
                Button(cmp("saveBackup")) { model.save() }.keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent).disabled(!model.ready || model.saving || !model.changed)
            }.padding(12)
        }.frame(minWidth: 700, minHeight: 390)
        .themePanel()
        .interactiveDismissDisabled()
        .confirmationDialog(L10n.t("native.source.discard"), isPresented: $model.confirm, titleVisibility: .visible) {
            Button(cmp("saveBackup")) { model.confirm = false; model.save() }.disabled(!model.ready)
            Button(L10n.t("native.source.discard"), role: .destructive) { model.finish(false) }
            Button(L10n.t("native.file.cancel"), role: .cancel) {}
        }
    }
}

extension FilemanTheme {
    @MainActor var editorPalette: [String: String] {
        let theme = self
        func hex(_ color: NSColor) -> String {
            let rgb = color.usingColorSpace(.sRGB) ?? color
            return String(format: "#%02x%02x%02x", Int((rgb.redComponent * 255).rounded()),
                          Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
        }
        return theme.themed ? [
            "base": theme.mode.nsAppearance?.name == .darkAqua ? "vs-dark" : "vs",
            "background": hex(theme.surface), "chrome": hex(theme.chrome),
            "ink": hex(theme.ink), "accent": hex(theme.accent)
        ] : [:]
    }
}

enum ReaderInput: Sendable {
    case file(URL, original: Bool)
    case content(String, partial: Bool = false)

    var partial: Bool {
        if case .content(_, let partial) = self { return partial }
        return false
    }

    @concurrent func load() async throws -> String {
        switch self {
        case .content(let text, _): return text
        case .file(let url, _):
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw CoreError.io(url.lastPathComponent) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= SourceDocument.limit else {
                throw CoreError.fileTooLarge(maxBytes: UInt64(SourceDocument.limit))
            }
            let data = try handle.read(upToCount: SourceDocument.limit + 1) ?? Data()
            guard data.count == info.st_size else { throw CoreError.io("File changed") }
            return try TextComparison.decode(data)
        }
    }
}

struct SourceReader<Fallback: View>: View {
    @State private var buffer: SourceBuffer
    let fallback: Fallback

    init(name: String, input: ReaderInput, hit: ContentHit? = nil, close: @escaping () -> Void = {},
         @ViewBuilder fallback: () -> Fallback) {
        _buffer = State(initialValue: SourceBuffer(ToolFile(path: name), hit: hit, preview: input) { _ in close() })
        self.fallback = fallback()
    }

    var body: some View {
        if buffer.issue.isEmpty {
            ZStack {
                MonacoView(buffer: buffer)
                if buffer.loading { ProgressView() }
            }
        } else {
            fallback
        }
    }
}

struct TextSourcePreview: View {
    let file: URL
    let original: Bool
    let name: String
    let edit: (() -> Void)?
    let analyze: () -> Void
    let close: () -> Void
    var hit: ContentHit? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(L10n.t("native.file.analyzeText"), action: analyze)
                if let edit { Button(L10n.t("native.file.editText"), action: edit).help("⌘E") }
            }.padding(10).padding(.trailing, 34)
            SourceReader(name: name, input: .file(file, original: original), hit: hit, close: close) {
                ProgressView().task { analyze() }
            }
        }.themePanel()
    }
}
