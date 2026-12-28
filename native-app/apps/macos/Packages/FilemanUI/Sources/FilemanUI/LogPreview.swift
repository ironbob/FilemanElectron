import AppKit
import FilemanCoreFFI
import SwiftUI

@MainActor
final class LogPane: NSView {
    let model: LogModel
    init(model: LogModel) {
        self.model = model
        super.init(frame: .zero)
        identifier = .init("logPreview")
        let host = NSHostingView(rootView: LogContent(model: model))
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        host.pinEdges(to: self)
    }
    required init?(coder: NSCoder) { nil }
}

@MainActor
func logLabel(_ key: String, _ args: [String: String] = [:]) -> String {
    L10n.t("native.logs." + key, args)
}

private struct LogContent: View {
    @Bindable var model: LogModel
    private var library: LogLibrary { model.library }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 10) {
                filterBar.padding(.trailing, 37)
                actions
            }.controlSize(.small).padding(12)
            Divider()
            if model.deviceID != nil {
                HStack {
                    Label(logLabel("deviceTail"), systemImage: "iphone")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button { model.refreshDeviceLog() } label: {
                        Label(logLabel("deviceRefresh"), systemImage: "arrow.clockwise")
                    }.disabled(model.busy || model.writing)
                }.font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                Divider()
            }
            if model.large { Text(logLabel("large")).foregroundStyle(.orange).padding(6) }
            if let issue = model.issue {
                Text((model.result == nil ? "" : logLabel("before") + " · ") + issue)
                    .foregroundStyle(.red).lineLimit(3).help(issue).textSelection(.enabled).padding(8)
            }
            if let result = model.result {
                LogTable(model: model, result: result, revision: model.revision)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay {
                        if result.count == 0 {
                            ContentUnavailableView {
                                Label(logLabel("none"), systemImage: "line.3.horizontal.decrease")
                            } actions: {
                                Button(logLabel("reset")) { model.query = "" }
                            }
                        }
                    }
            } else {
                Spacer()
            }
            Divider()
            status.padding(.horizontal, 12).frame(height: 31)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $model.editor) {
            LogSchemeEditor(model: model)
        }
        .sheet(isPresented: $model.levels) {
            LogLevelEditor(model: model, extra: library.data.extra)
        }
        .onChange(of: library.data.extra) { model.schedule(immediate: true) }
        .onChange(of: library.item(model.colorID)?.scheme) { _, scheme in
            model.activate(scheme == nil ? nil : model.colorID)
        }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Menu {
                Section(logLabel("hint")) {
                    forQueries(["level(error,warn)", "co(error) and not co(debug)", "lines(1-100)", "reg(^ERROR)"])
                }
                if !library.data.favorites.isEmpty {
                    Section(logLabel("star")) { forQueries(library.data.favorites) }
                }
                Section(logLabel("history")) { forQueries(library.data.history) }
            } label: { Image(systemName: "clock.arrow.circlepath") }
                .fixedSize().help(logLabel("history"))
            TextField("level(error,warn)  ·  co(timeout)  ·  lines(1-100)", text: $model.query)
                .font(.system(.body, design: .monospaced)).textFieldStyle(.roundedBorder)
                .onSubmit { model.schedule(immediate: true) }
            Button { model.query = "" } label: { Image(systemName: "xmark.circle") }
                .disabled(model.query.isEmpty).help(logLabel("clear"))
            Button { library.toggle(model.applied) } label: {
                Image(systemName: library.data.favorites.contains(model.applied) ? "star.fill" : "star")
            }.disabled(model.applied.isEmpty || model.busy || model.issue != nil).help(logLabel("star"))
            Toggle(logLabel("invert"), isOn: $model.invert)
            Toggle(logLabel("context"), isOn: $model.expanded)
            if model.expanded {
                Stepper("±\(model.radius)", value: $model.radius, in: 1...100).fixedSize()
            }
        }
    }

    private func forQueries(_ queries: [String]) -> some View {
        ForEach(queries, id: \.self) { query in
            Button(String(query.prefix(120))) { model.query = query }
        }
    }

    private func schemeName(_ saved: LogLibrary.Saved) -> String {
        if let index = library.presets.firstIndex(where: { $0.id == saved.id }) {
            return logLabel(index == 0 ? "severity" : "general")
        }
        return saved.scheme.name
    }

    private var schemes: some View {
        Menu {
            Button(logLabel("plain")) { model.activate(nil) }
            Section(logLabel("presets")) { choices(library.presets) }
            if !library.data.schemes.isEmpty {
                Section(logLabel("custom")) { choices(library.data.schemes) }
            }
            Divider()
            Button(logLabel("new")) { model.edit(new: true) }
            if let item = library.item(model.colorID) {
                Button(logLabel("duplicate")) { model.edit(copy: true) }
                if library.custom(item.id) {
                    Button(logLabel("edit")) { model.edit() }
                    Button(logLabel("export")) { model.savePanel(scheme: item.scheme) }
                    Button(logLabel("remove"), role: .destructive) {
                        library.remove(item.id)
                        model.activate(nil)
                    }
                }
            }
            Button(logLabel("import")) { model.importPanel() }
        } label: {
            Label(library.item(model.colorID).map(schemeName) ?? logLabel("plain"), systemImage: "paintpalette")
        }.frame(maxWidth: 145)
    }

    private func choices(_ saved: [LogLibrary.Saved]) -> some View {
        ForEach(saved) { item in
            Button { model.activate(item.id) } label: {
                if model.colorID == item.id { Label(schemeName(item), systemImage: "checkmark") }
                else { Text(schemeName(item)) }
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            schemes
            Button(logLabel("levels")) { model.levels = true }
            Spacer(minLength: 4)
            if model.colors != nil && !model.applied.isEmpty {
                Picker("", selection: $model.colorNavigation) {
                    Text(logLabel("filter")).tag(false)
                    Text(logLabel("colors")).tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            Group {
                Button { model.jump(true) } label: { Image(systemName: "chevron.up") }.help(logLabel("prev"))
                Button { model.jump(false) } label: { Image(systemName: "chevron.down") }.help(logLabel("next"))
            }.disabled(model.busy || model.result?.count == 0 || (model.applied.isEmpty && model.colors == nil))
            if let edit = model.editOriginal {
                Button(action: edit) { Image(systemName: "square.and.pencil") }
                    .help(L10n.t("native.file.editText") + " ⌘E")
            }
            Menu {
                Button(logLabel("copy")) { model.output(selection: true) }.disabled(model.selected.isEmpty)
                Button(logLabel("copyAll")) { model.output(selection: false) }
                Divider()
                Button(logLabel("saveSome")) { model.savePanel(selection: true) }.disabled(model.selected.isEmpty)
                Button(logLabel("save")) { model.savePanel() }
            } label: { Label(logLabel("result"), systemImage: "square.and.arrow.up") }
                .fixedSize().disabled(model.busy || model.writing || (model.result?.count ?? 0) == 0)
        }
    }

    private var status: some View {
        HStack {
            if model.busy || model.writing { ProgressView().controlSize(.small) }
            if let doc = model.result {
                Text(logLabel("hits", ["hits": doc.hits.formatted(), "count": doc.count.formatted(),
                                       "total": doc.total.formatted()])).monospacedDigit().fixedSize()
                if let index = model.selected.first {
                    Text(logLabel("position", ["n": (index+1).formatted()])).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(model.notice ?? logLabel("nochanges")).lineLimit(1).help(model.notice ?? "")
        }.font(.callout)
    }
}
