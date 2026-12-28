import CoreGraphics
import Foundation
import Testing
@testable import FilemanCoreFFI

func exerciseInspection(core: LiveFilemanCore, root: URL) async throws {
    let folder = root.appending(path: "空间")
    let sub = folder.appending(path: "sub/empty")
    let fm = FileManager.default
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    let file = folder.appending(path: "sub/test.bin")
    let data = Data((0..<524_319).map { UInt8(truncatingIfNeeded: $0) })
    try data.write(to: file)
    try Data([0,1,2]).write(to: folder.appending(path: ".hidden"))
    try fm.createSymbolicLink(at: folder.appending(path: "cycle"), withDestinationURL: folder)
    let source = ToolFile(path: folder.path)
    let task = try core.beginTool()
    await #expect(throws: CoreError.cancelled) {
        try await task.analyzeSpace(in: source) { _,_ in task.cancel() }
    }
    let result = try await core.beginTool().analyzeSpace(in: source)
    #expect(result.usage.files == 2 && result.usage.directories == 2 && result.skipped == 0)
    #expect(result.usage.bytes == data.count + 3)
    #expect(result.entries.map(\.name) == ["sub", ".hidden"])
    let tiles = result.tiles(in: CGSize(width: 700, height: 300))
    #expect(tiles.first?.entry.isDirectory == true && tiles.count == 2)
    #expect(try #require(tiles.first).share > 0.5)
    let bytes = ToolFile(path: file.path)
    let size = UInt64(data.count)
    let run = try core.beginTool()
    let a = try await run.readChunk(file: bytes, size: size, offset: 9, length: .max)
    #expect(a.offset == 9 && a.data == data[9..<262153])
    let b = try await run.readChunk(file: bytes, size: size, offset: size - 7, modified: a.modified)
    #expect(b.data == data.suffix(7))
    let empty = try await run.readChunk(file: bytes, size: size, offset: .max)
    #expect(empty.offset == size && empty.data.isEmpty)
    await #expect(throws: CoreError.self) { try await run.readChunk(file: bytes, size: size, offset: 0, modified: "stale") }
    run.cancel()
    await #expect(throws: CoreError.cancelled) { try await run.readChunk(file: bytes, size: size, offset: 0) }
    #expect(try Data(contentsOf: file) == data)
    print("FILEMAN_INSPECT_PASS totals hidden links cancel layout window EOF stale")
}
