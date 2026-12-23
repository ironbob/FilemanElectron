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
        case name, size, modified, kind
    }

    private let mode: Mode
    private let iconImageView = NSImageView()
    private let labelField = NSTextField(labelWithString: "")
    private let tagsView = TagDotsView()
    private let gitLabel = NSTextField(labelWithString: "")
    private let trailingStack = NSStackView()
    private var iconTask: Task<Void, Never>?
    private var representedPath: String = ""

    init(mode: Mode, identifier: NSUserInterfaceItemIdentifier) {
        self.mode = mode
        super.init(frame: .zero)
        self.identifier = identifier
        switch mode {
        case .name:
            configureNameLayout()
        case .size, .modified, .kind:
            configureMetaLayout()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureNameLayout() {
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        iconImageView.imageScaling = .scaleProportionallyDown
        iconImageView.setContentHuggingPriority(.required, for: .horizontal)
        iconImageView.setContentCompressionResistancePriority(.required, for: .horizontal)

        labelField.translatesAutoresizingMaskIntoConstraints = false
        labelField.font = .systemFont(ofSize: 13)
        labelField.textColor = .labelColor
        labelField.lineBreakMode = .byTruncatingMiddle
        labelField.maximumNumberOfLines = 1
        labelField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        labelField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        tagsView.translatesAutoresizingMaskIntoConstraints = false
        tagsView.setContentHuggingPriority(.required, for: .horizontal)
        tagsView.setContentCompressionResistancePriority(.required, for: .horizontal)

        gitLabel.translatesAutoresizingMaskIntoConstraints = false
        gitLabel.font = .monospacedSystemFont(ofSize: 10, weight: .bold)
        gitLabel.textColor = .systemOrange
        gitLabel.setContentHuggingPriority(.required, for: .horizontal)
        gitLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        trailingStack.translatesAutoresizingMaskIntoConstraints = false
        trailingStack.orientation = .horizontal
        trailingStack.alignment = .centerY
        trailingStack.spacing = 4
        trailingStack.setHuggingPriority(.required, for: .horizontal)
        trailingStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailingStack.addArrangedSubview(tagsView)
        trailingStack.addArrangedSubview(gitLabel)

        addSubview(iconImageView)
        addSubview(labelField)
        addSubview(trailingStack)
        self.imageView = iconImageView
        self.textField = labelField

        NSLayoutConstraint.activate([
            iconImageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            iconImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: 17),
            iconImageView.heightAnchor.constraint(equalToConstant: 17),

            labelField.leadingAnchor.constraint(equalTo: iconImageView.trailingAnchor, constant: 5),
            labelField.centerYAnchor.constraint(equalTo: centerYAnchor),
            labelField.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -3),

            trailingStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            trailingStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailingStack.leadingAnchor.constraint(greaterThanOrEqualTo: labelField.trailingAnchor, constant: 3)
        ])
    }

    private func configureMetaLayout() {
        labelField.translatesAutoresizingMaskIntoConstraints = false
        labelField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        labelField.textColor = .secondaryLabelColor
        labelField.lineBreakMode = .byTruncatingTail
        labelField.maximumNumberOfLines = 1
        labelField.alignment = mode == .size ? .right : .left
        addSubview(labelField)
        self.textField = labelField

        NSLayoutConstraint.activate([
            labelField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: mode == .size ? 4 : 6),
            labelField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: mode == .size ? -8 : -6),
            labelField.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColorsForBackgroundStyle() }
    }

    private func updateColorsForBackgroundStyle() {
        let emphasized = backgroundStyle == .emphasized
        switch mode {
        case .name:
            labelField.textColor = emphasized ? .alternateSelectedControlTextColor : .labelColor
            gitLabel.textColor = emphasized ? .alternateSelectedControlTextColor : .systemOrange
        case .size, .modified, .kind:
            labelField.textColor = emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
        }
    }

    func configureName(entry: FileEntry, provider: SystemIconProvider) {
        representedPath = entry.path
        labelField.stringValue = entry.name
        labelField.toolTip = entry.path
        tagsView.tags = entry.colorTags
        if let git = entry.gitStatus {
            gitLabel.stringValue = git.letter
            gitLabel.isHidden = false
        } else {
            gitLabel.stringValue = ""
            gitLabel.isHidden = true
        }
        setAccessibilityLabel(entry.name)

        iconTask?.cancel()
        if let cached = provider.cachedIcon(for: entry) {
            iconImageView.image = cached
            return
        }
        let fallback = Symbol.image(entry.kind == .dir ? "folder" : "doc", pointSize: 13)
        iconImageView.image = fallback
        iconTask = Task { @MainActor [weak self] in
            let image = await provider.icon(for: entry)
            guard let self, !Task.isCancelled, self.representedPath == entry.path, let image else { return }
            self.iconImageView.image = image
        }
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
        case .name:
            break
        }
        labelField.toolTip = labelField.stringValue
        updateColorsForBackgroundStyle()
    }
}

// MARK: - Grid item

@MainActor
final class FileGridItemView: NSView {
    let iconImageView = NSImageView()
    let labelField = NSTextField(labelWithString: "")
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
        labelField.lineBreakMode = .byTruncatingMiddle
        labelField.maximumNumberOfLines = 1
        addSubview(iconImageView)
        addSubview(labelField)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 108, height: iconSize + 38)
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
        labelField.frame = NSRect(
            x: 8,
            y: 10 + icon + 5,
            width: bounds.width - 16,
            height: 16
        )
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

    func configure(entry: FileEntry) {
        entryPath = entry.path
        tags = entry.colorTags
        labelField.stringValue = entry.name
        labelField.toolTip = entry.path
        needsDisplay = true
        setAccessibilityLabel(entry.name)
    }

    func setSelected(_ selected: Bool) {
        isSelectedForDisplay = selected
        windowIsActive = window?.isKeyWindow ?? true
        refreshSelectionAppearance()
    }

    private func refreshSelectionAppearance() {
        labelField.textColor = (isSelectedForDisplay && windowIsActive) ? .alternateSelectedControlTextColor : .labelColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isSelectedForDisplay {
            let fill = windowIsActive ? NSColor.selectedContentBackgroundColor : NSColor.unemphasizedSelectedContentBackgroundColor
            fill.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 4), xRadius: 10, yRadius: 10).fill()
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

    override func prepareForReuse() {
        super.prepareForReuse()
        iconTask?.cancel()
        iconTask = nil
    }

    func configure(entry: FileEntry, provider: SystemIconProvider, iconSize: CGFloat) {
        guard let gridView else { return }
        representedPath = entry.path
        gridView.configure(entry: entry)
        gridView.iconSize = iconSize
        gridView.setSelected(isSelected)
        iconTask?.cancel()
        if let cached = provider.cachedIcon(for: entry) {
            gridView.iconImageView.image = cached
            return
        }
        gridView.iconImageView.image = Symbol.image(entry.kind == .dir ? "folder" : "doc", pointSize: 22)
        iconTask = Task { @MainActor [weak self, weak gridView] in
            let image = await provider.icon(for: entry)
            guard let self, let gridView, !Task.isCancelled, self.representedPath == entry.path, let image else { return }
            gridView.iconImageView.image = image
        }
    }
}

// MARK: - Interactive subclasses

@MainActor
final class PaneTableView: NSTableView {
    var onTab: (() -> Void)?
    var onOpen: (() -> Void)?
    var onInteraction: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        onInteraction?()
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 48 {
            onTab?()
            return
        }
        if event.keyCode == 125 && event.modifierFlags.contains(.command) {
            onOpen?()
            return
        }
        super.keyDown(with: event)
    }
}

@MainActor
final class PaneCollectionView: NSCollectionView {
    var onTab: (() -> Void)?
    var onOpen: (() -> Void)?
    var onInteraction: (() -> Void)?
    var onMagnify: ((CGFloat) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        onInteraction?()
        if event.clickCount == 2 {
            let point = convert(event.locationInWindow, from: nil)
            if let indexPath = indexPathForItem(at: point) {
                selectionIndexPaths = [indexPath]
                onOpen?()
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 48 {
            onTab?()
            return
        }
        if event.keyCode == 125 && event.modifierFlags.contains(.command) {
            onOpen?()
            return
        }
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
        let color = windowActive ? NSColor.controlAccentColor : NSColor.separatorColor
        color.setFill()
        bounds.fill()
    }
}

@MainActor
final class PaneStatusBarView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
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
