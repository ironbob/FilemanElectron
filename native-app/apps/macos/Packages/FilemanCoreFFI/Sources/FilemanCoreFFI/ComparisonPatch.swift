import Foundation

/// Captures a writable destination before presenting an editable draft.
/// The user must explicitly save. Data is written to a sibling volume staging
/// directory and the previous file is retained as a uniquely named backup.
public struct ComparisonPatch: Sendable {
    public let destination: URL
    public let previous: String
    public let proposed: String
    public let selection: NSRange
    public let deviceID: String
    private let remote: RemoteFileDraft?
    private let identity: UInt64
    private let bytes: Data
    private let encoding: String.Encoding
    private let prefix: Data
    private let newline: String

    private static func fileID(_ url: URL) throws -> UInt64 {
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular, fm.isWritableFile(atPath: url.path),
              (attributes[.referenceCount] as? NSNumber)?.intValue == 1,
              let id = attributes[.systemFileNumber] as? NSNumber else { throw CoreError.readOnlyPath(path: url.path) }
        return id.uint64Value
    }

    @concurrent
    public static func prepare(core: LiveFilemanCore, pair: ComparisonPair, text: TextComparison,
                               block: Int, toRight: Bool, encoding choice: ComparisonEncoding,
                               replacement: String? = nil, sourceEncoding: ComparisonEncoding? = nil) async throws -> Self {
        guard replacement != nil || text.blocks.indices.contains(block), let target = toRight ? pair.right : pair.left,
              let source = toRight ? pair.left : pair.right,
              target.file != source.file, target.kind == .file else { throw CoreError.cancelled }
        var lines = toRight ? text.right : text.left
        let range: Range<Int>
        let incoming: ArraySlice<Substring>
        if let replacement {
            range = lines.indices
            incoming = replacement.split(separator: "\n", omittingEmptySubsequences: false)[...]
        } else {
            let delta = text.blocks[block]
            range = toRight ? delta.right : delta.left
            incoming = toRight ? text.left[delta.left] : text.right[delta.right]
        }
        let url = URL(fileURLWithPath: target.file.path)
        let remote: RemoteFileDraft?
        let identity: UInt64
        let data: Data
        if target.file.deviceID == "local" {
            remote = nil
            identity = try fileID(url)
            data = try await core.comparisonData(target, limit: 10 * 1024 * 1024)
        } else {
            let draft = try await RemoteFileDraft(target.file)
            remote = draft
            identity = 0
            data = draft.original
            guard try await core.beginTool().inspectForComparison(target.file) == target else {
                throw CoreError.io("File changed")
            }
        }
        let current = try TextComparison.decode(data, as: choice)
        if remote == nil, try fileID(url) != identity { throw CoreError.io("File changed") }
        guard current.utf8.elementsEqual(lines.joined(separator: "\n").utf8),
              try await core.beginTool().inspectForComparison(source.file) == source else {
            throw CoreError.io("File changed")
        }
        if let sourceEncoding {
            let sourceBytes = try await core.comparisonData(source, limit: 10 * 1024 * 1024)
            let expected = (toRight ? text.left : text.right).joined(separator: "\n")
            guard try TextComparison.decode(sourceBytes, as: sourceEncoding).utf8.elementsEqual(expected.utf8) else {
                throw CoreError.io("File changed")
            }
        }
        let (detected, skip) = TextComparison.signature(data)
        let encoding = choice.value ?? detected
        let prefix = Data(data.prefix(encoding == detected ? skip : 0))
        let endings = ["\n", "\r\n", "\r"].first { separator in
            guard let encoded = current.replacingOccurrences(of: "\n", with: separator).data(using: encoding) else {
                return false
            }
            return prefix + encoded == data
        }
        guard let newline = endings else { throw CoreError.unsupportedCapability("Encoding / CRLF / LF / CR") }
        lines.replaceSubrange(range, with: incoming)
        let proposed = lines.joined(separator: "\n")
        let start = min(proposed.utf16.count, lines.prefix(range.lowerBound).reduce(0) { $0 + $1.utf16.count + 1 })
        let length = incoming.joined(separator: "\n").utf16.count
        return Self(destination: url, previous: current, proposed: proposed,
                    selection: NSRange(location: start, length: replacement == nil ? length : 0),
                    deviceID: target.file.deviceID, remote: remote, identity: identity,
                    bytes: data, encoding: encoding, prefix: prefix, newline: newline)
    }

    @concurrent
    public func save(_ edited: String) async throws -> URL {
        let normalized = edited.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let formatted = normalized.replacingOccurrences(of: "\n", with: newline)
        guard !formatted.utf8.contains(0), let payload = formatted.data(using: encoding, allowLossyConversion: false),
              String(data: payload, encoding: encoding)?.utf8.elementsEqual(formatted.utf8) == true else {
            throw CoreError.unsupportedCapability(encoding.description)
        }
        let data = prefix + payload
        guard data.count <= 10 * 1024 * 1024 else { throw CoreError.fileTooLarge(maxBytes: 10 * 1024 * 1024) }
        guard data != bytes else { throw CoreError.cancelled }
        try Task.checkCancellation()
        if let remote {
            return URL(fileURLWithPath: try await remote.commit(data))
        }
        let coordinator = NSFileCoordinator()
        var failure: NSError?
        var result: Result<URL, Error>?
        coordinator.coordinate(writingItemAt: destination, options: .forReplacing, error: &failure) { url in
            result = Result {
                let fm = FileManager.default
                let directory = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                           appropriateFor: url, create: true)
                defer { try? fm.removeItem(at: directory) }
                let stage = directory.appending(path: "edit")
                try data.write(to: stage, options: .withoutOverwriting)
                let backup = "Fileman-\(UUID().uuidString).bak"
                guard url.standardizedFileURL == destination.standardizedFileURL, try Self.fileID(url) == identity,
                      try Data(contentsOf: url, options: .mappedIfSafe) == bytes,
                      try Self.fileID(url) == identity else { throw CoreError.io("File changed during preview") }
                try Task.checkCancellation()
                _ = try fm.replaceItemAt(url, withItemAt: stage, backupItemName: backup,
                                         options: .withoutDeletingBackupItem)
                return url.deletingLastPathComponent().appending(path: backup)
            }
        }
        if let failure { throw failure }
        guard let result else { throw CoreError.cancelled }
        return try result.get()
    }
}
