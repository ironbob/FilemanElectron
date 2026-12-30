import SwiftUI
import FilemanCoreFFI

struct ArchiveBrowser<Preview: View>: View {
    @Bindable var model: FolderContents
    let rows: [FolderContents.Row]
    let current: FolderContents.Row?
    @ViewBuilder let preview: () -> Preview
    @ObservedObject private var appearance = AppearanceManager.shared
    private var theme: FilemanTheme { appearance.theme }
    private var secondary: Color { Color(nsColor: theme.secondary) }
    private var accent: Color { Color(nsColor: theme.accent) }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "archivebox.fill").foregroundStyle(accent)
                    Text(model.title).font(.headline).lineLimit(1).truncationMode(.middle).help(model.title)
                    Spacer(minLength: 0)
                    if model.running {
                        ProgressView().controlSize(.small)
                        tool("stop.circle", "native.file.cancel", model.cancel)
                    } else {
                        tool("arrow.clockwise", "native.file.refresh", model.reload)
                    }
                }.padding(.horizontal, 14).frame(height: 44)
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(secondary)
                    TextField(L10n.t("native.archive.filter"), text: $model.query)
                        .textFieldStyle(.plain)
                        .disabled(model.running && !model.searching)
                        .onChange(of: model.query) { _, _ in
                            if model.searching { model.indexArchive(expanding: false) }
                        }
                        .onSubmit { model.indexArchive(expanding: false) }
                    if !model.query.isEmpty {
                        tool("xmark.circle.fill", "common.close") { model.query = "" }
                    }
                }.padding(.horizontal, 10).frame(height: 30)
                    .background(Color(nsColor: theme.surface), in: RoundedRectangle(cornerRadius: theme.radius))
                    .overlay(RoundedRectangle(cornerRadius: theme.radius).stroke(secondary.opacity(0.2)))
                    .padding(.horizontal, 10).padding(.bottom, 10)
                Divider()
                tree
                Divider()
                HStack(spacing: 10) {
                    Text(model.indexed && !model.searching ? model.summary :
                         L10n.t("preview.zip.itemsCount", ["n": String(rows.count)]))
                        .font(.caption).monospacedDigit().lineLimit(1)
                    Spacer()
                    Button(L10n.t("preview.common.expandAll"), action: model.expandAll)
                    Button(L10n.t("preview.common.collapseAll"), action: model.collapseAll)
                }.buttonStyle(.borderless).controlSize(.small).disabled(model.running).foregroundStyle(secondary).padding(.horizontal, 12).frame(height: 34)
            }.frame(minWidth: 214, idealWidth: 310, maxWidth: 360)
                .background(Color(nsColor: theme.chrome))
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text(current.map { model.relativePath($0).replacingOccurrences(of: "/", with: "  /  ") } ?? L10n.t("native.file.archiveTree"))
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Spacer(minLength: 0)
                    if let current, current.entry.canBrowseArchive {
                        Button(L10n.t("native.file.archiveTree")) { model.openNested(current) }
                    }
                    tool("chevron.left", "native.archive.previous") { model.step(-1) }
                    tool("chevron.right", "native.archive.next") { model.step(1) }
                }.padding(.horizontal, 14).frame(height: 44)
                Divider()
                if let current, current.entry.kind == .file {
                    preview()
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: current == nil ? "archivebox" : "folder.fill")
                            .font(.system(size: 46, weight: .light)).foregroundStyle(accent)
                        Text(current?.entry.name ?? model.title).font(.title3.weight(.semibold)).lineLimit(2)
                        Text(L10n.t("native.archive.hint")).foregroundStyle(secondary)
                    }.foregroundStyle(Color(nsColor: theme.ink)).multilineTextAlignment(.center).padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(minWidth: 150).background(Color(nsColor: theme.surface))
        }.tint(accent)
    }

    private func tool(_ icon: String, _ key: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(width: 22, height: 22).contentShape(Rectangle())
        }.buttonStyle(.borderless).help(L10n.t(key)).accessibilityLabel(L10n.t(key))
    }

    private var tree: some View {
        VStack(spacing: 0) {
            if !model.message.isEmpty {
                Text(model.message).font(.callout).foregroundStyle(.red).textSelection(.enabled).padding(10)
            }
            ScrollViewReader { proxy in
                List(rows, selection: $model.selected) { row in
                    entry(row).tag(row.id).listRowSeparator(.hidden)
                }
                .listStyle(.inset).scrollContentBackground(.hidden)
                .onChange(of: model.selected) { _, path in
                    if let path { proxy.scrollTo(path) }
                }
                .onKeyPress(.rightArrow) { disclosure(true) }
                .onKeyPress(.leftArrow) { disclosure(false) }
                .overlay {
                    if rows.isEmpty && model.message.isEmpty {
                        Text(L10n.t(model.running ? "preview.zip.buildingTree" :
                            (model.searching ? "native.quickJump.empty" : "native.archive.empty")))
                            .foregroundStyle(secondary)
                    }
                }
            }
        }
    }

    private func disclosure(_ expand: Bool) -> KeyPress.Result {
        guard let current, current.entry.kind == .dir, !model.searching, !model.running,
              model.expanded.contains(current.id) != expand else { return .ignored }
        model.toggle(current)
        return .handled
    }

    private func entry(_ row: FolderContents.Row) -> some View {
        let directory = row.entry.kind == .dir
        let open = model.searching || model.expanded.contains(row.id)
        let selected = model.selected == row.id
        return HStack(spacing: 6) {
            Image(systemName: open ? "chevron.down" : "chevron.right")
                .font(.system(size: 10, weight: .semibold)).frame(width: 10).opacity(directory ? 1 : 0)
            Image(systemName: directory ? (open ? "folder" : "folder.fill") : icon(row.entry.name))
                .foregroundStyle(selected ? Color.primary : accent).frame(width: 18)
            Text(row.entry.name).lineLimit(1).truncationMode(.middle)
                .fontWeight(directory ? .medium : .regular)
            Spacer(minLength: 0)
            if !directory {
                Text(Format.fileSize(row.entry)).font(.caption).monospacedDigit().opacity(0.8)
            }
        }.padding(.leading, CGFloat(min(row.depth, 9)) * 13).frame(minHeight: 25)
            .contentShape(Rectangle()).onTapGesture {
                model.selected = row.id
                if directory { model.toggle(row) }
            }.help(model.relativePath(row))
    }

    private func icon(_ name: String) -> String {
        switch FileKindRegistry.resolve(name)?.kind {
        case "image": "photo"
        case "video": "film"
        case "audio": "music.note"
        case "zip": "doc.zipper"
        case "text": "doc.text"
        default: "doc"
        }
    }
}
