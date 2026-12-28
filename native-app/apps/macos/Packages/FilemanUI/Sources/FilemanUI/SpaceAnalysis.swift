import AppKit
import FilemanCoreFFI
import SwiftUI

extension WorkspaceViewController {
    func canAnalyze(_ entry: SidebarEntry) -> Bool {
        guard !launchConfig.useMock, !hasOverlay || showingTool, entry.path.hasPrefix("/"),
              entry.deviceStatus == nil || entry.deviceStatus == .connected else { return false }
        if case .tag = entry.kind { return false }
        return bootstrap.devices.contains { $0.id == entry.deviceId && $0.capabilities.canList && $0.capabilities.canRead }
    }

    func analyzeSpace(_ root: ToolFile, deviceName: String) {
        guard let live = core as? LiveFilemanCore, !hasOverlay || showingTool else { return }
        let model = SpaceModel(core: live, root: root, deviceName: deviceName)
        openTool(model)
        model.start()
    }
}

@MainActor
func inspectionError(_ error: Error) -> String {
    let detail: String
    switch error as? CoreError {
    case .deviceOffline: return L10n.t("native.devices.offline")
    case .fileTooLarge(let limit): return L10n.t("native.hex.limit", ["size": Format.bytes(limit)])
    case .cancelled: return L10n.t("dupes.cancelled")
    case .io(let reason), .protocolError(let reason), .permissionDenied(let reason),
         .notFound(let reason), .unsupportedCapability(let reason): detail = reason
    default: detail = error.localizedDescription
    }
    return L10n.t("native.inspect.failed", ["detail": detail])
}

@MainActor @Observable
final class SpaceModel: WorkspaceTool {
    let root: ToolFile
    let deviceName: String
    private let core: LiveFilemanCore
    private let session = UUID()
    private var generation = UUID()
    private weak var workspace: WorkspaceViewController?
    private var worker: Task<Void, Never>?
    private var closed = false
    private(set) var currentPath = ""
    private(set) var progress: SpaceUsage?
    private(set) var report: SpaceReport?
    private(set) var message: String?

    init(core: LiveFilemanCore, root: ToolFile, deviceName: String) {
        self.core = core
        self.root = root
        self.deviceName = deviceName
    }

    var title: String {
        let name = (root.path as NSString).lastPathComponent
        return L10n.t("tabs.title.space", ["path": name == "/" ? deviceName : name])
    }
    var running: Bool { worker != nil }

    func controller(in workspace: WorkspaceViewController) -> NSViewController {
        self.workspace = workspace
        return NSHostingController(rootView: SpaceAnalysisView(model: self))
    }

    func close() {
        closed = true
        cancel()
        workspace = nil
    }

    func cancel() {
        guard let worker else { return }
        generation = UUID()
        worker.cancel()
        self.worker = nil
        progress = nil
        message = L10n.t("dupes.cancelled")
    }

    func start() {
        guard !closed else { return }
        cancel()
        let request = UUID()
        generation = request
        report = nil
        message = nil
        progress = nil
        currentPath = root.path
        do {
            let run = try core.beginTool(session: session)
            worker = Task { [weak self, root] in
                do {
                    let result = try await run.analyzeSpace(in: root) { [weak self] usage, path in
                        Task { @MainActor [weak self] in
                            guard let self, generation == request, running else { return }
                            progress = usage
                            currentPath = path
                        }
                    }
                    guard let self, generation == request else { return }
                    worker = nil
                    progress = nil
                    report = result
                } catch {
                    guard let self, generation == request else { return }
                    worker = nil
                    progress = nil
                    message = inspectionError(error)
                }
            }
        } catch { message = inspectionError(error) }
    }

    func activate(_ entry: SpaceEntry) {
        guard entry.others == 0, let workspace, workspace.activeTab.tool === self,
              report?.entries.contains(where: { $0.path == entry.path }) == true else { return }
        let item = ToolFile(deviceID: root.deviceID, path: entry.path)
        if entry.isDirectory { workspace.analyzeSpace(item, deviceName: deviceName) }
        else { workspace.revealToolFile(item) }
    }

    func activate(at point: CGPoint, in size: CGSize) {
        if let tile = report?.tiles(in: size).first(where: { $0.frame.contains(point) }) { activate(tile.entry) }
    }
}

private struct SpaceAnalysisView: View {
    let model: SpaceModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.deviceName + "  ·  " + model.root.path).font(.headline)
                        .lineLimit(1).truncationMode(.middle).help(model.root.path)
                    if let usage = model.report?.usage ?? model.progress {
                        Text(summary(usage)).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                Spacer()
                if model.running {
                    ProgressView().controlSize(.small)
                    Button(L10n.t("native.file.cancel")) { model.cancel() }
                } else {
                    Button { model.start() } label: { Label(L10n.t("treemap.rerun"), systemImage: "arrow.clockwise") }
                }
            }.padding(14)
            Divider()
            if let result = model.report {
                if result.skipped > 0 {
                    Text(L10n.t("native.space.skipped", ["count": "\(result.skipped)"]))
                        .foregroundStyle(.orange).help(result.examples.joined(separator: "\n")).padding(10)
                }
                if result.entries.isEmpty {
                    ContentUnavailableView(L10n.t("treemap.emptyDir"), systemImage: "folder")
                } else {
                    SpaceChart(model: model, report: result)
                }
            } else if model.running {
                Spacer()
                Text(L10n.t("treemap.analyzing", ["path": model.currentPath])).lineLimit(1)
                    .truncationMode(.middle).frame(maxWidth: .infinity).padding()
                Spacer()
            } else {
                ContentUnavailableView(model.message ?? "", systemImage: "info.circle")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .themePanel()
    }
}

@MainActor private func summary(_ usage: SpaceUsage) -> String {
    L10n.t("treemap.tooltipSummary", ["count": String(usage.files), "fileCount": String(usage.files),
                                    "dirCount": String(usage.directories), "size": Format.bytes(usage.bytes)])
}

private struct SpaceChart: View {
    @ObservedObject private var appearance = AppearanceManager.shared
    let model: SpaceModel
    let report: SpaceReport
    @State private var hovered: String?

    private func name(_ entry: SpaceEntry) -> String {
        entry.others == 0 ? entry.name : L10n.t("treemap.others", ["count": String(entry.others)])
    }
    private func tint(_ entry: SpaceEntry) -> Color {
        if entry.others > 0 { return .secondary }
        let share = Double(entry.usage.bytes) / Double(max(report.usage.bytes, 1))
        switch share {
        case 0.5...: return .red
        case 0.25...: return .orange
        case 0.1...: return .purple
        case 0.03...: return .indigo
        default: return .blue
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                if report.usage.bytes == 0 {
                    Text(L10n.t("native.space.zero")).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    GeometryReader { proxy in
                        let size = proxy.size
                        let tiles = report.tiles(in: size)
                        Canvas { context, _ in
                            for tile in tiles {
                                draw(tile, context: context)
                            }
                        }.contentShape(Rectangle())
                            .onTapGesture { point in model.activate(at: point, in: size) }
                            .onContinuousHover { phase in
                                if case .active(let point) = phase {
                                    hovered = tiles.first(where: { $0.frame.contains(point) })?.id
                                } else { hovered = nil }
                            }
                            .accessibilityHidden(true)
                    }.padding(10).frame(minWidth: 180, maxWidth: .infinity)
                }
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(report.entries) { item in
                            Button { model.activate(item) } label: {
                                HStack {
                                    Image(systemName: item.isDirectory ? "folder.fill" : (item.others > 0 ? "ellipsis" : "doc.fill"))
                                        .foregroundStyle(tint(item))
                                    VStack(spacing: 5) {
                                        HStack {
                                            Text(name(item)).lineLimit(1).truncationMode(.middle)
                                            Spacer()
                                            Text(Format.bytes(item.usage.bytes)).monospacedDigit().foregroundStyle(.secondary)
                                        }
                                        GeometryReader { size in
                                            let fraction = Double(item.usage.bytes) / Double(max(1, report.usage.bytes))
                                            Capsule().fill(.quaternary).overlay(alignment: .leading) {
                                                Capsule().fill(tint(item)).frame(width: size.size.width * fraction)
                                            }
                                        }.frame(height: 3)
                                    }
                                }.padding(8).contentShape(Rectangle())
                                    .background(hovered == item.id ? Color(nsColor: appearance.theme.accent).opacity(0.16) : .clear)
                            }.buttonStyle(.plain).disabled(item.others > 0)
                                .onHover { hovered = $0 ? item.id : nil }
                                .help(name(item) + "\n" + summary(item.usage))
                        }
                    }.padding(6)
                }.frame(minWidth: 190, idealWidth: 260, maxWidth: 296)
            }
            Divider()
            Group {
                if let item = report.entries.first(where: { $0.id == hovered }) {
                    Text(name(item) + "   ·   " + summary(item.usage)).monospacedDigit()
                } else { Text(L10n.t("native.space.hint")) }
            }.lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(.secondary).padding(10)
        }
    }

    private func draw(_ tile: SpaceTile, context: GraphicsContext) {
        let rect = tile.frame
        let inset = min(1.5, min(rect.width, rect.height) / 5)
        let shape = Path(roundedRect: rect.insetBy(dx: inset, dy: inset), cornerRadius: 5)
        let color = tint(tile.entry)
        context.fill(shape, with: .color(color.opacity(hovered == tile.id ? 0.48 : 0.26)))
        context.stroke(shape, with: .color(color.opacity(0.78)), lineWidth: hovered == tile.id ? 2.5 : 1)
        guard rect.width >= 60, rect.height >= 30 else { return }
        var clipped = context
        clipped.clip(to: Path(rect.insetBy(dx: 7, dy: 4)))
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let available = rect.width - 16
        func fits(_ label: Text) -> Bool {
            context.resolve(label).measure(in: CGSize(width: 10000, height: 100)).width <= available
        }
        let raw = name(tile.entry)
        var title = Text(raw).font(.headline)
        if !fits(title) {
            var prefix = min(60, raw.count)
            while prefix > 0 && !fits(title) {
                prefix -= 1
                title = Text(String(raw.prefix(prefix)) + "…").font(.headline)
            }
            if prefix == 0 { return }
        }
        let percent = tile.share.formatted(.percent.precision(.fractionLength(1)))
        let label = Format.bytes(tile.entry.usage.bytes) + "  ·  " + percent
        var detail = Text(label).font(.callout.monospacedDigit())
        if !fits(detail) { detail = Text(percent).font(.callout.monospacedDigit()) }
        let showDetail = rect.height > 55 && fits(detail)
        clipped.draw(title, at: CGPoint(x: center.x, y: center.y - (showDetail ? 10 : 0)))
        if showDetail {
            clipped.draw(detail.foregroundStyle(.secondary), at: CGPoint(x: center.x, y: center.y + 10))
        }
    }
}
