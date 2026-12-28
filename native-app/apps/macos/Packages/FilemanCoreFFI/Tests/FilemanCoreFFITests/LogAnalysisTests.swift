import Foundation
import Testing
@testable import FilemanCoreFFI

@Test func readOnlyLogAnalysis() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: dir) }
    let file = dir.appending(path: "text.log")
    let original = Data("\u{feff}start\r\n😀 WARN\r\nok\r\nERROR\r\nBIZFLOW\n".utf8)
    try original.write(to: file)
    let doc = try await LogAnalysis.open(file)
    let result = try await doc.filter("level(warn,error)", context: 1)
    #expect(doc.total == 6 && result.hits == 2 && result.count == 5)
    let colors = try LogColors(json: #"{"type":"fileman-color-scheme","version":1,"name":"test","rules":[{"matchType":"word","value":"WARN","scope":"fragment","colorKey":"red"}]}"#)
    let page = try await result.page(0, colors: colors)
    #expect(page.map(\.context) == [true,false,true,false,true])
    #expect(page[1].spans.first?.0 == NSRange(location: 3, length: 4))
    #expect(try await doc.jump(from: 1, backwards: false, colors: colors) == 1)
    #expect(try await result.jump(from: 1, backwards: true) == 3)
    #expect(try await result.jump(from: 3, backwards: false) == 1)
    #expect(try await doc.filter("level(biz)", levels: ["biz": ["bizflow"]]).hits == 1)
    #expect(try await result.filter("level(error,warn)", invert: true).hits == 4)
    #expect(try await result.filter("").count == 6)
    await #expect(throws: CoreError.self) { try await result.filter("co(") }
    await #expect(throws: CoreError.self) { try await result.output([]) }
    #expect(try await result.output([0,1,3]) == "1\tstart\n2\t😀 WARN\n4\tERROR\n")
    let export = dir.appending(path: "out.txt")
    try await result.output(to: export)
    #expect(try await Data(contentsOf: export) == Data(result.output().utf8))
    let sym = dir.appending(path: "link"), hard = dir.appending(path: "hard")
    try fm.createSymbolicLink(at: sym, withDestinationURL: file)
    try fm.linkItem(at: file, to: hard)
    for target in [file, sym, hard, export] {
        await #expect(throws: CoreError.self) { try await result.output(to: target) }
    }
    await #expect(throws: CoreError.self) { try await LogAnalysis.open(sym) }
    #expect(try Data(contentsOf: file) == original)
    #expect(try fm.contentsOfDirectory(atPath: dir.path).count == 4)
    let long = String(repeating: "你", count: 6000)
    try Data(long.utf8).write(to: file)
    let large = try await LogAnalysis.open(file)
    #expect(try await large.page(0).first?.clipped == true)
    #expect(try await large.output() == "1\t" + long + "\n")
    try Data([0xff,0xfe,65,0,10,0]).write(to: file)
    #expect(try await LogAnalysis.open(file).output() == "1\tA\n2\t\n")
    try Data([0,1]).write(to: file)
    await #expect(throws: CoreError.self) { try await LogAnalysis.open(file) }
    print("FILEMAN_LOG_PASS context colors selection exclusive utf16 clipped")
}
