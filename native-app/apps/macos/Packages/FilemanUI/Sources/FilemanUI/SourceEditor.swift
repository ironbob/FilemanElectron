import AppKit
import FilemanCoreFFI
import SwiftUI
import WebKit

@MainActor
enum SourceEditor {
    static func present(_ file: ToolFile, in window: NSWindow, saved: @escaping () -> Void) {
        guard window.attachedSheet == nil else { return }
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        panel.title = (file.path as NSString).lastPathComponent
        panel.isReleasedWhenClosed = false
        panel.contentViewController = NSHostingController(rootView: SourceSheet(model: SourceBuffer(file) {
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

    init(_ file: ToolFile, finish: @escaping (Bool) -> Void) {
        self.file = file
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
         "goto": L10n.t("native.source.go"), "find": L10n.t("native.doc.find"),
         "replace": L10n.t("native.source.replace"), "line": L10n.t("native.source.line"),
         "column": L10n.t("native.source.column"), "undo": cmp("undoEdit"), "redo": cmp("redoEdit")]
    }

    @ObservationIgnored private var paletteMode: AppearanceMode?

    func updatePalette(_ theme: FilemanTheme) {
        guard ready, let browser, paletteMode != theme.mode else { return }
        paletteMode = theme.mode
        func hex(_ color: NSColor) -> String {
            let rgb = color.usingColorSpace(.sRGB) ?? color
            return String(format: "#%02x%02x%02x", Int((rgb.redComponent * 255).rounded()),
                          Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
        }
        let palette: [String: String] = theme.themed ? [
            "base": theme.mode.nsAppearance?.name == .darkAqua ? "vs-dark" : "vs",
            "background": hex(theme.surface), "chrome": hex(theme.chrome),
            "ink": hex(theme.ink), "accent": hex(theme.accent)
        ] : [:]
        browser.callAsyncJavaScript("window.fileman.setPalette(palette)", arguments: ["palette": palette],
                                    in: nil, in: .page, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === browser, webView.url?.standardizedFileURL == page?.standardizedFileURL else { failed(); return }
        reader = Task { [weak self, weak webView, file] in
            do {
                let snapshot = try await SourceDocument.load(file)
                guard let self, let webView, !Task.isCancelled, webView === self.browser else { return }
                self.document = snapshot
                let arguments: [String: Any] = ["text": snapshot.text, "filename": (file.path as NSString).lastPathComponent,
                                                 "encoding": snapshot.encodingName, "labels": self.labels]
                webView.callAsyncJavaScript("window.fileman.openDocument(text, filename, encoding, labels); return true",
                                            arguments: arguments, in: nil, in: .page) { [weak self, weak webView] result in
                    guard let self, let webView, webView === self.browser else { return }
                    guard case .success = result else { self.failed(); return }
                    self.loading = false
                    self.ready = true
                    self.updatePalette(.current)
                    webView.window?.makeFirstResponder(webView)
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
        switch action {
        case "changed": changed = true
        case "clean": changed = false
        case "save": save()
        case "cancel": cancel()
        default: break
        }
    }

    func cancel() {
        guard !saving else { return }
        if changed { confirm = true } else { finish(false) }
    }

    func save() {
        guard ready, changed, !saving, !confirm, let browser, let document else { return }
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
            Button(L10n.t("native.source.discard"), role: .destructive) { model.finish(false) }
            Button(L10n.t("native.file.cancel"), role: .cancel) {}
        }
    }
}
