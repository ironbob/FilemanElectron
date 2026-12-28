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

    func find(_ pattern: Data, after cursor: UInt64?) async throws -> UInt64? {
        guard !pattern.isEmpty, pattern.count <= 4096, size >= pattern.count else { return nil }
        let run = try core.beginTool()
        let start = min(size, cursor.map { $0 + 1 } ?? 0)
        let overlap = UInt64(pattern.count - 1)
        var expected = version
        for region in [start..<size, 0..<min(size, start + overlap)] where !region.isEmpty {
            var base = region.lowerBound
            while base < region.upperBound {
                try Task.checkCancellation()
                let count = min(Self.capacity, region.upperBound - base)
                if count <= overlap { break }
                let chunk = try await run.readChunk(file: file, size: size, offset: base,
                                                    length: UInt32(count), modified: expected)
                guard chunk.offset == base, chunk.data.count == count else { throw CoreError.io("Incomplete byte window") }
                expected = chunk.modified
                if let range = chunk.data.range(of: pattern) { return base + UInt64(range.lowerBound) }
                base += count - overlap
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
