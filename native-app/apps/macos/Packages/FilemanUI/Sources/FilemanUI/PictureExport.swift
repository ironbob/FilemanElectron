import CoreImage
import FilemanCoreFFI
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PictureFormat: String, CaseIterable, Sendable {
    case keep, jpg, png, webp, heic
    var title: String { self == .jpg ? "JPEG" : rawValue.uppercased() }
    static func original(_ url: URL) -> Self? {
        let ext = url.pathExtension.lowercased()
        if ext == "jpeg" { return .jpg }
        guard let format = Self(rawValue: ext), format != .keep else { return nil }
        return format
    }
}

enum PictureError: Error {
    case decode, dimensions, encode, changed, replace
}

struct PictureStamp: Equatable, Sendable {
    let device: dev_t
    let file: ino_t
    let size: off_t
    let seconds: Int
    let nanos: Int
    let canWrite: Bool

    init(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw PictureError.changed }
        device = info.st_dev
        file = info.st_ino
        size = info.st_size
        seconds = info.st_ctimespec.tv_sec
        nanos = info.st_ctimespec.tv_nsec
        canWrite = info.st_nlink == 1 && info.st_mode & 0o222 != 0 && FileManager.default.isWritableFile(atPath: url.path)
    }
}

struct PictureSource: Sendable {
    let url: URL
    let stamp: PictureStamp
    let bitmap: CGImage
    let singleFrame: Bool
    let actualType: String
    var bounds: CGRect { CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height) }
    var replaceable: Bool {
        guard stamp.canWrite, singleFrame, let format = PictureFormat.original(url) else { return false }
        switch format {
        case .jpg: return actualType == UTType.jpeg.identifier
        case .png: return actualType == UTType.png.identifier
        case .heic: return actualType == UTType.heic.identifier
        case .webp: return actualType == UTType.webP.identifier
        case .keep: return false
        }
    }

    init(_ url: URL) throws {
        self.url = url
        stamp = try PictureStamp(url)
        guard let input = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else { throw PictureError.decode }
        guard w <= 80_000_000 / h else { throw PictureError.dimensions }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceThumbnailMaxPixelSize: max(w, h),
                                       kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(input, 0, options as CFDictionary),
              image.height > 0, image.width <= 80_000_000 / image.height else { throw PictureError.decode }
        guard try stamp == PictureStamp(url) else { throw PictureError.changed }
        bitmap = image
        singleFrame = CGImageSourceGetCount(input) == 1
        actualType = (CGImageSourceGetType(input) as String?) ?? ""
    }

    @concurrent
    static func load(_ url: URL) async throws -> PictureSource {
        try autoreleasepool { try Self(url) }
    }
}

struct PictureExport: Equatable, Sendable {
    var format: PictureFormat = .jpg
    var quality = 85
    var resize = false
    var maxEdge = 2048
    var suffix = "_converted"
    var name: String?
    var directory: URL?
    var replace = false

    static func legal(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name != "." && name != ".." &&
        name.utf8.count <= 245 && !name.contains { $0.isNewline || "/\\:\0".contains($0) }
    }

    var valid: Bool {
        (!resize || (16...65535).contains(maxEdge)) && (1...100).contains(quality) &&
        (replace || (name.map(Self.legal) ?? (suffix.isEmpty || Self.legal(suffix))))
    }

    func size(_ draft: PictureDraft) -> CGSize {
        let original = draft.dimensions
        let scale = resize ? min(1, CGFloat(maxEdge) / max(original.width, original.height)) : 1
        return CGSize(width: max(1, (original.width * scale).rounded()), height: max(1, (original.height * scale).rounded()))
    }

    func resolved(_ url: URL) -> PictureFormat {
        format == .keep ? PictureFormat.original(url) ?? .jpg : format
    }

    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let ci = CIContext(options: [.cacheIntermediates: false])

    func encode(_ source: PictureSource, draft: PictureDraft) throws -> Data {
        let output = resolved(source.url)
        guard valid, draft.crop.width >= 1, draft.crop.height >= 1, source.bounds.contains(draft.crop) else {
            throw PictureError.dimensions
        }
        if replace && (!source.replaceable || output != PictureFormat.original(source.url)) { throw PictureError.replace }
        let extent = size(draft), w = Int(extent.width), h = Int(extent.height)
        guard output != .webp || max(w,h) <= 16383 else { throw PictureError.encode }
        let flags = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: Self.space, bitmapInfo: flags) else { throw PictureError.encode }
        if output == .jpg {
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(origin: .zero, size: extent))
        }
        context.translateBy(x: 0, y: extent.height)
        context.scaleBy(x: extent.width / draft.dimensions.width, y: -extent.height / draft.dimensions.height)
        draft.draw(context, image: source.bitmap)
        if output == .webp {
            guard let memory = context.data else { throw PictureError.encode }
            let p = memory.assumingMemoryBound(to: UInt8.self)
            for i in stride(from: 0, to: w * h * 4, by: 4) where p[i+3] > 0 && p[i+3] < 255 {
                let alpha = Int(p[i+3])
                for c in 0..<3 { p[i+c] = UInt8(clamping: (Int(p[i+c]) * 255 + alpha/2) / alpha) }
            }
            guard let data = LiveFilemanCore.webP(Data(bytes: memory, count: w*h*4), width: w, height: h,
                                                   quality: UInt8(quality)) else { throw PictureError.encode }
            return data
        }
        guard let image = context.makeImage() else { throw PictureError.encode }
        let rendered = CIImage(cgImage: image)
        let options = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String):
                       Double(quality) / 100]
        let result: Data?
        switch output {
        case .jpg: result = Self.ci.jpegRepresentation(of: rendered, colorSpace: Self.space, options: options)
        case .png: result = Self.ci.pngRepresentation(of: rendered, format: .RGBA8, colorSpace: Self.space)
        case .heic: result = Self.ci.heifRepresentation(of: rendered, format: .RGBA8, colorSpace: Self.space, options: options)
        default: throw PictureError.encode
        }
        guard let result, !result.isEmpty else { throw PictureError.encode }
        return result
    }

    @concurrent
    func estimate(_ source: PictureSource, draft: PictureDraft) async throws -> Int {
        try Task.checkCancellation()
        return try autoreleasepool { try encode(source, draft: draft).count }
    }

    @MainActor
    func enqueue(_ core: LiveFilemanCore, urls: [URL], preview: PictureSource?, draft: PictureDraft?,
                 snapshots: [URL: PictureStamp]) async throws -> FileResult {
        guard let first = urls.first, valid else { throw PictureError.encode }
        let dir = replace ? first.deletingLastPathComponent() : directory ?? first.deletingLastPathComponent()
        let changed = L10n.t("native.pic.changed"), invalid = L10n.t("native.pic.invalid")
        let unsafe = L10n.t("native.pic.noReplace")
        return try await core.convertImages(paths: urls.map(\.path), directory: dir.path,
                                            format: format.rawValue, suffix: replace ? "" : suffix,
                                            name: replace ? nil : name, replace: replace) { url, type in
            do {
                let source = try preview ?? PictureSource(url)
                guard source.url.path == url.path, resolved(url).rawValue == type,
                      try PictureStamp(url) == source.stamp,
                      !replace || snapshots[url] == source.stamp else { throw PictureError.changed }
                return try encode(source, draft: draft ?? PictureDraft(crop: source.bounds))
            } catch {
                let message: String
                switch error {
                case PictureError.changed: message = changed
                case PictureError.replace: message = unsafe
                default: message = invalid
                }
                throw NSError(domain: "Fileman.Image", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
            }
        }
    }
}
