import AppKit
import FilemanCoreFFI
import SwiftUI

@MainActor @Observable
final class NameSearch: WorkspaceTool {
    let root: ToolFile
    private let core: LiveFilemanCore
    private weak var workspace: WorkspaceViewController?
    private var worker: Task<Void, Never>?
    var pattern = ""
    var extensions = ""
    var hidden: Bool
    var useIndex = false
    private(set) var paths = [String]()
    private(set) var skipped = 0
    private(set) var message = ""
    private let limit = 500

    init(core: LiveFilemanCore, root: ToolFile, hidden: Bool) {
        self.root = root
        self.core = core
        self.hidden = hidden
    }

    var title: String { L10n.t("native.file.searchNames") }
    var running: Bool { worker != nil }

    func controller(in workspace: WorkspaceViewController) -> NSViewController {
        self.workspace = workspace
        return NSHostingController(rootView: NameSearchView(model: self))
    }

    func reveal(_ path: String) {
        workspace?.revealToolFile(.init(deviceID: root.deviceID, path: path))
    }

    func close() {
        cancel()
        workspace = nil
    }

    func cancel() {
        worker?.cancel()
        worker = nil
        message = L10n.t("grep.cancelled")
    }

    func start() {
        guard !running, workspace != nil else { return }
        let term = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = Set(extensions.lowercased().split(whereSeparator: { ",;， ".contains($0) })
            .map { String($0.drop(while: { $0 == "." || $0 == "*" })) }.filter { !$0.isEmpty })
        guard !term.isEmpty || !suffixes.isEmpty else { return }
        let mask = term.isEmpty ? "*" : term.contains("*") || term.contains("?") ? term : "*\(term)*"
        let match = NSPredicate(format: "SELF LIKE[cd] %@", mask)
        let showHidden = hidden
        paths = []
        skipped = 0
        message = ""
        worker = Task {
            guard !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.worker = nil } }
            func matches(_ name: String) -> Bool {
                match.evaluate(with: name) && (suffixes.isEmpty || suffixes.contains((name as NSString).pathExtension.lowercased()))
            }
            if root.deviceID == "local", useIndex {
                await indexed(mask, hidden: showHidden, matches: matches)
                guard !Task.isCancelled else { return }
                if !paths.isEmpty {
                    message = L10n.t("native.names.indexed")
                    return
                }
            }
            var folders = [root.path]
            var seen = Set<String>()
            while !Task.isCancelled, let folder = folders.popLast() {
                guard seen.insert(folder).inserted else { continue }
                do {
                    let listing = try await core.listDirectory(deviceId: root.deviceID, path: folder,
                                                               sort: .init(), query: nil, showHidden: showHidden)
                    guard !Task.isCancelled else { return }
                    for (offset, entry) in listing.entries.enumerated() {
                        if offset.isMultiple(of: 256) {
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                        }
                        guard entry.name != ".", entry.name != ".." else { continue }
                        if entry.kind == .dir { folders.append(entry.path) }
                        if matches(entry.name) {
                            paths.append(entry.path)
                            if paths.count == limit { break }
                        }
                    }
                    if paths.count == limit { break }
                } catch {
                    guard !Task.isCancelled else { return }
                    skipped += 1
                    if folder == root.path { message = error.localizedDescription }
                }
            }
        }
    }

    private func indexed(_ mask: String, hidden: Bool, matches: (String) -> Bool) async {
        let query = NSMetadataQuery()
        query.searchScopes = [URL(fileURLWithPath: root.path, isDirectory: true)]
        query.predicate = NSPredicate(format: "%K LIKE[cd] %@", NSMetadataItemFSNameKey, mask)
        guard query.start() else { return }
        defer { query.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        repeat {
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return }
        } while query.isGathering
        query.disableUpdates()
        defer { query.enableUpdates() }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        for i in 0..<query.resultCount {
            if i.isMultiple(of: 128) {
                await Task.yield()
                guard !Task.isCancelled else { return }
            }
            guard let item = query.result(at: i) as? NSMetadataItem,
                  let path = item.value(forAttribute: NSMetadataItemPathKey) as? String,
                  path.hasPrefix(prefix), matches((path as NSString).lastPathComponent),
                  hidden || !path.dropFirst(prefix.count).split(separator: "/").contains(where: { $0.hasPrefix(".") })
            else { continue }
            paths.append(path)
            if paths.count == limit { break }
        }
    }
}

private struct NameSearchView: View {
    @Bindable var model: NameSearch
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.root.deviceID + " · " + model.root.path)
                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            HStack {
                TextField(L10n.t("native.names.pattern"), text: $model.pattern)
                    .focused($editing).onSubmit { model.start() }
                TextField(L10n.t("native.names.ext"), text: $model.extensions)
                    .frame(maxWidth: 168).onSubmit { model.start() }
                if model.running {
                    ProgressView().controlSize(.small)
                    Button(L10n.t("native.file.cancel")) { model.cancel() }
                } else {
                    Button(model.title) { model.start() }
                }
            }
            HStack {
                Toggle(L10n.t("native.file.hidden"), isOn: $model.hidden)
                if model.root.deviceID == "local" {
                    Toggle("Spotlight", isOn: $model.useIndex)
                }
            }.disabled(model.running)
            List(model.paths, id: \.self) { path in
                Button { model.reveal(path) } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text((path as NSString).lastPathComponent).lineLimit(1)
                            Text((path as NSString).deletingLastPathComponent)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.forward.square")
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(L10n.t("native.cmp.reveal"))
            }
            HStack {
                Text(L10n.t("native.names.count", ["count": String(model.paths.count), "skipped": String(model.skipped)]))
                Text(model.message).foregroundStyle(.secondary)
            }
        }.padding().onAppear { editing = true }
        .themePanel()
    }
}
