import AppKit
import FilemanCoreFFI
import FilemanHost
import SwiftUI

struct ChecksumSource {
    let file: ToolFile
    let deviceName: String
    let name: String
}

@MainActor @Observable
final class ChecksumModel {
    let sources: [ChecksumSource]
    private let core: LiveFilemanCore
    private let session = UUID()
    private var generation = UUID()
    private var worker: Task<Void, Never>?
    private(set) var algorithm = ChecksumAlgo.sha256
    private(set) var progress: ChecksumProgress?
    private(set) var hashes = [String]()
    private(set) var message: String?
    private(set) var copied: Int?

    init(core: LiveFilemanCore, sources: [ChecksumSource]) {
        self.core = core
        self.sources = sources
    }

    var running: Bool { worker != nil }
    var match: Bool? { hashes.count == 2 ? hashes[0] == hashes[1] : nil }
    var title: String {
        L10n.t(sources.count == 2 ? "dialogs.checksum.titleCompare" : "dialogs.checksum.titleSingle")
    }

    func start(_ algo: ChecksumAlgo) {
        cancel()
        algorithm = algo
        hashes = []
        message = nil
        copied = nil
        progress = nil
        let request = UUID()
        generation = request
        let files = sources.map(\.file)
        do {
            let run = try core.beginTool(session: session)
            worker = Task { [weak self] in
                do {
                    let results = try await run.checksums(files, algorithm: algo) { [weak self] update in
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == request, self.running else { return }
                            if let last = self.progress,
                               last.index > update.index || (last.index == update.index && last.completed > update.completed) {
                                return
                            }
                            self.progress = update
                        }
                    }
                    guard let self, self.generation == request else { return }
                    self.hashes = results
                    self.worker = nil
                } catch {
                    guard let self, self.generation == request else { return }
                    self.failed(error)
                }
            }
        } catch { failed(error) }
    }

    private func failed(_ error: Error) {
        worker = nil
        let detail: String
        switch error as? CoreError {
        case .cancelled:
            message = L10n.t("dialogs.checksum.cancelled")
            return
        case .io(let reason), .protocolError(let reason), .permissionDenied(let reason),
             .notFound(let reason), .unsupportedCapability(let reason): detail = reason
        case .deviceOffline: detail = L10n.t("native.devices.offline")
        default: detail = error.localizedDescription
        }
        message = L10n.t("dialogs.checksum.failed", ["message": detail])
    }

    func cancel() {
        guard let worker else { return }
        generation = UUID()
        worker.cancel()
        self.worker = nil
        message = L10n.t("dialogs.checksum.cancelled")
    }

    func copy(_ index: Int, to board: SystemPasteboardService) {
        guard hashes.indices.contains(index) else { return }
        board.copyString(hashes[index])
        copied = index
    }
}

struct ChecksumSheet: View {
    let model: ChecksumModel
    let clipboard: SystemPasteboardService
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(model.title).font(.headline)
                Spacer()
                Picker(L10n.t("dialogs.checksum.algo"),
                       selection: Binding(get: { model.algorithm }, set: { model.start($0) })) {
                    Text("MD5").tag(ChecksumAlgo.md5)
                    Text("SHA-1").tag(ChecksumAlgo.sha1)
                    Text("SHA-256").tag(ChecksumAlgo.sha256)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize().disabled(model.running)
            }
            ForEach(model.sources.indices, id: \.self) { index in
                let source = model.sources[index]
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: "doc")
                        Text(source.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        let copied = model.copied == index
                        Button { model.copy(index, to: clipboard) } label: {
                            Label(L10n.t(copied ? "dialogs.checksum.copied" : "dialogs.checksum.copy"),
                                  systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                        .disabled(!model.hashes.indices.contains(index))
                    }
                    Text(source.deviceName + "  ·  " + source.file.path)
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .help(source.file.path)
                    Text(model.hashes.indices.contains(index) ? model.hashes[index] : "—")
                        .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(9)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                }
            }
            status.frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
            Divider()
            HStack {
                if model.running {
                    Button(L10n.t("dialogs.checksum.cancel")) { model.cancel() }
                } else {
                    Button(L10n.t("native.checksum.retry")) { model.start(model.algorithm) }
                }
                Spacer()
                Button(L10n.t("dialogs.checksum.close")) { model.cancel(); close() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 588)
        .themePanel()
        .onDisappear { model.cancel() }
    }

    @ViewBuilder private var status: some View {
        if let same = model.match {
            let color: Color = same ? .green : .red
            Label(L10n.t(same ? "native.checksum.same" : "native.checksum.different",
                         ["algo": model.algorithm.rawValue.uppercased()]),
                  systemImage: same ? "checkmark.circle.fill" : "xmark.circle.fill")
                .fontWeight(.medium).foregroundStyle(color)
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
        } else if let message = model.message {
            Text(message).foregroundStyle(.secondary).lineLimit(2).help(message)
        } else if model.running, let p = model.progress {
            VStack {
                HStack {
                    Text(L10n.t("dialogs.checksum.hashing",
                                ["index": String(p.index + 1), "total": String(model.sources.count)]))
                    Spacer()
                    Text(L10n.t("native.checksum.bytes",
                                ["done": p.completed.formatted(), "total": p.total.formatted()])).monospacedDigit()
                }
                ProgressView(value: p.total == 0 ? 1 : Double(p.completed) / Double(p.total))
            }
        } else {
            Text(L10n.t(model.hashes.isEmpty ? "dialogs.checksum.preparing" : "dialogs.checksum.completed"))
                .foregroundStyle(.secondary)
        }
    }
}

extension WorkspaceViewController {
    func checksumSelection(compare: Bool) -> [ChecksumSource]? {
        func selected(_ state: PaneState, count: Int) -> [ChecksumSource]? {
            guard state.selectedRows.count == count, !state.isArchive, state.deviceType != .ios,
                  state.capabilities.canRead, state.loadError == nil, !state.isLoading else { return nil }
            let entries = state.selectedEntries
            guard entries.allSatisfy({ $0.kind == .file }) else { return nil }
            return entries.map {
                ChecksumSource(file: .init(deviceID: state.deviceId, path: $0.path),
                               deviceName: state.deviceName, name: $0.name)
            }
        }
        if !compare { return selected(activeState, count: 1) }
        if let pair = selected(activeState, count: 2) { return pair }
        let other = activeState.side == .left ? activeTab.right : activeTab.left
        guard activeTab.rightPaneVisible, let a = selected(activeState, count: 1)?.first,
              let b = selected(other, count: 1)?.first, a.file != b.file else { return nil }
        return [a, b]
    }

    func showChecksums(compare: Bool) {
        guard let parent = view.window, parent.attachedSheet == nil, let live = core as? LiveFilemanCore,
              let sources = checksumSelection(compare: compare) else { return }
        let model = ChecksumModel(core: live, sources: sources)
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = model.title
        sheet.isReleasedWhenClosed = false
        let form = ChecksumSheet(model: model, clipboard: clipboard) { [weak sheet] in
            if let sheet { sheet.sheetParent?.endSheet(sheet) }
        }
        sheet.contentViewController = NSHostingController(rootView: form)
        parent.beginSheet(sheet) { _ in model.cancel() }
        model.start(.sha256)
    }
}
