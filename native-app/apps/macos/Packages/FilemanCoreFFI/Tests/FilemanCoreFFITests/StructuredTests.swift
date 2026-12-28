import Foundation
import Testing
@testable import FilemanCoreFFI

func exerciseStructured(root: URL) async throws {
    let file = root.appending(path: "structured.json")
    let bytes = Data(#"{"rows":[{"k":1,"x":"a"},{"k":2}],"n":900719925474099312345}"#.utf8)
    try bytes.write(to: file)
    let locked = try await StructuredFile.open(file, json: true)
    #expect(locked.isJSON && !locked.canSave)
    await #expect(throws: CoreError.self) { try await locked.saveFormatting() }
    let input = try await StructuredFile.open(file, json: true, writableLocal: true)
    #expect(input.children(at: []).first?.key == "rows")
    #expect(input.children(at: ["rows"], offset: 1).first?.key == "1")
    #expect(try await input.query("$.rows[1].k") == "2")
    #expect(try await input.query("$.n") == "900719925474099312345")
    #expect(await input.interfaces()?.contains("x?: string;") == true)
    let expected = try await input.formatted()
    #expect(expected.contains("\n  \"rows\""))
    #expect(try Data(contentsOf: file) == bytes)
    try await input.saveFormatting()
    #expect(try Data(contentsOf: file) == Data(expected.utf8))
    let changed = try await StructuredFile.open(file, json: true, writableLocal: true)
    try Data("changed".utf8).write(to: file)
    await #expect(throws: CoreError.self) { try await changed.saveFormatting() }
    #expect(try Data(contentsOf: file) == Data("changed".utf8))
    let invalid = try await StructuredFile.open(file, json: true, writableLocal: true)
    #expect(!invalid.canSave && invalid.issue != nil)
    await #expect(throws: CoreError.self) { try await invalid.formatted() }
    try Data("item;value\nABC;10\nXYZ;2".utf8).write(to: file)
    let csv = try await StructuredFile.open(file, json: false)
    #expect(csv.headers == ["item","value"] && csv.delimiter == ";")
    #expect(csv.order(column: 1, descending: false) == [1,0])
    #expect(csv.order(column: 1, descending: true) == [0,1])
    print("FILEMAN_STRUCTURED_PASS csv tree query types numbers format save stale invalid")
}
