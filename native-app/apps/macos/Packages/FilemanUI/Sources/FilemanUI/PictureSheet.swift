import AppKit
import FilemanCoreFFI
import SwiftUI

@MainActor @Observable
final class PictureSettings {
    let urls: [URL]
    let preview: PictureSource?
    let draft: PictureDraft?
    var options = PictureExport()
    var snapshots: [URL: PictureStamp] = [:]
    var estimated: Int?
    var estimateFailed = false
    var expanded: Bool
    weak var sheet: NSWindow?
    var done: ((PictureExport?) -> Void)?

    init(urls: [URL], editor: PictureModel?) {
        self.urls = urls
        preview = editor?.source
        draft = editor?.draft
        expanded = editor?.dirty != true
        var config = PictureExport()
        if let preview = editor?.source {
            config.name = preview.url.deletingPathExtension().lastPathComponent + "_edited"
            config.format = PictureFormat.original(preview.url) ?? .png
            snapshots[preview.url] = preview.stamp
        }
        options = config
    }

    var canReplace: Bool {
        if let preview, !preview.replaceable { return false }
        return urls.allSatisfy { snapshots[$0]?.canWrite == true && PictureFormat.original($0) == options.resolved($0) }
    }

    func capture() async {
        guard preview == nil else { return }
        let inputs = urls
        snapshots = await Task.detached {
            var captured = [URL: PictureStamp]()
            for url in inputs { captured[url] = try? PictureStamp(url) }
            return captured
        }.value
    }

    func estimate() async {
        estimated = nil
        estimateFailed = false
        let choice = options
        guard choice.valid, let preview, let draft else { return }
        do {
            try await Task.sleep(for: .milliseconds(260))
            let bytes = try await choice.estimate(preview, draft: draft)
            if !Task.isCancelled && choice == options { estimated = bytes }
        } catch {
            if !Task.isCancelled && choice == options { estimateFailed = true }
        }
    }

    func chooseDirectory() {
        guard let sheet else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = options.directory ?? urls.first?.deletingLastPathComponent()
        panel.beginSheetModal(for: sheet) { [weak self] response in
            if response == .OK { self?.options.directory = panel.url }
        }
    }

    func accept() {
        guard options.valid, !estimateFailed else { return }
        if options.replace {
            guard canReplace, let sheet, sheet.attachedSheet == nil else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = pic("confirm", ["count": String(urls.count)])
            alert.informativeText = pic("backup")
            alert.addButton(withTitle: L10n.t("native.file.cancel"))
            alert.addButton(withTitle: pic("replace")).hasDestructiveAction = true
            let approved = options
            alert.beginSheetModal(for: sheet) { [weak self] result in
                guard result == .alertSecondButtonReturn, let self, self.canReplace,
                      approved == self.options else { return }
                self.done?(approved)
            }
        } else { done?(options) }
    }
}

struct PictureSheet: View {
    @Bindable var settings: PictureSettings

    private var choice: PictureExport { settings.options }
    private var count: String { String(settings.urls.count) }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker(L10n.t("dialogs.imageConvert.mode"), selection: $settings.options.replace) {
                        Text(pic("copy")).tag(false)
                        Text(pic("replace")).tag(true).disabled(!settings.canReplace)
                    }.pickerStyle(.segmented).help(settings.canReplace ? pic("backup") : pic("noReplace"))
                    if !choice.replace {
                        if let name = choice.name {
                            LabeledContent(pic("name")) {
                                TextField("", text: Binding(get: { name }, set: { settings.options.name = $0 }))
                                    .textFieldStyle(.roundedBorder).frame(minWidth: 164)
                                Text("." + choice.format.rawValue).foregroundStyle(.secondary)
                            }
                        } else {
                            TextField(L10n.t("dialogs.imageConvert.suffix"), text: $settings.options.suffix)
                                .textFieldStyle(.roundedBorder)
                        }
                        LabeledContent(L10n.t("dialogs.imageConvert.outputDir")) {
                            Text(choice.directory?.path ?? L10n.t("dialogs.imageConvert.sameFolder"))
                                .lineLimit(1).truncationMode(.middle)
                            if choice.directory != nil {
                                Button { settings.options.directory = nil } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.borderless)
                            }
                            Button(L10n.t("dialogs.imageConvert.choose")) { settings.chooseDirectory() }
                        }
                    }
                } footer: {
                    Text(pic(choice.replace ? "backup" : "hint")).fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    Button {
                        settings.expanded.toggle()
                    } label: {
                        Label(pic("options"), systemImage: settings.expanded ? "chevron.down" : "chevron.right")
                            .foregroundStyle(.primary)
                    }.buttonStyle(.plain)
                    if settings.expanded {
                        Picker(L10n.t("dialogs.imageConvert.format"), selection: $settings.options.format) {
                            ForEach(PictureFormat.allCases, id: \.self) { format in
                                if format != .keep || settings.preview == nil {
                                    Text(format == .keep ? pic("keep") : format.title).tag(format)
                                }
                            }
                        }.pickerStyle(.segmented).disabled(choice.replace)
                        if choice.format == .keep { Text(pic("keepHint")).foregroundStyle(.secondary).font(.caption) }
                        if choice.format != .png {
                            LabeledContent(pic("quality")) {
                                Slider(value: Binding(get: { Double(choice.quality) },
                                                      set: { settings.options.quality = Int($0) }), in: 1...100, step: 1)
                                Text("\(choice.quality)%").monospacedDigit().frame(width: 43)
                            }
                        }
                        Toggle(L10n.t("dialogs.imageConvert.maxEdge"), isOn: $settings.options.resize)
                        if choice.resize {
                            LabeledContent(L10n.t("dialogs.batchCompress.pxDownscaleOnly")) {
                                TextField("", value: $settings.options.maxEdge, format: .number.grouping(.never))
                                    .textFieldStyle(.roundedBorder).frame(width: 80)
                                Stepper("", value: $settings.options.maxEdge, in: 16...65535, step: 16).labelsHidden()
                            }
                        }
                    }
                }
                if let draft = settings.draft {
                    Section {
                        let size = choice.size(draft)
                        LabeledContent(pic("dimensions"), value: "\(Int(size.width)) × \(Int(size.height))")
                        if settings.estimateFailed {
                            Text(pic("invalid")).foregroundStyle(.red)
                        } else {
                            LabeledContent(pic("estimate"), value: settings.estimated.map { Format.bytes(UInt64($0)) } ?? pic("estimating"))
                        }
                    }
                }
            }.formStyle(.grouped)
            Divider()
            HStack {
                if !choice.valid { Text(pic("formatError")).foregroundStyle(.red) }
                Spacer()
                Button(L10n.t("native.file.cancel")) { settings.done?(nil) }.keyboardShortcut(.cancelAction)
                Button(choice.replace ? pic("replace") : settings.preview != nil ? pic("save") : pic("convert", ["count": count])) {
                    settings.accept()
                }.keyboardShortcut(.defaultAction)
                    .disabled(!choice.valid || (choice.replace && !settings.canReplace) || settings.estimateFailed)
            }.padding(14)
        }
        .frame(width: 504, height: settings.preview == nil ? 500 : 560)
        .themePanel()
        .background(.regularMaterial)
        .task { await settings.capture() }
        .task(id: choice) { await settings.estimate() }
    }
}

extension WorkspaceViewController {
    func showPictureExport(_ urls: [URL], editor: PictureModel? = nil) {
        guard !urls.isEmpty, let parent = view.window, parent.attachedSheet == nil, let live = core as? LiveFilemanCore else { return }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let settings = PictureSettings(urls: urls, editor: editor)
        let state = activeState
        let gallery = activeTab.tool as? PictureModel
        let location = state.currentLocation
        sheet.title = editor == nil ? L10n.t("dialogs.imageConvert.title") : L10n.t("preview.editToolbar.saveAsTip")
        sheet.isReleasedWhenClosed = false
        settings.sheet = sheet
        settings.done = { [weak sheet, weak self, weak settings] options in
            guard let self, let settings else { return }
            settings.done = nil
            if let sheet { sheet.sheetParent?.endSheet(sheet) }
            guard let options else { return }
            let parentPath = urls[0].deletingLastPathComponent().path
            let output = options.replace ? parentPath : options.directory?.path ?? parentPath
            guard self.canWrite(to: "local", path: output) else {
                self.showFailure(CoreError.readOnlyPath(path: output))
                return
            }
            gallery?.saving = true
            self.taskCenter.submit { [weak self] in
                defer {
                    gallery?.saving = false
                    self?.refreshVisible()
                }
                do {
                    let result = try await options.enqueue(live, urls: urls, preview: settings.preview,
                                                           draft: settings.draft, snapshots: settings.snapshots)
                    if let gallery {
                        if let path = result.destinations.first { gallery.notice = URL(fileURLWithPath: path) }
                        if editor != nil || options.replace { gallery.reload() }
                    } else if state.currentLocation == location && (options.directory?.path ?? state.path) == state.path {
                        state.selectAfterRefresh(result.destinations)
                    }
                } catch CoreError.cancelled {
                    if options.replace && editor == nil { gallery?.reload() }
                } catch {
                    if options.replace && editor == nil { gallery?.reload() }
                    self?.showFailure(error)
                }
            }
        }
        sheet.contentViewController = NSHostingController(rootView: PictureSheet(settings: settings))
        parent.beginSheet(sheet)
    }
}
