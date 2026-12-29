import AppKit
import Combine
import FilemanCoreFFI
import Foundation

extension Notification.Name {
    static let filemanTaskFinished = Notification.Name("fileman.taskFinished")
    static let filemanHistoryCleared = Notification.Name("fileman.historyCleared")
}

/// Main-actor projection of the Core throttled task event bus. Snapshots already
/// arrive coalesced at ~100 ms; SwiftUI and the toolbar capsule only observe this
/// small diffed state instead of touching Core.
@MainActor
public final class TaskCenter: ObservableObject {
    @Published public private(set) var tasks: [FileTaskSnapshot] = []
    @Published public private(set) var overallProgress: Double = 0
    @Published public private(set) var runningCount: Int = 0
    @Published public private(set) var pendingCount: Int = 0
    @Published public private(set) var speedHistory: [String: [Double]] = [:]

    @Published public private(set) var queuePaused = false
    @Published var managementError: String?
    public var onUpdate: (() -> Void)?

    private var submissions = 0
    public var hasUnfinishedFileOperations: Bool {
        canManage && (submissions > 0 || hasActiveTasks || (core as? LiveFilemanCore)?.hasActiveTasks == true)
    }

    // Register before scheduling async work so even an immediate Cmd-Q is safe.
    func submit(_ action: @escaping @MainActor () async -> Void) {
        submissions += 1
        Task {
            defer { submissions -= 1 }
            await action()
        }
    }

    var canManage: Bool { !(core is DemoCoreClient) }
    @Published private var retrying = Set<String>()

    func canRetry(_ task: FileTaskSnapshot) -> Bool {
        !retrying.contains(task.id) && (task.status == .failed || task.status == .cancelled || task.status == .completed) && (core as? LiveFilemanCore)?.canRetry(task.id) == true
    }

    func retry(_ task: FileTaskSnapshot) {
        guard let live = core as? LiveFilemanCore, canRetry(task) else { return }
        let required = live.retryRequiresPassword(task.id)
        var password: String?
        if task.status == .completed || task.opType == .appInstall || task.opType == .imageConvert || task.opType == .archive {
            let question = NSAlert()
            question.messageText = L10n.t(task.status == .completed ? "tasks.row.reexecute" : "tasks.row.retry")
            question.informativeText = L10n.t("native.tasks.replayHint") + "\n" + task.sourcePaths.prefix(4).joined(separator: "\n")
            let field = NSSecureTextField(frame: .init(x: 0, y: 0, width: 310, height: 26))
            if required || (task.opType == .archive && task.status == .failed) {
                field.placeholderString = L10n.t(required ? "native.archive.key" : "native.archive.retryKey")
                question.accessoryView = field
                question.window.initialFirstResponder = field
            }
            question.addButton(withTitle: L10n.t("native.file.cancel"))
            question.addButton(withTitle: L10n.t("native.file.confirm"))
            guard question.runModal() == .alertSecondButtonReturn else { return }
            password = field.stringValue.isEmpty ? nil : field.stringValue
            field.stringValue = ""
            if required && password == nil { NSSound.beep(); return }
        }
        guard retrying.insert(task.id).inserted else { return }
        submit { [weak self, password] in
            defer {
                self?.retrying.remove(task.id)
                NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
            }
            do { _ = try await live.retry(task.id, password: password) }
            catch CoreError.cancelled { return }
            catch {
                let alert = NSAlert()
                alert.messageText = L10n.t("native.file.failed")
                if case CoreError.io(let detail) = error {
                    alert.informativeText = task.opType == .appInstall ? InstallIssue.message(detail) : detail
                }
                else { alert.informativeText = error.localizedDescription }
                alert.runModal()
            }
        }
    }

    func cancel(_ id: String) { core.cancelTask(id) }

    func cancelActive(_ confirmed: Set<String>) {
        for item in activeTasks where confirmed.contains(item.id) { cancel(item.id) }
    }
    func toggleQueue() {
        managementError = nil
        do {
            try core.setPaused(!queuePaused)
            queuePaused.toggle()
        } catch { managementError = inspectionError(error) }
    }

    func clearHistory() {
        managementError = nil
        do {
            try core.clearHistory()
            NotificationCenter.default.post(name: .filemanHistoryCleared, object: self)
        } catch { managementError = inspectionError(error) }
    }

    private let core: FilemanCoreClient
    private var streamTask: Task<Void, Never>?

    public init(core: FilemanCoreClient) {
        self.core = core
    }

    deinit {
        streamTask?.cancel()
    }

    public func start() {
        guard streamTask == nil else { return }
        if let live = core as? LiveFilemanCore {
            do { queuePaused = try live.isQueuePaused() }
            catch { managementError = inspectionError(error) }
        }
        streamTask = Task { [weak self, core] in
            let updates = core.taskUpdates()
            for await snapshot in updates {
                guard !Task.isCancelled else { break }
                self?.apply(snapshot)
            }
        }
    }

    public func stop() {
        streamTask?.cancel()
        streamTask = nil
    }

    public var runningTasks: [FileTaskSnapshot] {
        tasks.filter { $0.status == .running }
    }

    public var pendingTasks: [FileTaskSnapshot] {
        tasks.filter { $0.status == .pending }
    }

    public var completedTasks: [FileTaskSnapshot] {
        tasks.filter { $0.status != .running && $0.status != .pending }
    }

    public var activeTasks: [FileTaskSnapshot] {
        tasks.filter { $0.status == .running || $0.status == .pending }
    }

    public var hasActiveTasks: Bool {
        runningCount > 0 || pendingCount > 0
    }

    private var receivedSnapshot = false
    private func apply(_ snapshot: [FileTaskSnapshot]) {
        let previous = Dictionary(tasks.map { ($0.id, $0.status) }, uniquingKeysWith: { _, status in status })
        // History is newest first. Deliver coalesced terminal events oldest first
        // so the newest failure and the newest undoable operation stay current.
        let finished = receivedSnapshot ? snapshot.reversed().filter {
            ($0.status == .failed || $0.status == .completed) && previous[$0.id] != $0.status
        } : []
        receivedSnapshot = true
        tasks = snapshot
        let running = snapshot.filter { $0.status == .running }
        let pending = snapshot.filter { $0.status == .pending }
        runningCount = running.count
        pendingCount = pending.count

        var totalBytes: UInt64 = 0
        var transferred: UInt64 = 0
        for task in running {
            totalBytes &+= task.progress.totalBytes
            transferred &+= task.progress.bytesTransferred
        }
        if totalBytes > 0 {
            overallProgress = min(1, max(0, Double(transferred) / Double(totalBytes)))
        } else {
            overallProgress = 0
        }

        var history = speedHistory
        var liveIDs = Set<String>()
        for task in running {
            liveIDs.insert(task.id)
            var samples = history[task.id] ?? []
            samples.append(task.progress.speed)
            if samples.count > 28 {
                samples.removeFirst(samples.count - 28)
            }
            history[task.id] = samples
        }
        for key in history.keys where !liveIDs.contains(key) {
            history.removeValue(forKey: key)
        }
        speedHistory = history
        onUpdate?()
        if canManage {
            for task in finished {
                NotificationCenter.default.post(name: .filemanTaskFinished, object: self, userInfo: ["task": task])
            }
        }
    }
}
