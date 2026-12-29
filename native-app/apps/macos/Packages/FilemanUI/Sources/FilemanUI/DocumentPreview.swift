import AppKit
import FilemanCoreFFI
import PDFKit
import SwiftUI

@MainActor
final class DocumentPreview: NSView, NSTextFieldDelegate {
    static let markdown = ["md", "markdown", "mdown", "mkd"]
    private let toolbar = NSStackView()
    private let container = NSView()
    private let status = NSTextField(labelWithString: "")
    private let search = NSSearchField()
    private var pdf: PDFView?
    private var page: NSTextField?
    private var text: NSTextView?
    private var source: String?
    private var reader: Task<Void, Never>?
    private var showingSource = false
    private var sourceView: NSView?
    private var searchControls = [NSView]()
    var closePreview: (() -> Void)?
    private var match: PDFSelection?
    private var query = ""

    private let editOriginal: (() -> Void)?

    @objc private func startEditing() { editOriginal?() }

    init(url: URL, ext: String, editOriginal: (() -> Void)? = nil) {
        self.editOriginal = editOriginal
        super.init(frame: .zero)
        container.translatesAutoresizingMaskIntoConstraints = false
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.orientation = .horizontal
        toolbar.spacing = 6
        addSubview(container)
        addSubview(toolbar)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            toolbar.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -44),
            container.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 7),
            container.bottomAnchor.constraint(equalTo: bottomAnchor),
            container.leadingAnchor.constraint(equalTo: leadingAnchor),
            container.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
        if ext == "pdf" {
            let viewer = PDFView()
            pdf = viewer
            attach(viewer)
            viewer.autoScales = true
            viewer.displayMode = .singlePageContinuous
            viewer.displayDirection = .vertical
            viewer.displaysPageBreaks = true
            button("chevron.left", "previous", #selector(previousPage))
            let field = NSTextField()
            field.widthAnchor.constraint(equalToConstant: 50).isActive = true
            field.target = self
            field.action = #selector(go)
            field.alignment = .center
            page = field
            toolbar.addArrangedSubview(field)
            toolbar.addArrangedSubview(status)
            button("chevron.right", "next", #selector(nextPage))
            button("minus.magnifyingglass", "smaller", #selector(smaller))
            button("plus.magnifyingglass", "larger", #selector(larger))
            button("arrow.up.left.and.arrow.down.right", "fit", #selector(fit))
            button("rotate.right", "rotate", #selector(rotatePage))
            NotificationCenter.default.addObserver(self, selector: #selector(changedPage),
                name: .PDFViewPageChanged, object: viewer)
            if let document = PDFDocument(url: url) {
                if document.isLocked {
                    let alert = NSAlert()
                    alert.messageText = L10n.t("native.archive.unlock")
                    let password = NSSecureTextField(frame: .init(x: 0, y: 0, width: 260, height: 24))
                    alert.accessoryView = password
                    alert.addButton(withTitle: L10n.t("native.file.open"))
                    alert.addButton(withTitle: L10n.t("native.file.cancel"))
                    alert.window.initialFirstResponder = password
                    if alert.runModal() == .alertFirstButtonReturn { _ = document.unlock(withPassword: password.stringValue) }
                    password.stringValue = ""
                }
                viewer.document = document
            }
            changedPage()
        } else {
            let scroll = NSTextView.scrollableTextView()
            scroll.hasHorizontalScroller = false
            let view = scroll.documentView as! NSTextView
            view.isEditable = false
            view.isSelectable = true
            view.textContainerInset = NSSize(width: 26, height: 18)
            view.textContainer?.widthTracksTextView = true
            view.usesFindBar = true
            text = view
            attach(scroll)
            button("chevron.left.forwardslash.chevron.right", "source", #selector(toggleSource))
            if editOriginal != nil {
                let edit = NSButton(image: Symbol.image("square.and.pencil", pointSize: 13, weight: .regular),
                                    target: self, action: #selector(startEditing))
                edit.toolTip = L10n.t("native.file.editText") + " ⌘E"
                edit.setAccessibilityLabel(L10n.t("native.file.editText"))
                toolbar.addArrangedSubview(edit)
            }
            toolbar.addArrangedSubview(status)
            reader = Task { [weak self] in
                do {
                    let content = try await Self.readMarkdown(url)
                    guard !Task.isCancelled, let self else { return }
                    self.source = content
                    self.render()
                } catch {
                    if !Task.isCancelled { self?.status.stringValue = inspectionError(error) }
                }
            }
        }
        status.lineBreakMode = .byTruncatingTail
        status.textColor = .secondaryLabelColor
        search.placeholderString = L10n.t("native.doc.find")
        search.target = self
        search.action = #selector(findNext)
        search.sendsSearchStringImmediately = false
        search.sendsWholeSearchString = true
        search.widthAnchor.constraint(equalToConstant: 150).isActive = true
        let firstSearchControl = toolbar.arrangedSubviews.count
        toolbar.addArrangedSubview(search)
        button("chevron.up", "previousMatch", #selector(findPrevious))
        button("chevron.down", "nextMatch", #selector(findNext))
        searchControls = Array(toolbar.arrangedSubviews.dropFirst(firstSearchControl))
    }

    required init?(coder: NSCoder) { nil }

    private func attach(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        view.pinEdges(to: container)
    }

    private func button(_ icon: String, _ key: String, _ action: Selector) {
        let name = L10n.t("native.doc." + key)
        let button = NSButton(image: NSImage(systemSymbolName: icon, accessibilityDescription: name) ?? NSImage(size: .zero),
                              target: self, action: action)
        button.bezelStyle = .rounded
        button.toolTip = name
        toolbar.addArrangedSubview(button)
    }

    func close() {
        reader?.cancel()
        NotificationCenter.default.removeObserver(self)
        pdf?.document = nil
    }
    func focusSearch() {
        if let sourceView { SourceEditor.find(in: sourceView) }
        else { window?.makeFirstResponder(search) }
    }
    @objc private func previousPage() { pdf?.goToPreviousPage(nil) }
    @objc private func nextPage() { pdf?.goToNextPage(nil) }
    @objc private func smaller() { pdf?.zoomOut(nil) }
    @objc private func larger() { pdf?.zoomIn(nil) }
    @objc private func fit() { pdf?.autoScales = true }
    @objc private func rotatePage() {
        guard let current = pdf?.currentPage else { return }
        current.rotation = (current.rotation + 90) % 360
        pdf?.layoutDocumentView()
    }

    @objc private func go() {
        guard let number = page?.integerValue, number > 0, let doc = pdf?.document,
              number <= doc.pageCount, let p = doc.page(at: number - 1) else { changedPage(); return }
        pdf?.go(to: p)
    }

    @objc private func changedPage() {
        guard let doc = pdf?.document, !doc.isLocked, let current = pdf?.currentPage else {
            status.stringValue = L10n.t("native.doc.unavailable")
            return
        }
        page?.integerValue = doc.index(for: current) + 1
        status.stringValue = "/ \(doc.pageCount)"
    }

    @objc private func findNext() { find(backward: false) }
    @objc private func findPrevious() { find(backward: true) }

    private func find(backward: Bool) {
        let fresh = query != search.stringValue
        query = search.stringValue
        guard !query.isEmpty else { pdf?.clearSelection(); match = nil; return }
        let options: NSString.CompareOptions = backward ? [.backwards, .caseInsensitive] : [.caseInsensitive]
        if let pdf, let document = pdf.document {
            let selected = document.findString(query, fromSelection: fresh ? nil : match, withOptions: options)
                ?? document.findString(query, fromSelection: nil, withOptions: options)
            guard let selected else { NSSound.beep(); return }
            match = selected
            pdf.setCurrentSelection(selected, animate: true)
            pdf.go(to: selected)
        } else if let text {
            let all = text.string as NSString
            let selected = text.selectedRange()
            let start = min(NSMaxRange(selected), all.length)
            let partial = backward ? NSRange(location: 0, length: min(selected.location, all.length))
                : NSRange(location: start, length: all.length - start)
            var found = all.range(of: query, options: options, range: partial)
            if fresh || found.location == NSNotFound { found = all.range(of: query, options: options) }
            guard found.location != NSNotFound else { NSSound.beep(); return }
            text.setSelectedRange(found)
            text.scrollRangeToVisible(found)
        }
    }

    @concurrent private static func readMarkdown(_ url: URL) async throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: 4_194_305) ?? Data()
        guard bytes.count <= 4_194_304 else { throw CoreError.fileTooLarge(maxBytes: 4_194_304) }
        return try TextComparison.decode(bytes)
    }

    @objc private func toggleSource() { showingSource.toggle(); render() }

    private func hideSourceView() {
        sourceView?.removeFromSuperview()
        sourceView = nil
        text?.enclosingScrollView?.isHidden = false
        searchControls.forEach { $0.isHidden = false }
    }

    private func render() {
        guard let source, let text else { return }
        hideSourceView()
        let raw = showingSource || source.utf8.count > 512 * 1024
        status.stringValue = raw ? L10n.t("native.doc.plain") : "Markdown"
        let body = NSMutableAttributedString(string: "")
        if raw {
            body.append(NSAttributedString(string: source, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
                                                                      .foregroundColor: NSColor.textColor]))
        } else {
            var code = false
            for line in source.components(separatedBy: "\n") {
                if line.hasPrefix("```") || line.hasPrefix("~~~") { code.toggle(); continue }
                let heading = !code ? line.prefix(while: { $0 == "#" }).count : 0
                let title = (1...6).contains(heading) && line.dropFirst(heading).first == " "
                let quote = !code && line.hasPrefix("> ")
                let bullet = !code && (line.hasPrefix("- ") || line.hasPrefix("* "))
                let content = title ? String(line.dropFirst(heading + 1)) :
                    quote ? "▎ " + String(line.dropFirst(2)) : bullet ? "• " + String(line.dropFirst(2)) : line
                let paragraph = NSMutableParagraphStyle()
                paragraph.paragraphSpacing = code ? 0 : 5
                paragraph.paragraphSpacingBefore = title ? 8 : 0
                let font = code ? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular) :
                    NSFont.systemFont(ofSize: title ? CGFloat(26 - 2 * heading) : 15, weight: title ? .bold : .regular)
                var attributes: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph,
                    .foregroundColor: quote ? NSColor.secondaryLabelColor : NSColor.textColor]
                if code { attributes[.backgroundColor] = NSColor.quaternaryLabelColor }
                if !code, let inline = try? AttributedString(markdown: String(content),
                    options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                    for run in inline.runs {
                        var attrs = attributes
                        if let intent = run.inlinePresentationIntent {
                            if intent.contains(.stronglyEmphasized) { attrs[.font] = NSFont.boldSystemFont(ofSize: font.pointSize) }
                            if intent.contains(.emphasized) { attrs[.font] = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
                            if intent.contains(.code) { attrs[.font] = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular) }
                        }
                        if let link = run.link, ["https","http"].contains(link.scheme?.lowercased() ?? "") { attrs[.link] = link }
                        body.append(NSAttributedString(string: String(inline[run.range].characters), attributes: attrs))
                    }
                    body.append(NSAttributedString(string: "\n", attributes: attributes))
                } else { body.append(NSAttributedString(string: String(content) + "\n", attributes: attributes)) }
            }
        }
        text.textStorage?.setAttributedString(body)
        text.scrollToBeginningOfDocument(nil)
        if showingSource {
            searchControls.forEach { $0.isHidden = true }
            text.enclosingScrollView?.isHidden = true
            let preview = SourceReader(name: "source.md", input: .content(source), close: { [weak self] in
                self?.closePreview?()
            }) {
                ProgressView().task { [weak self] in self?.hideSourceView() }
            }
            let hosting = NSHostingView(rootView: preview)
            sourceView = hosting
            attach(hosting)
        }
    }
}
