import AppKit
import Combine
import FilemanCoreFFI
import Foundation

private final class ProgressRingView: NSView {
    private let arc = CAShapeLayer()
    var tint: NSColor = .controlAccentColor {
        didSet { needsLayout = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        arc.fillColor = nil
        arc.lineCap = .round
        arc.lineWidth = 2.3
        arc.strokeEnd = 0
        layer?.addSublayer(arc)
    }

    required init?(coder: NSCoder) { fatalError("no storyboard") }

    func update(_ value: Double, animated: Bool) {
        let fraction = min(1, max(0, CGFloat(value)))
        guard arc.strokeEnd != fraction else { return }
        let previous = arc.presentation()?.strokeEnd ?? arc.strokeEnd
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.strokeEnd = fraction
        CATransaction.commit()
        arc.removeAnimation(forKey: "progress")
        if animated && BrowserMotion.enabled && fraction > previous {
            let transition = CABasicAnimation(keyPath: "strokeEnd")
            transition.fromValue = previous
            transition.toValue = fraction
            transition.duration = 0.15
            arc.add(transition, forKey: "progress")
        }
    }

    override func layout() {
        super.layout()
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let path = CGMutablePath()
        path.addArc(center: center, radius: max(0, min(bounds.width, bounds.height) / 2 - 2),
                    startAngle: .pi / 2, endAngle: -.pi * 1.5, clockwise: true)
        arc.frame = bounds
        arc.path = path
        arc.strokeColor = tint.cgColor
    }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSBezierPath(ovalIn: bounds.insetBy(dx: 2, dy: 2))
        track.lineWidth = arc.lineWidth
        NSColor.quaternaryLabelColor.setStroke()
        track.stroke()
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

    private var lastProgress = 0.0
    private var activeCount = 0
    private var unread = 0

    func setFailures(_ count: Int) {
        unread = count
        update(progress: lastProgress, runningCount: activeCount)
    }

    func update(progress: Double, runningCount: Int) {
        lastProgress = progress
        activeCount = runningCount
        let idle = runningCount == 0
        let failed = unread > 0
        let single = runningCount == 1 && !failed
        if ring.isHidden == single { BrowserMotion.fade(self) }
        ring.update(progress, animated: !ring.isHidden && single)
        ring.isHidden = !single
        idleIcon.isHidden = single
        idleIcon.image = NSImage(systemSymbolName: failed ? "exclamationmark.circle.fill" : "checklist",
                                 accessibilityDescription: nil)
        idleIcon.contentTintColor = failed ? .systemRed : .labelColor
        percentLabel.alignment = idle && !failed ? .center : .right
        percentLabel.stringValue = failed ? String(unread) :
            (idle ? L10n.t("tasks.drawer.title") : single ? Format.percent(progress) : String(runningCount))
        let description = failed ? L10n.t("tasks.badge.failure", ["count": String(unread)]) :
            (idle ? L10n.t("tasks.drawer.title") : L10n.t("tasks.badge.count", ["count": String(runningCount)]))
        setAccessibilityLabel(description)
        setAccessibilityValue(single ? Format.percent(progress) : description)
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

    func setFailures(_ count: Int) { control.setFailures(count) }

    public func bind(taskCenter: TaskCenter) {
        taskCenter.$overallProgress.combineLatest(taskCenter.$runningCount, taskCenter.$pendingCount)
            .receive(on: RunLoop.main)
            .sink { [weak self] progress, running, pending in
                self?.control.update(progress: progress, runningCount: running + pending)
            }
            .store(in: &cancellables)
        control.update(progress: taskCenter.overallProgress, runningCount: taskCenter.activeTasks.count)
    }

    @objc private func handlePress() {
        onToggle?()
    }
}
