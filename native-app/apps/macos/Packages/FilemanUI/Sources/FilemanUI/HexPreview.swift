import AppKit
import SwiftUI
import FilemanCoreFFI

/// One fixed-height viewport avoids allocating a row per line, or an
/// unrepresentably tall document view for multi-gigabyte disk images.
@MainActor
final class HexPreview: NSView, NSTextFieldDelegate {
    let store: HexWindowStore
    let grid: HexGrid
    private let scroller = NSScroller(frame: .init(x: 0, y: 0, width: 15, height: 300))
    private let jump = NSTextField()
    private let go = NSButton()
    private let findField = NSSearchField()
    private let findButton = NSButton()
    private let edit = NSButton()
    private var search: Task<Void, Never>?
    private let status = NSTextField(labelWithString: "")
    private let retry = NSButton()
    private let copy = NSButton()
    private let horizontal = NSScrollView()
    private let problem = NSTextField(wrappingLabelWithString: "")
    private var delta: CGFloat = 0
    private(set) var firstLine: UInt64 = 0
    private(set) var selection: UInt64?
    private var rowCount: UInt64 { store.size / 16 + (store.size % 16 > 0 ? 1 : 0) }
    private var visible: UInt64 { UInt64(max(1, Int(grid.bounds.height / HexGrid.lineHeight) - 1)) }
    private var maxLine: UInt64 { rowCount > visible ? rowCount - visible : 0 }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(core: LiveFilemanCore, file: ToolFile, size: UInt64, writable: Bool = false) {
        store = HexWindowStore(core: core, file: file, size: size)
        grid = HexGrid(store: store)
        super.init(frame: .zero)
        identifier = .init("hexPreview")
        for view in [horizontal, scroller, jump, go, status, retry, copy, problem, findField, findButton, edit] { addSubview(view) }
        findField.placeholderString = L10n.t("native.hex.searchHint")
        findField.sendsWholeSearchString = true
        findField.target = self
        findField.action = #selector(findNext)
        edit.isHidden = !writable || size > UInt64(ByteDraft.limit)
        horizontal.hasHorizontalScroller = true
        horizontal.hasVerticalScroller = false
        horizontal.autohidesScrollers = true
        horizontal.drawsBackground = false
        horizontal.documentView = grid
        grid.owner = self
        scroller.scrollerStyle = .legacy
        scroller.target = self
        scroller.action = #selector(scrollBar)
        jump.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        jump.placeholderString = "0x00000000"
        jump.setAccessibilityLabel(L10n.t("native.hex.jump"))
        jump.toolTip = L10n.t("native.hex.jump")
        jump.target = self
        jump.action = #selector(goTo)
        jump.delegate = self
        for (button, key, action) in [(go, "native.hex.go", #selector(goTo)),
                                      (copy, "native.hex.copy", #selector(copyByte)),
                                      (findButton, "native.doc.nextMatch", #selector(findNext)),
                                      (edit, "native.hex.modify", #selector(modify)),
                                      (retry, "native.hex.retry", #selector(reload))] {
            button.title = L10n.t(key)
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
            button.sizeToFit()
            button.frame.size.width = max(58, button.frame.width)
            button.frame.size.height = 26
        }
        status.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        status.lineBreakMode = .byTruncatingTail
        problem.alignment = .center
        problem.isSelectable = true
        problem.maximumNumberOfLines = 4
        store.didChange = { [weak self] in self?.updateStatus() }
        updateStatus()
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        FilemanTheme.current.chrome.setFill()
        dirtyRect.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 39, width: bounds.width, height: 1).fill()
        NSRect(x: 0, y: bounds.height - 32, width: bounds.width, height: 1).fill()
    }

    override func layout() {
        super.layout()
        jump.frame = .init(x: 12, y: 9, width: 147, height: 24)
        go.setFrameOrigin(.init(x: 164, y: 7))
        copy.setFrameOrigin(.init(x: go.frame.maxX + 6, y: 7))
        retry.setFrameOrigin(.init(x: copy.frame.maxX + 5, y: 7))
        let start = copy.frame.maxX + 8
        let reserved: CGFloat = edit.isHidden ? 0 : edit.frame.width + 6
        findField.frame = .init(x: start, y: 8, width: max(60, min(240, bounds.width - start - findButton.frame.width - reserved - 62)), height: 24)
        findButton.setFrameOrigin(.init(x: findField.frame.maxX + 5, y: 7))
        edit.setFrameOrigin(.init(x: findButton.frame.maxX + 6, y: 7))
        status.frame = .init(x: 12, y: max(0, bounds.height - 25), width: max(0, bounds.width - 24), height: 18)
        let height = max(0, bounds.height - 72)
        horizontal.frame = .init(x: 0, y: 40, width: max(0, bounds.width - 16), height: height)
        grid.frame.size = .init(width: max(grid.minimumWidth, horizontal.contentSize.width),
                                height: horizontal.contentSize.height)
        scroller.frame = .init(x: bounds.width - 16, y: 40, width: 16, height: height)
        problem.frame = .init(x: 25, y: bounds.midY - 32, width: max(0, bounds.width - 50), height: 75)
        move(to: firstLine)
    }

    func close() { search?.cancel(); store.close() }

    func focusSearch() { window?.makeFirstResponder(findField) }

    @objc private func findNext() {
        if let search {
            search.cancel()
            self.search = nil
            findButton.title = L10n.t("native.doc.nextMatch")
            updateStatus()
            return
        }
        let value = findField.stringValue
        let pattern = value.hasPrefix("\"") && value.hasSuffix("\"") && value.count > 2 ?
            Data(value.dropFirst().dropLast().utf8) : ByteDraft.hex(value)
        guard let pattern, !pattern.isEmpty, pattern.count <= 4096 else {
            status.stringValue = L10n.t("native.hex.searchHint")
            return
        }
        findButton.title = L10n.t("native.file.cancel")
        search = Task { [weak self, store, selection] in
            defer {
                if !Task.isCancelled {
                    self?.search = nil
                    self?.findButton.title = L10n.t("native.doc.nextMatch")
                }
            }
            do {
                let offset = try await store.find(pattern, after: selection)
                guard !Task.isCancelled else { return }
                if let offset { self?.select(offset) }
                else { self?.status.stringValue = L10n.t("native.hex.missing") }
            } catch { if !Task.isCancelled { self?.status.stringValue = inspectionError(error) } }
        }
    }

    @objc private func modify() {
        guard !edit.isHidden, let parent = window, parent.attachedSheet == nil else { return }
        if search != nil { findNext() }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = (store.file.path as NSString).lastPathComponent
        sheet.isReleasedWhenClosed = false
        let editor = ByteEditor(file: store.file, initial: Int(selection ?? 0)) {
            [weak self, weak sheet] size, backup in
            if let sheet { sheet.sheetParent?.endSheet(sheet) }
            guard let self, let size else { return }
            store.resize(UInt64(size))
            selection = nil
            grid.selectedByte = nil
            updateStatus()
            move(to: firstLine)
            if let backup { status.stringValue = cmp("backupSaved") + " " + backup.path }
            NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
        }
        sheet.contentViewController = NSHostingController(rootView: editor)
        parent.beginSheet(sheet)
    }

    private func updateStatus() {
        let error = store.message
        problem.stringValue = error ?? (store.size == 0 ? L10n.t("preview.hex.emptyFile") : "")
        problem.isHidden = problem.stringValue.isEmpty
        horizontal.isHidden = !problem.isHidden
        scroller.isHidden = !problem.isHidden
        retry.isHidden = error == nil
        findField.isHidden = error != nil
        findButton.isHidden = error != nil
        edit.isEnabled = error == nil
        jump.isEnabled = problem.isHidden
        go.isEnabled = problem.isHidden
        var detail = L10n.t(edit.isHidden ? "preview.hex.modeReadonly" : "native.hex.editable") + "  ·  " + Format.bytes(store.size)
        copy.isEnabled = false
        if let selection {
            detail += "  ·  " + L10n.t("preview.hex.offset") + " 0x" + HexGrid.address(selection)
            if let value = store.byte(at: selection) {
                copy.isEnabled = true
                let bits = String(value, radix: 2)
                detail += "  ·  " + L10n.t("native.hex.byte") + " 0x" + HexGrid.hex[Int(value)]
                    + "  /  \(value)  /  " + String(repeating: "0", count: 8 - bits.count) + bits
            }
        }
        status.stringValue = detail
        status.toolTip = detail
        grid.needsDisplay = true
    }

    private func move(to line: UInt64) {
        firstLine = min(line, maxLine)
        scroller.isEnabled = maxLine > 0
        scroller.knobProportion = min(1, CGFloat(visible) / CGFloat(max(1, rowCount)))
        scroller.doubleValue = Double(firstLine) / Double(max(1, maxLine))
        grid.firstLine = firstLine
        let offset = firstLine * 16
        let length = min(store.size - offset, (visible + 1) * 16)
        store.display(offset..<(offset + length))
        grid.needsDisplay = true
    }

    func select(_ offset: UInt64) {
        guard offset < store.size else { return }
        selection = offset
        grid.selectedByte = offset
        jump.stringValue = "0x" + HexGrid.address(offset)
        jump.textColor = .labelColor
        let line = offset / 16
        if line < firstLine || line >= firstLine + visible {
            move(to: line - min(line, visible / 2))
        }
        updateStatus()
    }

    @objc private func goTo() {
        var value = jump.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("0x") { value.removeFirst(2) }
        guard let offset = UInt64(value, radix: 16), offset < store.size else {
            jump.textColor = .systemRed
            status.stringValue = L10n.t("native.hex.invalid")
            return
        }
        select(offset)
        window?.makeFirstResponder(self)
    }

    @objc private func copyByte() {
        guard let selection, let value = store.byte(at: selection) else { return }
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(HexGrid.hex[Int(value)], forType: .string)
    }

    @objc private func reload() {
        store.reset()
        updateStatus()
        move(to: firstLine)
    }

    @objc private func scrollBar() {
        switch scroller.hitPart {
        case .decrementPage: scrollLines(-Int(visible))
        case .incrementPage: scrollLines(Int(visible))
        default: move(to: UInt64((scroller.doubleValue * Double(maxLine)).rounded()))
        }
    }

    func scrollLines(_ lines: Int) {
        if lines < 0 { move(to: firstLine - min(firstLine, UInt64(-lines))) }
        else { move(to: firstLine + UInt64(lines)) }
    }

    override func scrollWheel(with event: NSEvent) {
        delta -= event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : HexGrid.lineHeight)
        let lines = Int(delta / HexGrid.lineHeight)
        delta -= CGFloat(lines) * HexGrid.lineHeight
        if lines != 0 { scrollLines(lines) }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 116: scrollLines(-Int(visible))
        case 121: scrollLines(Int(visible))
        case 115: move(to: 0)
        case 119: move(to: maxLine)
        case 125: select((selection ?? firstLine * 16) + 16)
        case 126: select(max(16, selection ?? firstLine * 16) - 16)
        case 123: select(max(1, selection ?? firstLine * 16) - 1)
        case 124: select((selection ?? firstLine * 16) + 1)
        default: super.keyDown(with: event)
        }
    }
}

@MainActor
final class HexGrid: NSView {
    static let lineHeight: CGFloat = 20
    static let hex = (0...255).map { String(format: "%02X", $0) }
    static func address(_ n: UInt64) -> String { String(format: "%08llX", n) }
    let store: HexWindowStore
    weak var owner: HexPreview?
    var firstLine: UInt64 = 0
    var selectedByte: UInt64?
    override var isFlipped: Bool { true }
    private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private lazy var unit = ("0" as NSString).size(withAttributes: [.font: font]).width
    private var bytesX: CGFloat { 24 + CGFloat(Self.address(store.size).count) * unit }
    private var asciiX: CGFloat { bytesX + 50 * unit }
    var minimumWidth: CGFloat { asciiX + 16 * unit + 16 }

    init(store: HexWindowStore) {
        self.store = store
        super.init(frame: .zero)
        identifier = .init("hexGrid")
        setAccessibilityLabel(L10n.t("native.hex.header"))
    }
    required init?(coder: NSCoder) { nil }

    func row(_ line: UInt64) -> (address: String, hex: String, ascii: String)? {
        let offset = line * 16
        guard offset < store.size, store.byte(at: offset) != nil else { return nil }
        var hex = "", ascii = ""
        for column in 0..<16 {
            guard let value = store.byte(at: offset + UInt64(column)) else { break }
            if column > 0 { hex += column == 8 ? "  " : " " }
            hex += Self.hex[Int(value)]
            ascii.unicodeScalars.append(UnicodeScalar((32...126).contains(value) ? value : 46))
        }
        return (Self.address(offset), hex, ascii)
    }

    override func draw(_ dirtyRect: NSRect) {
        FilemanTheme.current.surface.setFill()
        dirtyRect.fill()
        func text(_ s: String, _ x: CGFloat, _ y: CGFloat, _ color: NSColor = .textColor) {
            (s as NSString).draw(at: .init(x: x, y: y + 2), withAttributes: [.font: font, .foregroundColor: color])
        }
        text(L10n.t("preview.hex.offset"), 12, 0, .secondaryLabelColor)
        text((0..<16).map { ($0 == 8 ? " " : "") + Self.hex[$0] }.joined(separator: " "), bytesX, 0, .secondaryLabelColor)
        text("ASCII", asciiX, 0, .secondaryLabelColor)
        for index in 0..<max(0, Int(bounds.height / Self.lineHeight) - 1) {
            let line = firstLine + UInt64(index)
            let y = CGFloat(index + 1) * Self.lineHeight
            guard line * 16 < store.size else { break }
            guard let item = row(line) else {
                text(L10n.t("preview.hex.loadingRow"), bytesX, y, .tertiaryLabelColor)
                break
            }
            if let selectedByte, selectedByte / 16 == line {
                let col = CGFloat(selectedByte % 16)
                FilemanTheme.current.accent.withAlphaComponent(0.3).setFill()
                NSRect(x: bytesX + unit * (3 * col + (col >= 8 ? 1 : 0)), y: y, width: unit * 2, height: Self.lineHeight).fill()
                NSRect(x: asciiX + unit * col, y: y, width: unit, height: Self.lineHeight).fill()
            }
            text(item.address, 12, y, .secondaryLabelColor)
            text(item.hex, bytesX, y)
            text(item.ascii, asciiX, y, .secondaryLabelColor)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = Int(point.y / Self.lineHeight) - 1
        guard row >= 0, point.x >= bytesX else { return }
        let x = (point.x - bytesX) / unit
        let column = point.x >= asciiX ? Int((point.x - asciiX) / unit) : Int((x >= 24 ? x - 1 : x) / 3)
        guard column >= 0, column < 16 else { return }
        owner?.select((firstLine + UInt64(row)) * 16 + UInt64(column))
        window?.makeFirstResponder(owner)
    }

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) { super.scrollWheel(with: event) }
        else { owner?.scrollWheel(with: event) }
    }
}
