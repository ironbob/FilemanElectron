@testable import FilemanCoreFFI
import Foundation
import Testing

private func record(_ name: String, _ kind: UInt8, target: String = "", tags: [UInt8] = []) -> Data {
    var bytes = Data()
    func put<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }
    put(UInt64(1234))
    put(Int64(-123))
    put(Int64(321))
    put(UInt16(0o755))
    put(UInt16(name.utf8.count))
    put(UInt16(target.utf8.count))
    put(kind)
    put(UInt8(tags.count))
    bytes.append(contentsOf: name.utf8)
    bytes.append(contentsOf: target.utf8)
    bytes.append(contentsOf: tags)
    return bytes
}

private func packed(_ records: Data...) -> Data {
    var data = Data("FML1".utf8)
    for _ in 0..<2 {
        withUnsafeBytes(of: UInt32(records.count).littleEndian) { data.append(contentsOf: $0) }
    }
    for item in records { data.append(item) }
    return data
}

@Test func indexedDirectoryPreservesMetadataAndIdentity() throws {
    let data = packed(record("a.TXT", 0, tags: [0, 2, 6, 7]), record("23 🏔️", 1),
                      record("别名", 2, target: "../资料"), record(".hidden", 0))
    let listing = try PackedDirectory.decode(data, directory: "/本地")
    let rows = listing.entries
    #expect(listing.totalCount == 4)
    #expect(rows.last?.fileExtension == nil)
    #expect(rows[2].symlinkTarget == "../资料")
    #expect(rows[2].kind == .symlink)
    #expect(rows[1].isDirectory)
    #expect(rows[1].path == "/本地/23 🏔️")
    let first = rows[0]
    #expect(first.fileExtension == "txt")
    #expect(first.size == 1234)
    #expect(first.mode == 0o755)
    #expect(first.modifiedTime.timeIntervalSince1970 == -123)
    #expect(first.createdTime?.timeIntervalSince1970 == 321)
    #expect(first.colorTags == [.red, .yellow, .gray, .teal])
    #expect(rows == DirectoryRows(Array(rows)))
    #expect(rows == (try PackedDirectory.decode(data, directory: "/本地/")).entries)
    #expect(rows != (try PackedDirectory.decode(data, directory: "/其他")).entries)
    let selected: Set<String> = ["/本地/别名", "/本地/.hidden", "/其他/a.TXT", "/本地/a.TXT/b"]
    #expect(rows.indexes(matching: selected) == IndexSet([2, 3]))
    #expect(DirectoryRows(Array(rows)).indexes(matching: selected) == IndexSet([2, 3]))
}

@Test func indexedDirectoryRejectsBadLateRecords() {
    var badName = record("x", 0)
    badName[32] = 0xff
    var badLink = record("sym", 2, target: "abc")
    badLink[badLink.count - 1] = 0xff
    for invalid in [record("x", 8), record("x", 0, tags: [8]), record(".", 1), record("..", 1),
                    record("a\0b", 1), record("sym", 2, target: "a\0b"), badName, badLink] {
        #expect(throws: CoreError.self) {
            try PackedDirectory.decode(packed(record("first", 0), invalid), directory: "/")
        }
    }
}
