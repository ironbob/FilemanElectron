import AppKit
import FilemanCoreFFI

extension LiveWorkspaceVerification {
    static func verifyTransferConflict(_ controller: MainWindowController, source: URL, fixture: URL) async throws {
        let workspace = controller.workspaceViewController
        let state = workspace.activeState
        let original = fixture.appending(path: "中文.txt")
        let duplicate = fixture.appending(path: "中文 2.txt")
        let local = source.appending(path: "中文.txt")
        let old = Data("old".utf8), new = Data("new content".utf8)
        try old.write(to: original, options: .withoutOverwriting)
        try new.write(to: local, options: .withoutOverwriting)
        defer {
            for file in [original, duplicate, local] { try? FileManager.default.removeItem(at: file) }
        }
        for code in [1000, 1002, 1001, 1003] {
            try await eventually("Ready to transfer") { controller.window?.attachedSheet == nil && !state.isLoading }
            workspace.submit(.init(.copy, targetDeviceID: state.deviceId, paths: [local.path],
                                   destination: "/sdcard"), selectIn: state)
            try await eventually("Transfer conflict") { controller.window?.attachedSheet != nil }
            guard let window = controller.window, let sheet = window.attachedSheet else { throw Failure("Missing prompt") }
            window.endSheet(sheet, returnCode: .init(rawValue: code))
            try await eventually("Confirm transfer") {
                !workspace.taskCenter.hasUnfinishedFileOperations && !state.isLoading && window.attachedSheet == nil
            }
            guard try Data(contentsOf: original) == (code == 1003 ? new : old),
                  try Data(contentsOf: local) == new else { throw Failure("Wrong transfer result \(code)") }
            if code == 1001 {
                guard try Data(contentsOf: duplicate) == new else { throw Failure("Missing renamed file") }
                try FileManager.default.removeItem(at: duplicate)
            } else if FileManager.default.fileExists(atPath: duplicate.path) {
                throw Failure("Unexpected duplicate \(code)")
            }
        }
        print("FILEMAN_TRANSFER_CONFLICT_UI_PASS cancel skip rename replace")
    }
}
