import AppKit
import FilemanCoreFFI

extension GitStatusBadge {
    var tint: NSColor {
        switch self {
        case .untracked: .systemBlue
        case .added: .systemGreen
        case .deleted, .conflicted: .systemRed
        case .modified: .systemOrange
        case .renamed: .systemPurple
        }
    }
}

extension RepositoryStatus {
    var label: String {
        guard let branch else { return "" }
        return "⑂ " + branch + (ahead > 0 ? " ↑\(ahead)" : "") + (behind > 0 ? " ↓\(behind)" : "")
    }
}

extension WorkspaceViewController {
    func refreshGit(_ state: PaneState, invalidate: Bool) {
        state.gitTask?.cancel()
        guard !isClosed, state.deviceId == "local", !state.isArchive, !launchConfig.useMock,
              state.loadError == nil else { state.git = nil; return }
        let path = state.path
        let generation = state.loadGeneration
        state.gitTask = Task { [weak self, weak state] in
            // Collapse fast navigation and keep Git off the listing path.
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            let next = await RepositoryStatus.load(deviceID: "local", path: path, invalidate: invalidate)
            guard !Task.isCancelled, let self, let state, !self.isClosed,
                  state.loadGeneration == generation, state.deviceId == "local", state.path == path,
                  state.git != next else { return }
            state.git = next
            self.pane(for: state)?.updateGit()
            self.observeVisibleDirectories()
        }
    }
}
