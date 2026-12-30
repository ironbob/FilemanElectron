import AppKit

/// The three split items share a panorama. Anchor the character and companion
/// to their own panes so resizing or collapsing a neighbor never crops a face.
@MainActor
final class ThemeSurface: NSView {
    enum Region { case sidebar, workspace, inspector }
    private let region: Region
    // Keep the blur behind the artwork and the controls. Applying alpha to the
    // window or its contentView would also fade filenames, icons and previews.
    private let material = NSVisualEffectView()
    private let tint = TintView()

    private final class TintView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            (superview as? ThemeSurface)?.drawTint()
        }
    }

    static var needsSolidBackground: Bool {
        let settings = NSWorkspace.shared
        return settings.accessibilityDisplayShouldReduceTransparency ||
            settings.accessibilityDisplayShouldIncreaseContrast
    }

    var inset: NSLayoutConstraint? { didSet { updateInset() } }

    init(_ region: Region) {
        self.region = region
        super.init(frame: .zero)
        wantsLayer = true
        material.blendingMode = .behindWindow
        material.material = .popover
        material.state = .followsWindowActiveState
        for layer in [material, tint] {
            layer.frame = bounds
            layer.autoresizingMask = [.width, .height]
            addSubview(layer)
        }
        refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
                                               name: .filemanAppearanceDidChange, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refresh),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("no storyboard") }

    @objc private func refresh() {
        material.isHidden = Self.needsSolidBackground
        tint.needsDisplay = true
        updateInset()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        tint.needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateInset()
        tint.needsDisplay = true
    }

    private var lastTopInset: CGFloat = 0
    override func layout() {
        super.layout()
        if safeAreaInsets.top != lastTopInset {
            lastTopInset = safeAreaInsets.top
            tint.needsDisplay = true
        }
    }

    private func updateInset() {
        guard let inset else { return }
        var height: CGFloat = 0
        if FilemanTheme.current.illustrated {
            switch region {
            case .sidebar:
                height = min(bounds.width * 1.13, bounds.height * 0.28)
            case .inspector:
                height = min(bounds.width * 1.04, bounds.height * 0.38)
            case .workspace:
                height = min(42, max(18, (bounds.height - 590) * 0.16))
            }
        }
        let constant = region == .sidebar ? -height.rounded() : height.rounded()
        if inset.constant != constant { inset.constant = constant }
    }

    private func drawTint() {
        let theme = FilemanTheme.current
        let solid = material.isHidden
        let base = region == .workspace ? theme.surface : theme.chrome
        // The title bar spans the workspace safe area. Keep the reading
        // surface quieter than the navigation areas, even over bright windows.
        let headerHeight = min(bounds.height, safeAreaInsets.top)
        let (header, body) = bounds.divided(atDistance: headerHeight, from: .maxYEdge)
        let opacity: CGFloat = switch region {
        case .sidebar: 0.28
        case .inspector: 0.46
        case .workspace: 0.76
        }
        theme.chrome.withAlphaComponent(solid ? 1 : 0.32).setFill()
        header.fill()
        base.withAlphaComponent(solid ? 1 : opacity).setFill()
        body.fill()
        guard let image = ThemeAssets.shared.backdrop() else { return }
        let reserved = abs(inset?.constant ?? 0)
        let w = image.size.width, h = image.size.height
        let source: NSRect
        var panel = bounds
        switch region {
        case .workspace:
            source = NSRect(x: w * 0.15, y: 0, width: w * 0.61, height: h)
            panel.size.height -= reserved + safeAreaInsets.top
        case .sidebar:
            source = NSRect(x: 0, y: 0, width: w * 0.165, height: h)
            panel.origin.y += reserved
            panel.size.height -= reserved
        case .inspector:
            source = NSRect(x: w * 0.76, y: 0, width: w * 0.24, height: h)
            panel.size.height -= reserved + safeAreaInsets.top
        }
        // Keep the exposed illustration vivid while blending only its area behind text.
        image.draw(in: bounds, from: source, operation: .sourceOver, fraction: solid ? 1 : 0.22)
        if region == .workspace && reserved > 0 {
            NSGraphicsContext.saveGraphicsState()
            NSRect(x: 0, y: panel.maxY, width: bounds.width, height: reserved).clip()
            image.draw(in: bounds, from: source, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
        }
        // Keep the unmasked areas in proportion on short or very tall windows.
        if region != .workspace && reserved > 0 {
            let top = region == .inspector
            let height = reserved + (top ? safeAreaInsets.top : 0)
            let aspect = max(1, bounds.width) / height
            let crop = min(h, max(h * (top ? 0.4 : 0.33), source.width / aspect))
            let width = min(w, crop * aspect)
            let target = NSRect(x: 0, y: top ? bounds.height - height : 0, width: bounds.width, height: height)
            image.draw(in: target, from: NSRect(x: top ? w - width : 0, y: top ? h - crop : 0,
                                               width: width, height: crop), operation: .sourceOver, fraction: solid ? 1 : 0.93)
        }
        if region == .workspace {
            let bar = NSRect(x: 0, y: bounds.maxY - safeAreaInsets.top,
                             width: min(520, bounds.width), height: safeAreaInsets.top)
            NSGradient(colors: [theme.chrome, theme.chrome.withAlphaComponent(0.93),
                                theme.chrome.withAlphaComponent(0)])?.draw(in: bar, angle: 0)
        }
        let path = NSBezierPath(roundedRect: panel, xRadius: theme.radius, yRadius: theme.radius)
        base.withAlphaComponent(solid ? 1 : (region == .workspace ? 0.70 : 0.53)).setFill()
        path.fill()
        theme.end.withAlphaComponent(0.75).setStroke()
        path.lineWidth = 2
        path.stroke()
    }
}
