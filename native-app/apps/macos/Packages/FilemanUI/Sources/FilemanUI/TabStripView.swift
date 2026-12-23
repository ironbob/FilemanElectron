import AppKit
import Foundation

struct TabDisplayItem: Equatable {
    let id: UUID
    let title: String
}

@MainActor
final class TabChipView: NSView {
    let tabID: UUID
    var isActive = false {
        didSet { refreshAppearance() }
    }
    var onClick: (() -> Void)?
    var onClose: (() -> Void)?
    var onCloseOthers: (() -> Void)?
    var onCloseRight: (() -> Void)?

    private let titleField = NSTextField(labelWithString: "")
    private let closeButton = NSButton(title: "", target: nil, action: nil)
    private var hovered = false
    private var trackingArea: NSTrackingArea?

    init(tabID: UUID, title: String) {
        self.tabID = tabID
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 12, weight: .medium)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleField.stringValue = title
        titleField.toolTip = title

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.isBordered = false
        closeButton.image = Symbol.image("xmark", pointSize: 8.5, weight: .semibold)
        closeButton.imagePosition = .imageOnly
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closePressed)
        closeButton.toolTip = L10n.t("common.close")
        closeButton.setAccessibilityLabel(L10n.t("native.tab.close", ["name": title]))

        addSubview(titleField)
        addSubview(closeButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 92),
            widthAnchor.constraint(lessThanOrEqualToConstant: 210),

            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleField.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -6),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 14),
            closeButton.heightAnchor.constraint(equalToConstant: 14)
        ])
        refreshAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        let windowActive = window?.isKeyWindow ?? true
        titleField.font = .systemFont(ofSize: 12, weight: isActive ? .semibold : .regular)
        titleField.textColor = isActive ? .labelColor : .secondaryLabelColor
        closeButton.isHidden = !isActive && !hovered
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let windowActive = window?.isKeyWindow ?? true
        let fill: NSColor?
        if isActive {
            fill = windowActive ? NSColor.controlAccentColor.withAlphaComponent(0.16) : NSColor.unemphasizedSelectedContentBackgroundColor
        } else if hovered {
            fill = NSColor.quaternaryLabelColor.withAlphaComponent(0.35)
        } else {
            fill = nil
        }
        if let fill {
            fill.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let close = NSMenuItem(title: L10n.t("tabs.menu.close"), action: #selector(closePressed), keyEquivalent: "")
        close.target = self
        menu.addItem(close)
        let others = NSMenuItem(title: L10n.t("native.tabmenu.closeOthers"), action: #selector(closeOthersPressed), keyEquivalent: "")
        others.target = self
        menu.addItem(others)
        let right = NSMenuItem(title: L10n.t("native.tabmenu.closeRight"), action: #selector(closeRightPressed), keyEquivalent: "")
        right.target = self
        menu.addItem(right)
        return menu
    }

    @objc private func closePressed() {
        onClose?()
    }

    @objc private func closeOthersPressed() {
        onCloseOthers?()
    }

    @objc private func closeRightPressed() {
        onCloseRight?()
    }
}

@MainActor
final class TabStripView: NSVisualEffectView {
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onAdd: (() -> Void)?
    var onCloseOthers: ((UUID) -> Void)?
    var onCloseRight: ((UUID) -> Void)?

    private let stack = NSStackView()
    private let addButton = NSButton(title: "", target: nil, action: nil)
    private let separator = NSView()
    private var chips: [TabChipView] = []
    private var tabOrder: [UUID] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        material = .headerView
        blendingMode = .withinWindow
        state = .followsWindowActiveState

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        addSubview(stack)

        addButton.translatesAutoresizingMaskIntoConstraints = false
        addButton.isBordered = false
        addButton.image = Symbol.image("plus", pointSize: 11, weight: .medium)
        addButton.imagePosition = .imageOnly
        addButton.contentTintColor = .secondaryLabelColor
        addButton.target = self
        addButton.action = #selector(addPressed)
        addButton.toolTip = L10n.t("native.tab.new")
        addButton.setAccessibilityLabel(L10n.t("native.tab.new"))
        addSubview(addButton)

        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.wantsLayer = true
        addSubview(separator)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: addButton.leadingAnchor, constant: -4),

            addButton.leadingAnchor.constraint(equalTo: stack.trailingAnchor, constant: 4),
            addButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.widthAnchor.constraint(equalToConstant: 22),
            addButton.heightAnchor.constraint(equalToConstant: 22),

            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        separator.layer?.backgroundColor = NSColor.separatorColor.cgColor
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        separator.layer?.backgroundColor = NSColor.separatorColor.cgColor
    }

    func configure(tabs: [TabDisplayItem], activeID: UUID) {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        chips.removeAll()
        tabOrder = tabs.map(\.id)
        for tab in tabs {
            let chip = TabChipView(tabID: tab.id, title: tab.title)
            chip.isActive = tab.id == activeID
            chip.onClick = { [weak self] in self?.onSelect?(tab.id) }
            chip.onClose = { [weak self] in self?.onClose?(tab.id) }
            chip.onCloseOthers = { [weak self] in self?.onCloseOthers?(tab.id) }
            chip.onCloseRight = { [weak self] in self?.onCloseRight?(tab.id) }
            stack.addArrangedSubview(chip)
            chips.append(chip)
        }
        addButton.toolTip = L10n.t("native.tab.new")
        needsLayout = true
    }

    @objc private func addPressed() {
        onAdd?()
    }
}
