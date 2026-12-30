import AppKit
import FilemanCoreFFI
import QuickLookUI
import UniformTypeIdentifiers

@MainActor
final class SidePreview: NSView {
    var resize: ((CGFloat) -> Void)?
    var dismiss: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let details = NSTextField(wrappingLabelWithString: "")
    private let grip = PreviewGrip()
    private let mediaInfo = NSTextField(wrappingLabelWithString: "")
    private var textScroll: NSScrollView?
    private lazy var button = NSButton(image: NSImage(systemSymbolName: "xmark.circle",
        accessibilityDescription: L10n.t("native.menu.closePreview"))!, target: self, action: #selector(hidePane))
    private lazy var preview = QLPreviewView(frame: .zero, style: .normal)!
    private var current: FileEntry?
    private var device = ""
    private var handle: PreviewFileHandle?
    private var worker: Task<Void, Never>?
    private var core: FilemanCoreClient?

    init() {
        super.init(frame: .zero)
        isHidden = true
        clipsToBounds = true
        label.lineBreakMode = .byTruncatingMiddle
        label.font = .preferredFont(forTextStyle: .headline)
        details.alignment = .center
        details.isSelectable = true
        mediaInfo.font = .preferredFont(forTextStyle: .caption1)
        mediaInfo.isSelectable = true
        mediaInfo.alignment = .center
        mediaInfo.maximumNumberOfLines = 3
        addSubview(mediaInfo)
        button.isBordered = false
        grip.resize = { [weak self] width in self?.resize?(width) }
        for view in [grip, label, button, details] as [NSView] { addSubview(view) }
        applyTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(applyTheme),
                                               name: .filemanAppearanceDidChange, object: nil)
    }

    @objc private func applyTheme() {
        let theme = FilemanTheme.current
        label.textColor = theme.ink
        details.textColor = theme.secondary
        mediaInfo.textColor = theme.secondary
        button.contentTintColor = theme.secondary
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let theme = FilemanTheme.current
        guard theme.themed else { return }
        theme.chrome.setFill()
        dirtyRect.fill()
    }

    required init?(coder: NSCoder) { nil }
    @objc private func hidePane() { dismiss?() }

    override func layout() {
        super.layout()
        grip.frame = .init(x: 0, y: 0, width: 7, height: bounds.height)
        button.frame = .init(x: max(0, bounds.width - 30), y: bounds.height - 29, width: 24, height: 22)
        label.frame = .init(x: 12, y: bounds.height - 28, width: max(0, bounds.width - 46), height: 20)
        let area = NSRect(x: 8, y: 0, width: max(0, bounds.width - 8), height: max(0, bounds.height - 36))
        let footer: CGFloat = mediaInfo.stringValue.isEmpty ? 0 : min(60, area.height / 3)
        mediaInfo.frame = .init(x: 12, y: 4, width: max(0, area.width - 14), height: max(0, footer - 4))
        let content = NSRect(x: area.minX, y: footer, width: area.width, height: area.height - footer)
        if !isHidden { preview.frame = content }
        textScroll?.frame = content
        details.frame = area.width >= 20 && area.height >= 24 ? area.insetBy(dx: 10, dy: 12) : .zero
    }

    func clear() {
        worker?.cancel()
        worker = nil
        textScroll?.removeFromSuperview()
        textScroll = nil
        mediaInfo.stringValue = ""
        if current != nil {
            preview.previewItem = nil
            preview.removeFromSuperview()
        }
        current = nil
        if let handle, let core { Task { await core.releasePreviewFile(handle) } }
        handle = nil
        core = nil
        label.stringValue = ""
        details.stringValue = L10n.t("native.file.previewPrompt")
    }

    func show(state: PaneState, core: FilemanCoreClient) {
        guard state.selectedRows.count == 1, let entry = state.primarySelection else { clear(); return }
        if device == state.deviceId && current == entry { return }
        clear()
        current = entry
        self.core = core
        device = state.deviceId
        label.stringValue = entry.name
        label.toolTip = entry.path
        var info = [Format.fileKind(entry), entry.symlinkTarget ?? entry.path]
        if entry.kind == .file { info.append(Format.fileSize(entry)) }
        if let created = entry.createdTime { info.append(L10n.t("native.info.created") + "  " + created.formatted()) }
        info.append(L10n.t("native.info.modified") + "  " + entry.modifiedTime.formatted())
        if let mode = entry.mode { info.append(L10n.t("native.info.mode") + String(format: "  %04o", mode & 0o7777)) }
        details.stringValue = info.joined(separator: "\n\n")
        details.toolTip = details.stringValue
        guard entry.kind == .file && state.capabilities.canRead else { return }
        let cached = state.isArchive || device != "local"
        worker = Task { [weak self, device] in
            do {
                try await Task.sleep(for: .milliseconds(130))
                let resolved = cached ? try await core.resolvePreviewFile(deviceId: device, path: entry.path) : nil
                guard let self, !Task.isCancelled else {
                    if let resolved { await core.releasePreviewFile(resolved) }
                    return
                }
                self.handle = resolved
                self.details.stringValue = ""
                let url = resolved?.localPath ?? URL(fileURLWithPath: entry.path)
                let kind = FileKindRegistry.resolve(entry.name)?.kind
                if kind == "text", entry.size <= 10 * 1024 * 1024,
                   let text = try? await ReaderInput.file(url, original: !cached).load() {
                    guard !Task.isCancelled, self.current == entry else { return }
                    let scroll = NSTextView.scrollableTextView()
                    if let field = scroll.documentView as? NSTextView {
                        field.isEditable = false
                        field.isRichText = false
                        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                        field.textContainerInset = .init(width: 8, height: 10)
                        field.string = text
                    }
                    self.textScroll = scroll
                    self.addSubview(scroll)
                    self.needsLayout = true
                    return
                }
                guard !Task.isCancelled, self.current == entry else { return }
                self.addSubview(self.preview)
                self.needsLayout = true
                self.preview.previewItem = url as NSURL
                if let ext = entry.fileExtension, let type = UTType(filenameExtension: ext),
                   type.conforms(to: .movie) || type.conforms(to: .audio) || type.conforms(to: .image) {
                    let values = await FileInfoWindow.media(url, type)
                    guard !Task.isCancelled, self.current == entry else { return }
                    let rows = [ext.uppercased(), Format.fileSize(entry)] + values.map { L10n.t("native.info." + $0.0) + " " + $0.1 }
                    self.mediaInfo.stringValue = rows.joined(separator: "   ·   ")
                    self.mediaInfo.toolTip = self.mediaInfo.stringValue
                    self.needsLayout = true
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.details.stringValue = inspectionError(error)
                self?.current = nil
            }
        }
    }
}

private final class PreviewGrip: NSView {
    var resize: ((CGFloat) -> Void)?
    private var start: CGFloat = 0
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: 2, y: 0, width: 1, height: bounds.height).fill()
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func mouseDown(with event: NSEvent) {
        start = (superview?.bounds.width ?? 0) + event.locationInWindow.x
    }
    override func mouseDragged(with event: NSEvent) { resize?(start - event.locationInWindow.x) }
}

@MainActor
final class NameLocator {
    private(set) var query = ""
    private var matches = [Int: Int]()
    private var worker: Task<Void, Never>?
    private var expiration: Task<Void, Never>?
    var changed: (() -> Void)?

    var status: String? {
        guard !query.isEmpty else { return nil }
        let count = worker == nil ? Format.integer(matches.count) : "…"
        return L10n.t("native.pane.locate", ["query": String(query.prefix(30)), "count": count])
    }

    func highlight(_ field: NSTextField, at index: Int) {
        let name = field.stringValue
        guard let length = matches[index], length > 0 else {
            field.stringValue = name
            return
        }
        let label = NSMutableAttributedString(string: name)
        let range = NSRange(location: 0, length: name.prefix(length).utf16.count)
        label.addAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.4), range: range)
        label.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        field.attributedStringValue = label
    }

    func clear() {
        worker?.cancel()
        expiration?.cancel()
        worker = nil
        expiration = nil
        guard !query.isEmpty else { return }
        query = ""
        matches.removeAll()
        changed?()
    }

    func handle(_ event: NSEvent, entries: DirectoryRows, select: @escaping @MainActor (Int) -> Void) -> Bool {
        if event.keyCode == 53, !query.isEmpty { clear(); return true }
        guard event.modifierFlags.intersection([.command, .option, .control, .function]).isEmpty,
              let text = event.characters, !text.isEmpty, text != " " || !query.isEmpty,
              text.rangeOfCharacter(from: .controlCharacters) == nil else { clear(); return false }
        query += text.lowercased()
        matches.removeAll()
        worker?.cancel()
        expiration?.cancel()
        worker = Task { [weak self, query] in
            let found = await Self.match(entries, query.trimmingCharacters(in: .whitespaces))
            guard !Task.isCancelled, let self else { return }
            self.matches = found
            self.worker = nil
            if let first = found.keys.min() { select(first) }
            self.changed?()
            self.expiration = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled else { return }
                self?.clear()
            }
        }
        changed?()
        return true
    }

    @concurrent private static func match(_ entries: DirectoryRows, _ query: String) async -> [Int: Int] {
        var found = [Int: Int]()
        guard !query.isEmpty else { return found }
        for i in entries.indices {
            if Task.isCancelled { return [:] }
            let name = entries[i].name
            if name.lowercased().hasPrefix(query) {
                found[i] = query.count
                continue
            }
            guard query.first?.isASCII == true,
                  name.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) }) else { continue }
            var full = "", initials = ""
            for (index, character) in name.enumerated() {
                let original = String(character).lowercased()
                let latin = original.applyingTransform(.mandarinToLatin, reverse: false) ?? original
                let part = latin.lowercased().replacingOccurrences(of: "ü", with: "v")
                    .folding(options: .diacriticInsensitive, locale: nil)
                full += part
                initials += part.prefix(1)
                if full.hasPrefix(query) || initials.hasPrefix(query) {
                    found[i] = index + 1
                    break
                }
                if !query.hasPrefix(full) && !query.hasPrefix(initials) { break }
            }
        }
        return found
    }
}
