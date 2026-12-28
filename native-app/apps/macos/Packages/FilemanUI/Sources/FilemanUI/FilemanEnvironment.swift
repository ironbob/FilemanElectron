import AppKit
import FilemanCoreFFI
import FilemanHost
import Foundation

/// The live core is the default. Screenshot fixtures require explicit --mock.
@MainActor
public final class FilemanEnvironment {
    public let core: FilemanCoreClient
    public let hostBridge: FilemanHostBridge
    public let taskCenter: TaskCenter
    public let iconProvider: SystemIconProvider
    public let launchConfig: LaunchConfiguration
    public private(set) var bootstrap: WorkspaceBootstrap?

    public init(launchConfig: LaunchConfiguration = .current, dataDirectory: URL? = nil, cacheDirectory: URL? = nil) {
        self.launchConfig = launchConfig
        let host = FilemanHostBridge()
        let core: FilemanCoreClient = launchConfig.useMock ? MockFilemanCore() : LiveFilemanCore(host: host, dataDirectory: dataDirectory, cacheDirectory: cacheDirectory, initialDirectory: launchConfig.initialDirectory)
        self.core = core
        self.hostBridge = host
        self.taskCenter = TaskCenter(core: core)
        self.iconProvider = SystemIconProvider.shared
    }

    @discardableResult
    public func prepare() async throws -> WorkspaceBootstrap {
        let bootstrap = try await core.bootstrap()
        self.bootstrap = bootstrap
        taskCenter.start()
        return bootstrap
    }

    public func makeMainWindowController(bootstrap: WorkspaceBootstrap, launchConfig: LaunchConfiguration) -> MainWindowController {
        MainWindowController(
            core: core,
            taskCenter: taskCenter,
            iconProvider: iconProvider,
            bootstrap: bootstrap,
            launchConfig: launchConfig
        )
    }
}
