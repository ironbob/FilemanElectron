import AppKit
import SwiftUI
import WebKit
import FilemanCoreFFI

struct ComparisonMonaco: NSViewRepresentable {
    @ObservedObject private var appearance = AppearanceManager.shared
    let viewer: ComparisonViewer
    let text: TextComparison

    func makeCoordinator() -> Coordinator { Coordinator(viewer, text) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.userContentController.add(context.coordinator, name: "filemanEditor")
        let browser = WKWebView(frame: .zero, configuration: config)
        browser.allowsLinkPreview = false
        browser.navigationDelegate = context.coordinator
        if let page = context.coordinator.page {
            browser.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        } else {
            Task { @MainActor in viewer.useMonaco = false }
        }
        return browser
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        var side = 1
        var line = 0
        if let i = viewer.hitRow, viewer.projection.rows.indices.contains(i) {
            let row = viewer.projection.rows[i]
            if row.a >= 0 && text.left[row.a].localizedCaseInsensitiveContains(viewer.query) {
                side = 0
                line = row.a + 1
            } else if row.b >= 0 { line = row.b + 1 }
        } else if text.blocks.indices.contains(viewer.current) {
            let block = text.blocks[viewer.current]
            side = block.right.isEmpty ? 0 : 1
            line = (side == 0 ? block.left : block.right).lowerBound + 1
        }
        context.coordinator.settings = [
            "inline": viewer.inline, "wrap": viewer.wrap, "whitespace": viewer.whitespace,
            "trim": viewer.trim, "context": viewer.contextOnly && viewer.query.isEmpty,
            "line": line, "side": side, "query": viewer.query, "palette": appearance.theme.editorPalette
        ]
        context.coordinator.refresh(view)
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.detached = true
        view.stopLoading()
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "filemanEditor")
        view.evaluateJavaScript("window.fileman?.dispose()", completionHandler: nil)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let page = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Monaco")
        let viewer: ComparisonViewer
        let text: TextComparison
        var settings: [String: Any] = [:]
        var detached = false
        private var navigated = false
        private var ready = false

        init(_ viewer: ComparisonViewer, _ text: TextComparison) {
            self.viewer = viewer
            self.text = text
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard !navigated, let page, action.targetFrame?.isMainFrame == true,
                  action.request.url?.standardizedFileURL == page.standardizedFileURL else { return .cancel }
            navigated = true
            return .allow
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let args = ["left": text.left.joined(separator: "\n"), "right": text.right.joined(separator: "\n"),
                        "leftName": viewer.pair.left?.name ?? "", "rightName": viewer.pair.right?.name ?? ""]
            webView.callAsyncJavaScript("window.fileman.openComparison(left, right, leftName, rightName)",
                                        arguments: args, in: nil, in: .page) { [weak self, weak webView] result in
                guard let self, !self.detached, let webView else { return }
                if case .failure = result { self.viewer.useMonaco = false; return }
                self.ready = true
                self.refresh(webView)
            }
        }

        func refresh(_ browser: WKWebView) {
            guard ready, !detached else { return }
            browser.callAsyncJavaScript("window.fileman.updateComparison(settings)", arguments: ["settings": settings],
                                        in: nil, in: .page) { [weak self] result in
                if case .failure = result, let self, !self.detached { self.viewer.useMonaco = false }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if !detached { viewer.useMonaco = false }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if !detached { viewer.useMonaco = false }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            if !detached { viewer.useMonaco = false }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard !detached, message.frameInfo.isMainFrame, let args = message.body as? [String: Int],
                  let line = args["line"], let side = args["side"] else { return }
            if let block = text.blocks.firstIndex(where: { (side == 0 ? $0.left : $0.right).contains(line - 1) }) {
                viewer.current = block
            }
        }
    }
}
