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
