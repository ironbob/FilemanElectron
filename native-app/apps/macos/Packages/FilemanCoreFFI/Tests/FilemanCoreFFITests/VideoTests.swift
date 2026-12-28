@testable import FilemanCoreFFI
import Foundation
import Testing

func exerciseVideo(core: LiveFilemanCore, folder: URL) async throws {
    let fm = FileManager.default
    let copies = folder.appending(path: "copies")
    try fm.createDirectory(at: copies, withIntermediateDirectories: false)
    let sample = try Data(contentsOf: folder.appending(path: "portrait.mov"))
    let sources = try (1...20).map { index in
        let url = folder.appending(path: "竖拍 \(index).MOV")
        try sample.write(to: url, options: .withoutOverwriting)
        return url.path
    }
    var options = VideoOptions()
    options.suffix = "-副本"
    options.resolution = .compact
    let batch = try await core.perform(.init(.videoConvert, paths: sources, destination: copies.path, video: options))
    #expect(batch.task.progress.items.map(\.sourcePath) == sources)
    #expect(batch.task.progress.items.allSatisfy { $0.status == "completed" })
    #expect(batch.destinations.count == 20)
    #expect(batch.task.progress.fraction == 1)
    for path in sources { #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == sample) }

    let wide = folder.appending(path: "wide.mov")
    for resolution in VideoOptions.Resolution.allCases {
        options.resolution = resolution
        options.suffix = "-" + resolution.rawValue
        options.quality = resolution == .keep ? .high : .small
        _ = try await core.perform(.init(.videoConvert, paths: [wide.path], destination: folder.path, video: options))
    }
    let corrupt = folder.appending(path: "corrupt.mov")
    try Data("invalid input".utf8).write(to: corrupt)
    let original = folder.appending(path: "portrait.mov")
    let taken = folder.appending(path: "portrait.mp4")
    try sample.write(to: taken)
    let partial = [corrupt.path, original.path]
    await #expect(throws: CoreError.self) {
        try await core.perform(.init(.videoConvert, paths: partial, destination: folder.path, video: .init()))
    }
    let tasks = await core.currentTasks()
    let failed = try #require(tasks.first { $0.sourcePaths == partial })
    #expect(failed.status == .failed)
    #expect(failed.progress.items.map(\.status) == ["failed", "completed"])
    #expect(failed.progress.items.first?.error != nil)
    #expect(failed.progress.items.last?.targetPath == folder.appending(path: "portrait-1.mp4").path)
    #expect(try Data(contentsOf: taken) == sample)
    let bad = folder.appending(path: "invalid.mts")
    try sample.write(to: bad)
    for path in [bad.path, folder.path] {
        await #expect(throws: CoreError.self) {
            try await core.perform(.init(.videoConvert, paths: [path], destination: folder.path, video: .init()))
        }
    }
    await #expect(throws: CoreError.self) {
        try await core.perform(.init(.videoConvert, paths: [original.path], destination: folder.path,
                                     conflict: .overwrite, video: .init()))
    }
    let paths = [taken.path, folder.appending(path: "long.mov").path, wide.path]
    let running = Task {
        try await core.perform(.init(.videoConvert, paths: paths, destination: folder.path, video: .init()))
    }
    var observations = [UInt8]()
    let limit = ContinuousClock.now + .seconds(12)
    while ContinuousClock.now < limit {
        if let job = await core.currentTasks().first(where: { $0.sourcePaths == paths }),
           job.status == .running, job.progress.currentFileIndex == 2,
           let pct = job.progress.currentPercent, pct > (observations.last ?? 0) {
            observations.append(pct)
            if observations.count >= 2 {
                core.cancelTask(job.id)
                break
            }
        }
        try await Task.sleep(for: .milliseconds(20))
    }
    if observations.count < 2 { running.cancel() }
    await #expect(throws: CoreError.cancelled) { try await running.value }
    #expect(observations.count >= 2)
    let after = await core.currentTasks()
    let cancelled = try #require(after.first { $0.sourcePaths == paths })
    #expect(cancelled.status == .cancelled)
    #expect(cancelled.progress.items.map(\.status) == ["completed", "cancelled"])
    let names = try fm.contentsOfDirectory(atPath: folder.path)
    #expect(names.contains("portrait-2.mp4"))
    #expect(!names.contains("long.mp4") && !names.contains("wide.mp4") && !names.contains("corrupt.mp4"))
    #expect(!names.contains { $0.hasPrefix(".fileman-video-") })
    #expect(try Data(contentsOf: taken) == sample)
    print("FILEMAN_VIDEO_CORE_PASS 20 corrupt collision source preserved progress \(observations) cancel cleanup")
}
