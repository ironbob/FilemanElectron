import AppKit
import FilemanCoreFFI
import SwiftUI

struct QuickLookHeader: View {
    @ObservedObject private var appearance = AppearanceManager.shared
    let entry: FileEntry
    let index: Int
    let total: Int
    let step: (Int) -> Void
    let full: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: close) { Image(systemName: "xmark.circle.fill") }
                    .help(L10n.t("preview.quickLook.closeTip"))
                Button { step(-1) } label: { Image(systemName: "chevron.left") }
                    .disabled(index == 0).help(L10n.t("preview.quickLook.prevTip"))
                Button { step(1) } label: { Image(systemName: "chevron.right") }
                    .disabled(index + 1 >= total).help(L10n.t("preview.quickLook.nextTip"))
                Text(L10n.t("preview.quickLook.itemOfTotal", ["index": String(index + 1), "total": String(total)]))
                    .font(.caption.monospacedDigit()).foregroundStyle(Color(nsColor: appearance.theme.secondary)).fixedSize()
                Text(entry.name).lineLimit(1).truncationMode(.middle).help(entry.path)
                Spacer(minLength: 0)
                if entry.kind == .file {
                    Button(L10n.t("preview.quickLook.openFullPreview"), action: full).controlSize(.small)
                }
            }.padding(.horizontal, 14).frame(height: 44)
            Divider()
        }
        .foregroundStyle(Color(nsColor: appearance.theme.ink))
        .themePanel()
    }
}

struct QuickLookFallback: View {
    let entry: FileEntry
    let error: String?
    let local: Bool
    let system: () -> Void

    private var detail: String {
        if let error { return error }
        if entry.kind == .dir { return L10n.t("preview.quickLook.unsupportedFolderDesc") }
        if FileKindRegistry.resolve(entry.name) == nil { return L10n.t("preview.quickLook.unsupportedUnknownDesc") }
        return L10n.t("preview.quickLook.unsupportedDesc")
    }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: entry.kind == .dir ? "folder" : "doc").font(.system(size: 50)).foregroundStyle(.secondary)
            Text(L10n.t("preview.quickLook.unsupportedTitle", ["name": entry.name]))
                .font(.headline).lineLimit(2).truncationMode(.middle)
            Text(detail).foregroundStyle(.secondary)
            if local {
                HStack {
                    Button(L10n.t("preview.quickLook.systemQuickLook"), action: system)
                    Button(L10n.t("preview.quickLook.revealInFinder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
                    }
                }
            }
        }.multilineTextAlignment(.center).padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
            .themePanel()
    }
}
