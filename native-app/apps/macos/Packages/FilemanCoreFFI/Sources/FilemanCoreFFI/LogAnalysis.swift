import Foundation
@preconcurrency import FilemanRust

// These handles wrap immutable Rust objects. Only the per-task cancellation
// flag can be changed, atomically, without invalidating other views.
private final class LogRequest: @unchecked Sendable {
    let work = FilemanRust.LogWork()

    @concurrent static func run<T: Sendable>(_ body: @Sendable (FilemanRust.LogWork) throws -> T) async throws -> T {
        let request = LogRequest()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do { return try body(request.work) }
            catch { throw translated(error) }
        } onCancel: { request.work.cancel() }
    }
}

public struct LogColors: @unchecked Sendable {
    fileprivate let raw: FilemanRust.LogPalette

    public init(json: String) throws {
        do { raw = try FilemanRust.compileLogScheme(json: json) }
        catch { throw translated(error) }
    }
}

public struct LogLine: Sendable {
    public let number: Int
    public let text: String
    public let context: Bool
    public let clipped: Bool
    public let tint: String?
    public let spans: [(NSRange, String)]
}

public final class LogAnalysis: Sendable {
    private struct Snapshot: @unchecked Sendable {
        let raw: FilemanRust.LogResult
    }

    private let snapshot: Snapshot
    public let total: Int
    public let count: Int
    public let hits: Int

    private init(_ raw: FilemanRust.LogResult) {
        snapshot = Snapshot(raw: raw)
        total = Int(raw.total())
        count = Int(raw.count())
        hits = Int(raw.hits())
    }

    public static func deviceSnapshot(_ id: String, lines: UInt32 = 2_000) async throws -> LogAnalysis {
        do {
            let snapshot = try await FilemanRust.captureDeviceLog(deviceId: id, maxLines: lines)
            return LogAnalysis(snapshot)
        } catch { throw translated(error) }
    }

    public static func open(_ url: URL) async throws -> LogAnalysis {
        try await LogRequest.run { try LogAnalysis($0.openLog(path: url.path)) }
    }

    public func filter(_ query: String, levels: [String: [String]] = [:], invert: Bool = false,
                       context: Int = 0) async throws -> LogAnalysis {
        try await LogRequest.run {
            try LogAnalysis($0.filterLog(source: self.snapshot.raw, query: query, levels: levels,
                                         invert: invert, context: UInt32(clamping: context)))
        }
    }

    @concurrent public func page(_ start: Int, colors: LogColors? = nil, limit: Int = 64) async throws -> [LogLine] {
        guard !Task.isCancelled else { return [] }
        let rows: [FilemanRust.LogRow]
        do { rows = try snapshot.raw.page(start: UInt32(clamping: start), limit: UInt32(clamping: limit), palette: colors?.raw) }
        catch { throw translated(error) }
        return rows.map {
            LogLine(number: Int($0.number), text: $0.text, context: $0.context, clipped: $0.clipped, tint: $0.tint,
                    spans: $0.spans.map { (NSRange(location: Int($0.start), length: Int($0.end - $0.start)), $0.key) })
        }
    }

    public func jump(from row: Int, backwards: Bool, colors: LogColors? = nil) async throws -> Int? {
        try await LogRequest.run {
            try $0.jumpLog(source: self.snapshot.raw, palette: colors?.raw, start: Int32(clamping: row),
                           backwards: backwards).map(Int.init)
        }
    }

    /// An absent selection means all visible rows. Empty selections must
    /// never accidentally copy or export the whole document.
    @discardableResult
    public func output(_ selection: IndexSet? = nil, to url: URL? = nil) async throws -> String {
        try await LogRequest.run {
            if selection?.isEmpty == true { throw CoreError.io("Empty selection") }
            let ranges = selection?.rangeView.flatMap { [UInt32(clamping: $0.lowerBound), UInt32(clamping: $0.upperBound)] }
            return try $0.writeLog(source: self.snapshot.raw, ranges: ranges ?? [], path: url?.path)
        }
    }
}
