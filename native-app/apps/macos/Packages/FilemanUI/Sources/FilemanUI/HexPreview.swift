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
    private let previous = NSButton()
    private let modeButton = NSButton()
    private let settings = NSButton()
    private let inspector = HexInspector()
    private var backPositions = [UInt64]()
    private var forwardPositions = [UInt64]()
    private var textMode = false
    private var rowWidth: UInt64 { UInt64(grid.columns) }
    private var rowPreference = UserDefaults.standard.integer(forKey: "fileman.hex.bprPref")
    private var panelWidth = CGFloat(UserDefaults.standard.double(forKey: "fileman.hex.inspectorWidth"))
    private var showInspector = !UserDefaults.standard.bool(forKey: "fileman.hex.inspectorCollapsed")
    private let edit = NSButton()
    private var copying: Task<Void, Never>?
    private var anchor: UInt64?
    private var search: Task<Void, Never>?
    private let status = NSTextField(labelWithString: "")
    private let retry = NSButton()
    private let copy = NSButton()
    private let horizontal = NSScrollView()
    private let problem = NSTextField(wrappingLabelWithString: "")
    private var delta: CGFloat = 0
    private(set) var firstLine: UInt64 = 0
    private(set) var selection: UInt64?
    private var rowCount: UInt64 { store.size / rowWidth + (store.size % rowWidth > 0 ? 1 : 0) }
    private var visible: UInt64 { UInt64(max(1, Int(grid.bounds.height / grid.rowHeight) - 1)) }
    private var maxLine: UInt64 { rowCount > visible ? rowCount - visible : 0 }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(core: LiveFilemanCore, file: ToolFile, size: UInt64, writable: Bool = false) {
        store = HexWindowStore(core: core, file: file, size: size)
        grid = HexGrid(store: store)
        super.init(frame: .zero)
        identifier = .init("hexPreview")
        for view in [horizontal, scroller, jump, go, status, retry, copy, problem, findField, findButton, edit] { addSubview(view) }
        if !(240...420).contains(panelWidth) { panelWidth = 300 }
        for button in [modeButton, previous, settings] {
            button.bezelStyle = .rounded
            button.target = self
            addSubview(button)
        }
        previous.image = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: nil)
        previous.action = #selector(findPrevious)
        previous.toolTip = L10n.t("preview.hex.prevMatchTip")
        modeButton.title = "Hex"
        modeButton.action = #selector(changeHexMode)
        modeButton.toolTip = L10n.t("preview.hex.findModeHexTip")
        settings.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil)
        settings.toolTip = L10n.t("preview.hex.viewSettingsTip")
        settings.action = #selector(viewMenu)
        addSubview(inspector)
        inspector.resetWidth = { [weak self] in
            self?.panelWidth = 300
            UserDefaults.standard.set(300, forKey: "fileman.hex.inspectorWidth")
            self?.needsLayout = true
        }
        inspector.resize = { [weak self] delta in
            guard let self else { return }
            panelWidth = min(420, max(240, panelWidth - delta))
            UserDefaults.standard.set(Double(panelWidth), forKey: "fileman.hex.inspectorWidth")
            needsLayout = true
        }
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
        let reserved = (edit.isHidden ? 0 : edit.frame.width + 6) + findButton.frame.width + 130
        let narrow = bounds.width - start - reserved < 100
        let y: CGFloat = narrow ? 39 : 7
        let leading = narrow ? 12 : start
        modeButton.frame = .init(x: leading, y: y, width: 56, height: 26)
        findField.frame = .init(x: leading + 59, y: y + 1,
                                width: max(60, min(255, bounds.width - leading - reserved - 54)), height: 24)
        previous.frame = .init(x: findField.frame.maxX + 4, y: y, width: 32, height: 26)
        findButton.setFrameOrigin(.init(x: previous.frame.maxX + 3, y: y))
        edit.setFrameOrigin(.init(x: findButton.frame.maxX + 6, y: y))
        settings.frame = .init(x: max(0, bounds.width - 82), y: 7, width: 38, height: 26)
        status.frame = .init(x: 12, y: max(0, bounds.height - 25), width: max(0, bounds.width - 24), height: 18)
        let top: CGFloat = narrow ? 72 : 40
        let height = max(0, bounds.height - top - 32)
        let sidebar = showInspector && bounds.width >= 610 ? min(panelWidth, bounds.width - 335) : 0
        inspector.isHidden = sidebar == 0
        inspector.frame = .init(x: bounds.width - sidebar, y: top, width: sidebar, height: height)
        let width = max(0, bounds.width - sidebar - 16)
        horizontal.frame = .init(x: 0, y: top, width: width, height: height)
        let oldOffset = firstLine * rowWidth
        grid.columns = [8, 16, 32].contains(rowPreference) ? rowPreference :
            ([32, 16, 8].first { grid.width(columns: $0) <= width } ?? 8)
        firstLine = oldOffset / rowWidth
        grid.frame.size = .init(width: max(grid.minimumWidth, horizontal.contentSize.width),
                                height: horizontal.contentSize.height)
        scroller.frame = .init(x: width, y: top, width: 16, height: height)
        problem.frame = .init(x: 25, y: bounds.midY - 32, width: max(0, bounds.width - 50), height: 75)
        move(to: firstLine)
    }

    func close() { copying?.cancel(); search?.cancel(); inspector.clear(); store.close() }

    func focusSearch() {
        if let range = grid.highlight, range.upperBound - range.lowerBound <= 4096 {
            let data = range.compactMap { store.byte(at: $0) }
            if data.count == range.count {
                textMode = false
                modeButton.title = "Hex"
                modeButton.toolTip = L10n.t("preview.hex.findModeHexTip")
                findField.placeholderString = L10n.t("native.hex.searchHint")
                findField.stringValue = data.map { HexGrid.hex[Int($0)] }.joined(separator: " ")
            }
        }
        window?.makeFirstResponder(findField)
        findField.selectText(nil)
    }

    private var query: String { textMode ? "\"" + findField.stringValue + "\"" : findField.stringValue }
    @objc private func findNext() { find(backwards: false) }
    @objc private func findPrevious() { find(backwards: true) }

    func find(backwards: Bool) {
        if let search {
            search.cancel()
            self.search = nil
            findButton.title = L10n.t("native.doc.nextMatch")
            updateStatus()
            return
        }
        guard let pattern = BytePattern(query), pattern.count <= 4096 else {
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
                let offset = try await store.find(pattern, after: selection, backwards: backwards)
                guard !Task.isCancelled else { return }
                if let offset {
                    self?.rememberPosition()
                    self?.select(offset)
                    self?.grid.highlight = offset..<(offset + UInt64(pattern.count))
                    self?.updateStatus()
                }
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
        let length = grid.highlight.map { $0.upperBound - $0.lowerBound } ?? 1
        let editor = ByteEditor(file: store.file, initial: Int(grid.highlight?.lowerBound ?? selection ?? 0),
                                initialQuery: query, initialLength: Int(min(65536, length))) {
            [weak self, weak sheet] size, backup in
            if let sheet { sheet.sheetParent?.endSheet(sheet) }
            guard let self, let size else { return }
            store.resize(UInt64(size))
            selection = nil
            backPositions.removeAll()
            forwardPositions.removeAll()
            grid.highlight = nil
            anchor = nil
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
        previous.isHidden = error != nil
        modeButton.isHidden = error != nil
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
        if let range = grid.highlight, range.upperBound - range.lowerBound > 1 {
            detail += "  ·  \(range.upperBound - range.lowerBound) B"
        }
        if showInspector { inspector.display(grid.highlight, store: store) }
        else { inspector.clear() }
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
        let offset = firstLine * rowWidth
        let length = min(store.size - offset, (visible + 1) * rowWidth)
        store.display(offset..<(offset + length))
        grid.needsDisplay = true
    }

    func select(_ offset: UInt64, extending: Bool = false) {
        guard offset < store.size else { return }
        selection = offset
        if !extending || anchor == nil { anchor = offset }
        let first = anchor ?? offset
        grid.highlight = min(first, offset)..<(max(first, offset) + 1)
        jump.stringValue = "0x" + HexGrid.address(offset)
        jump.textColor = .labelColor
        let line = offset / rowWidth
        if line < firstLine || line >= firstLine + visible {
            move(to: line - min(line, visible / 2))
        }
        updateStatus()
    }

    @objc private func changeHexMode() {
        textMode.toggle()
        modeButton.title = textMode ? L10n.t("preview.hex.findModeText") : "Hex"
        modeButton.toolTip = L10n.t(textMode ? "preview.hex.findModeTextTip" : "preview.hex.findModeHexTip")
        findField.placeholderString = textMode ? "UTF-8" : L10n.t("native.hex.searchHint")
        window?.makeFirstResponder(findField)
    }

    @objc private func viewMenu() {
        let menu = NSMenu()
        func add(_ title: String, _ tag: Int, _ checked: Bool) {
            let item = menu.addItem(withTitle: title, action: #selector(changeView(_:)), keyEquivalent: "")
            item.target = self
            item.tag = tag
            item.state = checked ? .on : .off
        }
        menu.addItem(.sectionHeader(title: L10n.t("preview.hex.bytesPerRow")))
        for n in [0, 8, 16, 32] { add(n == 0 ? L10n.t("preview.hex.auto") : "\(n)", n, rowPreference == n) }
        menu.addItem(.sectionHeader(title: L10n.t("preview.hex.fontSize")))
        for n in [12, 13, 14] { add("\(n)", n, grid.pointSize == n) }
        menu.addItem(.separator())
        add("ASCII", 100, grid.showASCII)
        add(L10n.t("preview.hex.inspectorTitle"), 101, showInspector)
        menu.popUp(positioning: nil, at: .init(x: settings.frame.minX, y: settings.frame.maxY), in: self)
    }

    @objc private func changeView(_ item: NSMenuItem) {
        let defaults = UserDefaults.standard
        switch item.tag {
        case 0, 8, 16, 32:
            rowPreference = item.tag
            defaults.set(rowPreference, forKey: "fileman.hex.bprPref")
        case 12...14:
            grid.pointSize = item.tag
            defaults.set(item.tag, forKey: "fileman.hex.fontSize")
        case 100:
            grid.showASCII.toggle()
            defaults.set(grid.showASCII, forKey: "fileman.hex.showAscii")
        case 101:
            showInspector.toggle()
            defaults.set(!showInspector, forKey: "fileman.hex.inspectorCollapsed")
        default: break
        }
        needsLayout = true
        updateStatus()
    }

    private func rememberPosition() {
        let offset = selection ?? firstLine * rowWidth
        if backPositions.last != offset { backPositions.append(offset) }
        if backPositions.count > 100 { backPositions.removeFirst() }
        forwardPositions.removeAll()
    }

    func shortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if event.keyCode == 99 || (flags.contains(.command) && event.charactersIgnoringModifiers?.lowercased() == "g") {
            find(backwards: flags.contains(.shift))
            return true
        }
        if event.window?.firstResponder is NSTextView { return false }
        if flags == [.command, .shift], event.charactersIgnoringModifiers == "+" { changeSize(by: 1); return true }
        if flags == .option, event.keyCode == 123 || event.keyCode == 124 {
            let present = selection ?? firstLine * rowWidth
            if event.keyCode == 123 {
                if let previous = backPositions.popLast() { forwardPositions.append(present); select(previous) }
            } else if let next = forwardPositions.popLast() { backPositions.append(present); select(next) }
            return true
        }
        if moveCursor(event) { return true }
        guard flags == .command else { return false }
        switch event.charactersIgnoringModifiers {
        case "a":
            guard store.size > 0 else { return true }
            anchor = 0
            selection = 0
            grid.highlight = 0..<store.size
            move(to: 0)
            updateStatus()
        case "c": copyByte()
        case "e": modify()
        case "l": window?.makeFirstResponder(jump); jump.selectText(nil)
        case "+", "=": changeSize(by: 1)
        case "-": changeSize(by: -1)
        default: return false
        }
        return true
    }

    private func changeSize(by amount: Int) {
        let item = NSMenuItem()
        item.tag = min(14, max(12, grid.pointSize + amount))
        changeView(item)
    }

    @objc private func goTo() {
        var value = jump.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sign = value.first
        if sign == "+" || sign == "-" { value.removeFirst() }
        let hex = value.hasPrefix("0x") || value.contains(where: { "abcdef".contains($0) })
        if value.hasPrefix("0x") { value.removeFirst(2) }
        guard !value.isEmpty, value.count <= 16, value.allSatisfy(\.isHexDigit),
              let magnitude = UInt64(value, radix: hex ? 16 : 10), store.size > 0 else {
            jump.textColor = .systemRed
            status.stringValue = L10n.t("native.hex.invalid")
            return
        }
        let base = selection ?? firstLine * rowWidth
        let offset: UInt64
        if sign == "-" { offset = base - min(base, magnitude) }
        else if sign == "+" { offset = base + min(store.size - 1 - base, magnitude) }
        else { offset = min(store.size - 1, magnitude) }
        rememberPosition()
        select(offset)
        window?.makeFirstResponder(self)
    }

    @objc func copyByte() {
        guard let range = grid.highlight else { return }
        copying?.cancel()
        guard range.upperBound - range.lowerBound <= 16 * 1024 * 1024 else {
            status.stringValue = L10n.t("native.hex.copyLimit")
            return
        }
        copying = Task { [weak self, store] in
            do {
                let data = try await store.readSelection(range)
                guard !Task.isCancelled, self?.grid.highlight == range else { return }
                var output = ""
                output.reserveCapacity(data.count * 3)
                for byte in data {
                    if !output.isEmpty { output.append(" ") }
                    output += HexGrid.hex[Int(byte)]
                }
                let board = NSPasteboard.general
                board.clearContents()
                board.setString(output, forType: .string)
            } catch { if !Task.isCancelled { self?.status.stringValue = inspectionError(error) } }
        }
    }

    @objc private func reload() {
        inspector.clear()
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
        delta -= event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : grid.rowHeight)
        let lines = Int(delta / grid.rowHeight)
        delta -= CGFloat(lines) * grid.rowHeight
        if lines != 0 { scrollLines(lines) }
    }

    private func moveCursor(_ event: NSEvent) -> Bool {
        guard store.size > 0, event.modifierFlags.intersection([.option, .control]).isEmpty else { return false }
        let command = event.modifierFlags.contains(.command)
        let offset = selection ?? firstLine * rowWidth
        let row = offset - offset % rowWidth
        let last = store.size - 1
        func advance(_ by: UInt64) -> UInt64 { offset + min(last - offset, by) }
        func retreat(_ by: UInt64) -> UInt64 { offset - min(offset, by) }
        let next: UInt64
        switch event.keyCode {
        case 116: next = retreat(visible * rowWidth)
        case 121: next = advance(visible * rowWidth)
        case 115: next = command ? 0 : row
        case 119: next = command ? last : min(last, row + (rowWidth - 1))
        case 125: next = command ? last : advance(rowWidth)
        case 126: next = command ? 0 : retreat(rowWidth)
        case 123: next = command ? row : retreat(1)
        case 124: next = command ? min(last, row + (rowWidth - 1)) : advance(1)
        default: return false
        }
        let extending = event.modifierFlags.contains(.shift)
        if extending && anchor == nil { anchor = offset }
        select(next, extending: extending)
        return true
    }

    override func keyDown(with event: NSEvent) {
        if !moveCursor(event) { super.keyDown(with: event) }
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
    var highlight: Range<UInt64>?
    override var isFlipped: Bool { true }
    var columns = 16
    var showASCII = (UserDefaults.standard.object(forKey: "fileman.hex.showAscii") as? Bool) ?? true
    var pointSize: Int = {
        let size = UserDefaults.standard.integer(forKey: "fileman.hex.fontSize")
        return (12...14).contains(size) ? size : 13
    }()
    var rowHeight: CGFloat { CGFloat(pointSize + 8) }
    private var font: NSFont { .monospacedSystemFont(ofSize: CGFloat(pointSize), weight: .regular) }
    private var unit: CGFloat { ("0" as NSString).size(withAttributes: [.font: font]).width }
    private var bytesX: CGFloat { 24 + CGFloat(Self.address(store.size).count) * unit }
    private var asciiX: CGFloat { bytesX + CGFloat(3 * columns + columns / 8) * unit }
    func width(columns: Int) -> CGFloat {
        bytesX + CGFloat((showASCII ? 4 : 3) * columns + columns / 8) * unit + 16
    }
    var minimumWidth: CGFloat { width(columns: columns) }

    init(store: HexWindowStore) {
        self.store = store
        super.init(frame: .zero)
        identifier = .init("hexGrid")
        setAccessibilityLabel(L10n.t("native.hex.header"))
    }
    required init?(coder: NSCoder) { nil }

    func row(_ line: UInt64) -> (address: String, hex: String, ascii: String)? {
        let offset = line * UInt64(columns)
        guard offset < store.size, store.byte(at: offset) != nil else { return nil }
        var hex = "", ascii = ""
        for column in 0..<columns {
            guard let value = store.byte(at: offset + UInt64(column)) else { break }
            if column > 0 { hex += column % 8 == 0 ? "  " : " " }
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
        let labels = (0..<columns).map { index in
            let padding = index > 0 && index % 8 == 0 ? " " : ""
            return padding + Self.hex[index]
        }
        text(labels.joined(separator: " "), bytesX, 0, .secondaryLabelColor)
        if showASCII { text("ASCII", asciiX, 0, .secondaryLabelColor) }
        for index in 0..<max(0, Int(bounds.height / rowHeight) - 1) {
            let line = firstLine + UInt64(index)
            let y = CGFloat(index + 1) * rowHeight
            guard line * UInt64(columns) < store.size else { break }
            guard let item = row(line) else {
                text(L10n.t("preview.hex.loadingRow"), bytesX, y, .tertiaryLabelColor)
                break
            }
            for column in 0..<columns where highlight?.contains(line * UInt64(columns) + UInt64(column)) == true {
                let col = CGFloat(column)
                FilemanTheme.current.accent.withAlphaComponent(0.3).setFill()
                NSRect(x: bytesX + unit * (3 * col + CGFloat(column / 8)), y: y, width: unit * 2, height: rowHeight).fill()
                if showASCII { NSRect(x: asciiX + unit * col, y: y, width: unit, height: rowHeight).fill() }
            }
            text(item.address, 12, y, .secondaryLabelColor)
            text(item.hex, bytesX, y)
            if showASCII { text(item.ascii, asciiX, y, .secondaryLabelColor) }
        }
    }

    override func mouseDown(with event: NSEvent) {
        hitByte(event, extending: event.modifierFlags.contains(.shift))
    }

    override func mouseDragged(with event: NSEvent) { hitByte(event, extending: true) }

    private func hitByte(_ event: NSEvent, extending: Bool) {
        let point = convert(event.locationInWindow, from: nil)
        let row = Int(point.y / rowHeight) - 1
        guard row >= 0 else { return }
        let base = (firstLine + UInt64(row)) * UInt64(columns)
        if point.x < bytesX {
            guard base < store.size else { return }
            owner?.select(base)
            owner?.select(min(store.size - 1, base + UInt64(columns - 1)), extending: true)
            window?.makeFirstResponder(owner)
            return
        }
        let x = Int((point.x - bytesX) / unit)
        let column: Int
        if point.x >= asciiX {
            guard showASCII else { return }
            column = Int((point.x - asciiX) / unit)
        } else { column = x / 25 * 8 + min(7, (x % 25) / 3) }
        guard column >= 0, column < columns else { return }
        owner?.select(base + UInt64(column), extending: extending)
        window?.makeFirstResponder(owner)
    }

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) { super.scrollWheel(with: event) }
        else { owner?.scrollWheel(with: event) }
    }
}
