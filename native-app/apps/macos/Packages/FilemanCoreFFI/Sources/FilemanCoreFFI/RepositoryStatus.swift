import Foundation
@preconcurrency import FilemanRust

public struct RepositoryStatus: Sendable, Equatable {
    public let directory: String
    public let root: String
    public let branch: String?
    public let ahead: UInt32
    public let behind: UInt32
    public let entries: [String: GitStatusBadge]
    public var metadataPath: String { (root as NSString).appendingPathComponent(".git") }

    @concurrent public static func load(deviceID: String, path: String, invalidate: Bool) async -> RepositoryStatus? {
        guard deviceID == "local", !Task.isCancelled,
              let raw = await FilemanRust.gitDirectory(deviceId: deviceID, path: path, refresh: invalidate),
              !Task.isCancelled else { return nil }
        return .init(directory: path, root: raw.root, branch: raw.branch, ahead: raw.ahead, behind: raw.behind,
                     entries: raw.entries.compactMapValues { GitStatusBadge(rawValue: String(describing: $0)) })
    }
}
