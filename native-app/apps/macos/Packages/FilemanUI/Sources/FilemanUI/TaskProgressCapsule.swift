import AppKit
import Combine
import FilemanCoreFFI
import Foundation

private final class ProgressRingView: NSView {
    var progress: Double = 0 {
        didSet {
            if abs(progress - oldValue) > 0.0005 { needsDisplay = true }
        }
    }
    var tint: NSColor = .controlAccentColor {
        didSet { needsDisplay = true }
    }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let radius = min(bounds.width, bounds.height) / 2 - 2
        guard radius > 0 else { return }
        let center = NSPoint(x: bounds.midX, y: bounds.midY)

        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = 2.3
        NSColor.quaternaryLabelColor.setStroke()
        track.stroke()

        let clamped = min(1, max(0, progress))
        guard clamped > 0.001 else { return }
        let active = NSBezierPath()
        active.appendArc(
            withCenter: center,
            radius: radius,
            startAngle: 90,
            endAngle: 90 - CGFloat(clamped) * 360,
            clockwise: true
        )
        active.lineWidth = 2.3
        active.lineCapStyle = .round
        tint.setStroke()
        active.stroke()
    }
}

private final class TaskProgressControl: NSControl {
    var onPress: (() -> Void)?
    private let ring = ProgressRingView()
    private let idleIcon = NSImageView()
    private let percentLabel = NSTextField(labelWithString: "")
    private var isPressed = false
    private var windowObservers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        NotificationCenter.default.addObserver(self, selector: #selector(refreshKeyState),
                                               name: .filemanAppearanceDidChange, object: nil)
        ring.translatesAutoresizingMaskIntoConstraints = false
        idleIcon.translatesAutoresizingMaskIntoConstraints = false
        idleIcon.image = NSImage(systemSymbolName: "checklist", accessibilityDescription: nil)
        idleIcon.contentTintColor = .labelColor
        percentLabel.translatesAutoresizingMaskIntoConstraints = false
        percentLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        percentLabel.textColor = .labelColor
        percentLabel.alignment = .right
        percentLabel.maximumNumberOfLines = 1

        addSubview(ring)
        addSubview(idleIcon)
        addSubview(percentLabel)
        NSLayoutConstraint.activate([
            ring.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            ring.centerYAnchor.constraint(equalTo: centerYAnchor),
            ring.widthAnchor.constraint(equalToConstant: 18),
            ring.heightAnchor.constraint(equalToConstant: 18),
            idleIcon.centerXAnchor.constraint(equalTo: ring.centerXAnchor),
            idleIcon.centerYAnchor.constraint(equalTo: ring.centerYAnchor),
            percentLabel.leadingAnchor.constraint(equalTo: ring.trailingAnchor, constant: 5),
            percentLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            percentLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(L10n.t("tasks.drawer.title"))
        setAccessibilityHelp(L10n.t("tasks.drawer.openTip"))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 74, height: 26) }

    func update(progress: Double, runningCount: Int) {
        let idle = runningCount == 0
        ring.isHidden = idle
        idleIcon.isHidden = !idle
        ring.progress = progress
        percentLabel.alignment = idle ? .center : .right
        percentLabel.stringValue = idle ? L10n.t("tasks.drawer.title") : Format.percent(progress)
        let description = idle ? L10n.t("tasks.drawer.title")
            : L10n.t("tasks.badge.progress", ["percent": "\(Int((progress * 100).rounded()))"])
        setAccessibilityLabel(description)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
        guard let window else {
            refreshKeyState()
            return
        }
        let center = NotificationCenter.default
        windowObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshKeyState() }
        })
        windowObservers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshKeyState() }
        })
        refreshKeyState()
    }

    @objc private func refreshKeyState() {
        let active = window?.isKeyWindow ?? true
        ring.tint = active ? FilemanTheme.current.accent : .secondaryLabelColor
        percentLabel.textColor = active ? .labelColor : .secondaryLabelColor
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        alphaValue = 0.65
        var keepTracking = true
        while keepTracking {
            guard let next = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged], until: .distantFuture, inMode: .eventTracking, dequeue: true) else {
                break
            }
            let location = convert(next.locationInWindow, from: nil)
            switch next.type {
            case .leftMouseUp:
                let inside = bounds.contains(location)
                endPress()
                if inside {
                    sendAction(action, to: target)
                }
                keepTracking = false
            case .leftMouseDragged:
                if bounds.contains(location) {
                    if alphaValue < 0.9 { alphaValue = 0.65 }
                } else if alphaValue < 0.9 {
                    alphaValue = 1
                }
            default:
                break
            }
        }
        if isPressed { endPress() }
    }

    private func endPress() {
        isPressed = false
        alphaValue = 1
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 49 {
            sendAction(action, to: target)
        } else {
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        sendAction(action, to: target)
        return true
    }
}

/// Floating glass capsule item hosted in the unified toolbar. Clicking it
/// toggles the trailing Inspector task drawer.
@MainActor
public final class TaskProgressCapsule: NSGlassEffectView {
    private let control = TaskProgressControl(frame: .zero)
    private var cancellables: Set<AnyCancellable> = []

    public var onToggle: (() -> Void)?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        style = .regular
        cornerRadius = 14
        tintColor = nil
        translatesAutoresizingMaskIntoConstraints = false

        control.target = self
        control.action = #selector(handlePress)
        contentView = control
        control.frame = NSRect(x: 0, y: 0, width: 74, height: 26)
        control.autoresizingMask = [.width, .height]

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 74),
            heightAnchor.constraint(equalToConstant: 26)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var intrinsicContentSize: NSSize { NSSize(width: 74, height: 26) }

    func setDrawerVisible(_ visible: Bool) {
        let hint = L10n.t(visible ? "tasks.drawer.closeTip" : "tasks.drawer.openTip")
        toolTip = hint
        control.setAccessibilityHelp(hint)
    }

    public func bind(taskCenter: TaskCenter) {
        taskCenter.$overallProgress.combineLatest(taskCenter.$runningCount)
            .removeDuplicates { $0 == $1 }
            .receive(on: RunLoop.main)
            .sink { [weak self] progress, count in
                self?.control.update(progress: progress, runningCount: count)
            }
            .store(in: &cancellables)
        control.update(progress: taskCenter.overallProgress, runningCount: taskCenter.runningCount)
    }

    @objc private func handlePress() {
        onToggle?()
    }
}
