import AppKit
import Foundation

/// Finder-compatible clipboard bridge (file URLs + strings) and LaunchServices helpers.
@MainActor
public final class SystemPasteboardService {
    public static let shared = SystemPasteboardService()

    private let pasteboard: NSPasteboard
    public init(pasteboard: NSPasteboard = .general) { self.pasteboard = pasteboard }

    public struct Selection: Sendable {
        public let device: String
        public let paths: [String]
        public let cut: Bool
        public let revision: Int
        public let archiveNames: [String]?
        public let archiveLease: (any Sendable)?
    }

    private var internalFiles: Selection?
    public var revision: Int { pasteboard.changeCount }

    public var selection: Selection? {
        if let internalFiles, revision == internalFiles.revision { return internalFiles }
        internalFiles = nil
        guard hasFileURLs else { return nil }
        let current = revision
        let paths = fileURLs().map(\.path)
        guard revision == current, !paths.isEmpty else { return nil }
        return Selection(device: "local", paths: paths, cut: false, revision: current, archiveNames: nil, archiveLease: nil)
    }

    public func putFiles(_ paths: [String], device: String, cut: Bool, archiveNames: [String]? = nil,
                         archiveLease: (any Sendable)? = nil) {
        guard !paths.isEmpty else { return }
        if let archiveNames, archiveNames.count != paths.count || cut { return }
        // A virtual member path is meaningful only to Fileman. Finder must
        // never receive a file URL for a file which doesn't exist on disk.
        if device == "local" && archiveNames == nil {
            copyFileURLs(paths.map { URL(fileURLWithPath: $0) })
        } else {
            pasteboard.clearContents()
            pasteboard.setString(UUID().uuidString, forType: .init("com.fileman.native.transfer"))
        }
        internalFiles = Selection(device: device, paths: paths, cut: cut, revision: revision,
                                  archiveNames: archiveNames, archiveLease: archiveLease)
    }

    public func finishMove(_ current: Int, remaining: [String] = []) {
        guard revision == current, let files = internalFiles, files.revision == current else { return }
        if !remaining.isEmpty {
            putFiles(remaining, device: files.device, cut: files.cut)
            return
        }
        internalFiles = nil
        pasteboard.clearContents()
    }

    public var containsImage: Bool {
        pasteboard.availableType(from: [.png, .tiff]) != nil
    }

    public var canCreateFile: Bool {
        !hasFileURLs && pasteboard.availableType(from: [.png, .tiff, .string]) != nil
    }

    public func payload() -> (Data, NSImage?)? {
        guard canCreateFile else { return nil }
        if let type = pasteboard.availableType(from: [.png, .tiff]) {
            guard let raw = pasteboard.data(forType: type), let bitmap = NSBitmapImageRep(data: raw),
                  let image = NSImage(data: raw), let png = bitmap.representation(using: .png, properties: [:])
            else { return nil }
            return (png, image)
        }
        guard let text = string(), !text.isEmpty else { return nil }
        return (Data(text.utf8), nil)
    }

    public var hasFileURLs: Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    public func copyFileURLs(_ urls: [URL]) {
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
    }

    public func copyImage(_ image: NSImage) -> Bool {
        pasteboard.clearContents()
        return pasteboard.writeObjects([image])
    }

    public func copyString(_ string: String) {
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }

    public func fileURLs() -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: options)
        guard let urls = objects as? [URL], urls.allSatisfy({
            $0.isFileURL && ($0.host == nil || $0.host == "" || $0.host == "localhost") && $0.path.hasPrefix("/")
        }) else { return [] }
        return urls
    }

    public func string() -> String? {
        pasteboard.string(forType: .string)
    }

    public func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }
}
