@testable import FilemanCoreFFI
import Foundation
import Testing

func exerciseThumbnails(core: LiveFilemanCore, phone: RemoteConnection, folder: URL, remote: String) async throws {
    let fm = FileManager.default
    for (name, data, width, height) in [("image.png", MockFilemanCore.greenPhoto, 16, 12),
                                       ("movie.mov", MockFilemanCore.redMovie, 8, 8)] {
        let fixture = folder.appending(path: name)
        try data.write(to: fixture, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: fixture) }
        let listed = try await core.listDirectory(deviceId: phone.id, path: remote, sort: .init(), query: nil)
        let entry = try #require(listed.entries.first(where: { $0.name == name }))
        #expect(entry.size == data.count && entry.fileExtension != nil)
        let handle = try await core.resolvePreviewFile(deviceId: phone.id, path: entry.path)
        let frame = await handle.thumbnail(movie: name.hasSuffix(".mov"))
        await core.releasePreviewFile(handle)
        #expect(frame?.width == width && frame?.height == height)
        #expect(!fm.fileExists(atPath: handle.localPath.path))
    }
    print("FILEMAN_THUMB_DEVICE_PASS \(phone.name) image movie release")
}
