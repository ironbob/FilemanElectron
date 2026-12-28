import AppKit
import FilemanCoreFFI
import SwiftUI

@MainActor @Observable
final class TaggedFiles: WorkspaceTool {
    let root = ToolFile(path: "/")
    let tag: FileColorTag
    private let core: LiveFilemanCore
    private weak var workspace: WorkspaceViewController?
    private var task: Task<Void, Never>?
    private(set) var groups = [Group]()
    private(set) var message = ""
    var title: String { L10n.t("native.sidebar.tags") + " · " + L10n.t("native.sidebar.tag." + tag.rawValue) }
    var running: Bool { task != nil }

    struct Group: Identifiable {
        let id: String
        let name: String
        let paths: [String]
        let failure: String?
    }

    init(core: LiveFilemanCore, tag: FileColorTag) {
        self.core = core
        self.tag = tag
    }

    func controller(in workspace: WorkspaceViewController) -> NSViewController {
        self.workspace = workspace
        return NSHostingController(rootView: TagResults(model: self))
    }

    func close() {
        task?.cancel()
        task = nil
        workspace = nil
    }

    func reveal(_ group: Group, _ path: String) {
        workspace?.revealToolFile(.init(deviceID: group.id, path: path))
    }

    func reload() {
        guard workspace != nil else { return }
        task?.cancel()
        groups = []
        message = ""
        task = Task {
            defer { if !Task.isCancelled { self.task = nil } }
            do {
                let devices = try await core.listDevices()
                for device in devices where device.status == .connected {
                    guard !Task.isCancelled else { return }
                    do {
                        let paths = try await core.taggedPaths(deviceID: device.id, tag: tag)
                        guard !Task.isCancelled else { return }
                        if !paths.isEmpty {
                            groups.append(.init(id: device.id, name: device.name, paths: paths, failure: nil))
                        }
                    } catch {
                        guard !Task.isCancelled else { return }
                        groups.append(.init(id: device.id, name: device.name, paths: [], failure: inspectionError(error)))
                    }
                }
                if !Task.isCancelled && groups.isEmpty { message = L10n.t("native.tags.empty") }
            } catch {
                if !Task.isCancelled { message = inspectionError(error) }
            }
        }
    }
}

private struct TagResults: View {
    let model: TaggedFiles
    var body: some View {
        VStack {
            HStack {
                Circle().fill(model.tag.swiftUIColor).frame(width: 12, height: 12)
                Text(model.title).font(.headline)
                Spacer()
                if model.running { ProgressView().controlSize(.small) }
                Button(L10n.t("native.file.refresh")) { model.reload() }
            }
            if !model.message.isEmpty { Text(model.message).foregroundStyle(.secondary) }
            List {
                ForEach(model.groups) { group in
                    Section(group.name + " · \(group.paths.count)") {
                        if let failure = group.failure { Text(failure).foregroundStyle(.secondary) }
                        ForEach(group.paths, id: \.self) { path in
                            Button { model.reveal(group, path) } label: {
                                HStack {
                                    Text(path).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Image(systemName: "arrow.up.forward.square")
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).help(L10n.t("native.cmp.reveal"))
                        }
                    }
                }
            }
        }
        .padding()
        .onAppear { model.reload() }
        .themePanel()
        .onReceive(NotificationCenter.default.publisher(for: .filemanMetadataChanged)) { _ in model.reload() }
    }
}
