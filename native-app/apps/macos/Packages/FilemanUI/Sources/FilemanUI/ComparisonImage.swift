import AppKit
import SwiftUI
import ImageIO
import FilemanCoreFFI

struct CompareBitmap: Sendable {
    let image: CGImage
    let bytes: Data
    private let missing: Bool
    let metadata: [PhotoField: String]
    var width: Int { missing ? 0 : image.width }
    var height: Int { missing ? 0 : image.height }
    init(blank: Bool) throws {
        missing = blank
        metadata = [:]
        bytes = Data(count: 4)
        image = try Self.render(bytes, 1, 1)
    }
    static let limit = 12_000_000
    static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    static let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    init(data: Data) throws {
        missing = false
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let attributes = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = attributes[kCGImagePropertyPixelWidth] as? Int,
              let h = attributes[kCGImagePropertyPixelHeight] as? Int,
              h > 0, w > 0, w <= Self.limit / h else { throw CoreError.unsupportedCapability("ImageIO · ≤ 12 MP") }
        metadata = PhotoField.read(attributes)
        let options: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceThumbnailMaxPixelSize: max(w,h),
                                       kCGImageSourceCreateThumbnailWithTransform: true]
        guard let input = CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary),
              input.height > 0, input.width <= Self.limit / input.height else { throw CoreError.io("ImageIO") }
        var pixels = Data(count: input.width * input.height * 4)
        try pixels.withUnsafeMutableBytes { p in
            guard let context = CGContext(data: p.baseAddress, width: input.width, height: input.height,
                bitsPerComponent: 8, bytesPerRow: 4 * input.width, space: Self.space, bitmapInfo: Self.format)
            else { throw CoreError.io("RGBA") }
            context.draw(input, in: CGRect(x: 0, y: 0, width: input.width, height: input.height))
        }
        image = try Self.render(pixels, input.width, input.height)
        bytes = pixels
    }

    private static func render(_ bytes: Data, _ width: Int, _ height: Int) throws -> CGImage {
        guard let provider = CGDataProvider(data: bytes as CFData),
              let result = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: 4 * width, space: space, bitmapInfo: CGBitmapInfo(rawValue: format),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw CoreError.io("RGBA") }
        return result
    }

    struct Difference: Sendable {
        let image: CGImage
        let count: Int
        let total: Int
    }

    func difference(_ other: Self, tolerance: Int, alignment: ImageAlignment = .init()) throws -> Difference {
        let canvas = ImageCanvas(self, other, alignment)
        let w = canvas.width, h = canvas.height
        guard h > 0, w > 0, w <= Self.limit / h else { throw CoreError.unsupportedCapability("≤ 12 MP") }
        var output = Data(count: w * h * 4)
        var count = 0
        try output.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
            try bytes.withUnsafeBytes { (left: UnsafeRawBufferPointer) in
                try other.bytes.withUnsafeBytes { (right: UnsafeRawBufferPointer) in
                    for y in 0..<h {
                        if y % 16 == 0 { try Task.checkCancellation() }
                        for x in 0..<w {
                            let ax = x - canvas.leftX, ay = y - canvas.leftY
                            let bx = x - canvas.rightX, by = y - canvas.rightY
                            let a = ax >= 0 && ay >= 0 && ax < width && ay < height
                            let b = bx >= 0 && by >= 0 && bx < canvas.rightWidth && by < canvas.rightHeight
                            let k = (y * w + x) * 4
                            let i = (ay * width + ax) * 4
                            if !a && !b { continue }
                            var changed = a != b
                            if a && b {
                                let j = alignment.originalPixel(x: bx, y: by, width: other.width, height: other.height) * 4
                                let alpha = Int(left[i+3]), beta = Int(right[j+3])
                                changed = abs(alpha - beta) > tolerance
                                if !changed {
                                    for channel in 0..<3 {
                                        let v = (Int(left[i+channel]) * 255 + alpha/2) / max(alpha,1)
                                        let u = (Int(right[j+channel]) * 255 + beta/2) / max(beta,1)
                                        if abs(v - u) > tolerance { changed = true; break }
                                    }
                                }
                            }
                            if changed {
                                target[k] = 255; target[k+1] = 40; target[k+2] = 120; target[k+3] = 255
                                count += 1
                            } else {
                                let gray = UInt8((Int(left[i]) + 2 * Int(left[i+1]) + Int(left[i+2])) / 4)
                                target[k] = gray; target[k+1] = gray; target[k+2] = gray; target[k+3] = left[i+3]
                            }
                        }
                    }
                }
            }
        }
        return try Difference(image: Self.render(output,w,h), count: count, total: canvas.total)
    }
}

enum ImageLayout: String, CaseIterable { case parallel, slide, blend, difference }

@MainActor @Observable
final class ComparisonPictures {
    let a: CompareBitmap
    let b: CompareBitmap
    var layout = ImageLayout.parallel { didSet { recalculate() } }
    var tolerance = 15.0 { didSet { recalculate() } }
    var alignment = ImageAlignment() { didSet { recalculate() } }
    var position = 0.5
    var zoom: CGFloat = 0
    var pan = CGSize.zero
    var mask: CompareBitmap.Difference?
    var error: String?
    var worker: Task<Void, Never>?

    init(_ a: CompareBitmap, _ b: CompareBitmap) { self.a = a; self.b = b }

    func cancel() { worker?.cancel(); worker = nil }

    func recalculate() {
        cancel()
        mask = nil
        error = nil
        guard layout == .difference else { return }
        let value = Int(tolerance)
        let job = Task.detached(priority: .userInitiated) { [a,b,alignment] in
            try await Task.sleep(for: .milliseconds(55))
            return try a.difference(b, tolerance: value, alignment: alignment)
        }
        worker = Task { [weak self] in
            do {
                let result = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                guard !Task.isCancelled else { return }
                self?.mask = result
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = inspectionError(error)
            }
            self?.worker = nil
        }
    }
}

struct ComparisonImageView: View {
    @Bindable var pictures: ComparisonPictures
    @State private var alignmentVisible = false
    @State private var metadataVisible = false
    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Picker("", selection: $pictures.layout) {
                    ForEach(ImageLayout.allCases, id: \.self) { Text(cmp($0.rawValue)).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                Toggle(cmp("alignment"), isOn: $alignmentVisible).toggleStyle(.button)
                    .disabled(pictures.a.width == 0 || pictures.b.width == 0)
                Toggle("EXIF", isOn: $metadataVisible).toggleStyle(.button)
                Button(cmp("fit")) { pictures.zoom = 0; pictures.pan = .zero }
                Button("1:1") { pictures.zoom = 1; pictures.pan = .zero }
                Button { pictures.zoom = 0; pictures.pan = .zero; pictures.position = 0.5; pictures.tolerance = 15; pictures.alignment = .init() }
                    label: { Image(systemName: "arrow.counterclockwise") }.help(cmp("reset"))
            }.padding(.horizontal,12)
            if alignmentVisible { AlignmentControls(pictures: pictures) }
            if metadataVisible { PhotoComparison(pictures: pictures) }
            if pictures.layout == .difference {
                HStack {
                    Text(cmp("tolerance") + " \(Int(pictures.tolerance))").monospacedDigit()
                    Slider(value: $pictures.tolerance, in: 0...255, step: 1).frame(maxWidth: 190)
                    Spacer()
                    if pictures.worker != nil { ProgressView().controlSize(.small) }
                    if let mask = pictures.mask {
                        Text("\(mask.count) / \(mask.total)  ·  " + String(format: "%.3f%%", Double(mask.count)*100 / Double(mask.total)))
                            .monospacedDigit()
                    }
                    if let error = pictures.error { Text(error).foregroundStyle(.red) }
                }.padding(.horizontal,12)
            } else if pictures.layout != .parallel {
                Slider(value: $pictures.position, in: 0...1).padding(.horizontal,12)
            }
            PictureSurface(pictures: pictures, alignment: pictures.alignment, layout: pictures.layout, mask: pictures.mask?.image,
                           zoom: pictures.zoom, pan: pictures.pan, fraction: pictures.position)
            HStack {
                Text("\(pictures.a.width) × \(pictures.a.height)  ↔  \(pictures.b.width) × \(pictures.b.height)")
                let canvas = ImageCanvas(pictures.a, pictures.b, pictures.alignment)
                if pictures.a.width != canvas.rightWidth || pictures.a.height != canvas.rightHeight {
                    Text(cmp("sizeMismatch")).foregroundStyle(.orange)
                }
                Spacer()
                Text(cmp("pan"))
            }.font(.caption).padding(.horizontal,12).padding(.bottom,8)
        }
    }
}

private struct PictureSurface: NSViewRepresentable {
    let pictures: ComparisonPictures
    let alignment: ImageAlignment
    let layout: ImageLayout
    let mask: CGImage?
    let zoom: CGFloat
    let pan: CGSize
    let fraction: Double
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {
        view.state = pictures
        view.needsDisplay = true
    }
    final class Surface: NSView {
        weak var state: ComparisonPictures?
        var scale: CGFloat = 1
        private var origin = CGPoint.zero
        private var originalPan = CGSize.zero
        override func scrollWheel(with event: NSEvent) {
            state?.zoom = min(32,max(0.01,scale * exp(event.scrollingDeltaY * 0.014)))
        }
        override func mouseDown(with event: NSEvent) {
            origin = event.locationInWindow
            originalPan = state?.pan ?? .zero
        }
        override func mouseDragged(with event: NSEvent) {
            state?.pan = CGSize(width: originalPan.width + event.locationInWindow.x - origin.x,
                                height: originalPan.height + event.locationInWindow.y - origin.y)
        }
        override func draw(_ dirtyRect: NSRect) {
            guard let state, let ctx = NSGraphicsContext.current?.cgContext else { return }
            NSColor.controlBackgroundColor.setFill()
            bounds.fill()
            NSColor.secondaryLabelColor.withAlphaComponent(0.12).setFill()
            for i in 0...Int(bounds.width / 10) {
                for j in stride(from: i % 2, through: Int(bounds.height / 10), by: 2) {
                    NSRect(x:i*10,y:j*10,width:10,height:10).fill()
                }
            }
            let w = state.layout == .parallel ? bounds.width/2 : bounds.width
            let transform = state.alignment
            let canvas = ImageCanvas(state.a, state.b, transform)
            let width = CGFloat(max(1,canvas.width)), height = CGFloat(max(1,canvas.height))
            let factor = window?.backingScaleFactor ?? 1
            scale = state.zoom > 0 ? state.zoom : max(0.01,min((w-16)/width,(bounds.height-16)/height)) * factor
            let s = scale / factor
            let x = (w-width*s)/2 + state.pan.width
            let top = bounds.midY + height*s/2 + state.pan.height
            func paint(_ image: CGImage, right: Bool = false, combined: Bool = false,
                       start: CGFloat = 0, alpha: CGFloat = 1, fraction: CGFloat = 1) {
                ctx.saveGState()
                ctx.clip(to: CGRect(x:start,y:0,width:w*fraction,height:bounds.height))
                ctx.setAlpha(alpha)
                ctx.interpolationQuality = scale >= 1 ? .none : .high
                if combined {
                    ctx.draw(image, in: CGRect(x:x, y:top-height*s, width:width*s, height:height*s))
                } else {
                    let px = right ? canvas.rightX : canvas.leftX
                    let py = right ? canvas.rightY : canvas.leftY
                    let iw = CGFloat(right ? canvas.rightWidth : state.a.width)
                    let ih = CGFloat(right ? canvas.rightHeight : state.a.height)
                    ctx.translateBy(x: x+start+(CGFloat(px)+iw/2)*s, y: top-(CGFloat(py)+ih/2)*s)
                    if right {
                        ctx.scaleBy(x: transform.mirrorX ? -1 : 1, y: transform.mirrorY ? -1 : 1)
                        ctx.rotate(by: -CGFloat(transform.turns) * .pi / 2)
                    }
                    let rawW = CGFloat(image.width)*s, rawH = CGFloat(image.height)*s
                    ctx.draw(image, in: CGRect(x: -rawW/2, y: -rawH/2, width: rawW, height: rawH))
                }
                ctx.restoreGState()
            }
            switch state.layout {
            case .parallel: paint(state.a.image); paint(state.b.image,right:true,start:w)
            case .blend: paint(state.a.image); paint(state.b.image,right:true,alpha:state.position)
            case .slide: paint(state.b.image,right:true); paint(state.a.image,fraction:state.position)
            case .difference: if let mask = state.mask { paint(mask.image,combined:true) }
            }
            if state.layout == .parallel || state.layout == .slide {
                FilemanTheme.current.accent.setFill()
                NSRect(x:state.layout == .parallel ? w : w*state.position,y:0,width:1,height:bounds.height).fill()
            }
        }
    }
}
