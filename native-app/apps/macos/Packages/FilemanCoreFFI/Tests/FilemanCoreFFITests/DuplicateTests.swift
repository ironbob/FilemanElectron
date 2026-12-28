import Foundation
import Testing
import os
@testable import FilemanCoreFFI

func exerciseDuplicates(core: LiveFilemanCore, root: URL) async throws {
    let fm = FileManager.default
    let folder = root.appending(path: "查重")
    let sub = folder.appending(path: "sub")
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    let a = folder.appending(path: "keep")
    let b = sub.appending(path: "copy-a")
    let c = sub.appending(path: "copy-b")
    let bytes = Data(repeating: 3, count: 65537)
    for item in [a, b, c] { try bytes.write(to: item) }
    try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 100)], ofItemAtPath: a.path)
    let samePrefix = folder.appending(path: "different")
    let different = bytes.dropLast() + Data([5])
    try different.write(to: samePrefix)
    try fm.createSymbolicLink(at: sub.appending(path: "loop"), withDestinationURL: folder)
    try fm.createSymbolicLink(at: sub.appending(path: "alias"), withDestinationURL: a)
    let source = ToolFile(path: folder.path)
    let stages = OSAllocatedUnfairLock(initialState: [DuplicateProgress.Stage]())
    let scan = try await core.beginTool().duplicates(in: source) { progress in
        stages.withLock { $0.append(progress.stage) }
    }
    #expect(stages.withLock { $0.contains(.scan) && $0.contains(.prefix) && $0.contains(.full) })
    #expect(scan.totalGroups == 1 && scan.files == 4 && scan.skipped == 0)
    #expect(scan.redundantBytes == 2 * UInt64(bytes.count))
    let group = try #require(scan.groups.first)
    #expect(group.files.first?.path == a.path)
    let ids = Set(group.files.dropFirst().map(\.id))
    #expect(ids.count == 2)
    for refused in [Set<UInt64>(), [UInt64.max], Set(group.files.map(\.id))] {
        await #expect(throws: CoreError.self) { try await core.removeDuplicates(scan, selected: refused, permanent: false) }
    }
    await #expect(throws: CoreError.self) { try await core.removeDuplicates(scan, selected: ids, permanent: true) }
    let token = try core.beginTool()
    await #expect(throws: CoreError.cancelled) {
        try await token.duplicates(in: source) { _ in token.cancel() }
    }
    let result = try await core.removeDuplicates(scan, selected: ids, permanent: false)
    #expect(result.task.opType == .recycle && result.destinations.count == 2)
    #expect(!fm.fileExists(atPath: b.path) && !fm.fileExists(atPath: c.path))
    #expect(try Data(contentsOf: a) == bytes)
    #expect(try Data(contentsOf: samePrefix) == different)
    _ = try await core.undoLast()
    #expect(try Data(contentsOf: b) == bytes)
    #expect(try Data(contentsOf: c) == bytes)
    // A queued cleanup must re-read both the retained copy and the candidate,
    // even when both length and timestamp are unchanged.
    for changed in [a, b] {
        let fresh = try await core.beginTool().duplicates(in: source)
        let id = try #require(fresh.groups.first?.files.first { $0.path == b.path }?.id)
        try core.setPaused(true)
        let task = Task { try await core.removeDuplicates(fresh, selected: [id], permanent: false) }
        for _ in 0..<100 {
            if await core.currentTasks().contains(where: { $0.status == .pending && $0.sourcePaths == [b.path] }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await core.currentTasks().contains { $0.status == .pending && $0.sourcePaths == [b.path] })
        let time = try #require(fm.attributesOfItem(atPath: changed.path)[.modificationDate] as? Date)
        try different.write(to: changed)
        try fm.setAttributes([.modificationDate: time], ofItemAtPath: changed.path)
        try core.setPaused(false)
        await #expect(throws: CoreError.self) { try await task.value }
        #expect(fm.fileExists(atPath: b.path))
        #expect(try Data(contentsOf: changed) == different)
        try bytes.write(to: changed)
    }
    print("FILEMAN_DUPLICATE_PASS prefix full links cancel select recycle undo queued-change keeper")
}
