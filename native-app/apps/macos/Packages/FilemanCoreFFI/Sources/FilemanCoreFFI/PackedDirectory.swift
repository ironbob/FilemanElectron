import Foundation

/// Immutable snapshot. A local listing retains the compact buffer, while remote
/// and mock listings can use their existing array without another conversion.
public struct DirectoryRows: RandomAccessCollection, Sendable, Equatable, ExpressibleByArrayLiteral {
    private enum Storage: Sendable {
        case array([FileEntry])
        case packed(PackedDirectory)
    }
    private let storage: Storage
    public var startIndex: Int { 0 }
    public var endIndex: Int {
        switch storage {
        case .array(let entries): entries.count
        case .packed(let directory): directory.offsets.count
        }
    }

    public init(_ entries: [FileEntry]) { storage = .array(entries) }
    public init(arrayLiteral elements: FileEntry...) { self.init(elements) }
    fileprivate init(_ packed: PackedDirectory) { storage = .packed(packed) }

    public subscript(index: Int) -> FileEntry {
        switch storage {
        case .array(let entries): entries[index]
        case .packed(let directory): directory[index]
        }
    }

    public func path(at index: Int) -> String {
        switch storage {
        case .array(let entries): entries[index].path
        case .packed(let directory): directory.path(at: index)
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs.storage, rhs.storage) {
        case (.array(let a), .array(let b)): a == b
        case (.packed(let a), .packed(let b)): a.prefix == b.prefix && a.data == b.data
        default: lhs.elementsEqual(rhs)
        }
    }

    /// Restore only selected rows on a file system refresh. Avoid expanding
    /// paths, dates, modes and tags for the rest of a large directory.
    public func indexes(matching paths: Set<String>) -> IndexSet {
        guard !paths.isEmpty else { return [] }
        switch storage {
        case .array(let entries):
            return IndexSet(entries.indices.filter { paths.contains(entries[$0].path) })
        case .packed(let directory):
            return directory.indexes(matching: paths)
        }
    }
}

/// FML1, see docs/02-ffi-contract.md. Validate every record once, then keep
/// byte offsets instead of pointers so that Data controls the buffer lifetime.
struct PackedDirectory: Sendable {
    private static let tags: [FileColorTag] = [.red, .orange, .yellow, .green, .blue, .purple, .gray, .teal]
    private static let kinds: [FileKind] = [.file, .dir, .symlink]
    let prefix: String
    let data: Data
    let offsets: [UInt32]

    private init(prefix: String, data: Data, offsets: [UInt32]) {
        self.prefix = prefix
        self.data = data
        self.offsets = offsets
    }

    static func decode(_ data: Data, directory: String) throws -> DirectoryListing {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let invalid = CoreError.protocolError("Invalid Fileman directory record")
            guard bytes.count >= 12, bytes.count <= UInt32.max,
                  bytes.prefix(4).elementsEqual("FML1".utf8) else { throw invalid }
            let total = Int(bytes.little(4, UInt32.self))
            let count = Int(bytes.little(8, UInt32.self))
            guard count <= total, count <= (bytes.count - 12) / 33 else { throw invalid }
            var offsets = [UInt32]()
            offsets.reserveCapacity(count)
            var position = 12
            for _ in 0..<count {
                guard bytes.count - position >= 32, bytes[position + 30] < kinds.count else { throw invalid }
                let nameLength = Int(bytes.little(position + 26, UInt16.self))
                let targetLength = Int(bytes.little(position + 28, UInt16.self))
                let nameStart = position + 32
                let nameEnd = nameStart + nameLength
                let targetEnd = nameEnd + targetLength
                let end = targetEnd + Int(bytes[position + 31])
                guard nameLength > 0, end <= bytes.count else { throw invalid }
                if bytes[nameStart] == 46 && (nameLength == 1 || (nameLength == 2 && bytes[nameStart + 1] == 46)) {
                    throw invalid
                }
                var ascii = true
                for i in nameStart..<nameEnd {
                    let byte = bytes[i]
                    guard byte != 47 && byte != 0 else { throw invalid }
                    if byte > 127 { ascii = false }
                }
                if !ascii && String(validating: bytes[nameStart..<nameEnd], as: UTF8.self) == nil { throw invalid }
                if targetLength > 0 {
                    let raw = bytes[nameEnd..<targetEnd]
                    guard !raw.contains(0), String(validating: raw, as: UTF8.self) != nil else { throw invalid }
                }
                for i in targetEnd..<end where bytes[i] >= tags.count { throw invalid }
                offsets.append(UInt32(position))
                position = end
            }
            guard position == bytes.count else { throw invalid }
            let prefix = directory.hasSuffix("/") ? directory : directory + "/"
            let packed = Self(prefix: prefix, data: data, offsets: offsets)
            return DirectoryListing(directoryPath: directory, rows: DirectoryRows(packed), totalCount: total)
        }
    }

    subscript(index: Int) -> FileEntry {
        let pos = Int(offsets[index])
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let start = pos + 32
            let nameEnd = start + Int(bytes.little(pos + 26, UInt16.self))
            let targetEnd = nameEnd + Int(bytes.little(pos + 28, UInt16.self))
            let end = targetEnd + Int(bytes[pos + 31])
            let name = String(decoding: bytes[start..<nameEnd], as: UTF8.self)
            let target = targetEnd > nameEnd ? String(decoding: bytes[nameEnd..<targetEnd], as: UTF8.self) : nil
            return FileEntry(name: name, path: prefix + name, kind: Self.kinds[Int(bytes[pos + 30])],
                             size: bytes.little(pos, UInt64.self),
                             modifiedTime: Date(timeIntervalSince1970: Double(bytes.little(pos + 8, Int64.self))),
                             createdTime: Date(timeIntervalSince1970: Double(bytes.little(pos + 16, Int64.self))),
                             mode: UInt32(bytes.little(pos + 24, UInt16.self)), symlinkTarget: target,
                             colorTags: bytes[targetEnd..<end].map { Self.tags[Int($0)] })
        }
    }

    func path(at index: Int) -> String {
        let start = Int(offsets[index]) + 32
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let end = start + Int(bytes.little(start - 6, UInt16.self))
            return prefix + String(decoding: bytes[start..<end], as: UTF8.self)
        }
    }

    func indexes(matching paths: Set<String>) -> IndexSet {
        let prefixLength = prefix.count
        var names = Set(paths.compactMap { path -> String? in
            guard path.hasPrefix(prefix) else { return nil }
            return String(path.dropFirst(prefixLength))
        })
        guard !names.isEmpty else { return [] }
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var found = IndexSet()
            for (index, offset) in offsets.enumerated() {
                let start = Int(offset) + 32
                let end = start + Int(bytes.little(Int(offset) + 26, UInt16.self))
                let name = String(decoding: bytes[start..<end], as: UTF8.self)
                if names.remove(name) != nil {
                    found.insert(index)
                    if names.isEmpty { break }
                }
            }
            return found
        }
    }
}

private extension UnsafeRawBufferPointer {
    func little<T: FixedWidthInteger>(_ offset: Int, _ type: T.Type) -> T {
        T(littleEndian: loadUnaligned(fromByteOffset: offset, as: type))
    }
}
