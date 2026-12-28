import Foundation
@preconcurrency import FilemanRust

public struct ContentQuery: Sendable {
    public var pattern: String
    public var isRegex = false
    public var caseSensitive = false
    public var include = ""
    public var exclude = ""
    public var limit: UInt32?

    public init(pattern: String = "") { self.pattern = pattern }
}

public struct ContentHit: Sendable, Equatable {
    public let path: String
    public let line: Int
    public let column: Int
    public let length: Int
    public let text: String
    public let highlight: NSRange
}

public struct ContentReport: Sendable {
    public let matches: UInt64
    public let truncated: Bool
    public let binary: UInt64
    public let oversized: UInt64
    public let skipped: UInt64
    public let examples: [String]
    public let usedRipgrep: Bool
}

public enum SearchUpdate: Sendable {
    case batch([ContentHit])
    case finished(ContentReport)
}

private final class SearchObserver: FilemanRust.ContentObserver, Sendable {
    let stream: AsyncThrowingStream<SearchUpdate, Error>.Continuation
    init(_ stream: AsyncThrowingStream<SearchUpdate, Error>.Continuation) { self.stream = stream }

    func onMatches(hits: [FilemanRust.ContentHit]) {
        stream.yield(.batch(hits.map {
            ContentHit(path: $0.path, line: Int(clamping: $0.line), column: Int(clamping: $0.column),
                       length: Int(clamping: $0.length), text: $0.text,
                       highlight: NSRange(location: Int($0.highlightStart), length: Int($0.highlightLength)))
        }))
    }
}

extension FileTool {
    // A single FIFO delivers every batch before completion, including a short final batch.
    public func search(in root: ToolFile, query: ContentQuery) -> AsyncThrowingStream<SearchUpdate, Error> {
        AsyncThrowingStream { continuation in
            let producer = Task { [self] in
                do {
                    let report = try await run.searchContent(
                        root: .init(deviceId: root.deviceID, path: root.path),
                        query: .init(pattern: query.pattern, isRegex: query.isRegex, caseSensitive: query.caseSensitive,
                                     include: query.include, exclude: query.exclude, limit: query.limit),
                        observer: SearchObserver(continuation))
                    continuation.yield(.finished(.init(matches: report.matches, truncated: report.truncated,
                        binary: report.binary, oversized: report.oversized, skipped: report.skipped,
                        examples: report.examples, usedRipgrep: report.usedRipgrep)))
                    continuation.finish()
                } catch { continuation.finish(throwing: translated(error)) }
            }
            continuation.onTermination = { [self] reason in
                if case .cancelled = reason {
                    cancel()
                    producer.cancel()
                }
            }
        }
    }
}
