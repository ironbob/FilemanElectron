import AppKit
import FilemanCoreFFI
import FilemanHost
import UniformTypeIdentifiers

/// Each workspace shares a single mobile read across its panes. Only cells
/// that survive scrolling request a temporary copy from the device.
@MainActor
final class MobileThumbnails {
    typealias Request = @MainActor () async -> NSImage?

    private let core: FilemanCoreClient
    private let images = ThumbnailCache(limit: 128, bytes: 24 * 1024 * 1024)
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(core: FilemanCoreClient) {
        self.core = core
    }

    func request(_ entry: FileEntry, in state: PaneState) -> Request? {
        guard !state.isArchive, [.android, .ios, .ohos].contains(state.deviceType),
              entry.kind == .file, (1...256 * 1024 * 1024).contains(entry.size),
              let ext = entry.fileExtension, let type = UTType(filenameExtension: ext),
              type.conforms(to: .image) || type.conforms(to: .movie) else { return nil }
        let device = state.deviceId
        let key = "\(device)\0\(entry.path)\0\(entry.size)\0\(entry.modifiedTime.timeIntervalSince1970)" as NSString
        let movie = type.conforms(to: .movie)
        return { [weak self] in
            await self?.image(device: device, path: entry.path, key: key, movie: movie)
        }
    }

    private func image(device: String, path: String, key: NSString, movie: Bool) async -> NSImage? {
        if let cached = images.object(forKey: key) { return cached }
        let generation = images.generation
        do { try await Task.sleep(for: .milliseconds(140)) } catch { return nil }
        if busy {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            busy = true
        }
        defer {
            if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
        }
        guard !Task.isCancelled else { return nil }
        if let cached = images.object(forKey: key) { return cached }
        guard let handle = try? await core.resolvePreviewFile(deviceId: device, path: path) else { return nil }
        let frame = Task.isCancelled ? nil : await handle.thumbnail(movie: movie)
        await core.releasePreviewFile(handle)
        guard let frame else { return nil }
        let image = NSImage(cgImage: frame, size: .zero)
        if generation == images.generation {
            images.setObject(image, forKey: key, cost: frame.bytesPerRow * frame.height)
        }
        return image
    }
}
