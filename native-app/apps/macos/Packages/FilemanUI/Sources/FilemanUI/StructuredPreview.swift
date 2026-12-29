import AppKit
import FilemanCoreFFI
import SwiftUI

@MainActor @Observable
final class StructuredModel {
    static let tables: Set<String> = ["csv", "tsv"]
    static let jsonTypes: Set<String> = ["json", "geojson", "ipynb", "har", "avsc", "mcmeta"]
    static func accepts(_ entry: FileEntry) -> Bool {
        let ext = (entry.fileExtension ?? (entry.path as NSString).pathExtension).lowercased()
        return entry.kind == .file && (tables.contains(ext) || jsonTypes.contains(ext))
    }

    let url: URL
    let name: String
    let json: Bool
    let writable: Bool
    private(set) var document: StructuredFile?
    private(set) var errorText: String?
    private(set) var source: String?
    private(set) var answer: String?
    private(set) var busy = false
    private(set) var saving = false
    private(set) var copied = false
    var editOriginal: (() -> Void)?
    var draft: String?
    var saveIssue: String?
    var path = "$"
    var showSource = false
    var treeAction = 0
    var closePreview: (() -> Void)?
    private var worker: Task<Void, Never>?
    private var textLoader: Task<Void, Never>?

    init(url: URL, name: String, writable: Bool) {
        self.url = url
        self.name = name
        self.json = Self.jsonTypes.contains((name as NSString).pathExtension.lowercased())
        self.writable = writable
        load()
    }

    func close() {
        worker?.cancel()
        worker = nil
        textLoader?.cancel()
        textLoader = nil
    }

    func load() {
        close()
        document = nil
        source = nil
        answer = nil
        errorText = nil
        busy = false
        copied = false
        worker = Task { [weak self, url, json, writable] in
            do {
                let loaded = try await StructuredFile.open(url, json: json, writableLocal: writable)
                guard let self, !Task.isCancelled else { return }
                showSource = json && (!loaded.isJSON || loaded.childCount == 0)
                document = loaded
                if showSource { loadSource() }
            } catch {
                guard !Task.isCancelled else { return }
                self?.errorText = inspectionError(error)
            }
        }
    }

    func loadSource() {
        guard let document, showSource, source == nil else { return }
        textLoader?.cancel()
        textLoader = Task { [weak self] in
            let text = await document.source()
            if !Task.isCancelled { self?.source = text }
        }
    }

    func clearAnswer() { answer = nil }

    func query() {
        guard let document, document.isJSON, !saving else { return }
        worker?.cancel()
        busy = true
        answer = nil
        errorText = nil
        worker = Task { [weak self, path] in
            do {
                let result = try await document.query(path)
                guard !Task.isCancelled else { return }
                self?.answer = result
            } catch {
                guard !Task.isCancelled else { return }
                self?.errorText = L10n.t("preview.json.pathQueryFailed") + " · " + inspectionError(error)
            }
            self?.busy = false
        }
    }

    func copyTypes(to board: NSPasteboard) {
        guard let document, document.isJSON, !busy, !saving else { return }
        busy = true
        copied = false
        errorText = nil
        worker = Task { [weak self] in
            let value = await document.interfaces()
            guard let self, !Task.isCancelled else { return }
            busy = false
            guard let value else { errorText = L10n.t("native.structured.noTypes"); return }
            board.clearContents()
            copied = board.setString(value, forType: .string)
        }
    }

    func format() {
        guard let document, document.isJSON, !busy, !saving else { return }
        busy = true
        errorText = nil
        saveIssue = nil
        worker = Task { [weak self] in
            do {
                let text = try await document.formatted()
                guard !Task.isCancelled else { return }
                self?.draft = text
            } catch {
                guard !Task.isCancelled else { return }
                self?.errorText = inspectionError(error)
            }
            self?.busy = false
        }
    }

    func save() {
        guard let document, document.canSave, draft != nil, !saving else { return }
        saving = true
        worker = Task { [weak self] in
            do {
                try await document.saveFormatting()
                guard let self, !Task.isCancelled else { return }
                saving = false
                draft = nil
                load()
            } catch {
                guard !Task.isCancelled else { return }
                self?.saving = false
                if case .io("File changed during preview") = error as? CoreError {
                    self?.saveIssue = L10n.t("native.structured.conflict")
                } else { self?.saveIssue = inspectionError(error) }
            }
        }
    }
}

@MainActor
final class StructuredPane: NSView {
    let model: StructuredModel

    init(url: URL, name: String, writable: Bool) {
        model = StructuredModel(url: url, name: name, writable: writable)
        super.init(frame: .zero)
        identifier = .init("structuredPreview")
        let host = NSHostingView(rootView: StructuredContent(model: model))
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        host.pinEdges(to: self)
    }
    required init?(coder: NSCoder) { nil }
}

private struct StructuredContent: View {
    @Bindable var model: StructuredModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let doc = model.document {
                controls(doc)
                Divider()
                if let message = model.errorText ?? doc.issue {
                    Text(message).foregroundStyle(.red).lineLimit(3).help(message).textSelection(.enabled).padding(9)
                }
                if doc.partial || doc.clipped {
                    Text(doc.partial ? L10n.t("native.structured.large")
                         : L10n.t("native.structured.clipped", ["shown": "\(doc.rows.count)"]))
                        .foregroundStyle(.orange).padding(9)
                }
                VSplitView {
                    contents(doc).frame(minHeight: 130, maxHeight: .infinity)
                    if let answer = model.answer {
                        VStack(spacing: 0) {
                            HStack {
                                Text(L10n.t("native.structured.result")).font(.headline)
                                Spacer()
                                Button(L10n.t("native.structured.copy")) {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(answer, forType: .string)
                                }
                                Button { model.clearAnswer() } label: { Image(systemName: "xmark") }
                            }.padding(8)
                            StructuredText(text: answer)
                        }.frame(minHeight: 90, idealHeight: 180)
                    }
                }
            } else if let error = model.errorText {
                ContentUnavailableView(error, systemImage: "exclamationmark.triangle")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .themePanel()
            .sheet(isPresented: Binding(get: { model.draft != nil }, set: { if !$0 { model.draft = nil } })) {
                formatSheet
            }
    }

    @ViewBuilder private func contents(_ doc: StructuredFile) -> some View {
        if model.showSource {
            if let text = model.source {
                SourceReader(name: model.name, input: .content(text, partial: doc.partial), close: { model.closePreview?() }) {
                    StructuredText(text: text)
                }
            }
            else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        } else if doc.isJSON {
            JSONOutline(treeAction: model.treeAction, document: doc)
        } else if doc.headers.isEmpty {
            ContentUnavailableView(L10n.t("native.structured.empty"), systemImage: "tablecells")
        } else { CSVTable(document: doc) }
    }

    private func controls(_ doc: StructuredFile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Picker("", selection: $model.showSource) {
                    Text(L10n.t(model.json ? "preview.json.treeMode" : "native.structured.table")).tag(false)
                    Text(L10n.t("preview.json.sourceMode")).tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    .disabled(model.json && (!doc.isJSON || doc.childCount == 0))
                    .onChange(of: model.showSource) { model.loadSource() }
                if let edit = model.editOriginal {
                    Button(action: edit) { Image(systemName: "square.and.pencil") }
                        .help(L10n.t("native.file.editText") + " ⌘E")
                        .disabled(model.saving || model.draft != nil)
                }
                if model.json {
                    if !doc.partial {
                        Text(L10n.t(doc.isJSON ? "preview.json.valid" : "preview.json.invalid"))
                            .foregroundStyle(doc.isJSON ? Color.secondary : Color.red)
                    }
                    Spacer()
                    if model.busy { ProgressView().controlSize(.small) }
                    Button(L10n.t("preview.json.formatJson")) { model.format() }
                        .disabled(!doc.isJSON || model.busy)
                    Button(L10n.t(model.copied ? "native.structured.copied" : "preview.json.copyTs")) {
                        model.copyTypes(to: .general)
                    }.disabled(!doc.isJSON || model.busy).help(L10n.t("preview.json.copyTsTip"))
                } else {
                    Text(L10n.t("native.structured.rows", ["total": doc.total.formatted(),
                          "delimiter": doc.delimiter == "\t" ? "Tab" : doc.delimiter]))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            }.padding(.trailing, 40)
            if doc.isJSON {
                HStack {
                    if !model.showSource {
                        Button { model.treeAction = abs(model.treeAction) + 1 } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                        }.help(L10n.t("preview.common.expandAll"))
                        Button { model.treeAction = -abs(model.treeAction) - 1 } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                        }.help(L10n.t("preview.common.collapseAll"))
                    }
                    TextField("$.items[0]", text: $model.path).font(.system(.body, design: .monospaced))
                        .textFieldStyle(.roundedBorder).onSubmit { model.query() }
                    Button(L10n.t("native.structured.query")) { model.query() }.help(L10n.t("preview.json.runPathQueryTip"))
                }
            }
        }.padding(12)
    }

    private var formatSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("native.structured.confirm", ["file": model.name])).font(.headline).lineLimit(1)
            StructuredText(text: model.draft ?? "")
            if let issue = model.saveIssue { Text(issue).foregroundStyle(.red).lineLimit(3) }
            HStack {
                Button(L10n.t("native.structured.copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.draft ?? "", forType: .string)
                }
                Spacer()
                Button(L10n.t(model.document?.canSave == true ? "native.file.cancel" : "native.structured.done")) {
                    model.draft = nil
                }.keyboardShortcut(.cancelAction)
                if model.document?.canSave == true {
                    Button(L10n.t("native.structured.save")) { model.save() }.buttonStyle(.borderedProminent)
                        .disabled(model.saveIssue != nil)
                }
            }.disabled(model.saving)
        }.padding(16).frame(width: 560, height: 420).interactiveDismissDisabled(model.saving)
    }
}

private struct StructuredText: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let field = scroll.documentView as! NSTextView
        field.isEditable = false
        field.isSelectable = true
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.textContainerInset = .init(width: 10, height: 8)
        field.textColor = .textColor
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {
        guard let field = view.documentView as? NSTextView, field.string != text else { return }
        field.string = text
        field.scrollToBeginningOfDocument(nil)
    }
}
