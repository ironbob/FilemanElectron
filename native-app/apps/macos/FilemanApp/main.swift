import AppKit
import FilemanUI

let application = NSApplication.shared
// Verification must never fall through into a normal launch, even when
// language or appearance flags accompany the verification switch.
let verifyThemes = CommandLine.arguments.dropFirst().contains("--verify-themes")
if verifyThemes || CommandLine.arguments.dropFirst().contains("--verify-local") {
    application.setActivationPolicy(.prohibited)
    Task { @MainActor in
        do {
            if verifyThemes {
                try await LiveWorkspaceVerification.verifyThemes()
            } else {
                try await LiveWorkspaceVerification.run()
            }
            exit(0)
        } catch {
            print("FILEMAN_LOCAL_FAIL \(error)")
            exit(1)
        }
    }
    application.run()
}
let appDelegate = AppDelegate()
application.delegate = appDelegate
application.setActivationPolicy(.regular)
application.run()
