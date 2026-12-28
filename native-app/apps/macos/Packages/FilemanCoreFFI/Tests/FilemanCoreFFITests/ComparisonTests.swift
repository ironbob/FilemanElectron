import Foundation
import Testing
@testable import FilemanCoreFFI

@Test func comparisonText() throws {
    #expect(try TextComparison.decode(Data([255,254,65,0,13,0,10,0])) == "A\n")
    #expect(throws: CoreError.self) { try TextComparison.decode(Data([0xff,1])) }
    #expect(try TextComparison.decode(Data([0xd6,0xd0,0xce,0xc4]), as: .gb18030) == "中文")
    #expect(try TextComparison.decode(Data([0xa4,0xa4,0xa4,0xe5]), as: .big5) == "中文")
    #expect(try TextComparison.decode(Data([0x41,0]), as: .utf16LE) == "A")
    let folded = try TextComparison(left: "Straße\nX", right: "STRASSE\nx", trim: false, ignoreCase: true)
    #expect(folded.blocks.isEmpty && folded.left.first == "Straße")
    let diff = try TextComparison(left: "a\n😉1\nz", right: "a\n😉2\nz\n", trim: false)
    #expect(diff.blocks.count == 2 && diff.blocks.first?.highlights[0]?.first?.0 == NSRange(location: 2, length: 1))
    #expect(diff.blocks.last?.right == 3..<4)
    #expect(try TextComparison(left: "x", right: "x ", trim: true).blocks.isEmpty)
}

func exerciseComparison(core: LiveFilemanCore, root: URL) async throws {
    let left = root.appending(path: "before")
    let right = root.appending(path: "after")
    let fm = FileManager.default
    for dir in [left,right] {
        try fm.createDirectory(at: dir.appending(path: "nested"), withIntermediateDirectories: true)
        try Data("same".utf8).write(to: dir.appending(path: "a"))
    }
    let a = left.appending(path: "a"), b = right.appending(path: "a")
    try Data("else".utf8).write(to: b)
    for url in [a,b] { try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1234567890)], ofItemAtPath: url.path) }
    try fm.createSymbolicLink(at: left.appending(path: "link"), withDestinationURL: left)
    let run = try core.beginTool()
    let rows = try await run.compareLevel(left: .init(path: left.path), right: .init(path: right.path), caseSensitive: true)
    #expect(rows.count == 3 && rows.first?.status == .unscanned)
    let pair = try #require(rows.first { $0.left?.name == "a" })
    #expect(pair.status == .unverified)
    let one = try #require(pair.left), two = try #require(pair.right)
    #expect(try await !run.verifyPair(one,two))
    #expect(try await core.comparisonData(one, limit: 4) == Data("same".utf8))
    await #expect(throws: CoreError.self) { try await core.comparisonData(one, limit: 3) }
    let cancelled = try core.beginTool()
    await #expect(throws: CoreError.cancelled) { try await cancelled.verifyPair(one,two) { _ in cancelled.cancel() } }
    try Data("changed".utf8).write(to: b)
    await #expect(throws: CoreError.self) { try await run.verifyPair(one,two) }
    for url in [left.appending(path: "link"), right.appending(path: "missing")] {
        await #expect(throws: CoreError.self) {
            try await run.compareLevel(left: nil, right: .init(path: url.path), caseSensitive: true)
        }
    }
    let overwrite = FileRequest(.copy, paths:[a.path], destination:right.path, conflict:.overwrite)
    try core.setPaused(true)
    defer { try? core.setPaused(false) }
    let pending = Task { try await core.perform(overwrite) }
    let limit = ContinuousClock.now + .seconds(5)
    while !core.hasActiveTasks && ContinuousClock.now < limit { try await Task.sleep(for:.milliseconds(10)) }
    try #require(core.hasActiveTasks)
    let later = Data("new arrival".utf8)
    try later.write(to:b, options:.atomic)
    try core.setPaused(false)
    await #expect(throws: CoreError.self) { try await pending.value }
    #expect(try Data(contentsOf:b) == later)
    _ = try await core.perform(overwrite)
    #expect(try Data(contentsOf:b) == Data(contentsOf:a))
    print("FILEMAN_COMPARE_PASS lazy missing symlink changed cancelled same-size-different queued-overwrite")
}
