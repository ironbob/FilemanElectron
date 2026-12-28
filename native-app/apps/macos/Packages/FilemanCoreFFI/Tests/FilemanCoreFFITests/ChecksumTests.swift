import Foundation
import os
import Testing
@testable import FilemanCoreFFI

func exerciseChecksums(core: LiveFilemanCore, root: URL) async throws {
    let file = root.appending(path: "文字 #+.dat")
    let empty = root.appending(path: "empty.dat")
    let link = root.appending(path: "link")
    try Data("abc".utf8).write(to: file)
    try Data().write(to: empty)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    let a = ToolFile(path: file.path)
    let b = ToolFile(path: empty.path)
    let session = UUID()
    let old = try core.beginTool(session: session)
    let current = try core.beginTool(session: session)
    await #expect(throws: CoreError.cancelled) { try await old.checksums([a]) }
    old.cancel()
    let updates = OSAllocatedUnfairLock(initialState: [ChecksumProgress]())
    let both = try await current.checksums([a, b]) { value in updates.withLock { $0.append(value) } }
    #expect(both == ["ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                     "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"])
    let events = updates.withLock { $0 }
    #expect(events.contains(.init(index: 0, completed: 3, total: 3)))
    #expect(events.last == .init(index: 1, completed: 0, total: 0))
    #expect(try await core.beginTool().checksums([a], algorithm: .md5) == ["900150983cd24fb0d6963f7d28e17f72"])
    #expect(try await core.beginTool().checksums([a], algorithm: .sha1) == ["a9993e364706816aba3e25717850c26c9cd0d89d"])
    for invalid: [ToolFile] in [[], [a, b, a], [.init(path: link.path)], [.init(path: root.path)],
                                 [.init(path: file.path + "::/virtual")]] {
        await #expect(throws: CoreError.self) { try await core.beginTool().checksums(invalid) }
    }
    let cancelled = try core.beginTool()
    await #expect(throws: CoreError.cancelled) {
        try await cancelled.checksums([a]) { _ in cancelled.cancel() }
    }
    let replaced = try core.beginTool()
    await #expect(throws: CoreError.self) {
        try await replaced.checksums([a, b]) { update in
            if update.index == 1 { try? Data("abcd".utf8).write(to: file) }
        }
    }
    #expect(try Data(contentsOf: file) == Data("abcd".utf8))
    print("FILEMAN_CHECKSUM_PASS vectors empty progress cancel replace changed symlink directory")
}
