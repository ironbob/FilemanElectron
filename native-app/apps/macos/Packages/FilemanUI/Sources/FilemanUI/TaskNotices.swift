import AppKit
import FilemanCoreFFI
import SwiftUI

/// The host occupies just the cards, leaving the rest of the file pane interactive.
@MainActor
final class TaskNotices: ObservableObject {
    struct Notice: Identifiable {
        let id: String
        let title: String
        let detail: String?
        let failed: Bool
        var undo: (() -> Void)?
        let reveal: (() -> Void)?
    }

    @Published private(set) var items = [Notice]()
    private weak var host: NSView?
    private var timers = [String: Task<Void, Never>]()

    func show(_ task: FileTaskSnapshot, in view: NSView, undo: (() -> Void)?, reveal: @escaping () -> Void) {
        let failure = task.error ?? task.progress.items.compactMap(\.error).first
        let detail = task.opType == .appInstall ? failure.map { InstallIssue.message($0) } : failure
        present(Notice(id: task.id, title: task.resultTitle, detail: detail,
                       failed: task.status == .failed, undo: undo, reveal: reveal), in: view)
    }

    func showMessage(_ title: String, in view: NSView) {
        present(Notice(id: UUID().uuidString, title: title, detail: nil,
                       failed: false, undo: nil, reveal: nil), in: view)
    }

    private func present(_ notice: Notice, in view: NSView) {
        if host == nil {
            let panel = NSHostingView(rootView: TaskNoticeList(model: self))
            panel.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(panel)
            NSLayoutConstraint.activate([
                panel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
                panel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14),
                panel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -28)
            ])
            host = panel
        }
        timers[notice.id]?.cancel()
        items.removeAll { $0.id == notice.id }
        if notice.undo != nil {
            for index in items.indices { items[index].undo = nil }
        }
        items.append(notice)
        if items.count > 3 { remove(items[0].id) }
        countdown(notice.id)
    }

    func countdown(_ id: String, paused: Bool = false) {
        timers.removeValue(forKey: id)?.cancel()
        guard !paused, items.contains(where: { $0.id == id }) else { return }
        timers[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.remove(id) }
        }
    }

    func remove(_ id: String) {
        timers.removeValue(forKey: id)?.cancel()
        items.removeAll { $0.id == id }
        if items.isEmpty { host?.removeFromSuperview(); host = nil }
    }

    func dismissTasks() {
        for item in items where item.reveal != nil { remove(item.id) }
    }

    func dismissAll() {
        for timer in timers.values { timer.cancel() }
        timers.removeAll()
        items.removeAll()
        host?.removeFromSuperview()
        host = nil
    }
}

private struct TaskNoticeList: View {
    @ObservedObject var model: TaskNotices

    var body: some View {
        VStack(spacing: 7) {
            ForEach(model.items) { item in
                let failed = item.failed
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(failed ? Color.red : Color.green)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).font(.headline).lineLimit(2).truncationMode(.middle)
                        if let detail = item.detail {
                            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 0)
                    if let undo = item.undo {
                        Button(L10n.t("tasks.toast.undo")) { model.remove(item.id); undo() }
                    }
                    if let reveal = item.reveal {
                        Button(L10n.t("tasks.toast.show")) { model.remove(item.id); reveal() }
                    }
                    Button { model.remove(item.id) } label: { Image(systemName: "xmark") }
                        .help(L10n.t("common.close"))
                }.padding(11).buttonStyle(.borderless)
                 .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                 .onHover { model.countdown(item.id, paused: $0) }
            }
        }.frame(idealWidth: 348, maxWidth: 372).fixedSize(horizontal: false, vertical: true)
    }
}
