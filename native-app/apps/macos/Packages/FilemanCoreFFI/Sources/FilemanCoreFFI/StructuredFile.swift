import Foundation
@preconcurrency import FilemanRust

public struct JSONChild: Sendable {
    public let key: String
    public let summary: String
    public let children: Int
}

/// Rust owns an immutable parse tree. Only the visible 200-child page
/// crosses the bridge, and CSV ordering passes row indices back to the UI.
public final class StructuredFile: @unchecked Sendable {
    private let raw: FilemanRust.StructuredPreview
    private let url: URL
    private let originalID: UInt64?
    public let isJSON: Bool
    public let issue: String?
    public let partial: Bool
    public let childCount: Int
    public let headers: [String]
    public let rows: [[String]]
    public let delimiter: String
    public let total: UInt64
    public let clipped: Bool
    public var canSave: Bool { originalID != nil && isJSON && !partial }

    private init(raw: FilemanRust.StructuredPreview, url: URL, originalID: UInt64?) {
        self.raw = raw
        self.url = url
        self.originalID = originalID
        let info = raw.info()
        isJSON = info.isJson
        issue = info.invalid
        partial = info.partial
        childCount = Int(info.children)
        headers = info.headers
        rows = info.rows
        delimiter = info.delimiter
        total = info.total
        clipped = info.clipped
    }

    private static func identity(_ url: URL) -> UInt64? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.referenceCount] as? NSNumber)?.intValue == 1,
              fm.isWritableFile(atPath: url.path) else { return nil }
        return (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    @concurrent public static func open(_ url: URL, json: Bool, writableLocal: Bool = false) async throws -> StructuredFile {
        let originalID = writableLocal && json ? identity(url) : nil
        do {
            let raw = try await FilemanRust.loadStructuredPreview(path: url.path, isJson: json)
            return StructuredFile(raw: raw, url: url, originalID: originalID)
        } catch { throw translated(error) }
    }

    public func children(at keys: [String], offset: Int = 0) -> [JSONChild] {
        raw.jsonChildren(keys: keys, offset: UInt64(max(0, offset))).map {
            .init(key: $0.key, summary: $0.summary, children: Int($0.children))
        }
    }

    public func order(column: Int, descending: Bool) -> [Int] {
        raw.csvOrder(column: UInt32(clamping: column), descending: descending).map(Int.init)
    }

    @concurrent public func source() async -> String { raw.source() }
    @concurrent public func interfaces() async -> String? { raw.typeScript() }
    @concurrent public func query(_ path: String) async throws -> String {
        do { return try raw.jsonQuery(path: path) }
        catch { throw translated(error) }
    }

    @concurrent public func formatted() async throws -> String {
        do { return try raw.formatJson() }
        catch { throw translated(error) }
    }

    /// Only the original local JSON can be formatted in place. Never replace
    /// a link, archive extraction, preview cache, partial or changed input.
    @concurrent public func saveFormatting() async throws {
        guard canSave, let originalID else { throw CoreError.readOnlyPath(path: url.path) }
        let bytes = Data(try await formatted().utf8)
        let original = Data(raw.source().utf8)
        try Task.checkCancellation()
        let coordinator = NSFileCoordinator()
        var failure: NSError?
        var result: Result<Void, Error>?
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &failure) { target in
            result = Result {
                let fm = FileManager.default
                let directory = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                           appropriateFor: target, create: true)
                defer { try? fm.removeItem(at: directory) }
                let temp = directory.appending(path: "formatted.json")
                try bytes.write(to: temp, options: .withoutOverwriting)
                guard Self.identity(target) == originalID,
                      try Data(contentsOf: target, options: .mappedIfSafe) == original,
                      Self.identity(target) == originalID else {
                    throw CoreError.io("File changed during preview")
                }
                _ = try fm.replaceItemAt(target, withItemAt: temp)
            }
        }
        if let failure { throw failure }
        guard let result else { throw CoreError.cancelled }
        try result.get()
    }
}
