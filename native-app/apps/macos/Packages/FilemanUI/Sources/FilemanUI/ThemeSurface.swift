import AppKit

/// The three split items share a panorama. Anchor the character and companion
/// to their own panes so resizing or collapsing a neighbor never crops a face.
@MainActor
final class ThemeSurface: NSView {
    enum Region { case sidebar, workspace, inspector }
    private let region: Region
    private var sidebarMaterial: NSVisualEffectView?
    private var sidebarTint: NSView?
    var inset: NSLayoutConstraint? { didSet { updateInset() } }

    init(_ region: Region) {
        self.region = region
        super.init(frame: .zero)
        wantsLayer = true
        if region == .sidebar {
            let material = NSVisualEffectView(frame: bounds)
            material.autoresizingMask = [.width, .height]
            material.material = .sidebar
            material.blendingMode = .behindWindow
            let tint = NSView(frame: material.bounds)
            tint.autoresizingMask = [.width, .height]
            tint.wantsLayer = true
            material.addSubview(tint)
            sidebarTint = tint
            addSubview(material)
            sidebarMaterial = material
            refresh()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
                                               name: .filemanAppearanceDidChange, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refresh),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("no storyboard") }

    @objc private func refresh() {
        let theme = FilemanTheme.current
        sidebarTint?.layer?.backgroundColor = theme.chrome.withAlphaComponent(theme.themed ? 0.65 : 0.42).cgColor
        sidebarMaterial?.isHidden = theme.illustrated ||
            NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        needsDisplay = true
        updateInset()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateInset()
        needsDisplay = true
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

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let theme = FilemanTheme.current
        guard theme.themed else { return }
        let base = region == .workspace ? theme.surface : theme.chrome
        base.setFill()
        bounds.fill()
        let reserved = abs(inset?.constant ?? 0)
        guard let image = ThemeAssets.shared.backdrop() else { return }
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
        image.draw(in: bounds, from: source, operation: .sourceOver, fraction: 1)
        // Keep the unmasked areas in proportion on short or very tall windows.
        if region != .workspace && reserved > 0 {
            let top = region == .inspector
            let height = reserved + (top ? safeAreaInsets.top : 0)
            let aspect = max(1, bounds.width) / height
            let crop = min(h, max(h * (top ? 0.4 : 0.33), source.width / aspect))
            let width = min(w, crop * aspect)
            let target = NSRect(x: 0, y: top ? bounds.height - height : 0, width: bounds.width, height: height)
            image.draw(in: target, from: NSRect(x: top ? w - width : 0, y: top ? h - crop : 0,
                                               width: width, height: crop), operation: .copy, fraction: 1)
        }
        if region == .workspace {
            let bar = NSRect(x: 0, y: bounds.maxY - safeAreaInsets.top,
                             width: min(520, bounds.width), height: safeAreaInsets.top)
            NSGradient(colors: [theme.chrome, theme.chrome.withAlphaComponent(0.93),
                                theme.chrome.withAlphaComponent(0)])?.draw(in: bar, angle: 0)
        }
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let path = NSBezierPath(roundedRect: panel, xRadius: theme.radius, yRadius: theme.radius)
        base.withAlphaComponent(opaque ? 1 : 0.955).setFill()
        path.fill()
        theme.end.withAlphaComponent(0.75).setStroke()
        path.lineWidth = 2
        path.stroke()
    }
}
