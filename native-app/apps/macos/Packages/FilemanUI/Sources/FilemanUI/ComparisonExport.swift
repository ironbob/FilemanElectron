import AppKit
import FilemanCoreFFI
import UniformTypeIdentifiers

extension ComparisonModel {
    func exportComparison(patch: Bool) {
        guard let window = workspace?.view.window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = patch ? "Fileman.patch" : "Fileman.html"
        if !patch { panel.allowedContentTypes = [.html] }
        panel.message = patch ? cmp("patchNote") : cmp("reportNote")
        let file = fileView
        panel.beginSheetModal(for: window) { [weak self, weak file] response in
            guard let self, response == .OK, let url = panel.url, !busy, file === fileView else { return }
            let text = file?.text
            let name = file?.pair.left?.name ?? "file"
            var records = [[String]]()
            if !patch {
                @MainActor func add(_ pair: ComparisonPair, _ status: ComparisonStatus, _ detail: String?) {
                    records.append([cmp(status.rawValue),pair.left?.file.path ?? "", pair.left.map { String($0.size) } ?? "",
                                    pair.right?.file.path ?? "",pair.right.map { String($0.size) } ?? "",detail ?? ""])
                }
                if let file {
                    add(file.pair, file.result ?? file.pair.status, file.notice)
                } else {
                    @MainActor func walk(_ node: CompareNode) {
                        add(node.pair, node.status, node.detail)
                        for child in node.children ?? [] { walk(child) }
                    }
                    walk(tree)
                }
            }
            let headers = [cmp("reportStatus"),cmp("left"),"B",cmp("right"),"B",cmp("reportDetail")]
            let title = cmp("report")
            Task {
                do {
                    if patch {
                        guard let text, file?.stale == false else { return }
                        let data = try await text.unifiedPatch(name: name)
                        try await Self.publish(data, url)
                    } else {
                        try await Self.report(records, headers, title, text, url)
                    }
                    if let file { file.notice = url.lastPathComponent } else { self.message = url.lastPathComponent }
                } catch { self.workspace?.showFailure(error) }
            }
        }
    }

    @concurrent private static func publish(_ data: Data, _ url: URL) async throws {
        try data.write(to: url, options: .withoutOverwriting)
    }

    @concurrent private static func report(_ rows: [[String]], _ headers: [String], _ title: String,
                                            _ text: TextComparison?, _ url: URL) async throws {
        func escape(_ value: String) -> String {
            value.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        var html = """
        <!doctype html><meta charset="utf-8"><title>\(escape(title))</title>
        <style>body{font:14px system-ui;margin:2rem;color:#223047}table{border-collapse:collapse;width:100%}
        td,th{padding:.55rem;text-align:left;border:1px solid #ccd4df;overflow-wrap:anywhere}
        th{background:#e9f1f9}tr:nth-child(even){background:#f5f7fa}
        pre{white-space:pre-wrap;overflow-wrap:anywhere;padding:1em}.a{background:#ffecec}.b{background:#e6fae9}</style>
        <h1>\(escape(title))</h1><table><tr>
        """
        for h in headers { html += "<th>" + escape(h) + "</th>" }
        html += "</tr>"
        for row in rows {
            html += "<tr>"
            for value in row { html += "<td>" + escape(value) + "</td>" }
            html += "</tr>"
        }
        html += "</table>"
        if let text {
            for block in text.blocks {
                html += "<pre class=a>− \(block.left.lowerBound + 1)\n" + escape(text.left[block.left].joined(separator:"\n")) + "</pre>"
                html += "<pre class=b>+ \(block.right.lowerBound + 1)\n" + escape(text.right[block.right].joined(separator:"\n")) + "</pre>"
            }
        }
        try await publish(Data(html.utf8), url)
    }
}
