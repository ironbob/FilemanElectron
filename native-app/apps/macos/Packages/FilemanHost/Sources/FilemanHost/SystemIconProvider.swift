import AppKit
import FilemanCoreFFI
import Foundation
import QuickLookThumbnailing
import UniformTypeIdentifiers

private struct SendableImage: @unchecked Sendable {
    let image: NSImage
}

/// File and folder icons come exclusively from `NSWorkspace`; rich previews come
/// from `QLThumbnailGenerator`. Cache misses are resolved off the main thread and
/// coalesced per icon key so fast scrolling of 100k rows never blocks a frame.
@MainActor
public final class SystemIconProvider {
    public static let shared = SystemIconProvider()

    private var cache: [String: NSImage] = [:]
    private var inFlight: [String: Task<SendableImage?, Never>] = [:]
    private var thumbnailCache: [String: NSImage] = [:]

    public init() {}

    public func cachedIcon(for entry: FileEntry) -> NSImage? {
        cache[Self.cacheKey(for: entry)]
    }

    public func icon(for entry: FileEntry) async -> NSImage? {
        let key = Self.cacheKey(for: entry)
        if let cached = cache[key] { return cached }
        let entrySnapshot = entry
        let task: Task<SendableImage?, Never>
        if let existing = inFlight[key] {
            task = existing
        } else {
            task = Task.detached(priority: .utility) {
                Self.loadWorkspaceIcon(for: entrySnapshot)
            }
            inFlight[key] = task
        }
        let loaded = await task.value
        inFlight[key] = nil
        if let image = loaded?.image {
            cache[key] = image
        }
        return loaded?.image
    }

    public func icon(forExtension ext: String?) async -> NSImage {
        let fake = FileEntry(
            name: ext.map { "file.\($0)" } ?? "file",
            path: ext ?? "public.data",
            kind: .file,
            size: 0,
            modifiedTime: .distantPast,
            fileExtension: ext
        )
        if let cached = cachedIcon(for: fake) { return cached }
        if let loaded = await icon(for: fake) { return loaded }
        return NSImage(size: NSSize(width: 32, height: 32))
    }

    public func folderIcon() async -> NSImage {
        let fake = FileEntry(name: "Folder", path: "public.folder", kind: .dir, size: 0, modifiedTime: .distantPast)
        if let cached = cachedIcon(for: fake) { return cached }
        if let loaded = await icon(for: fake) { return loaded }
        return NSImage(size: NSSize(width: 32, height: 32))
    }

    public func icon(forFileURL url: URL) async -> NSImage? {
        let key = "file:" + url.path
        if let cached = cache[key] { return cached }
        let task: Task<SendableImage?, Never>
        if let existing = inFlight[key] {
            task = existing
        } else {
            task = Task.detached(priority: .utility) {
                let image = NSWorkspace.shared.icon(forFile: url.path)
                return SendableImage(image: image)
            }
            inFlight[key] = task
        }
        let loaded = await task.value
        inFlight[key] = nil
        if let image = loaded?.image {
            cache[key] = image
        }
        return loaded?.image
    }

    public func thumbnail(for url: URL, size: CGSize) async -> NSImage? {
        let key = "thumb:\(url.path):\(Int(size.width))x\(Int(size.height))"
        if let cached = thumbnailCache[key] { return cached }
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: size,
            scale: 2,
            representationTypes: .thumbnail
        )
        let loaded: SendableImage? = await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
                if let representation {
                    continuation.resume(returning: SendableImage(image: representation.nsImage))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
        guard let image = loaded?.image else { return nil }
        thumbnailCache[key] = image
        return image
    }

    private static func cacheKey(for entry: FileEntry) -> String {
        switch entry.kind {
        case .dir:
            return "uti:public.folder"
        case .symlink:
            return "uti:public.symlink"
        case .file:
            if let ext = entry.fileExtension, !ext.isEmpty {
                let uti = UTType(filenameExtension: ext)?.identifier ?? "public.data"
                return "uti:\(uti)"
            }
            return "uti:public.data"
        }
    }

    nonisolated private static func loadWorkspaceIcon(for entry: FileEntry) -> SendableImage? {
        let type: UTType
        switch entry.kind {
        case .dir:
            type = .folder
        case .symlink:
            type = UTType("public.symlink") ?? .item
        case .file:
            if let ext = entry.fileExtension, let resolved = UTType(filenameExtension: ext) {
                type = resolved
            } else {
                type = .data
            }
        }
        let image = NSWorkspace.shared.icon(for: type)
        image.size = NSSize(width: 64, height: 64)
        return SendableImage(image: image)
    }
}
