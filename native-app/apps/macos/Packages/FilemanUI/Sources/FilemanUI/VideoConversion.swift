import AppKit
import FilemanCoreFFI
import SwiftUI

struct VideoSheet: View {
    let count: Int
    let size: UInt64
    let choose: (@escaping (String) -> Void) -> Void
    let done: (VideoOptions?, String?) -> Void
    @State private var options = VideoOptions()
    @State private var destination: String?

    private var valid: Bool {
        options.suffix.utf8.count <= 240 && !options.suffix.contains {
            $0 == "/" || $0 == ":" || $0.isNewline || $0 == "\0"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker(L10n.t("dialogs.videoConvert.quality"), selection: $options.quality) {
                        ForEach(VideoOptions.Quality.allCases, id: \.self) { value in
                            Text(L10n.t("dialogs.videoConvert.quality_" + value.rawValue)).tag(value)
                        }
                    }.pickerStyle(.segmented)
                    Picker(L10n.t("dialogs.videoConvert.resolution"), selection: $options.resolution) {
                        ForEach(VideoOptions.Resolution.allCases, id: \.self) { value in
                            Text(L10n.t("dialogs.videoConvert.resolution_" + value.rawValue)).tag(value)
                        }
                    }.pickerStyle(.segmented)
                } header: {
                    Text(L10n.t("dialogs.videoConvert.subtitle", ["count": String(count), "size": Format.bytes(size)]))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    TextField(L10n.t("dialogs.videoConvert.suffix"), text: $options.suffix,
                              prompt: Text(L10n.t("dialogs.videoConvert.suffixPlaceholder")))
                    LabeledContent(L10n.t("dialogs.videoConvert.outputDir")) {
                        Text(destination ?? L10n.t("dialogs.videoConvert.sameFolder"))
                            .lineLimit(1).truncationMode(.middle).help(destination ?? "")
                        if destination != nil {
                            Button { destination = nil } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless).help(L10n.t("dialogs.videoConvert.sameFolder"))
                        }
                        Button(L10n.t("dialogs.videoConvert.choose")) { choose { destination = $0 } }
                    }
                } footer: {
                    if valid { Text(L10n.t("dialogs.videoConvert.note")) }
                    else { Text(L10n.t("native.video.badSuffix")).foregroundStyle(.red) }
                }
            }.formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button(L10n.t("dialogs.videoConvert.cancel")) { done(nil, nil) }.keyboardShortcut(.cancelAction)
                Button(L10n.t("dialogs.videoConvert.confirm", ["count": String(count)])) { done(options, destination) }
                    .keyboardShortcut(.defaultAction).disabled(!valid)
            }.padding(14)
        }
        .frame(width: 480, height: 358)
        .themePanel()
        .background(.regularMaterial)
    }
}

extension WorkspaceViewController {
    func showVideoConversion(in state: PaneState) {
        guard let parent = view.window else { return }
        let paths = state.selectedPaths
        let folder = state.path
        let size = state.selectedEntries.reduce(UInt64(0)) { $0 + $1.size }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = L10n.t("dialogs.videoConvert.title")
        sheet.isReleasedWhenClosed = false
        let form = VideoSheet(count: paths.count, size: size, choose: { [weak sheet] accept in
            guard let sheet else { return }
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.directoryURL = URL(fileURLWithPath: folder, isDirectory: true)
            panel.beginSheetModal(for: sheet) { response in
                if response == .OK, let url = panel.url { accept(url.path) }
            }
        }, done: { [weak self, weak sheet] options, destination in
            if let sheet { sheet.sheetParent?.endSheet(sheet) }
            guard let self, let options, state.path == folder, state.deviceType == .local else { return }
            self.submit(.init(.videoConvert, paths: paths, destination: destination ?? folder, video: options),
                        selectIn: destination == nil ? state : nil)
        })
        sheet.contentViewController = NSHostingController(rootView: form)
        parent.beginSheet(sheet)
    }
}

struct TaskResults: View {
    @ObservedObject private var appearance = AppearanceManager.shared
    let task: FileTaskSnapshot
    let locate: (ToolFile, Bool) -> Void

    private var from: String { task.sourceDeviceId ?? "local" }
    private var to: String { task.targetDeviceId ?? from }

    var body: some View {
        let items = task.progress.items
        if let first = task.sourcePaths.first, first.hasPrefix("/") {
            HStack {
                endpoint("source", file: .init(deviceID: from, path: first), directory: false)
                if let folder = task.targetPath, folder.hasPrefix("/"), task.opType != .appInstall {
                    endpoint("target", file: .init(deviceID: to, path: folder), directory: true)
                }
            }.font(.caption)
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
                Text(L10n.t("native.tasks." + key))
            } icon: {
                if let image = ThemeAssets.shared.symbol(directory ? .folder : .doc) {
                    Image(nsImage: image).resizable().frame(width: 14, height: 14)
                } else {
                    Image(systemName: directory ? "folder" : "doc")
                }
            }
            .foregroundStyle(Color(nsColor: appearance.theme.accent))
        }.buttonStyle(.plain).help(file.path)
    }
}
