import AppKit
import FilemanCoreFFI
import SwiftUI

extension FileTaskSnapshot {
    @MainActor var resultTitle: String {
        let exporting = opType == .archive && sourcePaths.first?.contains("::") == true
        let action = L10n.t("tasks.verb." + (exporting ? "copy" : opType.rawValue))
        let count = max(1, sourcePaths.count, progress.items.count)
        if status == .cancelled {
            return L10n.t("tasks.sentence.cancelled", ["action": action, "count": String(count)])
        }
        let skipped = progress.items.filter { $0.status == "skipped" }.count
        if skipped > 0, status == .completed {
            let note = L10n.t("tasks.result.skipped", ["count": String(skipped)])
            let done = progress.items.filter { $0.status == "completed" }.count
            if done == 0 { return action + " · " + note }
            return L10n.t("tasks.sentence.doneMultiple", ["action": action, "count": String(done)]) + " · " + note
        }
        let source = sourcePaths.first?.components(separatedBy: "::").last
        let name = source.map { ($0 as NSString).lastPathComponent } ?? progress.currentFile
        if count == 1 && !name.isEmpty {
            return L10n.t(status == .failed ? "tasks.sentence.failedSingle" : "tasks.sentence.doneSingle",
                          ["action": action, "name": name])
        }
        return L10n.t(status == .failed ? "tasks.sentence.failedMultiple" : "tasks.sentence.doneMultiple",
                      ["action": action, "count": String(count)])
    }
}

struct TaskResults: View {
    @ObservedObject private var appearance = AppearanceManager.shared
    let task: FileTaskSnapshot
    let locate: (ToolFile, Bool) -> Void
    @State private var allErrors = false

    private var from: String { task.sourceDeviceId ?? "local" }
    private var to: String { task.targetDeviceId ?? from }

    var body: some View {
        let items = task.progress.items
        let failures = items.filter { $0.status == "failed" || $0.error != nil }
        if let first = task.sourcePaths.first, first.hasPrefix("/") {
            endpoint("source", file: .init(deviceID: from, path: first), directory: false)
        }
        if let folder = task.targetPath, folder.hasPrefix("/"), task.opType != .appInstall {
            endpoint("target", file: .init(deviceID: to, path: folder), directory: task.opType != .rename)
        }
        HStack {
            if task.progress.totalBytes > 0 {
                Text(L10n.t("tasks.detail.size") + "  " + Format.bytes(task.progress.totalBytes))
            }
            if let end = task.completedAt {
                let seconds = max(0, Int(end.timeIntervalSince(task.createdAt)))
                Text(L10n.t("tasks.detail.duration") + "  " + L10n.t("native.task.seconds", ["count": String(seconds)]))
            }
        }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        if let error = task.error, !error.isEmpty, !failures.contains(where: { $0.error == error }) {
            Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
        }
        ForEach(Array(failures.prefix(allErrors ? failures.count : 3).enumerated()), id: \.offset) { _, item in
            VStack(alignment: .leading, spacing: 2) {
                if item.sourcePath.hasPrefix("/") {
                    Button(item.sourcePath) {
                        locate(.init(deviceID: from, path: item.sourcePath), false)
                    }.buttonStyle(.link).lineLimit(1).truncationMode(.middle).help(item.sourcePath)
                } else {
                    Text(item.sourcePath).lineLimit(1).truncationMode(.middle).help(item.sourcePath)
                }
                if let error = item.error {
                    Text(task.opType == .appInstall ? InstallIssue.message(error) : error)
                        .foregroundStyle(.red).textSelection(.enabled)
                }
            }.font(.caption)
        }
        if failures.count > 3 {
            Button {
                allErrors.toggle()
            } label: {
                Label(L10n.t("tasks.detail.viewAll", ["count": String(failures.count)]),
                      systemImage: allErrors ? "chevron.up" : "chevron.down")
            }.buttonStyle(.link).font(.caption)
        }
        if !items.isEmpty {
            DisclosureGroup(L10n.t("native.tasks.items", ["count": String(items.count)])) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    let finished = item.status == "completed"
                    let skipped = item.status == "skipped"
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: finished ? "checkmark.circle.fill" :
                                skipped ? "arrow.forward.circle" : item.status == "cancelled" ? "stop.circle" : "exclamationmark.circle")
                            .foregroundStyle(finished ? Color.green : skipped ? Color.secondary : Color.orange)
                        if finished, let target = item.targetPath, target.hasPrefix("/"), task.opType != .appInstall {
                            Button((target as NSString).lastPathComponent) {
                                locate(.init(deviceID: to, path: target), false)
                            }.buttonStyle(.link).lineLimit(1).truncationMode(.middle).help(target)
                        } else {
                            Text((item.sourcePath as NSString).lastPathComponent)
                                .lineLimit(1).truncationMode(.middle)
                                .help(item.error.map { task.opType == .appInstall ? InstallIssue.message($0) : $0 }
                                      ?? (skipped ? L10n.t("native.tasks.skipItem") : item.sourcePath))
                        }
                        Spacer(minLength: 0)
                    }.padding(.top, 3)
                }
            }.font(.caption)
        }
    }

    private func endpoint(_ key: String, file: ToolFile, directory: Bool) -> some View {
        Button { locate(file, directory) } label: {
            Label {
                Text(L10n.t("native.tasks." + key) + "  " + file.path).lineLimit(1).truncationMode(.middle)
            } icon: {
                if let image = ThemeAssets.shared.symbol(directory ? .folder : .doc) {
                    Image(nsImage: image).resizable().frame(width: 14, height: 14)
                } else {
                    Image(systemName: directory ? "folder" : "doc")
                }
            }
            .foregroundStyle(Color(nsColor: appearance.theme.accent))
        }.buttonStyle(.plain).font(.caption).help(file.path).contextMenu {
            Button(L10n.t("tasks.drawer.copyPath")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.path, forType: .string)
            }
        }
    }
}
