import AppKit
import FilemanCoreFFI

// The cache is private to one preview. A new visible region supersedes an
// obsolete prefetch instead of starting concurrent full remote downloads.
@MainActor
final class HexWindowStore {
    static let capacity = UInt64(ByteWindow.capacity)
    static let types: Set<String> = ["bin","iso","dylib","so","exe","dat","o","a","class","wasm"]

    static func accepts(_ entry: FileEntry) -> Bool {
        entry.kind == .file && types.contains((entry.fileExtension ?? (entry.path as NSString).pathExtension).lowercased())
    }

    private let core: LiveFilemanCore
    let file: ToolFile
    private(set) var size: UInt64
    private let session = UUID()
    private var worker: Task<Void, Never>?
    private var active: UInt64?
    private var pending: [UInt64] = []
    private var pages: [UInt64: Data] = [:]
    private var version: String?
    private var closed = false
    private(set) var recency: [UInt64] = []
    private(set) var message: String?
    var didChange: (() -> Void)?

    init(core: LiveFilemanCore, file: ToolFile, size: UInt64) {
        self.core = core
        self.file = file
        self.size = size
    }

    func close() {
        closed = true
        didChange = nil
        reset()
    }

    func reset() {
        worker?.cancel()
        worker = nil
        active = nil
        pending.removeAll()
        pages.removeAll()
        recency.removeAll()
        message = nil
        version = nil
    }

    func byte(at offset: UInt64) -> UInt8? {
        guard offset < size else { return nil }
        let index = offset % Self.capacity
        return pages[offset - index]?[Int(index)]
    }

    func resize(_ length: UInt64) {
        reset()
        size = length
    }

    func readSelection(_ range: Range<UInt64>) async throws -> Data {
        let run = try core.beginTool()
        var data = Data()
        var start = range.lowerBound
        var expected = version
        while start < range.upperBound {
            try Task.checkCancellation()
            let length = min(range.upperBound - start, Self.capacity)
            let chunk = try await run.readChunk(file: file, size: size, offset: start,
                                                length: UInt32(length), modified: expected)
            guard chunk.offset == start, chunk.data.count == length, !closed else {
                throw CoreError.io("Incomplete byte window")
            }
            expected = chunk.modified
            data.append(chunk.data)
            start += length
        }
        return data
    }

    func find(_ pattern: Data, after cursor: UInt64?) async throws -> UInt64? {
        try await find(BytePattern(pattern), after: cursor, backwards: false)
    }

    func find(_ pattern: BytePattern, after cursor: UInt64?, backwards: Bool) async throws -> UInt64? {
        guard pattern.count > 0, pattern.count <= 4096, size >= pattern.count else { return nil }
        let run = try core.beginTool()
        let overlap = UInt64(pattern.count - 1)
        // Split candidate start positions, then extend each read by the tail of the pattern.
        let end = size - overlap
        let start = backwards ? min(end, cursor ?? end) : min(end, cursor.map { $0 + 1 } ?? 0)
        let regions = backwards ? [0..<start, start..<end] : [start..<end, 0..<start]
        var expected = version
        for region in regions {
            var low = region.lowerBound, high = region.upperBound
            while low < high {
                try Task.checkCancellation()
                let positions = min(Self.capacity - overlap, high - low)
                let base = backwards ? high - positions : low
                let count = positions + overlap
                let chunk = try await run.readChunk(file: file, size: size, offset: base,
                                                    length: UInt32(count), modified: expected)
                guard chunk.offset == base, chunk.data.count == count else { throw CoreError.io("Incomplete byte window") }
                expected = chunk.modified
                if let range = pattern.range(in: chunk.data, backwards: backwards) { return base + UInt64(range.lowerBound) }
                if backwards { high = base } else { low += positions }
            }
        }
        return nil
    }

    private func touch(_ base: UInt64) {
        recency.removeAll { $0 == base }
        recency.append(base)
        if recency.count > 4 { pages.removeValue(forKey: recency.removeFirst()) }
    }

    func display(_ range: Range<UInt64>) {
        guard !closed, message == nil, !range.isEmpty, range.lowerBound < size else { return }
        let capacity = Self.capacity
        let first = range.lowerBound / capacity * capacity
        let end = min(range.upperBound, size)
        let last = (end - 1) / capacity * capacity
        var wanted = [first]
        if first != last { wanted.append(last) }
        // Read ahead within 64 lines of a boundary, in either direction.
        if size - last > capacity, end - last >= capacity - 1024 { wanted.append(last + capacity) }
        if first > 0, range.lowerBound - first < 1024 { wanted.append(first - capacity) }
        for base in wanted where pages[base] != nil { touch(base) }
        pending = wanted.filter { pages[$0] == nil }
        if let active, pending.first != active {
            worker?.cancel()
            worker = nil
            self.active = nil
        }
        pump()
    }

    private func pump() {
        guard !closed, active == nil, !pending.isEmpty else { return }
        let base = pending.removeFirst()
        active = base
        do {
            let run = try core.beginTool(session: session)
            worker = Task { [weak self, file, size, version] in
                do {
                    let value = try await run.readChunk(file: file, size: size, offset: base, modified: version)
                    guard let self, !Task.isCancelled, active == base else { return }
                    guard value.offset == base, value.data.count == min(size - base, Self.capacity) else {
                        throw CoreError.io("Incomplete byte window")
                    }
                    self.version = value.modified
                    pages[base] = value.data
                    touch(base)
                    active = nil
                    worker = nil
                    didChange?()
                    pump()
                } catch {
                    guard let self, !Task.isCancelled, active == base else { return }
                    failed(error)
                }
            }
        } catch { failed(error) }
    }

    private func failed(_ error: Error) {
        reset()
        message = inspectionError(error)
        didChange?()
    }
}

/// A mask bit is clear only for a wildcard nibble. Text searches always match exact UTF-8 bytes.
struct BytePattern: Sendable {
    let bytes: Data
    private let mask: [UInt8]
    var count: Int { bytes.count }

    init(_ data: Data) {
        bytes = data
        mask = []
    }

    init?(_ input: String) {
        if input.count >= 2 && input.first == "\"" && input.last == "\"" {
            let text = Data(input.dropFirst().dropLast().utf8)
            guard !text.isEmpty else { return nil }
            self.init(text)
            return
        }
        let digits = input.filter { !$0.isWhitespace }
        guard !digits.isEmpty, digits.count.isMultiple(of: 2), digits.count <= 131072 else { return nil }
        var data = Data(), masks = [UInt8]()
        var byte: UInt8 = 0, bits: UInt8 = 0
        for (i, char) in digits.enumerated() {
            byte <<= 4
            bits <<= 4
            if char != "?" {
                guard let nibble = char.hexDigitValue else { return nil }
                byte |= UInt8(nibble)
                bits |= 15
            }
            if i % 2 == 1 { data.append(byte); masks.append(bits) }
        }
        self.init(data, masks: masks.contains(where: { $0 != 255 }) ? masks : [])
    }

    private init(_ data: Data, masks: [UInt8]) {
        bytes = data
        mask = masks
    }

    func range(in data: Data, from start: Int = 0, backwards: Bool = false) -> Range<Int>? {
        guard count > 0, start >= data.startIndex, data.endIndex - start >= count else { return nil }
        if mask.isEmpty {
            return data.range(of: bytes, options: backwards ? .backwards : [], in: start..<data.endIndex)
        }
        let end = data.endIndex - count
        var offset = backwards ? end : start
        while offset >= start && offset <= end {
            if mask.indices.allSatisfy({ data[offset + $0] & mask[$0] == bytes[$0] }) {
                return offset..<(offset + count)
            }
            offset += backwards ? -1 : 1
        }
        return nil
    }
}
