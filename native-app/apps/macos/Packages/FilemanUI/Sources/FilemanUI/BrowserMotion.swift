import AppKit

/// Animate presentation only. Selection, hit testing and command targets change immediately.
@MainActor
enum BrowserMotion {
    static var enabled: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    static func fade(_ view: NSView, duration: TimeInterval = 0.12) {
        guard enabled, view.window?.isVisible == true, !view.isHiddenOrHasHiddenAncestor,
              let layer = view.layer else { return }
        let transition = CATransition()
        transition.type = .fade
        transition.duration = duration
        transition.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(transition, forKey: "browser.fade")
    }

    static func animate(_ view: NSView, property: String, from: CGFloat, to: CGFloat, duration: TimeInterval) {
        guard enabled, view.window?.isVisible == true, let layer = view.layer, from != to else { return }
        let animation = CABasicAnimation(keyPath: property)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(animation, forKey: "browser." + property)
    }

    static func track(_ view: NSView, moves: Bool = false) {
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect]
        if moves { options.insert(.mouseMoved) }
        view.addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: view, userInfo: nil))
    }
}

final class FolderHeaderView: NSTableHeaderView {
    var focused = false {
        didSet {
            guard oldValue != focused else { return }
            BrowserMotion.fade(self)
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard focused else { return }
        FilemanTheme.current.accent.withAlphaComponent(0.085).setFill()
        dirtyRect.fill(using: .sourceOver)
    }
}

extension TabSession {
    var pairedFolders: FolderPair? {
        guard tool == nil, alias == nil, rightPaneVisible else { return nil }
        return FolderPair(left: left.displayTitle(), right: right.displayTitle(), side: activeSide)
    }
}

struct FolderPair: Equatable {
    let left, right: String
    let side: PaneSide
    var title: String { left + " / " + right }

    @MainActor func label(width: CGFloat, active: Bool, prefix: String) -> NSAttributedString {
        let theme = FilemanTheme.current
        let result = NSMutableAttributedString()
        let normal = NSFont.systemFont(ofSize: 12)
        let bold = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let separator = " / "
        let fixed = ((prefix + separator) as NSString).size(withAttributes: [.font: normal]).width
        func measure(_ name: String) -> CGFloat {
            (name as NSString).size(withAttributes: [.font: bold]).width
        }
        let available = max(0, width - fixed - 6)
        func append(_ name: String, other: String, focused: Bool) {
            let space = max(available / 2, available - measure(other))
            var text = name
            if measure(text) > space {
                var head = ""
                for character in name {
                    let next = head + String(character)
                    if measure(next + "…") > space { break }
                    head = next
                }
                text = head + "…"
            }
            result.append(NSAttributedString(string: text, attributes: [
                .font: focused ? bold : normal,
                .foregroundColor: focused && active ? theme.ink : theme.secondary
            ]))
        }
        let secondary: [NSAttributedString.Key: Any] = [.font: normal, .foregroundColor: theme.secondary]
        result.append(NSAttributedString(string: prefix, attributes: secondary))
        append(left, other: right, focused: side == .left)
        result.append(NSAttributedString(string: separator, attributes: secondary))
        append(right, other: left, focused: side == .right)
        return result
    }
}

final class StripButton: NSButton {
    private var hovered = false
    private var installedTracking = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hovered = false
        guard !installedTracking else { return }
        BrowserMotion.track(self)
        installedTracking = true
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        BrowserMotion.fade(self, duration: 0.09)
        needsDisplay = true
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
        super.mouseExited(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovered && isEnabled {
            FilemanTheme.current.ink.withAlphaComponent(0.07).setFill()
            let side = min(bounds.width, bounds.height) - 2
            NSBezierPath(ovalIn: NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2,
                                        width: side, height: side)).fill()
        }
        super.draw(dirtyRect)
    }

    override func mouseDown(with event: NSEvent) {
        if isEnabled { BrowserMotion.animate(self, property: "opacity", from: 0.55, to: 1, duration: 0.08) }
        super.mouseDown(with: event)
    }
}
