import AppKit
import SwiftUI
import FilemanCoreFFI
import QuickLookUI

struct PictureView: View {
    @ObservedObject private var appearance = AppearanceManager.shared
    @Bindable var model: PictureModel
    @State private var fallback = false

    private func icon(_ system: String, _ title: String, selected: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system).frame(width: 24, height: 24)
                .background(selected ? Color(nsColor: appearance.theme.accent).opacity(0.2) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .foregroundStyle(selected ? Color(nsColor: appearance.theme.accent) : .primary)
        }.buttonStyle(.borderless).help(title).accessibilityLabel(title)
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if model.tool == .crop { cropBar }
            HStack(spacing: 0) {
                ZStack {
                    if let failure = model.failure {
                        ContentUnavailableView {
                            Label(model.title, systemImage: "photo.badge.exclamationmark")
                        } description: { Text(failure) } actions: {
                            Button(pic("preview")) { fallback = true }
                            Button(L10n.t("native.file.refresh")) { model.reload() }
                            Button(L10n.t("native.file.reveal")) {
                                NSWorkspace.shared.activateFileViewerSelecting([model.urls[model.index]])
                            }
                        }
                    } else if model.source != nil {
                        PictureCanvas(model: model)
                    } else { ProgressView() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.tool != .pan && model.tool != .crop && model.source != nil {
                    Divider()
                    PictureRail(model: model)
                }
            }
            Divider()
            footer
        }
        .themePanel()
        .sheet(isPresented: $fallback) {
            VStack {
                PictureFallback(url: model.urls[model.index])
                Button(L10n.t("native.menu.closePreview")) { fallback = false }.keyboardShortcut(.cancelAction)
            }.padding().frame(width: 640, height: 480)
        }
        .disabled(model.saving)
        .overlay { if model.saving { ProgressView().padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            icon("chevron.left", L10n.t("preview.common.prevImageAria")) { model.step(-1) }.disabled(model.index == 0)
            Text("\(model.index + 1) / \(model.urls.count)").monospacedDigit().font(.caption)
            icon("chevron.right", L10n.t("preview.common.nextImageAria")) { model.step(1) }.disabled(model.index + 1 >= model.urls.count)
            Divider().frame(height: 18)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    icon("minus.magnifyingglass", L10n.t("preview.common.zoomOutTip")) { model.magnify(model.scale / 1.25) }
                    Menu("\(Int((model.scale * 100).rounded()))%") {
                        Button(L10n.t("preview.image.fitWindowTip")) { model.fit() }
                        ForEach([25, 50, 100, 200, 400], id: \.self) { p in
                            Button("\(p)%") { model.magnify(CGFloat(p) / 100) }
                        }
                    }.menuStyle(.borderlessButton).fixedSize()
                    icon("plus.magnifyingglass", L10n.t("preview.common.zoomInTip")) { model.magnify(model.scale * 1.25) }
                    icon("arrow.down.right.and.arrow.up.left", L10n.t("preview.image.fitWindowTip")) { model.fit() }
                    icon("rotate.left", L10n.t("preview.image.rotateLeftTip")) { model.rotate(-1) }.disabled(model.tool == .crop)
                    icon("rotate.right", L10n.t("preview.image.rotateRightTip")) { model.rotate(1) }.disabled(model.tool == .crop)
                    Divider().frame(height: 18)
                    icon("hand.raised", pic("pan"), selected: model.tool == .pan) { model.choose(.pan) }
                    icon("crop", L10n.t("preview.editToolbar.cropTip"), selected: model.tool == .crop) { model.choose(.crop) }
                    let annotating = model.tool != .crop && model.tool != .pan
                    icon("pencil.tip.crop.circle", L10n.t("preview.editToolbar.annotateTip"), selected: annotating) {
                        model.choose(annotating ? .pan : .select)
                    }
                    icon("arrow.uturn.backward", L10n.t("preview.editToolbar.undoTip")) { model.undo() }.disabled(!model.canUndo)
                    icon("arrow.uturn.forward", L10n.t("preview.editToolbar.redoTip")) { model.undo(true) }.disabled(!model.canRedo)
                }.padding(.horizontal, 2)
            }.disabled(model.source == nil)
            Button(L10n.t(model.dirty || model.candidate != nil ? "preview.editToolbar.done" : "preview.editToolbar.saveAsTip")) {
                model.save()
            }.buttonStyle(.borderedProminent).disabled(model.source == nil)
            Menu {
                Button(L10n.t("preview.editToolbar.saveAsTip")) { model.save() }.disabled(model.source == nil)
                Button(L10n.t("preview.editToolbar.batchCompress")) { model.workspace?.showPictureExport(model.urls) }
                    .disabled(model.dirty)
                Button(L10n.t("preview.editToolbar.batchRename")) { model.renameCollection() }
                    .disabled(model.urls.count < 2 || model.dirty)
                Divider()
                Button(L10n.t("native.file.refresh")) { if model.authorizeChange() { model.reload() } }
                Button(L10n.t("native.file.reveal")) { NSWorkspace.shared.activateFileViewerSelecting([model.urls[model.index]]) }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize().help(L10n.t("preview.editToolbar.moreAria"))
        }.padding(.horizontal, 12).frame(height: 44).background(.bar)
            .accessibilityElement(children: .contain).accessibilityLabel(L10n.t("preview.editToolbar.toolbarAria"))
    }

    private var cropBar: some View {
        HStack {
            Text(L10n.t("preview.image.dragToCropHint")).lineLimit(1)
            Spacer()
            Picker("", selection: $model.ratio) {
                Text(L10n.t("preview.image.aspectFree")).tag(CGFloat.zero)
                Text("1∶1").tag(CGFloat(1))
                Text("4∶3").tag(CGFloat(4.0 / 3))
                Text("3∶2").tag(CGFloat(1.5))
                Text("16∶9").tag(CGFloat(16.0 / 9))
                Text("9∶16").tag(CGFloat(9.0 / 16))
            }.labelsHidden().frame(width: 90).onChange(of: model.ratio) { model.candidate = nil }
            Button(L10n.t("native.file.cancel")) { model.choose(.pan) }
            Button(pic("apply")) { model.applyCrop() }.disabled(model.candidate == nil)
        }.padding(.horizontal, 12).frame(height: 38)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let notice = model.notice {
                Button(pic("saved", ["name": notice.lastPathComponent])) {
                    NSWorkspace.shared.activateFileViewerSelecting([notice])
                }.buttonStyle(.link).lineLimit(1).help(notice.path)
            } else {
                Text(model.title).lineLimit(1).truncationMode(.middle)
            }
            if let source = model.source {
                let size = model.candidate?.applying(model.draft.transform).size ?? model.draft.dimensions
                if model.dirty { Text(L10n.t("preview.editToolbar.editedBadge")).foregroundStyle(Color(nsColor: appearance.theme.accent)) }
                Spacer()
                if !source.singleFrame { Text(pic("singleFrame")).foregroundStyle(.orange) }
                Text("\(Int(size.width)) × \(Int(size.height)) px").monospacedDigit()
                Text(Format.bytes(UInt64(source.stamp.size)))
            }
        }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12).frame(height: 30).background(.bar)
    }
}

private struct PictureFallback: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> QLPreviewView {
        let preview = QLPreviewView(frame: .zero, style: .normal)!
        preview.previewItem = url as NSURL
        return preview
    }
    func updateNSView(_ view: QLPreviewView, context: Context) {}
    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) {
        view.previewItem = nil
        view.close()
    }
}
