@testable import FilemanCoreFFI
import Foundation
import Testing

func exerciseConflicts(_ core: LiveFilemanCore, root: URL, devices: [(RemoteConnection, String)]) async throws {
    let old = Data("first version".utf8), new = Data("new".utf8)
    let local = root.appending(path: "overwrite.txt")
    let fm = FileManager.default
    for (phone, parent) in devices {
        let prefix = parent == "/" ? "/" : parent + "/"
        let path = prefix + "overwrite.txt"
        let renamed = prefix + "overwrite 2.txt"
        let request = FileRequest(.copy, targetDeviceID: phone.id, paths: [local.path], destination: parent)
        try old.write(to: local)
        let first = try await core.reviewTransfer(request)
        #expect(first.conflicts.isEmpty && !first.canReplace)
        _ = try await first.commit(.rename)
        await #expect(throws: CoreError.self) { try await first.commit(.rename) }
        try new.write(to: local)
        let move = try await core.reviewTransfer(.init(.move, targetDeviceID: phone.id,
                                                       paths: [local.path], destination: parent))
        #expect(move.conflicts == [path] && move.canReplace)
        let skipped = try await move.commit(.skip)
        #expect(skipped.destinations.isEmpty)
        #expect(try Data(contentsOf: local) == new)
        let same = try await core.reviewTransfer(.init(.copy, deviceID: phone.id, paths: [path], destination: parent))
        #expect(!same.canReplace)
        await #expect(throws: CoreError.self) { try await same.commit(.overwrite) }
        let keep = try await core.reviewTransfer(request)
        let duplicate = try await keep.commit(.rename)
        #expect(duplicate.destinations == [renamed])
        let get = FileRequest(.copy, deviceID: phone.id, targetDeviceID: "local", paths: [path], destination: root.path)
        let stale = try await core.reviewTransfer(get)
        #expect(stale.canReplace)
        try Data("changed while waiting".utf8).write(to: local)
        await #expect(throws: CoreError.self) { try await stale.commit(.overwrite) }
        #expect(try Data(contentsOf: local) == Data("changed while waiting".utf8))
        _ = try await core.reviewTransfer(get).commit(.overwrite)
        #expect(try Data(contentsOf: local) == old)
        try new.write(to: local)
        _ = try await core.reviewTransfer(request).commit(.overwrite)
        try old.write(to: local)
        _ = try await core.reviewTransfer(get).commit(.overwrite)
        #expect(try Data(contentsOf: local) == new)
        _ = try await core.perform(.init(.delete, deviceID: phone.id, paths: [path, renamed]))
        print("FILEMAN_TRANSFER_REVIEW_PASS \(phone.name)")
    }
    let fixture = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["FILEMAN_TEST_APK_ROOT"]))
    let source = root.appending(path: "rollback.txt")
    let directory = fixture.appending(path: "sdcard")
    let destination = directory.appending(path: "rollback.txt")
    try old.write(to: destination, options: .withoutOverwriting)
    try new.write(to: source)
    let marker = fixture.appending(path: "fail-publish")
    try Data().write(to: marker)
    let transfer = try await core.reviewTransfer(.init(.copy, targetDeviceID: devices[0].0.id,
                                                       paths: [source.path], destination: "/sdcard"))
    await #expect(throws: CoreError.self) { try await transfer.commit(.overwrite) }
    #expect(!fm.fileExists(atPath: marker.path))
    #expect(try Data(contentsOf: destination) == old)
    let names = try fm.contentsOfDirectory(atPath: directory.path)
    #expect(!names.contains { $0.hasPrefix(".fileman-") })
    try fm.removeItem(at: destination)
    print("FILEMAN_TRANSFER_CONFLICT_PASS Android iPhone HarmonyOS skip move rename overwrite stale rollback")
}
