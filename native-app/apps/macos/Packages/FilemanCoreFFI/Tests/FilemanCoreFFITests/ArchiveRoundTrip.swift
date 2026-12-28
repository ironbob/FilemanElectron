@testable import FilemanCoreFFI
import Foundation
import Testing

func exerciseArchives(core: LiveFilemanCore, root: URL) async throws {
    let fm = FileManager.default
    let folder = root.appending(path: "archives")
    let source = folder.appending(path: "样本")
    let leaf = "[1] @中文 ' .bin"
    let payload = Data((0..<400_021).map { UInt8(truncatingIfNeeded: $0) })
    try fm.createDirectory(at: source.appending(path: "空目录"), withIntermediateDirectories: true)
    try payload.write(to: source.appending(path: leaf))
    try Data().write(to: source.appending(path: "empty"))
    let sibling = folder.appending(path: "@extra")
    try Data("extra".utf8).write(to: sibling)
    let password = UUID().uuidString
    for name in ["plain.7z", "locked.7z", "private.zip"] {
        let key = name.hasPrefix("plain") ? nil : (name.hasSuffix(".7z") ? "中文 " : "") + password
        let request = FileRequest(.archive, paths: [source.path, sibling.path], destination: folder.path,
                                  name: name, archivePassword: key)
        let task = try await core.perform(request)
        let archive = try #require(task.destinations.first)
        #expect(task.task.progress.bytesTransferred == UInt64(payload.count + 5))
        let original = try Data(contentsOf: URL(fileURLWithPath: archive))
        await #expect(throws: CoreError.self) { try await core.perform(request) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: archive)) == original)
        if key != nil {
            for invalid: String? in [nil, "wrong"] {
                do {
                    try await core.prepareArchive(archive, password: invalid)
                    Issue.record("Missing or wrong password accepted")
                } catch CoreError.authRequired { }
            }
        }
        try await core.prepareArchive(archive, password: key)
        let base = try core.archiveRoot(archive)
        let dir = base + source.lastPathComponent
        #expect(try await core.isDirectory(deviceId: "local", path: dir))
        #expect(try await core.parentPath(deviceId: "local", path: dir) == base)
        let listing = try await core.listDirectory(deviceId: "local", path: dir, sort: .init(), query: nil)
        #expect(Set(listing.entries.map(\.name)) == ["empty", "空目录", leaf])
        let handle = try await core.resolvePreviewFile(deviceId: "local", path: dir + "/" + leaf)
        #expect(try Data(contentsOf: handle.localPath) == payload)
        await core.releasePreviewFile(handle)
        #expect(!fm.fileExists(atPath: handle.localPath.path))
        let promised = folder.appending(path: "export-" + name + "-folder")
        try await core.exportForFilePromise(deviceID: "local", path: dir, to: promised)
        #expect(try Data(contentsOf: promised.appending(path: leaf)) == payload)
        #expect(try fm.contentsOfDirectory(atPath: promised.appending(path: "空目录").path).isEmpty)
        let single = folder.appending(path: "export-" + name + "-file")
        try await core.exportForFilePromise(deviceID: "local", path: base + "@extra", to: single)
        #expect(try Data(contentsOf: single) == Data("extra".utf8))
        let unpack = FileRequest(.archive, paths: [archive], destination: folder.path)
        let result = try await core.perform(unpack)
        let out = try #require(result.destinations.first)
        #expect(try Data(contentsOf: URL(fileURLWithPath: out).appending(path: "样本/" + leaf)) == payload)
        await #expect(throws: CoreError.self) { try await core.perform(unpack) }
        if key != nil {
            try original.write(to: URL(fileURLWithPath: archive), options: .atomic)
            do {
                try await core.prepareArchive(archive)
                Issue.record("Replaced archive inherited password")
            } catch CoreError.authRequired { }
        }
    }
    // Locally generated RAR 4 store-method fixture with one implicit folder.
    let rar = folder.appending(path: "sample.rar")
    let fixture = try #require(Data(base64Encoded: "UmFyIRoHAM+QcwAADQAAAAAAAACDQHQAgDEAEAAAABAAAAADbs5X9gAwoVgUMBEApIEAAGZvbGRlci9zYW1wbGUudHh0RmlsZW1hbiBSQVIgdGVzdASwewAABwA="))
    try fixture.write(to: rar)
    try await core.prepareArchive(rar.path)
    let rarRoot = try core.archiveRoot(rar.path)
    let listing = try await core.listDirectory(deviceId: "local", path: rarRoot, sort: .init(), query: nil)
    #expect(listing.entries.map(\.name) == ["folder"])
    let rarPreview = try await core.resolvePreviewFile(deviceId: "local", path: rarRoot + "folder/sample.txt")
    let sample = Data("Fileman RAR test".utf8)
    #expect(try Data(contentsOf: rarPreview.localPath) == sample)
    await core.releasePreviewFile(rarPreview)
    _ = try await core.perform(.init(.archive, paths: [rar.path], destination: folder.path))
    #expect(try Data(contentsOf: folder.appending(path: "sample/folder/sample.txt")) == sample)

    // Cancel only after the child has opened the staging file.
    let large = folder.appending(path: "large.bin")
    try Data().write(to: large)
    let handle = try FileHandle(forWritingTo: large)
    try handle.truncate(atOffset: 256 * 1024 * 1024)
    try handle.close()
    let compression = Task {
        try await core.perform(.init(.archive, paths: [large.path], destination: folder.path, name: "cancelled.7z"))
    }
    for _ in 0..<400 {
        if let task = await core.currentTasks().first(where: { $0.sourcePaths == [large.path] && $0.status == .running }),
           let stage = try fm.contentsOfDirectory(atPath: folder.path).first(where: { $0.hasPrefix(".fileman-") }),
           fm.fileExists(atPath: folder.appending(path: stage + "/payload").path) {
            core.cancelTask(task.id)
            break
        }
        try await Task.sleep(for: .milliseconds(5))
    }
    await #expect(throws: CoreError.cancelled) { try await compression.value }
    #expect(!fm.fileExists(atPath: folder.appending(path: "cancelled.7z").path))
    #expect(try large.resourceValues(forKeys: [.fileSizeKey]).fileSize == 256 * 1024 * 1024)
    for db in try fm.contentsOfDirectory(at: root.appending(path: "data"), includingPropertiesForKeys: nil) {
        #expect(try Data(contentsOf: db).range(of: Data(password.utf8)) == nil)
    }
    #expect(try !fm.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix(".fileman-") })
    print("FILEMAN_7ZZ_PASS create encrypted-zip encrypted-7z browse preview export extract collision replacement rar cancel")
}
