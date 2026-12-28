@testable import FilemanCoreFFI
import Foundation
import Testing

func exerciseImageQueue(core: LiveFilemanCore, root: URL) async throws {
    let fm = FileManager.default
    let folder = root.appending(path: "Images", directoryHint: .isDirectory)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    let input = folder.appending(path: "照片.png")
    let original = MockFilemanCore.greenPhoto
    try original.write(to: input)
    let inputs = [input.path]
    @Sendable func run(_ name: String?, replace: Bool = false, ext: String = "png") async throws -> FileResult {
        try await core.convertImages(paths: inputs, directory: folder.path, format: ext, suffix: "_edited",
                                     name: name, replace: replace) { _, _ in original }
    }
    let first = try await run(nil)
    #expect(first.destinations == [folder.appending(path: "照片_edited.png").path])
    #expect(first.task.progress.items.first?.status == "completed")
    #expect(try await run(nil).destinations == [folder.appending(path: "照片_edited-1.png").path])
    #expect(try await run("中文").destinations == [folder.appending(path: "中文.png").path])
    #expect(try await run("中文").destinations == [folder.appending(path: "中文-1.png").path])
    for name in [".", "..", "../outside", "x\\y", "a:b", " ", ""] {
        await #expect(throws: CoreError.self) { try await run(name) }
    }
    await #expect(throws: CoreError.self) { try await run(nil, replace: true, ext: "jpg") }
    let alias = folder.appending(path: "link.png")
    try fm.createSymbolicLink(at: alias, withDestinationURL: input)
    await #expect(throws: CoreError.self) {
        try await core.convertImages(paths: [alias.path], directory: folder.path, format: "png",
                                     suffix: "_edited", name: nil, replace: true) { _, _ in original }
    }
    try fm.removeItem(at: alias)
    try fm.linkItem(at: input, to: alias)
    await #expect(throws: CoreError.self) { try await run(nil, replace: true) }
    try fm.removeItem(at: alias)
    let replaced = Data("replacement".utf8)
    await #expect(throws: CoreError.self) {
        try await core.convertImages(paths: inputs, directory: folder.path, format: "png", suffix: "",
                                     name: nil, replace: true) { url, _ in
            try replaced.write(to: url, options: .atomic)
            return original
        }
    }
    #expect(try Data(contentsOf: input) == replaced)
    _ = try await run(nil, replace: true)
    #expect(try Data(contentsOf: input) == original)
    let items = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    let backup = try #require(items.first { $0.pathExtension == "bak" })
    #expect(try Data(contentsOf: backup) == replaced)
    let next = folder.appending(path: "next.png")
    try original.write(to: next)
    await #expect(throws: CoreError.self) {
        try await core.convertImages(paths: [input.path, next.path], directory: folder.path, format: "keep",
                                     suffix: "_mixed", name: nil, replace: false) { url, _ in
            if url.path == input.path { throw CocoaError(.fileReadCorruptFile) }
            return original
        }
    }
    #expect(try Data(contentsOf: folder.appending(path: "next_mixed.png")) == original)
    #expect(!fm.fileExists(atPath: folder.appending(path: "照片_mixed.png").path))
    try core.setPaused(true)
    let paused = Task { try await run("cancelled") }
    var stream = core.taskUpdates().makeAsyncIterator()
    while let batch = await stream.next() {
        if let task = batch.first(where: { $0.opType == .imageConvert && $0.status == .pending }) {
            core.cancelTask(task.id)
            break
        }
    }
    try core.setPaused(false)
    await #expect(throws: CoreError.cancelled) { try await paused.value }
    #expect(!fm.fileExists(atPath: folder.appending(path: "cancelled.png").path))
    let (entered, continuation) = AsyncStream<Void>.makeStream()
    let resume = DispatchSemaphore(value: 0)
    let running = Task {
        try await core.convertImages(paths: [input.path, next.path], directory: folder.path, format: "png",
                                     suffix: "_stopped", name: nil, replace: false) { _, _ in
            continuation.yield(())
            _ = resume.wait(timeout: .now() + 4)
            return original
        }
    }
    var notifications = entered.makeAsyncIterator()
    _ = await notifications.next()
    running.cancel()
    resume.signal()
    await #expect(throws: CoreError.cancelled) { try await running.value }
    #expect(try !fm.contentsOfDirectory(atPath: folder.path).contains { $0.hasSuffix("_stopped.png") })
    #expect(try !fm.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix(".fileman-image-") })
    print("FILEMAN_IMAGE_QUEUE_PASS name conflict unsafe stale backup partial pause cancel running-cancel cleanup")
}
