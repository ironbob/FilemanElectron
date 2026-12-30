import AppKit
import FilemanCoreFFI
import FilemanHost
import Foundation

// MARK: - Tag dots

private final class TagDotsView: NSView {
    var tags: [FileColorTag] = [] {
        didSet {
            isHidden = tags.isEmpty
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: CGFloat(tags.count) * 8, height: 8)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        for (index, tag) in tags.enumerated() {
            tag.nsColor.setFill()
            let dot = NSRect(x: CGFloat(index) * 8 + 1, y: (bounds.height - 6) / 2, width: 6, height: 6)
            NSBezierPath(ovalIn: dot).fill()
        }
    }
}

// MARK: - List row cells

@MainActor
final class FileRowCellView: NSTableCellView {
    enum Mode {
        case name, size, modified, kind, permissions
    }

    private let mode: Mode
    private lazy var iconImageView = NSImageView()
    let labelField = NSTextField(labelWithString: "")
    private lazy var tagsView = TagDotsView()
    private var badgeColor: NSColor = .systemOrange
    private(set) lazy var gitLabel = NSTextField(labelWithString: "")
    private var iconTask: Task<Void, Never>?
    private var representedPath: String = ""

    init(mode: Mode, identifier: NSUserInterfaceItemIdentifier) {
        self.mode = mode
        super.init(frame: .zero)
        self.identifier = identifier
        switch mode {
        case .name:
            configureNameLayout()
        case .size, .modified, .kind, .permissions:
            configureMetaLayout()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func isNameWhitespace(at point: NSPoint) -> Bool {
        guard mode == .name, labelField.frame.width > 0 else { return false }
        let textEnd = labelField.frame.minX + ceil(labelField.intrinsicContentSize.width)
        return point.x > textEnd + 4 && point.x < labelField.frame.maxX
    }

    private func configureNameLayout() {
        iconImageView.imageScaling = .scaleProportionallyDown
        labelField.font = .systemFont(ofSize: 13)
        labelField.textColor = .labelColor
        labelField.lineBreakMode = .byTruncatingMiddle
        labelField.maximumNumberOfLines = 1
        gitLabel.font = .monospacedSystemFont(ofSize: 10, weight: .bold)
        gitLabel.textColor = .systemOrange
        addSubview(iconImageView)
        addSubview(labelField)
        addSubview(tagsView)
        addSubview(gitLabel)
        imageView = iconImageView
        textField = labelField
    }

    private func configureMetaLayout() {
        labelField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        labelField.textColor = .secondaryLabelColor
        labelField.lineBreakMode = .byTruncatingTail
        labelField.maximumNumberOfLines = 1
        labelField.alignment = mode == .size ? .right : .left
        addSubview(labelField)
        textField = labelField
    }

    // Fixed-height cells use the actual column bounds. Keep the native label
    // and image views for selection styling, accessibility and inline editing.
    override func layout() {
        super.layout()
        func rect(_ x: CGFloat, _ width: CGFloat, _ height: CGFloat) -> NSRect {
            NSRect(x: x, y: floor(bounds.midY - height / 2), width: max(0, width), height: height)
        }
        let height = ceil(labelField.intrinsicContentSize.height)
        guard mode == .name else {
            labelField.frame = rect(mode == .size ? 4 : 6, bounds.width - 12, height)
            return
        }
        iconImageView.frame = FilemanTheme.current.themed ? rect(2, 20, 20) : rect(4, 17, 17)
        var right = bounds.width - 5
        if !gitLabel.isHidden {
            let badge = gitLabel.intrinsicContentSize
            right -= ceil(badge.width)
            gitLabel.frame = rect(right, ceil(badge.width), ceil(badge.height))
            right -= 4
        }
        if !tagsView.isHidden {
            let width = min(tagsView.intrinsicContentSize.width, max(0, right - 46))
            right -= width
            tagsView.frame = rect(right, width, 8)
            right -= 3
        }
        labelField.frame = rect(26, right - 26, height)
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColorsForBackgroundStyle() }
    }

    private func updateColorsForBackgroundStyle() {
        let emphasized = backgroundStyle == .emphasized
        switch mode {
        case .name:
            labelField.textColor = emphasized ? .alternateSelectedControlTextColor : FilemanTheme.current.ink
            gitLabel.textColor = emphasized ? .alternateSelectedControlTextColor : badgeColor
        case .size, .modified, .kind, .permissions:
            labelField.textColor = emphasized ? .alternateSelectedControlTextColor : FilemanTheme.current.secondary
        }
    }

    func cancelIconLoad() {
        iconTask?.cancel()
        iconTask = nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelIconLoad()
    }

    func configureName(entry: FileEntry, provider: SystemIconProvider, thumbnail: MediaThumbnails.Request?) {
        representedPath = entry.path
        labelField.stringValue = entry.name
        labelField.toolTip = entry.symlinkTarget.map { entry.path + " → " + $0 } ?? entry.path
        tagsView.tags = entry.colorTags
        badgeColor = entry.gitStatus?.tint ?? .secondaryLabelColor
        updateColorsForBackgroundStyle()
        if entry.kind == .symlink || entry.gitStatus != nil {
            gitLabel.stringValue = [entry.kind == .symlink ? "↗" : nil, entry.gitStatus?.letter]
                .compactMap { $0 }.joined(separator: " ")
            gitLabel.isHidden = false
        } else {
            gitLabel.stringValue = ""
            gitLabel.isHidden = true
        }
        needsLayout = true
        setAccessibilityLabel(entry.name)

        iconTask?.cancel()
        let cached = ThemeAssets.shared.file(entry) ?? provider.cachedIcon(for: entry)
        iconImageView.image = cached ?? Symbol.image(entry.kind == .dir ? "folder" : "doc", pointSize: 13)
        guard thumbnail != nil || cached == nil else { return }
        iconTask = Task { @MainActor [weak self] in
            if cached == nil, let image = await provider.icon(for: entry), !Task.isCancelled {
                self?.iconImageView.image = image
            }
            guard !Task.isCancelled, let image = await thumbnail?(), !Task.isCancelled,
                  self?.representedPath == entry.path else { return }
            self?.iconImageView.image = image
        }
    }

    private static func permissions(_ mode: UInt32) -> String {
        var result = ""
        for index in 0..<3 {
            let bits = (mode >> (6 - index * 3)) & 7
            result += bits & 4 == 0 ? "-" : "r"
            result += bits & 2 == 0 ? "-" : "w"
            let executable = bits & 1 != 0
            if mode & (0o4000 >> index) != 0 {
                let special = index == 2 ? "t" : "s"
                result += executable ? special : special.uppercased()
            } else {
                result += executable ? "x" : "-"
            }
        }
        return result
    }

    func configureMeta(entry: FileEntry) {
        representedPath = entry.path
        switch mode {
        case .size:
            labelField.stringValue = Format.fileSize(entry)
        case .modified:
            labelField.stringValue = Format.date(entry.modifiedTime)
        case .kind:
            labelField.stringValue = Format.fileKind(entry)
        case .permissions:
            labelField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            labelField.stringValue = entry.mode.map { Self.permissions($0) } ?? "—"
        case .name:
            break
        }
        if mode == .permissions, let bits = entry.mode {
            labelField.toolTip = String(format: "%04o", bits & 0o7777)
        } else {
            labelField.toolTip = labelField.stringValue
        }
        updateColorsForBackgroundStyle()
    }
}

// MARK: - Grid item

@MainActor
final class FileGridItemView: NSView {
    let iconImageView = NSImageView()
    private let playBadge = NSImageView()
    private let favoriteBadge = NSImageView()
    private var hovered = false
    var paneActive = true {
        didSet { if oldValue != paneActive { needsDisplay = true } }
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        if !isSelectedForDisplay { BrowserMotion.fade(self, duration: 0.09) }
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    func showFavorite(_ favorite: Bool) {
        favoriteBadge.isHidden = !favorite
    }
    let labelField = NSTextField(labelWithString: "")
    let gitLabel = NSTextField(labelWithString: "")
    private var badgeColor: NSColor = .systemOrange
    private(set) var entryPath: String = ""
    private(set) var tags: [FileColorTag] = []
    private(set) var isSelectedForDisplay = false
    private var windowIsActive = true
    private var windowObservers: [NSObjectProtocol] = []
    var iconSize: CGFloat = 64 {
        didSet { needsLayout = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconImageView.imageScaling = .scaleProportionallyDown
        labelField.font = .systemFont(ofSize: 12)
        labelField.textColor = .labelColor
        labelField.alignment = .center
        labelField.cell?.usesSingleLineMode = false
        labelField.cell?.wraps = true
        labelField.lineBreakMode = .byCharWrapping
        labelField.maximumNumberOfLines = 2
        BrowserMotion.track(self)
        addSubview(iconImageView)
        favoriteBadge.image = Symbol.image("star.circle.fill", pointSize: 17)
        favoriteBadge.contentTintColor = .systemOrange
        favoriteBadge.isHidden = true
        addSubview(favoriteBadge)
        playBadge.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
        playBadge.contentTintColor = .white
        playBadge.imageScaling = .scaleProportionallyDown
        playBadge.wantsLayer = true
        playBadge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
        playBadge.layer?.cornerRadius = 8
        playBadge.isHidden = true
        addSubview(playBadge)
        addSubview(labelField)
        gitLabel.font = .monospacedSystemFont(ofSize: 11, weight: .bold)
        gitLabel.isHidden = true
        addSubview(gitLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 108, height: iconSize + 54)
    }

    override func layout() {
        super.layout()
        let icon = iconSize
        iconImageView.frame = NSRect(
            x: (bounds.width - icon) / 2,
            y: 10,
            width: icon,
            height: icon
        )
        favoriteBadge.frame = NSRect(x: iconImageView.frame.maxX - 15, y: 9, width: 18, height: 18)
        if !playBadge.isHidden, let size = iconImageView.image?.size {
            let ratio = min(1, icon / max(size.width, size.height, 1))
            playBadge.frame = NSRect(x: iconImageView.frame.midX - size.width * ratio / 2 + 2,
                                     y: iconImageView.frame.midY + size.height * ratio / 2 - 18,
                                     width: 16, height: 16)
        }
        labelField.frame = NSRect(
            x: 8,
            y: 10 + icon + 5,
            width: bounds.width - (gitLabel.isHidden ? 16 : 30),
            height: 32
        )
        fitName()
        gitLabel.frame = NSRect(x: bounds.width - 20, y: 10 + icon + 6, width: 14, height: 16)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
        windowIsActive = window?.isKeyWindow ?? true
        needsDisplay = true
        guard let window else { return }
        let center = NotificationCenter.default
        let keyObserver = center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.windowIsActive = true
                self?.refreshSelectionAppearance()
            }
        }
        let resignObserver = center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.windowIsActive = false
                self?.refreshSelectionAppearance()
            }
        }
        windowObservers = [keyObserver, resignObserver]
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshSelectionAppearance()
    }

    // Preserve the suffix on long names without changing the selection or rename value.
    private var fullName = ""
    private func fitName() {
        guard let font = labelField.font, !fullName.isEmpty, labelField.bounds.width > 8 else { return }
        let text = Self.displayName(fullName, width: labelField.bounds.width - 12, font: font)
        if labelField.stringValue != text { labelField.stringValue = text }
    }

    static func displayName(_ name: String, width: CGFloat, font: NSFont) -> String {
        func fits(_ text: String) -> Bool {
            ceil((text as NSString).size(withAttributes: [.font: font]).width) <= width
        }
        guard !fits(name) else { return name }
        var first = ""
        for character in name {
            let next = first + String(character)
            if !fits(next) { break }
            first = next
        }
        let ext = (name as NSString).pathExtension
        if !ext.isEmpty && fits("." + ext) {
            first = String(first.prefix(max(0, name.count - ext.count - 1)))
        }
        var tail = String(name.dropFirst(first.count))
        if fits(tail) {
            // Avoid orphaned letters or a lone extension on line two.
            while first.count > 1, first.count > tail.count, let character = first.last {
                let candidate = String(character) + tail
                guard fits(candidate) else { break }
                tail = candidate
                first.removeLast()
            }
        } else {
            var suffix = "…"
            for character in tail.reversed() {
                let candidate = "…" + String(character) + suffix.dropFirst()
                guard fits(candidate) else { break }
                suffix = candidate
            }
            tail = suffix
        }
        return first + "\n" + tail
    }

    func showThumbnail(_ image: NSImage, movie: Bool) {
        iconImageView.image = image
        playBadge.isHidden = !movie || min(image.size.width, image.size.height) < 20
        needsLayout = true
    }

    func configure(entry: FileEntry) {
        playBadge.isHidden = true
        entryPath = entry.path
        tags = entry.colorTags
        gitLabel.stringValue = entry.gitStatus?.letter ?? ""
        gitLabel.isHidden = entry.gitStatus == nil
        badgeColor = entry.gitStatus?.tint ?? .secondaryLabelColor
        refreshSelectionAppearance()
        needsLayout = true
        fullName = entry.kind == .symlink ? "↗ " + entry.name : entry.name
        labelField.stringValue = fullName
        labelField.toolTip = entry.symlinkTarget.map { entry.path + " → " + $0 } ?? entry.path
        needsDisplay = true
        setAccessibilityLabel(entry.name)
    }

    func setSelected(_ selected: Bool) {
        isSelectedForDisplay = selected
        windowIsActive = window?.isKeyWindow ?? true
        refreshSelectionAppearance()
    }

    private func refreshSelectionAppearance() {
        gitLabel.textColor = badgeColor
        labelField.textColor = FilemanTheme.current.ink
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isSelectedForDisplay || (hovered && windowIsActive) else { return }
        let theme = FilemanTheme.current
        let color = paneActive && windowIsActive ? theme.accent : theme.secondary
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 3),
                                 xRadius: theme.radius + 2, yRadius: theme.radius + 2)
        color.withAlphaComponent(isSelectedForDisplay ? 0.12 : 0.055).setFill()
        shape.fill()
        if isSelectedForDisplay {
            color.setStroke()
            shape.lineWidth = paneActive && windowIsActive ? 1.5 : 1
            shape.stroke()
        }
    }
}

@MainActor
final class FileGridItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("FileGridItem")

    private var iconTask: Task<Void, Never>?
    private var representedPath: String = ""

    private var gridView: FileGridItemView? { view as? FileGridItemView }

    override func loadView() {
        view = FileGridItemView(frame: NSRect(x: 0, y: 0, width: 108, height: 104))
    }

    override var isSelected: Bool {
        didSet {
            gridView?.setSelected(isSelected)
        }
    }

    func cancelIconLoad() {
        iconTask?.cancel()
        iconTask = nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelIconLoad()
    }

    func configure(entry: FileEntry, provider: SystemIconProvider, iconSize: CGFloat,
                   thumbnail: MediaThumbnails.Request?, local: Bool) {
        guard let gridView else { return }
        representedPath = entry.path
        gridView.configure(entry: entry)
        gridView.iconSize = iconSize
        gridView.setSelected(isSelected)
        iconTask?.cancel()
        let cached = ThemeAssets.shared.file(entry, grid: true) ?? provider.cachedIcon(for: entry)
        let richPreview = local && entry.kind == .file && entry.fileExtension?.lowercased() == "pdf"
        gridView.iconImageView.image = cached ?? Symbol.image(entry.kind == .dir ? "folder" : "doc", pointSize: 22)
        guard richPreview || thumbnail != nil || cached == nil else { return }
        iconTask = Task { @MainActor [weak self, weak gridView] in
            if cached == nil, let image = await provider.icon(for: entry), !Task.isCancelled {
                gridView?.iconImageView.image = image
            }
            guard !Task.isCancelled, self?.representedPath == entry.path else { return }
            if let thumbnail {
                if let image = await thumbnail(), !Task.isCancelled, self?.representedPath == entry.path {
                    gridView?.showThumbnail(image, movie: MediaThumbnails.Kind(entry) == .movie)
                }
                return
            }
            guard richPreview, let self, let gridView else { return }
            let size = CGSize(width: iconSize, height: iconSize)
            let thumb = await provider.thumbnail(for: URL(fileURLWithPath: entry.path), size: size, modified: entry.modifiedTime)
            if !Task.isCancelled, self.representedPath == entry.path, let thumb {
                gridView.iconImageView.image = thumb
            }
        }
    }
}

// MARK: - Interactive subclasses

@MainActor
final class PaneTableView: NSTableView {
    var locate: ((NSEvent) -> Bool)?
    var onCommand: ((FileCommand) -> Void)?
    var contextMenu: ((Int) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        onInteraction?()
        let point = convert(event.locationInWindow, from: nil)
        return contextMenu?(row(at: point))
    }

    var onTab: (() -> Bool)?
    var navigateSelection: ((NSEvent) -> Bool)?
    var pointerSelection: ((Int?, NSEvent) -> Bool)?
    var onOpen: (() -> Void)?
    var onInteraction: (() -> Void)?
    var onColumnArrow: ((Bool) -> Bool)?

    override var acceptsFirstResponder: Bool { true }

    private var marquee: MarqueeSelection?

    func canStartMarquee(at point: NSPoint) -> Bool {
        let row = row(at: point)
        guard row >= 0 else { return point.y >= 0 }
        // Keep icons, filenames, badges and all metadata columns available for file drags.
        let column = column(at: point)
        guard column >= 0, tableColumns[column].identifier.rawValue == "name",
              let cell = view(atColumn: column, row: row, makeIfNecessary: false) as? FileRowCellView
        else { return false }
        return cell.isNameWhitespace(at: cell.convert(point, from: self))
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        endMarquee()
        super.viewWillMove(toWindow: newWindow)
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(windowLostFocus),
                                                   name: NSWindow.didResignKeyNotification, object: newWindow)
        }
    }

    @objc private func windowLostFocus() { endMarquee(restore: true) }

    func endMarquee(restore: Bool = false, click: Bool = false) {
        let pending = marquee
        marquee = nil
        pending?.finish(restore: restore, click: click)
    }

    override func mouseDown(with event: NSEvent) {
        endMarquee()
        onInteraction?()
        let point = convert(event.locationInWindow, from: nil)
        let hit = row(at: point)
        if pointerSelection?(hit < 0 ? nil : hit, event) == true { return }
        guard event.clickCount == 1, event.modifierFlags.intersection([.shift, .control, .option]).isEmpty,
              canStartMarquee(at: point) else {
            super.mouseDown(with: event)
            return
        }
        guard window?.makeFirstResponder(self) == true else { return }
        marquee = MarqueeSelection(table: self, origin: point, additive: event.modifierFlags.contains(.command))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let marquee else { super.mouseDragged(with: event); return }
        marquee.drag(event)
    }

    override func mouseUp(with event: NSEvent) {
        guard marquee != nil else { super.mouseUp(with: event); return }
        endMarquee(click: true)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 && marquee != nil { endMarquee(restore: true); return }
        if (event.keyCode == 123 || event.keyCode == 124),
           event.modifierFlags.intersection([.control, .command, .option, .shift]).isEmpty,
           onColumnArrow?(event.keyCode == 124) == true { return }
        if event.modifierFlags.intersection([.control, .command, .option, .shift]).isEmpty {
            if event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 120 { onCommand?(.rename); return }
            if event.keyCode == 49 {
                if locate?(event) != true { onCommand?(.preview) }
                return
            }
            if event.keyCode == 117 { onCommand?(.trash); return }
        }
        if event.keyCode == 48, event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            if onTab?() != true {
                if event.modifierFlags.contains(.shift) { window?.selectPreviousKeyView(self) }
                else { window?.selectNextKeyView(self) }
            }
            return
        }
        if navigateSelection?(event) == true { return }
        if event.keyCode == 125 && event.modifierFlags.contains(.command) {
            onOpen?()
            return
        }
        if locate?(event) == true { return }
        super.keyDown(with: event)
    }
}

@MainActor
final class PaneCollectionView: NSCollectionView {
    var locate: ((NSEvent) -> Bool)?
    var onCommand: ((FileCommand) -> Void)?
    var contextMenu: ((Int) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        onInteraction?()
        let point = convert(event.locationInWindow, from: nil)
        return contextMenu?(indexPathForItem(at: point)?.item ?? -1)
    }

    var onTab: (() -> Bool)?
    var navigateSelection: ((NSEvent) -> Bool)?
    var pointerSelection: ((Int?, NSEvent) -> Bool)?
    var onOpen: (() -> Void)?
    var onInteraction: (() -> Void)?
    var onMagnify: ((CGFloat) -> Void)?
    var onDoubleClick: ((Int) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        onInteraction?()
        let hit = indexPathForItem(at: convert(event.locationInWindow, from: nil))?.item
        if pointerSelection?(hit, event) == true { return }
        if event.clickCount == 2, let hit {
            onDoubleClick?(hit)
            return
        }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.control, .command, .option, .shift]).isEmpty {
            if event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 120 { onCommand?(.rename); return }
            if event.keyCode == 49 {
                if locate?(event) != true { onCommand?(.preview) }
                return
            }
            if event.keyCode == 117 { onCommand?(.trash); return }
        }
        if event.keyCode == 48, event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            if onTab?() != true {
                if event.modifierFlags.contains(.shift) { window?.selectPreviousKeyView(self) }
                else { window?.selectNextKeyView(self) }
            }
            return
        }
        if navigateSelection?(event) == true { return }
        if event.keyCode == 125 && event.modifierFlags.contains(.command) {
            onOpen?()
            return
        }
        if locate?(event) == true { return }
        super.keyDown(with: event)
    }

    override func magnify(with event: NSEvent) {
        onMagnify?(event.magnification)
    }
}

// MARK: - Pane chrome views

@MainActor
final class PaneIndicatorView: NSView {
    var isActive: Bool = false {
        didSet { needsDisplay = true }
    }
    private var windowObservers: [NSObjectProtocol] = []

    override var isOpaque: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
        needsDisplay = true
        guard let window else { return }
        let center = NotificationCenter.default
        let key = center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
        let resign = center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
        windowObservers = [key, resign]
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isActive else { return }
        let windowActive = window?.isKeyWindow ?? true
        let color = windowActive ? FilemanTheme.current.accent : NSColor.separatorColor
        color.setFill()
        bounds.fill()
    }
}

@MainActor
final class PaneStatusBarView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        FilemanTheme.current.chrome.withAlphaComponent(0.60).setFill()
        bounds.fill(using: .sourceOver)
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }
}

@MainActor
final class PaneBannerView: NSVisualEffectView {
    var onAction: (() -> Void)?
    var onClose: (() -> Void)?

    private let iconView = NSImageView()
    private let messageLabel = NSTextField(labelWithString: "")
    private let actionButton = NSButton(title: "", target: nil, action: nil)
    private let closeButton = NSButton(title: "", target: nil, action: nil)
    private let stack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .headerView
        blendingMode = .withinWindow
        state = .followsWindowActiveState

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.font = .systemFont(ofSize: 12)
        messageLabel.textColor = .labelColor
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.maximumNumberOfLines = 1
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        actionButton.translatesAutoresizingMaskIntoConstraints = false
        actionButton.isBordered = false
        actionButton.font = .systemFont(ofSize: 12, weight: .medium)
        actionButton.contentTintColor = .controlAccentColor
        actionButton.target = self
        actionButton.action = #selector(actionPressed)
        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.isBordered = false
        closeButton.image = Symbol.image("xmark.circle.fill", pointSize: 12)
        closeButton.imagePosition = .imageOnly
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closePressed)
        closeButton.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        closeButton.toolTip = L10n.t("native.pane.clearFilter")

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(messageLabel)
        stack.addArrangedSubview(actionButton)
        stack.addArrangedSubview(closeButton)
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),
            closeButton.widthAnchor.constraint(equalToConstant: 18),
            closeButton.heightAnchor.constraint(equalToConstant: 18)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(icon: String, text: String, actionTitle: String?, closeTooltip: String) {
        iconView.image = Symbol.image(icon, pointSize: 12)
        messageLabel.stringValue = text
        messageLabel.toolTip = text
        if let actionTitle {
            actionButton.title = actionTitle
            actionButton.isHidden = false
        } else {
            actionButton.title = ""
            actionButton.isHidden = true
        }
        closeButton.toolTip = closeTooltip
        closeButton.setAccessibilityLabel(closeTooltip)
        setAccessibilityLabel(text)
    }

    @objc private func actionPressed() {
        onAction?()
    }

    @objc private func closePressed() {
        onClose?()
    }
}
