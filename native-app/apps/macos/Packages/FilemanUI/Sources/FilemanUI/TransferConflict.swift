import AppKit
import FilemanCoreFFI

extension WorkspaceViewController {
    func chooseConflictStrategy(_ review: ReviewedTransfer, targetID: String) async throws -> ConflictStrategy {
        guard !isClosed else { throw CoreError.cancelled }
        guard !review.conflicts.isEmpty else { return .rename }
        guard let window = view.window else { throw CoreError.cancelled }
        // Concurrent drops may finish reviewing while an earlier sheet is open.
        // Each review has its own list of conflicts and needs its own decision.
        while window.attachedSheet != nil {
            guard !isClosed, view.window === window else { throw CoreError.cancelled }
            try await Task.sleep(for: .milliseconds(120))
        }
        guard !isClosed, view.window === window, !Task.isCancelled else { throw CoreError.cancelled }
        let alert = NSAlert()
        alert.alertStyle = .warning
        let name = bootstrap.devices.first { $0.id == targetID }?.name ?? targetID
        alert.messageText = L10n.t("native.transfer.title", ["count": String(review.conflicts.count), "name": name])
        let message = L10n.t(review.canReplace ? "native.transfer.warning" : "native.transfer.restricted")
        var paths = Array(review.conflicts.prefix(5))
        if review.conflicts.count > 5 { paths.append("…") }
        alert.informativeText = message + "\n\n" + paths.joined(separator: "\n")
        alert.addButton(withTitle: L10n.t("native.file.cancel"))
        alert.addButton(withTitle: L10n.t("native.transfer.both"))
        alert.addButton(withTitle: L10n.t("native.transfer.skip"))
        if review.canReplace {
            alert.addButton(withTitle: L10n.t("native.transfer.replace")).hasDestructiveAction = true
        }
        let choice = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
        }
        guard !isClosed else { throw CoreError.cancelled }
        switch choice {
        case .alertSecondButtonReturn: return .rename
        case .alertThirdButtonReturn: return .skip
        case NSApplication.ModalResponse(rawValue: 1003) where review.canReplace: return .overwrite
        default: throw CoreError.cancelled
        }
    }
}
