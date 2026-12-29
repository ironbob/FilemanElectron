import AppKit
import FilemanCoreFFI
import SwiftUI
import UniformTypeIdentifiers

struct ComparisonView: View {
    @ObservedObject private var appearance = AppearanceManager.shared
    @Bindable var model: ComparisonModel
    @State private var editingFilters = false
    @State private var dropLeft = false
    @State private var dropRight = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if model.fileView != nil && model.isFolder {
                    Button { model.back() } label: { Label(cmp("back"), systemImage: "chevron.left") }
                }
                source(true)
                Button { model.swap() } label: { Image(systemName:"arrow.left.arrow.right") }
                    .help(cmp("swap")).disabled(model.busy)
                source(false)
                Menu {
                    Button(cmp("report")) { model.exportComparison(patch: false) }
                    if let viewer = model.fileView, viewer.text != nil {
                        Button(cmp("patch")) { model.exportComparison(patch: true) }
                            .disabled(viewer.pair.left == nil || viewer.pair.right == nil || viewer.stale)
                    }
                } label: { Image(systemName: "square.and.arrow.up") }
                    .fixedSize().help(cmp("report")).disabled(model.busy || model.fileView?.worker != nil)
                Button { model.reload() } label: { Image(systemName:"arrow.clockwise") }
                    .help(cmp("reload")).disabled(model.busy)
            }.padding(12)
            if let viewer = model.fileView {
                Divider()
                ComparisonFileView(model:model, viewer:viewer).id(ObjectIdentifier(viewer))
            } else {
                directory
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
            .themePanel()
    }

    @ViewBuilder private func source(_ first: Bool) -> some View {
        let viewer = model.fileView
        let source = first != (viewer?.reversed ?? false) ? model.left : model.right
        let item = first ? viewer?.pair.left : viewer?.pair.right
        let path = viewer == nil ? source.file.path : item?.file.path ?? cmp("missing")
        let device = item.flatMap { entry in model.workspace?.bootstrap.devices.first { $0.id == entry.file.deviceID }?.name }
        VStack(alignment:.leading,spacing:3) {
            Text((device ?? source.deviceName) + "   ·   " + ((path as NSString).lastPathComponent))
                .font(.headline).lineLimit(1).truncationMode(.middle)
            Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if let viewer, viewer.kind == .text, item != nil {
                EncodingPicker(viewer: viewer, index: first ? 0 : 1)
            }
            if let item {
                let tag = FileKindRegistry.resolve(item.name)?.language ?? ""
                let ext = (item.name as NSString).pathExtension.uppercased()
                Text([tag.isEmpty ? ext : tag, Format.bytes(item.size),item.modified].filter { !$0.isEmpty }.joined(separator:"   ·   "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }.help(path + "\n" + cmp("oneDrop")).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: appearance.theme.accent).opacity((first ? dropLeft : dropRight) ? 0.15 : 0)))
            .onDrop(of: [UTType.fileURL], isTargeted: first ? $dropLeft : $dropRight) { providers in
                model.receive(providers, onLeft: first)
            }
    }

    private var directory: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("",selection:$model.filter) {
                    ForEach(PairFilter.allCases,id:\.self) { Text(cmp($0.rawValue)).tag($0) }
                }.labelsHidden().frame(maxWidth:135)
                Button { editingFilters = true } label: {
                    Image(systemName: model.fields.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }.help(cmp("criteria")).popover(isPresented: $editingFilters) { ComparisonFilterEditor(model: model) }
                Button(cmp("scan")) { model.scan([model.tree],mode:.all) }.disabled(model.busy)
                Menu(cmp("verify")) {
                    Button(cmp("selected")) { model.verify(model.selected) }.disabled(!model.selected.contains(where:\.pairedFiles))
                    Button(cmp("visible")) { model.verify(model.visible) }.disabled(!model.visible.contains(where:\.pairedFiles))
                    Divider()
                    Button(cmp("verifyScanned")) { model.verify(model.scannedPairs()) }.disabled(!model.hasPairs)
                }.fixedSize().disabled(model.busy)
                Spacer()
                Button { model.step(-1) } label: { Image(systemName:"chevron.up") }.help("⇧F7")
                Button { model.step(1) } label: { Image(systemName:"chevron.down") }.help("F7")
                Button(cmp("toLeft")) { model.askCopy(toRight:false) }.disabled(model.plan(toRight:false).isEmpty)
                Button(cmp("toRight")) { model.askCopy(toRight:true) }.disabled(model.plan(toRight:true).isEmpty)
            }.padding(.horizontal,12).padding(.bottom,10).controlSize(.small)
            Divider()
            if !model.fields.isEmpty {
                HStack {
                    Text(model.fields.summary).lineLimit(1).help(model.fields.summary)
                    Spacer()
                    Button(cmp("clearFilter")) { model.clearFilters() }.buttonStyle(.link)
                }.font(.caption).padding(.horizontal,12).padding(.vertical,5)
                Divider()
            }
            ComparisonTable(model:model, revision:model.revision, selection:model.selection, focus:model.focus)
                .overlay {
                    if model.visible.isEmpty && !model.busy {
                        ContentUnavailableView(model.message ?? cmp("empty"),systemImage:"folder")
                    }
                }
            Divider()
            HStack {
                if model.busy {
                    ProgressView().controlSize(.small)
                    Text(model.progress).lineLimit(1).truncationMode(.middle)
                    if model.running { Button(L10n.t("native.file.cancel")) { model.cancel() } }
                } else {
                    Text(cmp("summary",["count":"\(model.total)", "changes":"\(model.differences)"]))
                    if model.filtering {
                        Button(cmp("hidden",["count":"\(model.hidden)"])) { model.clearFilters() }.buttonStyle(.link)
                    }
                    Spacer()
                    if let message = model.message {
                        Text(message).foregroundStyle(.orange).lineLimit(1).help(message)
                    } else {
                        Text(cmp("basis")).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }.font(.caption).padding(.horizontal,12).frame(height:34)
        }
    }
}

private struct EncodingPicker: View {
    @Bindable var viewer: ComparisonViewer
    let index: Int

    var body: some View {
        Picker(cmp("encoding"), selection: $viewer.encodings[index]) {
            ForEach(ComparisonEncoding.allCases, id: \.self) { code in
                Text(code == .automatic ? cmp("detect") : code.rawValue).tag(code)
            }
        }.controlSize(.small).fixedSize().disabled(viewer.worker != nil)
    }
}

private struct ComparisonFileView: View {
    let model: ComparisonModel
    @Bindable var viewer: ComparisonViewer

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if model.isFolder {
                    Button(cmp("prev")) { model.nextFile(-1) }
                    Button(cmp("next")) { model.nextFile(1) }
                }
                if let result = viewer.result { Text(cmp(result.rawValue)) }
                if let notice = viewer.notice { Text(notice).foregroundStyle(.orange).lineLimit(1).help(notice) }
                Spacer()
                if viewer.worker != nil {
                    ProgressView().controlSize(.small)
                    Text(viewer.progress)
                    Button(L10n.t("native.file.cancel")) { viewer.cancel() }
                } else if viewer.pair.left != nil && viewer.pair.right != nil {
                    if viewer.text != nil {
                        Menu(cmp("editText")) {
                            Button(cmp("editLeft")) { viewer.editSide(right: false, merge: false) }
                                .disabled(!viewer.canEdit(right: false))
                            Button(cmp("editRight")) { viewer.editSide(right: true, merge: false) }
                                .disabled(!viewer.canEdit(right: true))
                            Divider()
                            Button(cmp("mergeLeft")) { viewer.editSide(right: false, merge: true) }
                                .disabled(!viewer.canEdit(right: false))
                            Button(cmp("mergeRight")) { viewer.editSide(right: true, merge: true) }
                                .disabled(!viewer.canEdit(right: true))
                        }.disabled(viewer.stale).fixedSize()
                    }
                    if viewer.text?.blocks.isEmpty == false {
                        Menu(cmp("editChange")) {
                            Button(cmp("adoptLeft")) { viewer.adopt(toRight: true) }.disabled(!viewer.canAdopt(toRight: true))
                            Button(cmp("adoptRight")) { viewer.adopt(toRight: false) }.disabled(!viewer.canAdopt(toRight: false))
                        }.fixedSize()
                    }
                    Button(cmp("verify")) { viewer.verify() }.disabled(viewer.stale)
                }
            }.controlSize(.small).padding(10)
            if let backup = viewer.backup {
                HStack {
                    Text(cmp("backupSaved") + " " + backup.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    if viewer.backupDevice == "local" {
                        Button(cmp("showBackup")) { NSWorkspace.shared.activateFileViewerSelecting([backup]) }
                    } else {
                        Text(viewer.backupDevice).foregroundStyle(.secondary)
                    }
                    Button { viewer.backup = nil } label: { Image(systemName: "xmark") }
                }.font(.caption).padding(.horizontal,12).padding(.bottom,6)
            }
            if let text = viewer.text {
                ComparisonTextView(viewer:viewer,text:text)
            } else if let pictures = viewer.pictures {
                ComparisonImageView(pictures:pictures)
            } else if viewer.worker == nil {
                ContentUnavailableView {
                    Label(cmp("metadata"),systemImage:"doc.text.magnifyingglass")
                } description: {
                    Text(viewer.notice ?? cmp("fallback"))
                } actions: {
                    HStack {
                        external(viewer.pair.left,side:"left")
                        external(viewer.pair.right,side:"right")
                    }
                }
            } else { Spacer() }
        }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.top)
        .sheet(item: $viewer.draft) { draft in ComparisonEditor(viewer: viewer, draft: draft) }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(4)) } catch { return }
                await viewer.checkFreshness()
            }
        }
    }

    @ViewBuilder func external(_ item: ComparisonItem?, side: String) -> some View {
        if let item, item.file.deviceID == "local" {
            Button(cmp("external") + " · " + cmp(side)) {
                NSWorkspace.shared.open(URL(fileURLWithPath:item.file.path))
            }
        }
    }
}
