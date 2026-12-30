import AppKit
import UniformTypeIdentifiers
import SwiftUI
import FilemanCoreFFI

@MainActor
struct FilemanTheme {
    let mode: AppearanceMode
    let surface, chrome, ink, secondary, accent, selection, end: NSColor
    var themed: Bool { mode != .system }
    var illustrated: Bool { mode == .magic || mode == .mech || mode == .fox }
    var radius: CGFloat {
        switch mode {
        case .magic: 11
        case .mech: 1
        case .fox: 3
        default: 6
        }
    }
    static var current: Self { AppearanceManager.shared.theme }

    init(_ mode: AppearanceMode) {
        self.mode = mode
        switch mode {
        case .system:
            surface = .textBackgroundColor
            chrome = .windowBackgroundColor
            ink = .labelColor
            secondary = .secondaryLabelColor
            accent = .controlAccentColor
            selection = .selectedContentBackgroundColor
            end = .controlAccentColor
            return
        case .light:
            (surface, chrome, ink, secondary, accent, selection, end) =
                Self.colors(0xffffff, 0xecf5ff, 0x18283c, 0x52657d, 0x1267da, 0x1066d5, 0x24b7ed)
        case .dark:
            (surface, chrome, ink, secondary, accent, selection, end) =
                Self.colors(0x171f2b, 0x1c2b3a, 0xe7eff9, 0xa1b1c4, 0x59dbec, 0x126078, 0x68e4df)
        case .magic:
            (surface, chrome, ink, secondary, accent, selection, end) =
                Self.colors(0xfff9fd, 0xffeff8, 0x47284e, 0x70516f, 0xb1276b, 0xb32b70, 0xf981bc)
        case .mech:
            (surface, chrome, ink, secondary, accent, selection, end) =
                Self.colors(0x071828, 0x0b2030, 0xe4f4ff, 0xa8ccde, 0x55eaff, 0x0e5774, 0xff793f)
        case .fox:
            (surface, chrome, ink, secondary, accent, selection, end) =
                Self.colors(0xfff6e3, 0xffebca, 0x3d2420, 0x76513c, 0x9c2019, 0x9c231a, 0xd69634)
        }
    }

    private static func colors(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ e: Int, _ f: Int, _ g: Int)
        -> (NSColor, NSColor, NSColor, NSColor, NSColor, NSColor, NSColor) {
        func rgb(_ code: Int) -> NSColor {
            NSColor(srgbRed: CGFloat(code >> 16) / 255, green: CGFloat((code >> 8) & 255) / 255,
                    blue: CGFloat(code & 255) / 255, alpha: 1)
        }
        return (rgb(a), rgb(b), rgb(c), rgb(d), rgb(e), rgb(f), rgb(g))
    }

    func styleTable(_ table: NSTableView, striped: Bool = false) {
        let color: NSColor = themed ? surface : .textBackgroundColor
        if table.backgroundColor != color { table.backgroundColor = color }
        if striped && table.usesAlternatingRowBackgroundColors == themed {
            table.usesAlternatingRowBackgroundColors = !themed
        }
    }

    func drawSelection(_ rect: NSRect, active: Bool) {
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        guard active else {
            secondary.withAlphaComponent(0.13).setFill()
            path.fill()
            secondary.withAlphaComponent(0.55).setStroke()
            path.stroke()
            return
        }
        let stop = mode == .magic ? NSColor(srgbRed: 0.54, green: 0.27, blue: 0.68, alpha: 1) : selection
        NSGradient(starting: selection, ending: stop)?.draw(in: path, angle: 0)
        if mode == .mech {
            end.setFill()
            NSRect(x: rect.minX, y: rect.minY, width: 3, height: rect.height).fill()
        } else if mode == .fox {
            end.setStroke()
            NSBezierPath(roundedRect: rect.insetBy(dx: 2, dy: 2), xRadius: 2, yRadius: 2).stroke()
        }
    }
}

// Each sheet has 8 columns. Rows 0–1 are list icons, 2–3 grid icons,
// and 4–7 navigation and command symbols. Keep only the active sheet decoded.
enum ThemeFile: Int, CaseIterable {
    case photos, favorites, movies, image, video, audio, pdf, code, archive, document, table, design
    case copy, folder, download, trash

    init?(_ entry: FileEntry) {
        let ext = entry.fileExtension?.lowercased() ?? ""
        if entry.kind == .dir {
            guard ext != "app" else { return nil }
            let name = entry.name.lowercased()
            if ["电影", "剧集", "纪录片", "影片", "视频", "剪辑", "video", "movie", "film"].contains(where: name.contains) {
                self = .movies
            } else if ["照片", "图片", "相册", "原盘", "photo", "image", "camera", "dcim", "picture"].contains(where: name.contains) {
                self = .photos
            } else { self = .folder }
            return
        }
        guard entry.kind == .file else { return nil }
        switch ext {
        case "png", "webp", "jpeg", "jpg", "heic", "gif", "tiff", "svg", "bmp", "avif", "raw": self = .image
        case "mov", "mp4", "mkv", "avi", "webm", "m4v", "flv": self = .video
        case "wav", "aac", "mp3", "ogg", "m4a", "flac", "aiff", "opus": self = .audio
        case "pdf": self = .pdf
        case "zip", "7z", "rar", "gz", "tar", "tgz", "bz2", "xz": self = .archive
        case "csv", "tsv", "xls", "xlsx", "numbers": self = .table
        case "psd", "sketch", "fig", "ai": self = .design
        case "txt", "rtf", "md", "doc", "docx", "pages", "log", "srt", "ppt", "pptx": self = .document
        case "app", "dmg", "pkg", "apk", "ipa", "exe": return nil
        default: self = FileKindRegistry.resolve(entry.name)?.language == nil ? .document : .code
        }
    }
}

enum ThemeSymbol: Int, CaseIterable {
    case folder, home, desktop, download, doc, image, film, drive, nas, cloud, phone, compare
    case list, grid, sort, pane, search, copy, check, zip, shield, left, right, music, code
    case play, brush, trash, refresh, arrow, star, crest
}

@MainActor
final class ThemeAssets {
    static let shared = ThemeAssets()
    private var images: [Int: NSImage] = [:]
    private lazy var genericFolder: NSImage = {
        let source = NSWorkspace.shared.icon(for: .folder)
        let image = source.copy() as? NSImage ?? source
        image.size = NSSize(width: 128, height: 128)
        return image
    }()
    private var sheet: CGImage?
    private var landscape: NSImage?

    func reset() {
        sheet = nil
        images.removeAll()
        landscape = nil
    }

    private func load(_ name: String) -> NSImage? {
        guard let url = Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Themes") else { return nil }
        return NSImage(contentsOf: url)
    }

    func backdrop() -> NSImage? {
        let theme = FilemanTheme.current
        guard theme.illustrated else { return nil }
        if landscape == nil { landscape = load(theme.mode.rawValue) }
        return landscape
    }

    // The chooser needs a small sample of each theme without retaining five full sheets.
    private var samples = [AppearanceMode: NSImage]()
    func sample(_ mode: AppearanceMode) -> NSImage? {
        if mode == .system { return NSImage(systemSymbolName: "circle.lefthalf.filled", accessibilityDescription: nil) }
        if let image = samples[mode] { return image }
        guard let atlas = load(mode.rawValue + "-icons")?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return nil }
        let side = atlas.width / 8
        guard let tile = atlas.cropping(to: CGRect(x: side, y: 2 * side, width: side, height: side)) else { return nil }
        let size = NSSize(width: 36, height: 36)
        guard let context = CGContext(data: nil, width: 72, height: 72, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(tile, in: CGRect(x: 0, y: 0, width: 72, height: 72))
        guard let sample = context.makeImage() else { return nil }
        let image = NSImage(cgImage: sample, size: size)
        samples[mode] = image
        return image
    }

    func file(_ entry: FileEntry, grid: Bool = false) -> NSImage? {
        guard FilemanTheme.current.themed, let kind = ThemeFile(entry) else { return nil }
        // The large folder tile in the atlas includes a star.
        if grid && kind == .folder {
            return genericFolder
        }
        return file(kind, grid: grid)
    }

    func file(_ kind: ThemeFile, grid: Bool = false) -> NSImage? {
        tile(kind.rawValue + (grid ? 16 : 0), points: grid ? 128 : 20)
    }

    func symbol(_ kind: ThemeSymbol) -> NSImage? {
        tile(kind.rawValue + 32, points: 18)
    }

    private func tile(_ index: Int, points: CGFloat) -> NSImage? {
        let theme = FilemanTheme.current
        guard theme.themed else { return nil }
        if let image = images[index] { return image }
        if sheet == nil {
            sheet = load(theme.mode.rawValue + "-icons")?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        guard let sheet else { return nil }
        let size = sheet.width / 8
        let rect = CGRect(x: index % 8 * size, y: index / 8 * size, width: size, height: size)
        guard let tile = sheet.cropping(to: rect) else { return nil }
        let image = NSImage(cgImage: tile, size: NSSize(width: points, height: points))
        images[index] = image
        return image
    }
}

@MainActor
final class ThemeRowView: NSTableRowView {
    private var hovered = false
    private var installedTracking = false

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        hovered = false
        guard !installedTracking, superview is PaneTableView || superview is NSOutlineView else { return }
        installedTracking = true
        BrowserMotion.track(self)
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        if !isSelected { BrowserMotion.fade(self, duration: 0.09) }
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }

    override func drawBackground(in dirtyRect: NSRect) {
        let theme = FilemanTheme.current
        guard let table = superview as? NSTableView else { return }
        if hovered && !isSelected && window?.isKeyWindow == true {
            theme.accent.withAlphaComponent(0.09).setFill()
        } else if table is NSOutlineView {
            return
        } else if table.usesAlternatingRowBackgroundColors {
            return super.drawBackground(in: dirtyRect)
        } else {
            guard table.row(for: self) % 2 == 1 else { return }
            theme.ink.withAlphaComponent(0.028).setFill()
        }
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 0), xRadius: theme.radius, yRadius: theme.radius).fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        let theme = FilemanTheme.current
        guard theme.themed || superview is PaneTableView else { return super.drawSelection(in: dirtyRect) }
        theme.drawSelection(bounds.insetBy(dx: 4, dy: 0.5), active: isEmphasized)
    }
}

private struct ThemePanel: ViewModifier {
    @ObservedObject private var appearance = AppearanceManager.shared

    func body(content: Content) -> some View {
        let theme = appearance.theme
        content
            .tint(Color(nsColor: theme.accent))
            .background(Color(nsColor: theme.chrome).opacity(theme.themed ? 0.9 : 1))
    }
}

extension View {
    func themePanel() -> some View { modifier(ThemePanel()) }
}
