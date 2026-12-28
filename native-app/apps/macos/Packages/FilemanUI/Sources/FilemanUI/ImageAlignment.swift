import FilemanCoreFFI
import ImageIO
import SwiftUI

/// Coordinates are measured from the top left of the left-hand image.
/// The right image rotates clockwise, then mirrors in display axes, then moves.
struct ImageAlignment: Equatable, Sendable {
    var dx = 0
    var dy = 0
    var turns = 0
    var mirrorX = false
    var mirrorY = false

    func originalPixel(x: Int, y: Int, width: Int, height: Int) -> Int {
        let w = turns.isMultiple(of: 2) ? width : height
        let h = turns.isMultiple(of: 2) ? height : width
        let u = mirrorX ? w - 1 - x : x
        let v = mirrorY ? h - 1 - y : y
        switch turns {
        case 1: return (height - 1 - u) * width + v
        case 2: return (height - 1 - v) * width + width - 1 - u
        case 3: return u * width + width - 1 - v
        default: return v * width + u
        }
    }
}

struct ImageCanvas: Sendable {
    let leftX, leftY, rightX, rightY, rightWidth, rightHeight, width, height, total: Int

    init(_ a: CompareBitmap, _ b: CompareBitmap, _ transform: ImageAlignment) {
        leftX = max(-transform.dx, 0)
        leftY = max(-transform.dy, 0)
        rightX = max(transform.dx, 0)
        rightY = max(transform.dy, 0)
        rightWidth = transform.turns.isMultiple(of: 2) ? b.width : b.height
        rightHeight = transform.turns.isMultiple(of: 2) ? b.height : b.width
        width = max(leftX + a.width, rightX + rightWidth)
        height = max(leftY + a.height, rightY + rightHeight)
        let overlapX = max(0, min(leftX + a.width, rightX + rightWidth) - max(leftX, rightX))
        let overlapY = max(0, min(leftY + a.height, rightY + rightHeight) - max(leftY, rightY))
        total = a.width * a.height + b.width * b.height - overlapX * overlapY
    }
}

enum PhotoField: String, CaseIterable, Sendable {
    case captured, orientation, camera, lens, color, iso, exposure, aperture, focal

    static func read(_ properties: [CFString: Any]) -> [Self: String] {
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        func string(_ value: Any?) -> String? {
            if let string = value as? String { return String(string.prefix(200)) }
            if let number = value as? NSNumber { return number.stringValue }
            return nil
        }
        var result: [Self: String] = [:]
        result[.captured] = string(exif[kCGImagePropertyExifDateTimeOriginal]) ?? string(tiff[kCGImagePropertyTIFFDateTime])
        result[.orientation] = string(properties[kCGImagePropertyOrientation]) ?? string(tiff[kCGImagePropertyTIFFOrientation])
        let camera = [tiff[kCGImagePropertyTIFFMake], tiff[kCGImagePropertyTIFFModel]].compactMap(string)
        if !camera.isEmpty { result[.camera] = camera.joined(separator: " ") }
        result[.lens] = string(exif[kCGImagePropertyExifLensModel])
        result[.color] = string(properties[kCGImagePropertyProfileName]) ?? string(exif[kCGImagePropertyExifColorSpace])
            ?? string(properties[kCGImagePropertyColorModel])
        result[.iso] = string((exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first)
        result[.exposure] = string(exif[kCGImagePropertyExifExposureTime])
        result[.aperture] = string(exif[kCGImagePropertyExifFNumber])
        result[.focal] = string(exif[kCGImagePropertyExifFocalLength])
        return result
    }
}

struct AlignmentControls: View {
    @Bindable var pictures: ComparisonPictures

    private func offset(_ label: String, _ value: Binding<Int>) -> some View {
        let bounded = Binding<Int>(get: { value.wrappedValue }, set: { value.wrappedValue = min(100_000,max(-100_000,$0)) })
        return HStack(spacing: 3) {
            Text(label)
            TextField(label, value: bounded, format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder).frame(width: 65)
            Stepper(label, value: bounded, in: -100_000...100_000).labelsHidden()
        }
    }

    var body: some View {
        HStack {
            Text(cmp("adjustRight"))
            offset("X", $pictures.alignment.dx)
            offset("Y", $pictures.alignment.dy)
            Button { pictures.alignment.turns = (pictures.alignment.turns + 1) % 4 } label: {
                Label("\(pictures.alignment.turns * 90)°", systemImage: "rotate.right")
            }.help(cmp("rotate"))
            Toggle(isOn: $pictures.alignment.mirrorX) { Image(systemName: "arrow.left.and.right") }
                .toggleStyle(.button).help(cmp("flipX"))
            Toggle(isOn: $pictures.alignment.mirrorY) { Image(systemName: "arrow.up.and.down") }
                .toggleStyle(.button).help(cmp("flipY"))
            Button(cmp("resetAlignment")) { pictures.alignment = .init() }
            Spacer()
        }.controlSize(.small).padding(.horizontal,12)
    }
}

struct PhotoComparison: View {
    @ObservedObject private var appearance = AppearanceManager.shared
    let pictures: ComparisonPictures
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            GridRow {
                Text("EXIF")
                Text(cmp("left"))
                Text(cmp("right"))
            }.fontWeight(.medium)
            ForEach(PhotoField.allCases, id: \.self) { field in
                let a = pictures.a.metadata[field]
                let b = pictures.b.metadata[field]
                GridRow {
                    Text(cmp("photo." + field.rawValue)).foregroundStyle(.secondary)
                    Text(a ?? "—").frame(maxWidth: .infinity, alignment: .leading)
                    Text(b ?? "—").frame(maxWidth: .infinity, alignment: .leading)
                }.foregroundStyle(a == b ? Color.primary : Color(nsColor: appearance.theme.accent))
            }
        }.font(.caption).textSelection(.enabled).lineLimit(1).padding(.horizontal,12)
    }
}
