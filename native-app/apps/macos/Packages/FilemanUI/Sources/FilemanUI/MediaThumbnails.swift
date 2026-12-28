import AppKit
import FilemanCoreFFI
import FilemanHost
import UniformTypeIdentifiers

/// A workspace shares decoded frames across list, grid and neighboring columns.
@MainActor
final class MediaThumbnails {
    typealias Request = @MainActor () async -> NSImage?

    enum Kind {
        case photo, movie

        init?(_ entry: FileEntry) {
            guard entry.kind == .file else { return nil }
            switch FileKindRegistry.resolve(entry.name)?.kind {
            case "image": self = .photo
            case "video": self = .movie
            default:
                guard let ext = entry.fileExtension, let type = UTType(filenameExtension: ext) else { return nil }
                if type.conforms(to: .image) { self = .photo }
                else if type.conforms(to: .movie) || type.conforms(to: .video) { self = .movie }
                else { return nil }
            }
        }
    }

    private let core: FilemanCoreClient
    private let images = ThumbnailCache(limit: 180, bytes: 24 * 1024 * 1024)
    private let disk = Slots(2)
    private let transfer = Slots(1)

    init(core: FilemanCoreClient) { self.core = core }

    func request(_ entry: FileEntry, in state: PaneState) -> Request? {
        guard state.capabilities.canRead else { return nil }
        return request(entry, device: state.deviceId, type: state.deviceType, archive: state.isArchive)
    }

    func request(_ entry: FileEntry, device: String, type: DeviceType, archive: Bool = false) -> Request? {
        guard entry.size > 0, let kind = Kind(entry) else { return nil }
        let local = type == .local && !archive && core is LiveFilemanCore
        let network = [.smb, .ssh, .webdav].contains(type)
        let canStream = network || type == .android || type == .ios
        let prefixOnly = canStream && kind == .movie && entry.size > (network ? 16 : 256) * 1024 * 1024
        let key = "\(device)\0\(entry.path)\0\(entry.size)\0\(entry.modifiedTime.timeIntervalSince1970)" as NSString
        return { [weak self] in
            guard let self else { return nil }
            if let cached = images.object(forKey: key) { return cached }
            let generation = images.generation
            // Let transient cells disappear before starting I/O. Serialize temporary copies.
            let slots = local ? disk : transfer
            do { try await Task.sleep(for: .milliseconds(local ? 35 : 140)) } catch { return nil }
            await slots.acquire()
            defer { slots.release() }
            guard !Task.isCancelled else { return nil }
            if let cached = images.object(forKey: key) { return cached }

            let result: NSImage?
            if local {
                let handle = PreviewFileHandle(localPath: URL(fileURLWithPath: entry.path), isTempCache: false, size: entry.size)
                result = await decode(handle, kind: kind, modified: entry.modifiedTime)
            } else if prefixOnly, let live = core as? LiveFilemanCore {
                // Large network videos should never be downloaded in full just by scrolling.
                result = await prefixFrame(live, device: device, entry: entry)
            } else {
                guard entry.size <= 256 * 1024 * 1024 || core is MockFilemanCore,
                      let handle = try? await core.resolvePreviewFile(deviceId: device, path: entry.path) else { return nil }
                result = await decode(handle, kind: kind, modified: entry.modifiedTime)
                await core.releasePreviewFile(handle)
            }
            guard let image = result, !Task.isCancelled else { return nil }
            if generation == images.generation {
                let pixels = image.representations.first
                let cost = (pixels?.pixelsWide ?? 208) * (pixels?.pixelsHigh ?? 208) * 4
                images.setObject(image, forKey: key, cost: max(1, cost))
            }
            return image
        }
    }

    private func decode(_ handle: PreviewFileHandle, kind: Kind, modified: Date) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        if let frame = await handle.thumbnail(movie: kind == .movie) {
            return NSImage(cgImage: frame, size: .zero)
        }
        guard !Task.isCancelled else { return nil }
        if kind == .movie, let frame = await VideoThumbnail.frame(handle.localPath) {
            return NSImage(cgImage: frame, size: .zero)
        }
        guard !Task.isCancelled else { return nil }
        return await SystemIconProvider.shared.thumbnail(for: handle.localPath, size: .init(width: 104, height: 104),
                                                         modified: modified)
    }

    private func prefixFrame(_ live: LiveFilemanCore, device: String, entry: FileEntry) async -> NSImage? {
        guard let tool = try? live.beginTool(),
              let chunk = try? await tool.readChunk(file: .init(deviceID: device, path: entry.path),
                                                    size: entry.size, offset: 0),
              !Task.isCancelled, let frame = await VideoThumbnail.firstFrame(chunk.data) else { return nil }
        return NSImage(cgImage: frame, size: .zero)
    }

    @MainActor
    private final class Slots {
        private var available: Int
        private var waiting: [CheckedContinuation<Void, Never>] = []

        init(_ count: Int) { available = count }

        func acquire() async {
            if available > 0 { available -= 1 }
            else { await withCheckedContinuation { waiting.append($0) } }
        }

        func release() {
            if waiting.isEmpty { available += 1 }
            else { waiting.removeFirst().resume() }
        }
    }
}
