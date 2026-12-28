import Darwin
import os
@testable import FilemanCoreFFI
import Foundation
import Testing

private final class TestHost: HostBridge {
    let trash: URL
    init(trash: URL) { self.trash = trash }
    let keys = OSAllocatedUnfairLock(initialState: [String: String]())
    func keychainGet(key: String) -> String? { keys.withLock { $0[key] } }
    func keychainSet(key: String, value: String) throws { keys.withLock { $0[key] = value } }
    func keychainDelete(key: String) throws { keys.withLock { $0[key] = nil } }
    func resolveBundledTool(_ tool: BundledTool) -> String? {
        if tool == .iosLibrary { return ProcessInfo.processInfo.environment["FILEMAN_TEST_AFC_LIB"] }
        if tool == .hdc { return ProcessInfo.processInfo.environment["FILEMAN_TEST_HDC"] }
        if tool == .adb { return ProcessInfo.processInfo.environment["FILEMAN_TEST_ADB_CLIENT"] }
        if tool == .ffmpeg { return ProcessInfo.processInfo.environment["FILEMAN_TEST_FFMPEG"] }
        if tool == .ripgrep { return ProcessInfo.processInfo.environment["FILEMAN_TEST_RG"] }
        if tool == .sevenZip { return ProcessInfo.processInfo.environment["FILEMAN_TEST_7ZZ"] }
        return tool == .smbLibrary ? ProcessInfo.processInfo.environment["FILEMAN_TEST_SMB_LIB"] : nil
    }
    func isAppActive() -> Bool { true }

    func moveToOSTrash(localPath: String) throws -> String {
        let src = URL(fileURLWithPath: localPath)
        let dst = trash.appendingPathComponent(src.lastPathComponent)
        try FileManager.default.moveItem(at: src, to: dst)
        return dst.path
    }
}

@Test func liveFilesystemRoundTrip() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: "FilemanTests-\(UUID().uuidString)")
    let left = root.appending(path: "left")
    let right = root.appending(path: "right")
    let trash = root.appending(path: "trash")
    for dir in [left, right, trash] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    defer { try? fm.removeItem(at: root) }
    let host = TestHost(trash: trash)
    let core = LiveFilemanCore(host: host, dataDirectory: root.appending(path: "data"),
                                cacheDirectory: root.appending(path: "cache"), initialDirectory: left)
    let boot = try await core.bootstrap()
    defer { core.shutdown() }
    if ProcessInfo.processInfo.environment["FILEMAN_BENCH_LIST"] == "1" {
        try await benchmarkLocalListing(core: core, folder: root.appending(path: "100k"))
    }
    if let fixtures = ProcessInfo.processInfo.environment["FILEMAN_VIDEO_FIXTURES"] {
        try await exerciseVideo(core: core, folder: URL(fileURLWithPath: fixtures))
        try core.clearHistory()
    }
    try await exerciseChecksums(core: core, root: root)
    #expect(boot.defaultLeft.path == left.path)
    #expect(boot.devices.first?.deviceType == .local)
    func list(_ query: String? = nil, hidden: Bool = false) async throws -> [String] {
        try await core.listDirectory(deviceId: "local", path: left.path, sort: SortSpec(),
                                     query: query, showHidden: hidden).entries.map(\.name)
    }
    let doc = left.appending(path: "文档")
    let file = doc.appending(path: "Note.txt")
    let renamed = doc.appending(path: "Note 1.txt")
    let data = Data(repeating: 84, count: 1_048_587)
    _ = try await core.perform(.init(.mkdir, destination: left.path, name: "文档"))
    _ = try await core.perform(.init(.touch, destination: doc.path, name: "Note.txt"))
    try data.write(to: file)
    _ = try await core.perform(.init(.rename, paths: [file.path], name: "Note 1.txt"))
    _ = try await core.perform(.init(.touch, destination: left.path, name: ".hidden"))
    #expect(try await list() == ["文档"])
    #expect(try await list("Hid", hidden: true) == [".hidden"])
    let preview = try await core.resolvePreviewFile(deviceId: "local", path: renamed.path)
    #expect(preview.size == UInt64(data.count))
    await core.releasePreviewFile(.init(localPath: preview.localPath, isTempCache: true, size: 0))
    #expect(try Data(contentsOf: renamed) == data)
    let meta = try #require(core.metadata)
    try await meta.symlink(deviceID: "local", directory: doc.path, name: "alias", target: "Note 1.txt")
    let errors = try await meta.chmod(deviceID: "local", path: renamed.path, mode: 0o640, recursive: false)
    #expect(errors.isEmpty)
    try await meta.setFavorite(deviceID: "local", path: doc.path, enabled: true)
    let workspace = try await meta.workspace()
    #expect(workspace.sections.flatMap(\.entries).contains { $0.path == doc.path })
    try await meta.setTags(deviceID: "local", paths: [renamed.path], tags: [.red, .orange])
    let contents = try await core.listDirectory(deviceId: "local", path: doc.path, sort: SortSpec(), query: nil)
    let first = try #require(contents.entries.first { $0.path == renamed.path })
    #expect(first.mode == 0o640)
    #expect(first.colorTags == [.red, .orange])
    #expect(contents.entries.first(where: { $0.name == "alias" })?.symlinkTarget == "Note 1.txt")
    #expect(meta.relativePaths(from: right.path, paths: [renamed.path, right.path]) == ["../left/文档/Note 1.txt", "."])
    let copy = try await core.perform(.init(.copy, paths: [doc.path], destination: right.path))
    let result = right.appending(path: "文档")
    #expect(copy.destinations == [result.path])
    #expect(copy.task.progress.bytesTransferred == data.count)
    #expect(try Data(contentsOf: result.appending(path: "Note 1.txt")) == data)
    #expect(try fm.destinationOfSymbolicLink(atPath: result.appending(path: "alias").path) == "Note 1.txt")
    let duplicate = try await core.perform(.init(.copy, paths: [doc.path], destination: right.path))
    #expect(duplicate.destinations == [right.appending(path: "文档 2").path])
    await #expect(throws: CoreError.self) { try await core.perform(.init(.copy, paths: [doc.path], destination: doc.path)) }
    await #expect(throws: CoreError.self) { try await core.perform(.init(.rename, paths: [renamed.path], name: "../escape")) }
    await #expect(throws: CoreError.self) { try await core.perform(.init(.touch, destination: doc.path, name: "Note 1.txt")) }
    #expect(try Data(contentsOf: renamed) == data)
    let moved = try await core.perform(.init(.move, paths: [renamed.path], destination: right.path))
    #expect(!fm.fileExists(atPath: renamed.path))
    let recycled = try await core.perform(.init(.recycle, paths: moved.destinations))
    #expect(try Data(contentsOf: trash.appending(path: "Note 1.txt")) == data)
    _ = try await core.perform(.init(.restore, paths: recycled.destinations, destination: renamed.path))
    #expect(try Data(contentsOf: renamed) == data)
    let restored = try await core.listDirectory(deviceId: "local", path: doc.path, sort: SortSpec(), query: nil)
    #expect(restored.entries.first(where: { $0.path == renamed.path })?.colorTags == [.red, .orange])
    _ = try await core.perform(.init(.delete, paths: [result.path]))
    #expect(!fm.fileExists(atPath: result.path))
    await #expect(throws: CoreError.self) { try await core.perform(.init(.delete, paths: [doc.path + "/"])) }
    #expect(try Data(contentsOf: renamed) == data)

    try core.setPaused(true)
    let queued = Task { try await core.perform(.init(.delete, paths: [renamed.path])) }
    var queueStream = core.taskUpdates().makeAsyncIterator()
    while let tasks = await queueStream.next() {
        if tasks.contains(where: { $0.status == .pending }) { break }
    }
    #expect(core.hasActiveTasks)
    let temp = doc.appending(path: "original")
    try fm.moveItem(at: renamed, to: temp)
    let replacement = Data("replacement".utf8)
    try replacement.write(to: renamed)
    let later = Task { try await core.perform(.init(.touch, destination: left.path, name: "never")) }
    while let tasks = await queueStream.next() {
        if let task = tasks.first(where: { $0.status == .pending && $0.opType == .touch }) {
            core.cancelTask(task.id)
            try core.clearHistory()
            break
        }
    }
    await #expect(throws: CoreError.cancelled) { try await later.value }
    #expect(core.hasActiveTasks)
    try core.setPaused(false)
    await #expect(throws: CoreError.self) { try await queued.value }
    #expect(try Data(contentsOf: renamed) == replacement)
    #expect(!fm.fileExists(atPath: left.appending(path: "never").path))
    try fm.removeItem(at: renamed)
    try fm.moveItem(at: temp, to: renamed)
    try core.setPaused(true)
    let pending = Task { try await core.perform(.init(.delete, paths: [renamed.path])) }
    var updates = core.taskUpdates().makeAsyncIterator()
    while let tasks = await updates.next() {
        if let job = tasks.first(where: { $0.status == .pending }) {
            core.cancelTask(job.id)
            break
        }
    }
    await #expect(throws: CoreError.cancelled) { try await pending.value }
    try core.setPaused(false)
    #expect(try Data(contentsOf: renamed) == data)
    try core.clearHistory()
    #expect(await core.currentTasks().isEmpty)
    #expect(!core.canUndo)
    let a = right.appending(path: "old-a.jpg")
    let b = right.appending(path: "old-b.jpg")
    try data.write(to: a)
    try replacement.write(to: b)
    let pair = [a.path, b.path]
    let collision = try await core.previewRename(paths: pair, find: "-a", replace: "-b")
    #expect(collision.filter { $0.conflict }.count == 2)
    await #expect(throws: CoreError.self) {
        try await core.perform(.init(.batchRename, paths: pair, renameNames: collision.map(\.name)))
    }
    #expect(try Data(contentsOf: b) == replacement)
    let renamePreview = try await core.previewRename(paths: pair, start: 3, step: 2, padding: 3)
    #expect(renamePreview.map(\.name) == ["003.jpg", "005.jpg"])
    let batch = try await core.perform(.init(.batchRename, paths: pair, renameNames: renamePreview.map(\.name)))
    #expect(batch.destinations.count == 2)
    #expect(core.canUndo)
    try data.write(to: a)
    await #expect(throws: CoreError.self) { try await core.undoLast() }
    #expect(try Data(contentsOf: b) == replacement)
    #expect(try Data(contentsOf: a) == data)
    #expect(core.canUndo)
    try fm.removeItem(at: a)
    let undo = try await core.undoLast()
    #expect(undo.destinations == [a.path])
    #expect(try Data(contentsOf: a) == data)
    #expect(!core.canUndo)
    _ = try await core.perform(.init(.recycle, paths: pair))
    _ = try await core.undoLast()
    #expect(try Data(contentsOf: b) == replacement)
    _ = try await core.perform(.init(.move, paths: pair, destination: left.path))
    _ = try await core.undoLast()
    #expect(try Data(contentsOf: a) == data)
    _ = try await core.perform(.init(.rename, paths: [a.path], name: "other"))
    let other = right.appending(path: "other")
    try fm.moveItem(at: other, to: right.appending(path: "original"))
    try replacement.write(to: other)
    await #expect(throws: CoreError.self) { try await core.undoLast() }
    #expect(try Data(contentsOf: other) == replacement)
    #expect(!fm.fileExists(atPath: a.path))

    let missingParent = right.appending(path: "new-parent")
    await #expect(throws: CoreError.self) {
        try await core.perform(.init(.copy, paths: [other.path], destination: missingParent.path))
    }
    let last = await core.currentTasks()
    let failed = try #require(last.first(where: { $0.targetPath == missingParent.path }))
    #expect(core.canRetry(failed.id))
    try fm.createDirectory(at: missingParent, withIntermediateDirectories: false)
    let retried = try await core.retry(failed.id)
    #expect(retried.task.status == .completed)
    #expect(!core.canRetry(failed.id))
    #expect(try Data(contentsOf: missingParent.appending(path: "other")) == replacement)
    await #expect(throws: CoreError.self) { try await core.retry(failed.id) }

    // The second source is at NAME_MAX. A collision needs a suffix, which
    // cannot fit. Removing the collision makes just that item retriable.
    let maxName = String(repeating: "x", count: 255)
    let long = right.appending(path: maxName)
    let partial = left.appending(path: "partial")
    try fm.createDirectory(at: partial, withIntermediateDirectories: false)
    try replacement.write(to: long)
    try data.write(to: partial.appending(path: maxName))
    await #expect(throws: CoreError.self) {
        try await core.perform(.init(.copy, paths: [other.path, long.path], destination: partial.path))
    }
    let tasks = await core.currentTasks()
    let interrupted = try #require(tasks.first(where: { $0.targetPath == partial.path }))
    #expect(interrupted.status == .failed)
    #expect(try Data(contentsOf: partial.appending(path: "other")) == replacement)
    #expect(try Data(contentsOf: partial.appending(path: maxName)) == data)
    try fm.removeItem(at: partial.appending(path: maxName))
    let remaining = try await core.retry(interrupted.id)
    #expect(remaining.destinations == [partial.appending(path: maxName).path])
    #expect(try fm.contentsOfDirectory(atPath: partial.path).count == 2)

    let pack = try await core.perform(.init(.archive, paths: [missingParent.path], destination: right.path, name: "files.zip"))
    let archive = try #require(pack.destinations.first)
    let archiveRoot = try core.archiveRoot(archive)
    let listing = try await core.listDirectory(deviceId: "local", path: archiveRoot, sort: SortSpec(), query: nil)
    let inner = try #require(listing.entries.first)
    #expect(inner.name == "new-parent" && inner.kind == .dir)
    let child = try await core.listDirectory(deviceId: "local", path: inner.path, sort: SortSpec(), query: nil)
    let nested = try #require(child.entries.first)
    #expect(try await core.parentPath(deviceId: "local", path: inner.path) == archiveRoot)
    #expect(try await core.parentPath(deviceId: "local", path: archiveRoot) == right.path)
    let cached = try await core.resolvePreviewFile(deviceId: "local", path: nested.path)
    #expect(cached.isTempCache)
    #expect(try Data(contentsOf: cached.localPath) == replacement)
    await core.releasePreviewFile(cached)
    #expect(!fm.fileExists(atPath: cached.localPath.path))
    await #expect(throws: CoreError.self) { try await core.perform(.init(.delete, paths: [nested.path])) }
    let promises = root.appending(path: "promises")
    try fm.createDirectory(at: promises, withIntermediateDirectories: false)
    let promised = promises.appending(path: "Finder 分配 2.txt")
    try await core.exportForFilePromise(deviceID: "local", path: nested.path, to: promised)
    #expect(try Data(contentsOf: promised) == replacement)
    try data.write(to: promised)
    await #expect(throws: CoreError.self) {
        try await core.exportForFilePromise(deviceID: "local", path: nested.path, to: promised)
    }
    #expect(try Data(contentsOf: promised) == data)
    let exportedFolder = promises.appending(path: "selected", directoryHint: .isDirectory)
    try await core.exportForFilePromise(deviceID: "local", path: inner.path, to: exportedFolder)
    #expect(try Data(contentsOf: exportedFolder.appending(path: "other")) == replacement)
    let bad = promises.appending(path: "rejected")
    for invalid in [archive, archiveRoot, archiveRoot + "../escape", archiveRoot + "missing"] {
        await #expect(throws: CoreError.self) {
            try await core.exportForFilePromise(deviceID: "local", path: invalid, to: bad)
        }
    }
    try core.setPaused(true)
    let queuedPromise = Task { try await core.exportForFilePromise(deviceID: "local", path: nested.path, to: bad) }
    for _ in 0..<150 {
        if await core.currentTasks().contains(where: { $0.status == .pending && $0.sourcePaths == [nested.path] }) { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    let originalArchive = URL(fileURLWithPath: archive)
    let savedArchive = root.appending(path: "saved.zip")
    try fm.moveItem(at: originalArchive, to: savedArchive)
    try fm.copyItem(at: savedArchive, to: originalArchive)
    try core.setPaused(false)
    await #expect(throws: CoreError.self) { try await queuedPromise.value }
    #expect(try fm.contentsOfDirectory(atPath: promises.path).sorted() == [promised.lastPathComponent, "selected"])
    print("FILEMAN_ZIP_EXPORT_PASS file folder collision malformed replaced")
    _ = try await core.perform(.init(.archive, paths: [archive], destination: left.path))
    #expect(try Data(contentsOf: left.appending(path: "files/new-parent/other")) == replacement)
    await #expect(throws: CoreError.self) { try await core.perform(.init(.archive, paths: [archive], destination: left.path)) }
    #expect(try Data(contentsOf: left.appending(path: "files/new-parent/other")) == replacement)
    try await exerciseDuplicates(core: core, root: root)
    try await exerciseSearch(core: core, root: root)
    try await exerciseInspection(core: core, root: root)
    try await exerciseComparison(core: core, root: root)
    try await exerciseStructured(root: root)
    try await exerciseImageQueue(core: core, root: root)
    if ProcessInfo.processInfo.environment["FILEMAN_TEST_7ZZ"] != nil {
        try await exerciseArchives(core: core, root: root)
    }
    if ProcessInfo.processInfo.environment["FILEMAN_TEST_DAV"] != nil {
        try await exerciseDevices(core: core, root: root)
        #expect(host.keys.withLock { $0.isEmpty })
    }
}

private func benchmarkLocalListing(core: LiveFilemanCore, folder: URL) async throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    for index in 0..<100_000 {
        let path = folder.path + "/File-\(index).txt"
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        close(fd)
    }
    for iteration in 1...3 {
        let start = ContinuousClock.now
        let result = try await core.listDirectory(deviceId: "local", path: folder.path, sort: SortSpec(), query: nil)
        let elapsed = ContinuousClock.now - start
        #expect(result.entries.count == 100_000)
        #expect(result.entries[9999].name == "File-9999.txt")
        #expect(result.entries.last?.path == folder.path + "/File-99999.txt")
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("FILEMAN_BENCH_LIST iteration=\(iteration) elapsed=\(elapsed) peakRSSMiB=\(usage.ru_maxrss / 1048576)")
    }
}

@Test func packedDirectoryRejectsInvalidRecords() throws {
    var empty = Data("FML1".utf8)
    empty.append(contentsOf: [UInt8](repeating: 0, count: 8))
    #expect(try PackedDirectory.decode(empty, directory: "/").entries.isEmpty)
    var data = empty
    data[4] = 1
    data[8] = 1
    data.append(contentsOf: [UInt8](repeating: 0, count: 32))
    data[38] = 3
    data.append(contentsOf: "a/b".utf8)
    #expect(throws: CoreError.self) { try PackedDirectory.decode(data, directory: "/") }
    data[45] = 98
    #expect(try PackedDirectory.decode(data, directory: "/").entries.first?.path == "/abb")
    for length in 0..<data.count {
        #expect(throws: CoreError.self) { try PackedDirectory.decode(data.prefix(length), directory: "/") }
    }
}
