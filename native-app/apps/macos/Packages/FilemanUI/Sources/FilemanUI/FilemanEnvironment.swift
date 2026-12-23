import AppKit
import FilemanCoreFFI
import FilemanHost
import Foundation

/// Composition root shared with the App target. Phase 0 wires the Mock core; the
/// live UniFFI implementation will replace it behind the same `FilemanCoreClient`.
@MainActor
public final class FilemanEnvironment {
    public let core: FilemanCoreClient
    public let hostBridge: FilemanHostBridge
    public let taskCenter: TaskCenter
    public let iconProvider: SystemIconProvider
    public let launchConfig: LaunchConfiguration
    public private(set) var bootstrap: WorkspaceBootstrap?

    public init(launchConfig: LaunchConfiguration = .current) {
        self.launchConfig = launchConfig
        let core = MockFilemanCore()
        self.core = core
        self.hostBridge = FilemanHostBridge()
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
