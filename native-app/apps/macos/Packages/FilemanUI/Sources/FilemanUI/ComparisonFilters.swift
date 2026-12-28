import FilemanCoreFFI
import SwiftUI

/// Within a pair, one side must satisfy every field. Ranges are inclusive.
struct ComparisonFilters: Codable, Equatable {
    var name = ""
    var extensions = ""
    var minimum = ""
    var maximum = ""
    var from: Date?
    var through: Date?

    var isEmpty: Bool { self == ComparisonFilters() }
    var valid: Bool {
        let low = UInt64(minimum)
        let high = UInt64(maximum)
        return (minimum.isEmpty || low != nil) && (maximum.isEmpty || high != nil) &&
            (low ?? 0) <= (high ?? .max) &&
            Calendar.current.startOfDay(for: from ?? .distantPast) <= (through ?? .distantFuture)
    }

    func predicate() -> (ComparisonItem) -> Bool {
        let allowed = Set(extensions.lowercased().split(whereSeparator: { $0.isWhitespace || ",，;".contains($0) })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) })
        let min = UInt64(minimum), max = UInt64(maximum)
        let start = from.map { Calendar.current.startOfDay(for: $0) }
        let end = through.flatMap { Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: $0)) }
        return { item in
            guard name.isEmpty || item.name.localizedCaseInsensitiveContains(name) else { return false }
            if !allowed.isEmpty {
                guard item.kind == .file, allowed.contains((item.name as NSString).pathExtension.lowercased()) else { return false }
            }
            if let min, item.kind != .file || item.size < min { return false }
            if let max, item.kind != .file || item.size > max { return false }
            if start != nil || end != nil {
                guard let date = (try? Date(item.modified, strategy: .iso8601)) ??
                        (try? Date(item.modified, strategy: .iso8601.time(includingFractionalSeconds: true))) else { return false }
                if let start, date < start { return false }
                if let end, date >= end { return false }
            }
            return true
        }
    }

    var summary: String {
        var parts = [name, extensions].filter { !$0.isEmpty }
        if !minimum.isEmpty { parts.append("≥ \(minimum) B") }
        if !maximum.isEmpty { parts.append("≤ \(maximum) B") }
        if let from { parts.append("≥ " + from.formatted(date: .numeric, time: .omitted)) }
        if let through { parts.append("≤ " + through.formatted(date: .numeric, time: .omitted)) }
        return parts.joined(separator: " · ")
    }
}

struct ComparisonPreset: Codable, Equatable {
    let status: PairFilter
    let fields: ComparisonFilters
}

@MainActor
struct ComparisonFilterEditor: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("native.comparison.presets") private var saved = Data()
    @State private var fields: ComparisonFilters
    @State private var status: PairFilter
    @State private var title = ""
    let model: ComparisonModel

    init(model: ComparisonModel) {
        self.model = model
        _fields = State(initialValue: model.fields)
        _status = State(initialValue: model.filter)
    }

    private var presets: [String: ComparisonPreset] {
        (try? JSONDecoder().decode([String: ComparisonPreset].self, from: saved)) ?? [:]
    }

    private var key: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save(_ preset: ComparisonPreset?) {
        var items = presets
        items[key] = preset
        if let data = try? JSONEncoder().encode(items) { saved = data }
    }

    private func date(_ name: String, _ value: Binding<Date?>) -> some View {
        HStack {
            Toggle(cmp(name), isOn: Binding(get: { value.wrappedValue != nil },
                                            set: { value.wrappedValue = $0 ? Date() : nil }))
            if value.wrappedValue != nil {
                DatePicker(cmp(name), selection: Binding(get: { value.wrappedValue ?? Date() },
                                                       set: { value.wrappedValue = $0 }),
                           displayedComponents: .date).labelsHidden()
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(cmp("criteria")).font(.headline)
                Spacer()
                Picker("", selection: $status) {
                    ForEach(PairFilter.allCases, id: \.self) { Text(cmp($0.rawValue)).tag($0) }
                }.labelsHidden().frame(width: 160)
            }
            Text(cmp("sameSide")).font(.caption).foregroundStyle(.secondary)
            TextField(cmp("containsName"), text: $fields.name)
            TextField(cmp("suffixes"), text: $fields.extensions)
            HStack {
                TextField(cmp("minSize"), text: $fields.minimum)
                Text("–")
                TextField(cmp("maxSize"), text: $fields.maximum)
            }
            HStack {
                date("fromDate", $fields.from)
                Spacer()
                date("untilDate", $fields.through)
            }
            if !fields.valid { Text(cmp("badRange")).foregroundStyle(.red).font(.caption) }
            Divider()
            HStack {
                Menu(cmp("presets")) {
                    ForEach(presets.keys.sorted(), id: \.self) { name in
                        Button(name) {
                            guard let preset = presets[name] else { return }
                            title = name
                            fields = preset.fields
                            status = preset.status
                        }
                    }
                }.fixedSize().disabled(presets.isEmpty)
                TextField(cmp("presetName"), text: $title)
                Button(cmp(presets[key] == nil ? "savePreset" : "updatePreset")) {
                    save(.init(status: status, fields: fields))
                }.disabled(key.isEmpty || !fields.valid)
                Button { save(nil); title = "" } label: { Image(systemName: "trash") }
                    .disabled(presets[key] == nil).help(cmp("deletePreset"))
            }
            HStack {
                Button(cmp("clearFilter")) { fields = .init(); status = .all }
                Spacer()
                Button(L10n.t("native.file.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(cmp("applyFilter")) {
                    model.applyFilters(.init(status: status, fields: fields))
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!fields.valid)
            }
        }.textFieldStyle(.roundedBorder).padding(18).frame(width: 438)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}
