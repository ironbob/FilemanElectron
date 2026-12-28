import AppKit
import FilemanCoreFFI
import QuickLookUI

@MainActor
final class SidePreview: NSView {
    var resize: ((CGFloat) -> Void)?
    var dismiss: (() -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let details = NSTextField(wrappingLabelWithString: "")
    private let grip = PreviewGrip()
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
        details.textColor = .secondaryLabelColor
        details.isSelectable = true
        button.isBordered = false
        grip.resize = { [weak self] width in self?.resize?(width) }
        for view in [grip, label, button, details] as [NSView] { addSubview(view) }
    }

    required init?(coder: NSCoder) { nil }
    @objc private func hidePane() { dismiss?() }

    override func layout() {
        super.layout()
        grip.frame = .init(x: 0, y: 0, width: 7, height: bounds.height)
        button.frame = .init(x: max(0, bounds.width - 30), y: bounds.height - 29, width: 24, height: 22)
        label.frame = .init(x: 12, y: bounds.height - 28, width: max(0, bounds.width - 46), height: 20)
        let area = NSRect(x: 8, y: 0, width: max(0, bounds.width - 8), height: max(0, bounds.height - 36))
        if !isHidden { preview.frame = area }
        details.frame = area.width >= 20 && area.height >= 24 ? area.insetBy(dx: 10, dy: 12) : .zero
    }

    func clear() {
        worker?.cancel()
        worker = nil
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
        details.stringValue = [Format.fileKind(entry), entry.symlinkTarget ?? entry.path,
                               entry.modifiedTime.formatted()].joined(separator: "\n\n")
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
                self.addSubview(self.preview)
                self.needsLayout = true
                self.preview.previewItem = (resolved?.localPath ?? URL(fileURLWithPath: entry.path)) as NSURL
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
    private var query = ""
    private var last = -Double.infinity
    private var worker: Task<Void, Never>?

    func clear() {
        worker?.cancel()
        worker = nil
        query = ""
    }

    func handle(_ event: NSEvent, entries: DirectoryRows, select: @escaping @MainActor (Int) -> Void) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control, .function]).isEmpty,
              let text = event.characters, !text.isEmpty, text != " ",
              text.rangeOfCharacter(from: .controlCharacters) == nil else { clear(); return false }
        if event.timestamp - last > 0.8 { clear() }
        last = event.timestamp
        query += text.lowercased()
        worker?.cancel()
        worker = Task { [query] in
            guard let index = await Self.match(entries, query), !Task.isCancelled else { return }
            select(index)
        }
        return true
    }

    @concurrent private static func match(_ entries: DirectoryRows, _ query: String) async -> Int? {
        for i in entries.indices {
            if Task.isCancelled { return nil }
            if entries[i].name.lowercased().hasPrefix(query) { return i }
        }
        guard query.first?.isASCII == true else { return nil }
        for i in entries.indices {
            if Task.isCancelled { return nil }
            let name = entries[i].name
            guard name.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) }),
                  let latin = name.applyingTransform(.mandarinToLatin, reverse: false) else { continue }
            let parts = latin.lowercased().replacingOccurrences(of: "ü", with: "v")
                .folding(options: .diacriticInsensitive, locale: nil).split(whereSeparator: \.isWhitespace)
            if parts.joined().hasPrefix(query) || String(parts.compactMap(\.first)).hasPrefix(query) { return i }
        }
        return nil
    }
}
