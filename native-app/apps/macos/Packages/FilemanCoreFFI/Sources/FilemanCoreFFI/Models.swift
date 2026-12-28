import Foundation

// MARK: - Identifiers & enums

public enum DeviceType: String, Sendable, Codable, CaseIterable {
    case local, smb, ssh, webdav, android, ohos, ios
}

public enum DeviceStatus: String, Sendable, Codable {
    case connected, disconnected, connecting
}

public enum PairingStatus: String, Sendable, Codable {
    case unpaired, pairing, paired
}

public enum FileKind: String, Sendable, Codable {
    case file, dir, symlink
}

public enum ConflictStrategy: String, Sendable, Codable {
    case skip, overwrite, rename
}

public enum FileOperationType: String, Sendable, Codable, CaseIterable {
    case copy, move, delete, rename, mkdir, touch, batchRename, recycle, restore
    case archive, imageConvert, videoConvert, appInstall
}

public enum FileOperationStatus: String, Sendable, Codable {
    case pending, running, completed, failed, cancelled
}

public enum ChecksumAlgo: String, Sendable, Codable {
    case md5, sha1, sha256
}

public enum FileColorTag: String, Sendable, Codable, CaseIterable, Hashable {
    case red, orange, yellow, green, blue, purple, gray, teal
}

public enum GitStatusBadge: String, Sendable, Codable, Hashable {
    case modified, added, untracked, deleted, renamed, conflicted

    public var letter: String {
        switch self {
        case .modified: "M"
        case .added: "A"
        case .untracked: "U"
        case .deleted: "D"
        case .renamed: "R"
        case .conflicted: "C"
        }
    }
}

// MARK: - Device

public struct DeviceConfig: Sendable, Codable, Hashable {
    public var host: String?
    public var port: UInt16?
    public var username: String?
    public var rootPath: String?
    public var share: String?
    public var domain: String?
    public var url: String?

    public init(
        host: String? = nil,
        port: UInt16? = nil,
        username: String? = nil,
        rootPath: String? = nil,
        share: String? = nil,
        domain: String? = nil,
        url: String? = nil
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.rootPath = rootPath
        self.share = share
        self.domain = domain
        self.url = url
    }
}

public struct DeviceCapabilities: Sendable, Codable, Hashable {
    public var canRead: Bool
    public var canWrite: Bool
    public var canDelete: Bool
    public var canRename: Bool
    public var canMkdir: Bool
    public var canList: Bool
    public var canStat: Bool
    public var canCopy: Bool
    public var canMove: Bool
    public var canSearch: Bool
    public var canCopyFrom: Bool
    public var canCopyTo: Bool
    public var canMoveFrom: Bool
    public var canMoveTo: Bool
    public var canStream: Bool
    public var canCaptureScreenshot: Bool
    public var canArchive: Bool
    public var canRecycle: Bool
    public var canGrepContent: Bool
    public var canSymlink: Bool
    public var canChmod: Bool
    public var canChown: Bool
    public var maxFileSize: UInt64?
    public var readonlyPaths: [String]
    public var hiddenPaths: [String]

    public init(
        canRead: Bool = true,
        canWrite: Bool = false,
        canDelete: Bool = false,
        canRename: Bool = false,
        canMkdir: Bool = false,
        canList: Bool = true,
        canStat: Bool = true,
        canCopy: Bool = false,
        canMove: Bool = false,
        canSearch: Bool = false,
        canCopyFrom: Bool = false,
        canCopyTo: Bool = false,
        canMoveFrom: Bool = false,
        canMoveTo: Bool = false,
        canStream: Bool = false,
        canCaptureScreenshot: Bool = false,
        canArchive: Bool = false,
        canRecycle: Bool = false,
        canGrepContent: Bool = false,
        canSymlink: Bool = false,
        canChmod: Bool = false,
        canChown: Bool = false,
        maxFileSize: UInt64? = nil,
        readonlyPaths: [String] = [],
        hiddenPaths: [String] = []
    ) {
        self.canRead = canRead
        self.canWrite = canWrite
        self.canDelete = canDelete
        self.canRename = canRename
        self.canMkdir = canMkdir
        self.canList = canList
        self.canStat = canStat
        self.canCopy = canCopy
        self.canMove = canMove
        self.canSearch = canSearch
        self.canCopyFrom = canCopyFrom
        self.canCopyTo = canCopyTo
        self.canMoveFrom = canMoveFrom
        self.canMoveTo = canMoveTo
        self.canStream = canStream
        self.canCaptureScreenshot = canCaptureScreenshot
        self.canArchive = canArchive
        self.canRecycle = canRecycle
        self.canGrepContent = canGrepContent
        self.canSymlink = canSymlink
        self.canChmod = canChmod
        self.canChown = canChown
        self.maxFileSize = maxFileSize
        self.readonlyPaths = readonlyPaths
        self.hiddenPaths = hiddenPaths
    }

    public static let local = DeviceCapabilities(
        canRead: true,
        canWrite: true,
        canDelete: true,
        canRename: true,
        canMkdir: true,
        canCopy: true,
        canMove: true,
        canSearch: true,
        canCopyFrom: true,
        canCopyTo: true,
        canMoveFrom: true,
        canMoveTo: true,
        canStream: true,
        canArchive: true,
        canRecycle: true,
        canGrepContent: true,
        canSymlink: true,
        canChmod: true,
        canChown: true,
        hiddenPaths: ["/System", "/private/var"]
    )

    public static let smb = DeviceCapabilities(
        canWrite: true,
        canDelete: true,
        canRename: true,
        canMkdir: true,
        canCopy: true,
        canMove: true,
        canSearch: true,
        canCopyFrom: true,
        canCopyTo: true,
        canMoveFrom: true,
        canMoveTo: true,
        canStream: true,
        canArchive: true,
        canGrepContent: true,
        hiddenPaths: ["@eaDir", ".recycle"]
    )

    public static let ssh = DeviceCapabilities(
        canWrite: true,
        canDelete: true,
        canRename: true,
        canMkdir: true,
        canCopy: true,
        canMove: true,
        canSearch: true,
        canCopyFrom: true,
        canCopyTo: true,
        canMoveFrom: true,
        canMoveTo: true,
        canStream: true,
        canArchive: true,
        canGrepContent: true,
        canSymlink: true,
        canChmod: true,
        readonlyPaths: ["/etc", "/var/log"]
    )

    public static let webdav = DeviceCapabilities(
        canWrite: true,
        canDelete: true,
        canRename: true,
        canMkdir: true,
        canCopy: true,
        canMove: true,
        canSearch: true,
        canCopyFrom: true,
        canCopyTo: true,
        canMoveFrom: true,
        canMoveTo: true,
        canStream: true
    )

    public static let android = DeviceCapabilities(
        canWrite: true,
        canDelete: true,
        canRename: true,
        canMkdir: true,
        canCopy: true,
        canMove: true,
        canSearch: true,
        canCopyFrom: true,
        canCopyTo: true,
        canMoveFrom: true,
        canMoveTo: true,
        canStream: true,
        canCaptureScreenshot: true,
        canArchive: true,
        hiddenPaths: [".thumbnails", ".trashed"]
    )

    public static let ohos = DeviceCapabilities(
        canWrite: true,
        canDelete: true,
        canRename: true,
        canMkdir: true,
        canCopy: true,
        canMove: true,
        canSearch: true,
        canCopyFrom: true,
        canCopyTo: true,
        canMoveFrom: true,
        canMoveTo: true,
        canStream: true,
        canCaptureScreenshot: true,
        canArchive: true
    )

    public static let ios = DeviceCapabilities(
        canWrite: true,
        canDelete: true,
        canRename: true,
        canMkdir: true,
        canCopy: true,
        canMove: true,
        canSearch: true,
        canCopyFrom: true,
        canCopyTo: true,
        canMoveFrom: true,
        canMoveTo: true,
        canStream: true,
        canCaptureScreenshot: true
    )
}

public struct Device: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var deviceType: DeviceType
    public var name: String
    public var status: DeviceStatus
    public var rootPath: String
    public var config: DeviceConfig?
    public var pairingStatus: PairingStatus?
    public var model: String?
    public var capabilities: DeviceCapabilities

    public init(
        id: String,
        deviceType: DeviceType,
        name: String,
        status: DeviceStatus,
        rootPath: String,
        config: DeviceConfig? = nil,
        pairingStatus: PairingStatus? = nil,
        model: String? = nil,
        capabilities: DeviceCapabilities
    ) {
        self.id = id
        self.deviceType = deviceType
        self.name = name
        self.status = status
        self.rootPath = rootPath
        self.config = config
        self.pairingStatus = pairingStatus
        self.model = model
        self.capabilities = capabilities
    }
}

// MARK: - Files

public struct FileEntry: Sendable, Hashable, Identifiable {
    public var name: String
    public var path: String
    public var kind: FileKind
    public var size: UInt64
    public var modifiedTime: Date
    public var createdTime: Date?
    public var mode: UInt32?
    public var fileExtension: String?
    public var symlinkTarget: String?
    public var gitStatus: GitStatusBadge?
    public var colorTags: [FileColorTag]

    public var id: String { path }

    public var isDirectory: Bool { kind == .dir }

    public init(
        name: String,
        path: String,
        kind: FileKind,
        size: UInt64,
        modifiedTime: Date,
        createdTime: Date? = nil,
        mode: UInt32? = nil,
        fileExtension: String? = nil,
        symlinkTarget: String? = nil,
        gitStatus: GitStatusBadge? = nil,
        colorTags: [FileColorTag] = []
    ) {
        self.name = name
        self.path = path
        self.kind = kind
        self.size = size
        self.modifiedTime = modifiedTime
        self.createdTime = createdTime
        self.mode = mode
        self.fileExtension = fileExtension ?? Self.extensionOf(name: name)
        self.symlinkTarget = symlinkTarget
        self.gitStatus = gitStatus
        self.colorTags = colorTags
    }

    private static func extensionOf(name: String) -> String? {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        let ext = String(name[name.index(after: dot)...])
        return ext.isEmpty ? nil : ext.lowercased()
    }
}

public struct PathSegment: Sendable, Hashable {
    public var label: String
    public var fullPath: String
    public var isArchiveRoot: Bool
    public var isInsideArchive: Bool

    public init(label: String, fullPath: String, isArchiveRoot: Bool = false, isInsideArchive: Bool = false) {
        self.label = label
        self.fullPath = fullPath
        self.isArchiveRoot = isArchiveRoot
        self.isInsideArchive = isInsideArchive
    }
}

public struct SortSpec: Sendable, Codable, Hashable {
    public enum Field: String, Sendable, CaseIterable, Codable {
        case name, modified, size, kind
    }

    public enum Order: String, Sendable, Codable {
        case ascending, descending
    }

    public var field: Field
    public var order: Order
    public var foldersFirst: Bool

    public init(field: Field = .name, order: Order = .ascending, foldersFirst: Bool = true) {
        self.field = field
        self.order = order
        self.foldersFirst = foldersFirst
    }
}

public struct DirectoryListing: Sendable {
    public var directoryPath: String
    public let entries: DirectoryRows
    public var totalCount: Int

    public init(directoryPath: String, entries: [FileEntry], totalCount: Int? = nil) {
        self.directoryPath = directoryPath
        self.entries = DirectoryRows(entries)
        self.totalCount = totalCount ?? entries.count
    }

    init(directoryPath: String, rows: DirectoryRows, totalCount: Int) {
        self.directoryPath = directoryPath
        self.entries = rows
        self.totalCount = totalCount
    }
}

public struct PreviewFileHandle: Sendable, Hashable {
    public var id: String
    public var localPath: URL
    public var isTempCache: Bool
    public var size: UInt64

    public init(id: String = UUID().uuidString, localPath: URL, isTempCache: Bool, size: UInt64) {
        self.id = id
        self.localPath = localPath
        self.isTempCache = isTempCache
        self.size = size
    }
}

// MARK: - Sidebar & bootstrap

public struct SidebarEntry: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        case favorite
        case volume
        case device(deviceId: String)
        case tag(FileColorTag)
    }

    public var id: String
    public var kind: Kind
    public var title: String?
    public var titleKey: String?
    public var subtitleKey: String?
    public var deviceId: String
    public var path: String
    public var deviceType: DeviceType?
    public var deviceStatus: DeviceStatus?
    public var pairingStatus: PairingStatus?
    public var tag: FileColorTag?
    public var isReadOnlyVolume: Bool

    public init(
        id: String,
        kind: Kind,
        title: String? = nil,
        titleKey: String? = nil,
        subtitleKey: String? = nil,
        deviceId: String,
        path: String,
        deviceType: DeviceType? = nil,
        deviceStatus: DeviceStatus? = nil,
        pairingStatus: PairingStatus? = nil,
        tag: FileColorTag? = nil,
        isReadOnlyVolume: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.titleKey = titleKey
        self.subtitleKey = subtitleKey
        self.deviceId = deviceId
        self.path = path
        self.deviceType = deviceType
        self.deviceStatus = deviceStatus
        self.pairingStatus = pairingStatus
        self.tag = tag
        self.isReadOnlyVolume = isReadOnlyVolume
    }
}

public struct SidebarSectionModel: Sendable, Identifiable {
    public var id: String
    public var titleKey: String
    public var entries: [SidebarEntry]

    public init(id: String, titleKey: String, entries: [SidebarEntry]) {
        self.id = id
        self.titleKey = titleKey
        self.entries = entries
    }
}

public struct PaneLocation: Sendable, Hashable {
    public var deviceId: String
    public var path: String
    public var title: String?

    public init(deviceId: String, path: String, title: String? = nil) {
        self.deviceId = deviceId
        self.path = path
        self.title = title
    }
}

public struct WorkspaceBootstrap: Sendable {
    public var sections: [SidebarSectionModel]
    public var devices: [Device]
    public var defaultLeft: PaneLocation
    public var defaultRight: PaneLocation
    public var recentLocations: [QuickJumpSuggestion]

    public init(
        sections: [SidebarSectionModel],
        devices: [Device],
        defaultLeft: PaneLocation,
        defaultRight: PaneLocation,
        recentLocations: [QuickJumpSuggestion] = []
    ) {
        self.sections = sections
        self.devices = devices
        self.defaultLeft = defaultLeft
        self.defaultRight = defaultRight
        self.recentLocations = recentLocations
    }
}

public struct QuickJumpSuggestion: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable {
        case favorite, recent, folder
    }

    public var id: String
    public var kind: Kind
    public var title: String?
    public var titleKey: String?
    public var subtitle: String?
    public var deviceId: String
    public var path: String

    public init(
        id: String,
        kind: Kind,
        title: String? = nil,
        titleKey: String? = nil,
        subtitle: String? = nil,
        deviceId: String,
        path: String
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.titleKey = titleKey
        self.subtitle = subtitle
        self.deviceId = deviceId
        self.path = path
    }
}

// MARK: - Tasks

public struct TaskItem: Sendable, Codable, Hashable {
    public let sourcePath: String
    public let targetPath: String?
    public let status: String
    public let error: String?
}

public struct FileOperationProgress: Sendable, Codable, Hashable {
    public var currentPercent: UInt8?
    public var items: [TaskItem]
    public var currentFile: String
    public var currentFileIndex: Int
    public var totalFiles: Int
    public var bytesTransferred: UInt64
    public var totalBytes: UInt64
    public var speed: Double

    public init(
        currentFile: String = "",
        currentFileIndex: Int = 0,
        totalFiles: Int = 0,
        bytesTransferred: UInt64 = 0,
        totalBytes: UInt64 = 0,
        speed: Double = 0,
        currentPercent: UInt8? = nil,
        items: [TaskItem] = []
    ) {
        self.currentPercent = currentPercent
        self.items = items
        self.currentFile = currentFile
        self.currentFileIndex = currentFileIndex
        self.totalFiles = totalFiles
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.speed = speed
    }

    public var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(bytesTransferred) / Double(totalBytes)))
    }
}

public struct FileTaskSnapshot: Sendable, Hashable, Identifiable {
    public var id: String
    public var opType: FileOperationType
    public var status: FileOperationStatus
    public var progress: FileOperationProgress
    public var sourceDeviceId: String?
    public var targetDeviceId: String?
    public var targetPath: String?
    public var sourcePaths: [String]
    public var createdAt: Date
    public var completedAt: Date?
    public var error: String?

    public init(
        id: String,
        opType: FileOperationType,
        status: FileOperationStatus,
        progress: FileOperationProgress,
        sourceDeviceId: String? = nil,
        targetDeviceId: String? = nil,
        targetPath: String? = nil,
        sourcePaths: [String] = [],
        createdAt: Date = Date(),
        completedAt: Date? = nil,
        error: String? = nil
    ) {
        self.id = id
        self.opType = opType
        self.status = status
        self.progress = progress
        self.sourceDeviceId = sourceDeviceId
        self.targetDeviceId = targetDeviceId
        self.targetPath = targetPath
        self.sourcePaths = sourcePaths
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.error = error
    }

    public var etaSeconds: Double? {
        guard status == .running, progress.speed > 0 else { return nil }
        let remaining = progress.totalBytes - min(progress.totalBytes, progress.bytesTransferred)
        return Double(remaining) / progress.speed
    }
}

// MARK: - Host bridge

public enum BundledTool: String, Sendable, CaseIterable {
    case adb, hdc, sevenZip, ffmpeg, ffprobe, smbLibrary, iosLibrary, ripgrep
}

public protocol HostBridge: AnyObject, Sendable {
    func keychainGet(key: String) -> String?
    func keychainSet(key: String, value: String) throws
    func keychainDelete(key: String) throws
    func resolveBundledTool(_ tool: BundledTool) -> String?
    func moveToOSTrash(localPath: String) throws -> String
    func isAppActive() -> Bool
}

// MARK: - Errors

public enum CoreError: Error, Sendable, Equatable {
    case notFound(path: String)
    case permissionDenied(detail: String)
    case authRequired(deviceId: String)
    case deviceOffline(deviceId: String)
    case pairingRequired(deviceId: String)
    case readOnlyPath(path: String)
    case fileTooLarge(maxBytes: UInt64)
    case unsupportedCapability(String)
    case toolMissing(String)
    case cancelled
    case io(String)
    case protocolError(String)
}

// MARK: - POC: chunked log

public struct LogDocumentPlan: Sendable, Hashable {
    public var id: String
    public var targetBytes: Int
    public var chunkBytes: Int
    public var chunkCount: Int
    public var totalBytes: Int
    public var totalLines: Int
    public var lineBytes: Int

    public init(
        id: String,
        targetBytes: Int,
        chunkBytes: Int,
        chunkCount: Int,
        totalBytes: Int,
        totalLines: Int,
        lineBytes: Int
    ) {
        self.id = id
        self.targetBytes = targetBytes
        self.chunkBytes = chunkBytes
        self.chunkCount = chunkCount
        self.totalBytes = totalBytes
        self.totalLines = totalLines
        self.lineBytes = lineBytes
    }
}

public struct LogChunk: Sendable {
    public var index: Int
    public var text: String
    public var byteCount: Int
    public var lineCount: Int
    public var firstLineNumber: Int

    public init(index: Int, text: String, byteCount: Int, lineCount: Int, firstLineNumber: Int) {
        self.index = index
        self.text = text
        self.byteCount = byteCount
        self.lineCount = lineCount
        self.firstLineNumber = firstLineNumber
    }
}
