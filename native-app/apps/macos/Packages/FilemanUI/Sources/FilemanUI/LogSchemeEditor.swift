import SwiftUI
import FilemanCoreFFI

struct LogSchemeEditor: View {
    @Bindable var model: LogModel
    @State private var issues: [Int: String] = [:]
    @State private var failure: String?
    @State private var validated: LogScheme?
    @State private var sample: [LogLine] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(logLabel(model.editingID == nil ? "new" : "edit")).font(.headline)
            TextField(logLabel("name"), text: $model.draft.name).textFieldStyle(.roundedBorder)
            Divider()
            ScrollView {
                VStack(alignment: .leading) {
                    ForEach(model.draft.rules.indices, id: \.self) { index in
                        row(index)
                        if let issue = issues[index] {
                            Text(issue).font(.caption).foregroundStyle(.red).lineLimit(4).help(issue)
                        }
                    }
                }
            }.frame(height: 185)
            Button(logLabel("add"), systemImage: "plus") { model.draft.rules.append(LogRule()) }
                .disabled(model.draft.rules.count >= 128)
            Text(logLabel("preview")).font(.headline)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(sample, id: \.number) { line in
                    Text(styled(line)).lineLimit(1).font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(line.tint.map { Color(nsColor: logTint($0)).opacity(0.17) } ?? .clear)
                }
            }.frame(height: 62, alignment: .topLeading)
            if let failure { Text(failure).foregroundStyle(.red).lineLimit(2) }
            HStack {
                Spacer()
                Button(L10n.t("native.file.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(logLabel("apply")) {
                    do {
                        model.activate(try model.library.save(model.draft, replacing: model.editingID))
                        dismiss()
                    } catch { failure = inspectionError(error) }
                }.keyboardShortcut(.defaultAction)
                    .disabled(validated != model.draft || !issues.isEmpty || model.draft.rules.isEmpty ||
                              model.draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width: 720).background(Color(nsColor: .windowBackgroundColor))
        .task(id: model.draft) {
            do {
                let draft = model.draft
                try await Task.sleep(for: .milliseconds(160))
                let (colors, errors) = try await draft.preview()
                let preview = try await model.result?.page(model.selected.first ?? 0, colors: colors, limit: 3) ?? []
                try Task.checkCancellation()
                issues = errors
                failure = nil
                sample = preview
                validated = draft
            } catch { if !Task.isCancelled { failure = inspectionError(error) } }
        }
    }

    private func styled(_ line: LogLine) -> AttributedString {
        let value = NSMutableAttributedString(string: line.text)
        for (range, key) in line.spans {
            value.addAttribute(.backgroundColor, value: logTint(key).withAlphaComponent(0.26), range: range)
        }
        return AttributedString(value)
    }

    private func row(_ index: Int) -> some View {
        // SwiftUI may still ask a disappearing row for its value after delete.
        let rule = Binding<LogRule>(
            get: { model.draft.rules.indices.contains(index) ? model.draft.rules[index] : LogRule() },
            set: { if model.draft.rules.indices.contains(index) { model.draft.rules[index] = $0 } }
        )
        return HStack {
            Text("\(index+1)").monospacedDigit().frame(width: 25)
            picker(["contains", "word", "equals", "regex"], rule.matchType)
            TextField(logLabel("match"), text: rule.value).textFieldStyle(.roundedBorder)
                .foregroundStyle(issues[index] == nil ? Color.primary : Color.red)
            picker(["line", "fragment"], rule.scope)
            Circle().fill(Color(nsColor: logTint(rule.colorKey.wrappedValue))).frame(width: 10)
            picker(["red","orange","yellow","green","cyan","blue","purple","pink","gray"], rule.colorKey)
            Button { model.draft.rules.swapAt(index, index-1) } label: { Image(systemName: "arrow.up") }
                .disabled(index == 0).help(logLabel("up"))
            Button { model.draft.rules.swapAt(index, index+1) } label: { Image(systemName: "arrow.down") }
                .disabled(index + 1 == model.draft.rules.count).help(logLabel("down"))
            Button { model.draft.rules.remove(at: index) } label: { Image(systemName: "trash") }
                .help(L10n.t("native.file.delete"))
        }.controlSize(.small)
    }

    private func picker(_ options: [String], _ binding: Binding<String>) -> some View {
        Picker("", selection: binding) {
            ForEach(options, id: \.self) { Text(logLabel($0)).tag($0) }
        }.labelsHidden().frame(width: 90)
    }
}

struct LogLevelEditor: View {
    let model: LogModel
    @State var extra: [String: String]
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(logLabel("levels")).font(.headline)
            ForEach(model.library.baseline.keys.sorted(), id: \.self) { level in
                Text("level(\(level))  ·  " + (model.library.baseline[level] ?? []).joined(separator: ", "))
                    .font(.callout).foregroundStyle(.secondary)
                TextField(logLabel("extra"), text: Binding(get: { extra[level] ?? "" }, set: { extra[level] = $0 })).textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button(L10n.t("native.file.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(logLabel("apply")) {
                    model.library.updateLevels(extra)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 530)
    }
}
