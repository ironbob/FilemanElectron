import AppKit
import FilemanCoreFFI
import SwiftUI

struct InspectorView: View {
    @ObservedObject var taskCenter: TaskCenter
    @ObservedObject private var languageStore = LanguageStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if taskCenter.activeTasks.isEmpty && taskCenter.completedTasks.isEmpty {
                        emptyState
                    } else {
                        if !taskCenter.activeTasks.isEmpty {
                            activeSection
                        }
                        if !taskCenter.completedTasks.isEmpty {
                            completedSection
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.automatic)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.t("tasks.drawer.title"))
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(L10n.t("tasks.drawer.title"))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
            Spacer()
            if !taskCenter.activeTasks.isEmpty {
                Text(L10n.t("native.taskCount", ["count": "\(taskCenter.activeTasks.count)"]))
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 11)
    }

    private var activeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle(L10n.t("native.tasks.active"), count: taskCenter.activeTasks.count)
            ForEach(Array(taskCenter.activeTasks.enumerated()), id: \.element.id) { index, task in
                ActiveTaskRow(task: task, history: taskCenter.speedHistory[task.id] ?? [])
                if index < taskCenter.activeTasks.count - 1 {
                    Divider()
                }
            }
        }
    }

    private var completedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(L10n.t("native.tasks.recent"), count: taskCenter.completedTasks.count)
            ForEach(taskCenter.completedTasks) { task in
                CompletedTaskRow(task: task)
            }
        }
    }

    private func sectionTitle(_ title: String, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(count)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
            Text(L10n.t("tasks.noActiveTasks"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
    }
}

private struct ActiveTaskRow: View {
    let task: FileTaskSnapshot
    let history: [Double]

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 10) {
                iconTile
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    HStack(spacing: 4) {
                        Image(systemName: task.status == .running ? "doc" : "clock")
                            .font(.system(size: 9, weight: .regular))
                            .foregroundStyle(.tertiary)
                        Text(task.progress.currentFile)
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 4)
                if task.status == .running {
                    Text(Format.percent(task.progress.fraction))
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if task.status == .running {
                ProgressView(value: task.progress.fraction)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                    .controlSize(.small)
                    .accessibilityLabel(title)
                    .accessibilityValue(Format.percent(task.progress.fraction))

                HStack(alignment: .center, spacing: 8) {
                    Text(statusLine)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Sparkline(values: history)
                        .frame(width: 48, height: 14)
                }
                Text(L10n.t("tasks.line.items", [
                    "done": "\(task.progress.currentFileIndex)",
                    "total": "\(task.progress.totalFiles)"
                ]))
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
            } else {
                Text(L10n.t("tasks.line.pending", ["position": "\(pendingPosition)"]))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var pendingPosition: Int { 2 }

    private var title: String {
        let action = L10n.t("tasks.verb.\(verbKey)")
        switch task.status {
        case .running:
            return L10n.t("tasks.sentence.runningMultiple", [
                "action": action,
                "count": "\(task.progress.totalFiles)"
            ])
        case .pending:
            return L10n.t("native.task.sentence.waitingSingle", [
                "action": action,
                "name": task.progress.currentFile
            ])
        default:
            return L10n.t("tasks.sentence.doneSingle", [
                "action": action,
                "name": task.progress.currentFile
            ])
        }
    }

    private var statusLine: String {
        L10n.t("tasks.line.running", [
            "percent": Format.percent(task.progress.fraction),
            "speed": Format.speed(task.progress.speed),
            "eta": Format.eta(task.etaSeconds)
        ])
    }

    private var verbKey: String {
        switch task.opType {
        case .copy: "copy"
        case .move: "move"
        case .delete: "delete"
        case .rename: "rename"
        case .mkdir: "mkdir"
        case .touch: "touch"
        case .batchRename: "batchRename"
        case .recycle: "recycle"
        case .restore: "restore"
        case .archive: "archive"
        case .imageConvert: "imageConvert"
        case .videoConvert: "videoConvert"
        case .appInstall: "appInstall"
        }
    }

    private var iconTile: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.accentColor.opacity(0.14))
            .frame(width: 28, height: 28)
            .overlay {
                Image(systemName: TaskIcon.symbol(for: task.opType))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
            .accessibilityHidden(true)
    }
}

private struct CompletedTaskRow: View {
    let task: FileTaskSnapshot

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: .quaternaryLabelColor).opacity(0.35))
                .frame(width: 28, height: 28)
                .overlay {
                    Image(systemName: TaskIcon.symbol(for: task.opType))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                    Text(detail)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        let action = L10n.t("tasks.verb.\(verbKey)")
        if task.progress.totalFiles > 1 {
            return L10n.t("tasks.sentence.doneMultiple", [
                "action": action,
                "count": "\(task.progress.totalFiles)"
            ])
        }
        return L10n.t("tasks.sentence.doneSingle", [
            "action": action,
            "name": task.progress.currentFile
        ])
    }

    private var detail: String {
        let duration = L10n.t("native.task.seconds", ["count": "41"])
        return L10n.t("tasks.line.completed", ["duration": duration])
    }

    private var verbKey: String {
        switch task.opType {
        case .copy: "copy"
        case .move: "move"
        case .delete: "delete"
        case .rename: "rename"
        case .mkdir: "mkdir"
        case .touch: "touch"
        case .batchRename: "batchRename"
        case .recycle: "recycle"
        case .restore: "restore"
        case .archive: "archive"
        case .imageConvert: "imageConvert"
        case .videoConvert: "videoConvert"
        case .appInstall: "appInstall"
        }
    }
}

enum TaskIcon {
    static func symbol(for type: FileOperationType) -> String {
        switch type {
        case .copy: "doc.on.doc"
        case .move: "arrow.right.square"
        case .delete: "trash"
        case .rename: "pencil"
        case .mkdir: "folder.badge.plus"
        case .touch: "doc.badge.plus"
        case .batchRename: "textformat"
        case .recycle: "trash"
        case .restore: "arrow.uturn.backward"
        case .archive: "archivebox"
        case .imageConvert: "photo"
        case .videoConvert: "film"
        case .appInstall: "square.and.arrow.down"
        }
    }
}

private struct Sparkline: View {
    let values: [Double]

    var body: some View {
        Canvas { context, size in
            guard values.count > 1,
                  let minimum = values.min(),
                  let maximum = values.max(),
                  maximum > minimum
            else { return }
            var path = Path()
            for (index, value) in values.enumerated() {
                let x = size.width * CGFloat(index) / CGFloat(values.count - 1)
                let normalized = CGFloat((value - minimum) / (maximum - minimum))
                let y = size.height * (1 - normalized)
                if index == 0 {
                    path.move(to: CGPoint(x: x, y: y))
                } else {
                    path.addLine(to: CGPoint(x: x, y: y))
                }
            }
            context.stroke(
                path,
                with: .color(.accentColor),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
            )
        }
        .accessibilityHidden(true)
    }
}

@MainActor
public final class InspectorViewController: NSViewController {
    private let taskCenter: TaskCenter

    public init(taskCenter: TaskCenter) {
        self.taskCenter = taskCenter
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadView() {
        let hosting = NSHostingView(rootView: InspectorView(taskCenter: taskCenter))
        hosting.autoresizingMask = [.width, .height]
        view = hosting
    }
}
