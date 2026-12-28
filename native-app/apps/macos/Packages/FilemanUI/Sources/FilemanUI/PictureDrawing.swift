import CoreGraphics
import CoreText
import Foundation

enum PictureTool: String, CaseIterable, Sendable {
    case pan, crop, select, arrow, rect, ellipse, freehand, text
    var icon: String {
        switch self {
        case .pan: "hand.raised"
        case .crop: "crop"
        case .select: "cursorarrow"
        case .arrow: "arrow.up.right"
        case .rect: "rectangle"
        case .ellipse: "circle"
        case .freehand: "pencil.tip"
        case .text: "character.textbox"
        }
    }
}

enum PictureFill: String, CaseIterable, Sendable { case outline, solid, both }

struct PictureInk: Equatable, Sendable {
    static let colors = [0xff3b30, 0xff9500, 0xffcc00, 0x34c759, 0x007aff, 0xaf52de, 0xffffff, 0x000000]
    var rgb = colors[0]
    var width: CGFloat = 4
    var opacity: CGFloat = 1
    var fill = PictureFill.outline
    var color: CGColor {
        CGColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

struct PictureMark: Identifiable, Equatable, Sendable {
    var id = UUID()
    let tool: PictureTool
    var points: [CGPoint]
    var ink: PictureInk
    var text = ""
    var textScale: CGFloat = 1

    private var fontSize: CGFloat { max(14, ink.width * 5) * textScale }
    private var line: CTLine {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): ink.color
        ]))
    }
    var bounds: CGRect {
        let start = points[0]
        if tool == .text {
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            return CGRect(origin: start, size: CGSize(width: max(width, 1), height: ascent + descent))
        }
        var x1 = start.x, x2 = x1, y1 = start.y, y2 = y1
        for point in points.dropFirst() {
            x1 = min(x1, point.x); x2 = max(x2, point.x)
            y1 = min(y1, point.y); y2 = max(y2, point.y)
        }
        return CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
    }

    func mapped(from: CGRect, to: CGRect) -> Self {
        var mark = self
        let sx = from.width == 0 ? 1 : to.width / from.width
        let sy = from.height == 0 ? 1 : to.height / from.height
        mark.points = points.map { CGPoint(x: to.minX + ($0.x - from.minX) * sx, y: to.minY + ($0.y - from.minY) * sy) }
        if tool == .text { mark.textScale = min(100, max(0.1, textScale * min(sx, sy))) }
        return mark
    }

    var path: CGPath {
        let path = CGMutablePath()
        switch tool {
        case .rect: path.addRect(bounds)
        case .ellipse: path.addEllipse(in: bounds)
        case .arrow:
            let a = points[0], b = points[1], angle = atan2(b.y - a.y, b.x - a.x)
            let length = min(hypot(b.x - a.x, b.y - a.y) * 0.45, max(10, ink.width * 4))
            path.move(to: a); path.addLine(to: b)
            for direction in [angle - 0.50, angle + 0.50] {
                path.move(to: b)
                path.addLine(to: CGPoint(x: b.x - cos(direction) * length, y: b.y - sin(direction) * length))
            }
        case .freehand: path.addLines(between: points)
        default: break
        }
        return path
    }

    func hit(_ point: CGPoint, tolerance: CGFloat) -> Bool {
        if tool == .text { return bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(point) }
        let shape = path
        if (tool == .rect || tool == .ellipse) && ink.fill != .outline && shape.contains(point) { return true }
        return shape.copy(strokingWithWidth: ink.width + 2 * tolerance, lineCap: .round,
                          lineJoin: .round, miterLimit: 1).contains(point)
    }

    func draw(_ context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setAlpha(ink.opacity)
        context.setLineWidth(ink.width)
        context.setLineJoin(.round)
        context.setLineCap(.round)
        context.setStrokeColor(ink.color)
        context.setFillColor(ink.color)
        if tool == .text {
            let line = line
            var ascent: CGFloat = 0
            _ = CTLineGetTypographicBounds(line, &ascent, nil, nil)
            context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            context.textPosition = CGPoint(x: points[0].x, y: points[0].y + ascent)
            CTLineDraw(line, context)
            return
        }
        let shape = path
        if (tool == .rect || tool == .ellipse) && ink.fill != .outline {
            if ink.fill == .both { context.setAlpha(ink.opacity * 0.28) }
            context.addPath(shape)
            context.fillPath()
            if ink.fill == .solid { return }
            context.setAlpha(ink.opacity)
        }
        context.addPath(shape)
        context.strokePath()
    }
}

/// All edits use full-resolution, EXIF-normalized, top-left image coordinates.
struct PictureDraft: Equatable, Sendable {
    var crop: CGRect
    var turns = 0
    var marks: [PictureMark] = []

    var dimensions: CGSize {
        turns % 2 == 0 ? crop.size : CGSize(width: crop.height, height: crop.width)
    }

    var transform: CGAffineTransform {
        let x = crop.minX, y = crop.minY
        switch turns {
        case 1: return .init(a: 0, b: 1, c: -1, d: 0, tx: crop.maxY, ty: -x)
        case 2: return .init(a: -1, b: 0, c: 0, d: -1, tx: crop.maxX, ty: crop.maxY)
        case 3: return .init(a: 0, b: -1, c: 1, d: 0, tx: -y, ty: crop.maxX)
        default: return .init(translationX: -x, y: -y)
        }
    }

    func draw(_ context: CGContext, image: CGImage, annotations: Bool = true) {
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(transform)
        context.clip(to: crop)
        context.saveGState()
        context.translateBy(x: 0, y: CGFloat(image.height))
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.restoreGState()
        if annotations { marks.forEach { $0.draw(context) } }
    }
}
