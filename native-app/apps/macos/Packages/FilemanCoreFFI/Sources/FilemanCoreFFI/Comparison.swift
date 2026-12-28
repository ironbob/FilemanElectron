import Foundation
import CoreFoundation
@preconcurrency import FilemanRust

public enum ComparisonStatus: String, Sendable {
    case onlyLeft, onlyRight, conflict, typeMismatch, unscanned, unverified, leftNewer, rightNewer
    case different, unsupported, unknownTime, equal, failed, verifying, scanned, partial
}

public struct ComparisonItem: Sendable, Equatable {
    public let file: ToolFile
    public let name: String
    public let kind: FileKind
    public let size: UInt64
    public let modified: String

    fileprivate init(_ item: FilemanRust.ComparedItem, device: String) {
        file = ToolFile(deviceID: device, path: item.path)
        name = item.name
        kind = switch item.kind {
        case .file: .file
        case .dir: .dir
        case .symlink: .symlink
        }
        size = item.size
        modified = item.modified
    }
}

public struct ComparisonPair: Sendable {
    public let left: ComparisonItem?
    public let right: ComparisonItem?
    public let status: ComparisonStatus

    public init(left: ComparisonItem?, right: ComparisonItem?, status: ComparisonStatus) {
        self.left = left
        self.right = right
        self.status = status
    }
}

private extension ToolFile {
    var comparisonSource: FilemanRust.ToolFile { .init(deviceId: deviceID, path: path) }
}

extension FileTool {
    private func comparing<T: Sendable>(_ action: @Sendable () async throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            guard !Task.isCancelled else { throw CoreError.cancelled }
            do {
                let result = try await action()
                guard !Task.isCancelled else { throw CoreError.cancelled }
                return result
            } catch { throw translated(error) }
        } onCancel: { self.cancel() }
    }

    public func compareLevel(left: ToolFile?, right: ToolFile?, caseSensitive: Bool) async throws -> [ComparisonPair] {
        try await comparing {
            let pairs = try await self.run.compareLevel(left: left?.comparisonSource, right: right?.comparisonSource,
                                                        caseSensitive: caseSensitive)
            return pairs.map { pair in
                ComparisonPair(left: pair.left.map { ComparisonItem($0, device: left?.deviceID ?? "") },
                               right: pair.right.map { ComparisonItem($0, device: right?.deviceID ?? "") },
                               status: ComparisonStatus(rawValue: pair.status) ?? .failed)
            }
        }
    }

    public func inspectForComparison(_ file: ToolFile) async throws -> ComparisonItem {
        try await comparing {
            try await ComparisonItem(self.run.compareStat(file: file.comparisonSource), device: file.deviceID)
        }
    }

    public func verifyPair(_ left: ComparisonItem, _ right: ComparisonItem,
                           progress: @escaping @Sendable (ChecksumProgress) -> Void = { _ in }) async throws -> Bool {
        try await comparing {
            let items = [left, right]
            return try await self.run.verifyPair(files: items.map(\.file.comparisonSource), sizes: items.map(\.size),
                                                 modified: items.map(\.modified), observer: ByteObserver(progress))
        }
    }
}

public struct LineDelta: Sendable {
    public let left: Range<Int>
    public let right: Range<Int>
    public let highlights: [Int: [(NSRange, NSRange)]]
}

public enum ComparisonEncoding: String, CaseIterable, Sendable {
    case automatic
    case utf8 = "UTF-8", utf16LE = "UTF-16 LE", utf16BE = "UTF-16 BE"
    case gb18030 = "GB18030", big5 = "Big5", shiftJIS = "Shift JIS"
    case western = "Windows-1252", latin1 = "ISO-8859-1"

    var value: String.Encoding? {
        switch self {
        case .automatic: nil
        case .utf8: .utf8
        case .utf16LE: .utf16LittleEndian
        case .utf16BE: .utf16BigEndian
        case .gb18030: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(0x0632))
        case .big5: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(0x0A03))
        case .shiftJIS: .shiftJIS
        case .western: .windowsCP1252
        case .latin1: .isoLatin1
        }
    }
}

public struct TextComparison: Sendable {
    public let left: [Substring]
    public let right: [Substring]
    public let longest: Int
    public let blocks: [LineDelta]

    static func signature(_ bytes: Data) -> (String.Encoding, Int) {
        let encoding: String.Encoding
        let skip: Int
        if bytes.starts(with: [0xff, 0xfe, 0, 0]) { (encoding, skip) = (.utf32LittleEndian, 4) }
        else if bytes.starts(with: [0, 0, 0xfe, 0xff]) { (encoding, skip) = (.utf32BigEndian, 4) }
        else if bytes.starts(with: [0xff, 0xfe]) { (encoding, skip) = (.utf16LittleEndian, 2) }
        else if bytes.starts(with: [0xfe, 0xff]) { (encoding, skip) = (.utf16BigEndian, 2) }
        else { (encoding, skip) = (.utf8, bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0) }
        return (encoding, skip)
    }

    public static func decode(_ bytes: Data, as choice: ComparisonEncoding = .automatic) throws -> String {
        let (encoding, skip) = signature(bytes)
        let selected = choice.value ?? encoding
        guard let text = String(data: bytes.dropFirst(selected == encoding ? skip : 0), encoding: selected),
              !text.utf8.contains(0) else {
            throw CoreError.unsupportedCapability(choice == .automatic ? "UTF-8 / Unicode BOM" : choice.rawValue)
        }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    public init(left: String, right: String, trim: Bool, ignoreCase: Bool = false) throws {
        do {
            let limit = 10 * 1024 * 1024
            guard max(left.utf8.count, right.utf8.count) <= limit else { throw CoreError.fileTooLarge(maxBytes: UInt64(limit)) }
            let ops = try FilemanRust.computeFileDiff(
                left: ignoreCase ? left.folding(options: .caseInsensitive, locale: nil) : left,
                right: ignoreCase ? right.folding(options: .caseInsensitive, locale: nil) : right, trim: trim)
            // Use UTF-8 line boundaries, including trailing empty lines.
            self.left = left.split(separator: "\n", omittingEmptySubsequences: false)
            self.right = right.split(separator: "\n", omittingEmptySubsequences: false)
            longest = max(self.left.lazy.map { $0.utf8.count }.max() ?? 0, self.right.lazy.map { $0.utf8.count }.max() ?? 0)
            guard longest <= 131072 else { throw CoreError.unsupportedCapability("128 KiB") }
            blocks = ops.map { op in
                var spans = [Int: [(NSRange, NSRange)]]()
                // Unicode case folding can change UTF-16 offsets. Keep the original lines intact.
                for span in op.spans where !ignoreCase {
                    spans[Int(span.line), default: []].append((
                        NSRange(location: Int(span.start), length: Int(span.end - span.start)),
                        NSRange(location: Int(span.otherStart), length: Int(span.otherEnd - span.otherStart))))
                }
                return LineDelta(left: Int(op.left)..<Int(op.left + op.removed),
                                 right: Int(op.right)..<Int(op.right + op.inserted), highlights: spans)
            }
        } catch let error as CoreError { throw error }
        catch { throw translated(error) }
    }
}

extension LiveFilemanCore {
    /// Never hand a temporary device preview to an external application. Read one
    /// bounded snapshot, close the descriptor, release the preview, and re-stat.
    public func comparisonData(_ item: ComparisonItem, limit: UInt64) async throws -> Data {
        guard item.kind == .file, item.size <= limit else { throw CoreError.fileTooLarge(maxBytes: limit) }
        let check = try beginTool()
        guard try await check.inspectForComparison(item.file) == item else { throw CoreError.io("File changed") }
        let handle = try await resolvePreviewFile(deviceId: item.file.deviceID, path: item.file.path)
        let result = Result<Data, Error> {
            let descriptor = open(handle.localPath.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard descriptor >= 0 else { throw CoreError.io(item.file.path) }
            let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? input.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size >= 0, UInt64(info.st_size) == item.size else { throw CoreError.io("File changed") }
            var data = Data()
            while data.count <= item.size {
                try Task.checkCancellation()
                guard let chunk = try input.read(upToCount: min(262144, Int(item.size) + 1 - data.count)), !chunk.isEmpty else { break }
                data.append(chunk)
            }
            guard data.count == item.size else { throw CoreError.io("File changed") }
            return data
        }
        await releasePreviewFile(handle)
        let bytes = try result.get()
        guard try await check.inspectForComparison(item.file) == item else { throw CoreError.io("File changed") }
        return bytes
    }
}
