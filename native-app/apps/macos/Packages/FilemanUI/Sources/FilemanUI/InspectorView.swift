import AppKit
import FilemanCoreFFI
import SwiftUI

@MainActor
final class TaskDrawerState: ObservableObject {
    @Published var history = false
    @Published var selected: String?
    @Published var expanded = Set<String>()
    @Published var focusRequest = UUID()
    var close: (() -> Void)?
    var onInteraction: (() -> Void)?

    func focus() { focusRequest = UUID() }

    func toggle(_ id: String) {
        onInteraction?()
        selected = id
        if !expanded.insert(id).inserted { expanded.remove(id) }
    }
}

struct InspectorView: View {
    @ObservedObject var taskCenter: TaskCenter
    @ObservedObject var drawer: TaskDrawerState
    @ObservedObject private var appearance = AppearanceManager.shared
    let locate: (ToolFile, Bool) -> Void
    @ObservedObject private var languageStore = LanguageStore.shared
    @State private var cancelling = Set<String>()
    @FocusState private var focused: Bool

    private var rows: [FileTaskSnapshot] {
        if !drawer.history { return taskCenter.activeTasks }
        return taskCenter.completedTasks.sorted { ($0.completedAt ?? $0.createdAt) > ($1.completedAt ?? $1.createdAt) }
    }

    private func day(_ task: FileTaskSnapshot) -> String {
        let calendar = Calendar.current
        let date = task.completedAt ?? task.createdAt
        let today = calendar.startOfDay(for: Date())
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: today).day ?? 0
        if days < 1 { return "today" }
        if days == 1 { return "yesterday" }
        return days <= 7 ? "week" : "earlier"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if let error = taskCenter.managementError {
                HStack {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    Spacer()
                    Button { taskCenter.managementError = nil } label: { Image(systemName: "xmark") }
                        .help(L10n.t("common.close"))
                }.padding(.horizontal, 12).padding(.bottom, 8)
            }
            Divider()
            results
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .tint(Color(nsColor: appearance.theme.accent))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.t("tasks.drawer.title"))
        .simultaneousGesture(TapGesture().onEnded { drawer.onInteraction?() })
        .alert(L10n.t("tasks.drawer.cancelAllTitle"), isPresented: Binding(
            get: { !cancelling.isEmpty }, set: { if !$0 { cancelling = [] } }
        ), presenting: cancelling) { ids in
            Button(L10n.t("native.file.cancel"), role: .cancel) {}
            Button(L10n.t("tasks.drawer.cancelAll"), role: .destructive) { taskCenter.cancelActive(ids) }
        } message: { ids in
            Text(L10n.t("tasks.drawer.cancelAllMessage", ["count": String(ids.count)]))
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                if appearance.theme.illustrated, let crest = ThemeAssets.shared.symbol(.crest) {
                    Image(nsImage: crest).resizable().frame(width: 26, height: 26).accessibilityHidden(true)
                }
                Text(L10n.t("tasks.drawer.title")).font(.headline)
                Spacer()
                if taskCenter.canManage {
                    if drawer.history && !taskCenter.completedTasks.isEmpty {
                        Button { taskCenter.clearHistory() } label: { Image(systemName: "clear") }
                            .help(L10n.t("tasks.drawer.clearHistory"))
                    }
                    Menu {
                        Button(L10n.t(taskCenter.queuePaused ? "tasks.drawer.resumeQueue" : "tasks.drawer.pauseQueue")) {
                            taskCenter.toggleQueue()
                        }
                        Button(L10n.t("tasks.drawer.cancelAll"), role: .destructive) {
                            cancelling = Set(taskCenter.activeTasks.map(\.id))
                        }.disabled(taskCenter.activeTasks.isEmpty)
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize().help(L10n.t("tasks.drawer.more"))
                }
                Button { drawer.close?() } label: { Image(systemName: "xmark") }
                    .help(L10n.t("tasks.drawer.closeTip"))
            }.buttonStyle(.borderless)
            Picker("", selection: Binding(get: { drawer.history }, set: { history in
                drawer.onInteraction?()
                drawer.history = history
                drawer.selected = nil
                focused = true
            })) {
                Text(L10n.t("tasks.tab.active") + "  \(taskCenter.activeTasks.count)").tag(false)
                Text(L10n.t("tasks.tab.history") + "  \(taskCenter.completedTasks.count)").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if taskCenter.queuePaused {
                HStack {
                    Text(L10n.t("tasks.drawer.queuePausedHint")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(L10n.t("native.file.resume")) { taskCenter.toggleQueue() }.controlSize(.small)
                }
            }
        }.padding(12)
    }

    private var results: some View {
        let tasks = rows
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if tasks.isEmpty {
                        emptyState
                    } else if drawer.history {
                        ForEach(["today", "yesterday", "week", "earlier"], id: \.self) { key in
                            let group = tasks.filter { day($0) == key }
                            if !group.isEmpty {
                                sectionTitle(L10n.t("tasks.group." + key), count: group.count).padding(.top, 6)
                                ForEach(group) { task in row(task, active: false) }
                            }
                        }
                        Text(L10n.t("tasks.group.cap")).font(.caption).foregroundStyle(.tertiary)
                    } else {
                        ForEach(tasks) { task in row(task, active: true) }
                    }
                }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            }
            .focusable().focused($focused).focusEffectDisabled()
            .onKeyPress(.downArrow) { move(1, in: tasks) }
            .onKeyPress(.upArrow) { move(-1, in: tasks) }
            .onKeyPress(.return) {
                guard let id = drawer.selected, tasks.contains(where: { $0.id == id }) else { return .ignored }
                drawer.toggle(id)
                return .handled
            }
            .onKeyPress(.escape) { drawer.close?(); return .handled }
            .onChange(of: drawer.selected) { _, id in
                if let id { proxy.scrollTo(id) }
            }
            .onChange(of: drawer.focusRequest) { _, _ in
                DispatchQueue.main.async {
                    focused = true
                    if let id = drawer.selected { proxy.scrollTo(id, anchor: .center) }
                }
            }
            .onChange(of: taskCenter.tasks.map(\.id)) { _, ids in
                drawer.expanded.formIntersection(ids)
            }
            .onChange(of: tasks.map(\.id)) { _, ids in
                if let id = drawer.selected, !ids.contains(id) { drawer.selected = nil }
            }
        }
    }

    private func move(_ delta: Int, in tasks: [FileTaskSnapshot]) -> KeyPress.Result {
        guard !tasks.isEmpty else { return .handled }
        drawer.onInteraction?()
        let current = tasks.firstIndex { $0.id == drawer.selected }
        let next = current.map { min(tasks.count - 1, max(0, $0 + delta)) } ?? 0
        drawer.selected = tasks[next].id
        return .handled
    }

    private func row(_ task: FileTaskSnapshot, active: Bool) -> some View {
        let expanded = drawer.expanded.contains(task.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                Button {
                    drawer.toggle(task.id)
                    focused = true
                } label: {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.caption2).foregroundStyle(.secondary).frame(width: 9, height: 19)
                        if active {
                            ActiveTaskRow(task: task, history: taskCenter.speedHistory[task.id] ?? [],
                                pendingPosition: taskCenter.pendingTasks.firstIndex(where: { $0.id == task.id })
                                    .map { $0 + 1 } ?? 1)
                        } else {
                            CompletedTaskRow(task: task)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
                if active && taskCenter.canManage {
                    Button { taskCenter.cancel(task.id) } label: { Image(systemName: "xmark.circle") }
                        .help(L10n.t("tasks.row.cancel")).buttonStyle(.borderless)
                } else if !active {
                    if let url = finderTarget(task) {
                        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                            Image(systemName: "magnifyingglass")
                        }.help(L10n.t("tasks.row.showInFinder")).buttonStyle(.borderless)
                    }
                    if taskCenter.canRetry(task) {
                        Button { taskCenter.retry(task) } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless).help(L10n.t(task.status == .completed ? "tasks.row.reexecute" : "tasks.row.retry"))
                    }
                }
            }
            if expanded {
                TaskResults(task: task, locate: locate)
            }
        }.padding(7)
         .background(drawer.selected == task.id ? Color.accentColor.opacity(0.13) : Color.clear,
                     in: RoundedRectangle(cornerRadius: 7))
         .id(task.id)
    }

    private func finderTarget(_ task: FileTaskSnapshot) -> URL? {
        guard task.status == .completed, task.opType != .appInstall,
              (task.targetDeviceId ?? task.sourceDeviceId ?? "local") == "local",
              let path = task.progress.items.first(where: { $0.status == "completed" && $0.targetPath != nil })?.targetPath ?? task.targetPath,
              path.hasPrefix("/"), !path.contains("::") else { return nil }
        return URL(fileURLWithPath: path)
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
            Text(L10n.t(drawer.history ? "tasks.noHistory" : "tasks.noActiveTasks"))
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
    @ObservedObject private var appearance = AppearanceManager.shared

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
                TransferMeter(value: task.progress.fraction, theme: appearance.theme)
                    .accessibilityLabel(title)
                    .accessibilityValue(Format.percent(task.progress.fraction))

                HStack(alignment: .center, spacing: 8) {
                    Text(statusLine)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
                if task.progress.currentPercent == nil, history.count > 1 {
                    Sparkline(values: history)
                        .stroke(Color(nsColor: appearance.theme.accent),
                                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .frame(height: appearance.theme.themed ? 32 : 14)
                        .background(Color(nsColor: appearance.theme.accent).opacity(0.05))
                        .accessibilityHidden(true)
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

    let pendingPosition: Int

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
        if let percent = task.progress.currentPercent {
            if task.opType == .appInstall {
                return percent == 100 ? L10n.t("native.install.running") :
                    L10n.t("native.install.progress", ["percent": String(percent)])
            }
            return L10n.t("native.video.progress", ["percent": String(percent)])
        }
        return L10n.t("tasks.line.running", [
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

    private var iconTile: some View { TaskBadge(type: task.opType) }
}

private struct TaskBadge: View {
    let type: FileOperationType
    @ObservedObject private var appearance = AppearanceManager.shared

    private var kind: ThemeFile? {
        switch type {
        case .copy: .copy
        case .archive: .archive
        case .recycle, .delete: .trash
        case .imageConvert: .image
        case .videoConvert: .video
        case .mkdir: .folder
        case .touch: .document
        case .appInstall: .download
        default: nil
        }
    }

    var body: some View {
        let tint = Color(nsColor: appearance.theme.accent)
        Group {
            if let kind, let icon = ThemeAssets.shared.file(kind) {
                Image(nsImage: icon).resizable()
            } else {
                RoundedRectangle(cornerRadius: appearance.theme.radius).fill(tint.opacity(0.14))
                    .overlay { Image(systemName: TaskIcon.symbol(for: type)).foregroundStyle(tint) }
            }
        }.frame(width: 30, height: 30).accessibilityHidden(true)
    }
}

private struct TransferMeter: View {
    let value: Double
    let theme: FilemanTheme

    var body: some View {
        if theme.themed {
            GeometryReader { proxy in
                let width = proxy.size.width * min(1, max(0, value))
                let tint = Color(nsColor: theme.accent)
                let end = Color(nsColor: theme.end)
                ZStack(alignment: .leading) {
                    Capsule().fill(tint.opacity(0.15))
                    if theme.mode == .mech {
                        Canvas { context, size in
                            for x in stride(from: CGFloat.zero, to: width, by: 10) {
                                let bar = CGRect(x: x, y: 0, width: min(8, width - x), height: size.height)
                                context.fill(Path(bar), with: .color(tint))
                            }
                        }
                    } else {
                        Capsule().fill(LinearGradient(colors: [tint, end], startPoint: .leading, endPoint: .trailing))
                            .frame(width: width)
                    }
                }.frame(height: 7)
                .overlay(alignment: .leading) {
                    if theme.illustrated, let image = ThemeAssets.shared.symbol(.crest) {
                        Image(nsImage: image).resizable().frame(width: 26, height: 26)
                            .offset(x: width - 13)
                    }
                }.position(x: proxy.size.width / 2, y: proxy.size.height / 2)
            }.frame(height: theme.illustrated ? 16 : 8)
        } else {
            ProgressView(value: value).progressViewStyle(.linear).controlSize(.small)
        }
    }
}

private struct CompletedTaskRow: View {
    let task: FileTaskSnapshot

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            TaskBadge(type: task.opType)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    Image(systemName: task.status == .completed ? "checkmark.circle.fill" :
                            task.status == .cancelled ? "stop.circle" : "exclamationmark.circle")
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

    private var title: String { task.resultTitle }

    private var detail: String {
        if task.status == .cancelled { return L10n.t("native.file.cancelled") }
        if task.status == .failed, task.opType == .appInstall,
           let code = task.progress.items.compactMap(\.error).first { return InstallIssue.message(code) }
        if task.status == .failed { return task.error ?? L10n.t("native.file.failed") }
        let seconds = Int((task.completedAt ?? task.createdAt).timeIntervalSince(task.createdAt))
        let duration = L10n.t("native.task.seconds", ["count": String(max(0, seconds))])
        return L10n.t("tasks.line.completed", ["duration": duration])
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

private struct Sparkline: Shape {
    let values: [Double]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard values.count > 1, let minimum = values.min(), let maximum = values.max(),
              maximum > minimum else { return path }
        for (index, value) in values.enumerated() {
            let x = rect.minX + rect.width * CGFloat(index) / CGFloat(values.count - 1)
            let y = rect.maxY - rect.height * CGFloat((value - minimum) / (maximum - minimum))
            let point = CGPoint(x: x, y: y)
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }
}

@MainActor
public final class InspectorViewController: NSViewController {
    private let taskCenter: TaskCenter
    let drawer = TaskDrawerState()
    weak var workspace: WorkspaceViewController?

    public init(taskCenter: TaskCenter) {
        self.taskCenter = taskCenter
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadView() {
        let hosting = NSHostingView(rootView: InspectorView(taskCenter: taskCenter, drawer: drawer) { [weak self] file, directory in
            guard let workspace = self?.workspace, !workspace.isClosed else { return }
            guard let device = workspace.bootstrap.devices.first(where: { $0.id == file.deviceID }),
                  device.status == .connected else {
                workspace.showFailure(CoreError.deviceOffline(deviceId: file.deviceID))
                return
            }
            if directory {
                workspace.openSidebarTab(.init(id: "task." + file.path, kind: .favorite, deviceId: file.deviceID,
                                               path: file.path), split: false)
            } else {
                workspace.revealToolFile(file)
            }
        })
        let root = ThemeSurface(.inspector)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(hosting)
        let top = hosting.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor)
        root.inset = top
        NSLayoutConstraint.activate([
            top,
            hosting.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            hosting.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        view = root
    }
}
