import AppKit
import FilemanCoreFFI
import UniformTypeIdentifiers

/// AppKit keeps only a weak delegate. Each provider retains its own immutable
/// request so switching directories or closing the source tab cannot redirect it.
private final class FilePromiseWriter: NSObject, NSFilePromiseProviderDelegate, Sendable {
    let core: LiveFilemanCore
    let center: TaskCenter
    let deviceID: String
    let path: String
    let name: String
    let archiveLease: PackagePreview?

    init(core: LiveFilemanCore, center: TaskCenter, deviceID: String, entry: FileEntry,
         archiveLease: PackagePreview?) {
        self.archiveLease = archiveLease
        self.core = core
        self.center = center
        self.deviceID = deviceID
        path = entry.path
        name = entry.name
        super.init()
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        name
    }

    // Foundation's Objective-C callback is not annotated Sendable. The writer
    // schedules it exactly once, and only invokes it on the main operation queue.
    private struct Reply: @unchecked Sendable {
        let complete: (Error?) -> Void
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        let reply = Reply(complete: completionHandler)
        Task { @MainActor in
            center.submit { [self] in
                do {
                    try await core.exportForFilePromise(deviceID: deviceID, path: path, to: url)
                    reply.complete(nil)
                } catch CoreError.cancelled {
                    reply.complete(CocoaError(.userCancelled))
                } catch CoreError.io(let detail) {
                    reply.complete(CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: detail]))
                } catch {
                    reply.complete(error)
                }
            }
        }
    }
}

extension WorkspaceViewController {
    func promisedItem(_ entry: FileEntry, in state: PaneState) -> NSFilePromiseProvider? {
        guard let live = core as? LiveFilemanCore, !isClosed, !hasOverlay,
              !state.isLoading, state.loadError == nil, entry.canPromiseFile,
              state.isArchive || (state.deviceType != .local && state.capabilities.canCopyFrom) else { return nil }
        let inferred = entry.fileExtension.flatMap { UTType(filenameExtension: $0) }
        let fileType = inferred.flatMap { $0.conforms(to: .data) ? $0 : nil } ?? .data
        let writer = FilePromiseWriter(core: live, center: taskCenter, deviceID: state.deviceId,
                                       entry: entry, archiveLease: state.activePackagePreview)
        let provider = NSFilePromiseProvider(fileType: (entry.isDirectory ? UTType.folder : fileType).identifier,
                                             delegate: writer)
        provider.userInfo = writer
        return provider
    }

    func receivePromises(_ receivers: [NSFilePromiseReceiver], into directory: URL) {
        guard !launchConfig.useMock, !isClosed else { return }
        for receiver in receivers {
            receiver.receivePromisedFiles(atDestination: directory, options: [:], operationQueue: .main) {
                [weak self] _, error in
                Task { @MainActor in
                    guard let self, !self.isClosed else { return }
                    if let error {
                        if (error as NSError).code != NSUserCancelledError { self.showFailure(error) }
                    } else {
                        self.refreshVisible()
                    }
                }
            }
        }
    }
}

extension FileEntry {
    var canPromiseFile: Bool {
        kind != .symlink && !name.isEmpty && name != "." && name != ".." &&
            !name.contains("/") && !name.contains("\0")
    }
}
