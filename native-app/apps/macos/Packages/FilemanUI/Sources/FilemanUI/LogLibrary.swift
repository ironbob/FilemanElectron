import Foundation
import Observation
import FilemanCoreFFI

struct LogRule: Codable, Equatable, Sendable {
    var matchType = "contains"
    var value = ""
    var scope = "fragment"
    var colorKey = "red"
}

struct LogScheme: Codable, Equatable, Sendable {
    var type = "fileman-color-scheme"
    var version = 1
    var name: String
    var rules: [LogRule]

    func json() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }

    // Compile valid rows for live preview. An invalid draft can never replace
    // the saved scheme or enter the import library.
    @concurrent func preview() async throws -> (LogColors?, [Int: String]) {
        var valid = self
        valid.name = "Preview"
        valid.rules = []
        var issues: [Int: String] = [:]
        for (offset, rule) in rules.enumerated() {
            try Task.checkCancellation()
            do {
                _ = try LogColors(json: LogScheme(name: "Preview", rules: [rule]).json())
                valid.rules.append(rule)
            } catch CoreError.io(let detail) {
                let summary = detail.split(separator: "\n").last.map(String.init) ?? detail
                issues[offset] = "#\(offset + 1) · " + summary.replacingOccurrences(of: "Rule 1: ", with: "")
            }
        }
        return (valid.rules.isEmpty ? nil : try LogColors(json: valid.json()), issues)
    }

    @concurrent static func read(_ url: URL) async throws -> LogScheme {
        let resource = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard resource.isRegularFile == true, (resource.fileSize ?? .max) <= 262144 else {
            throw CoreError.fileTooLarge(maxBytes: 262144)
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: 262145) ?? Data()
        let json = String(decoding: data, as: UTF8.self)
        _ = try LogColors(json: json)
        return try JSONDecoder().decode(Self.self, from: data)
    }

    @concurrent func export(to url: URL) async throws {
        let data = try JSONEncoder().encode(self)
        try data.write(to: url, options: .withoutOverwriting)
    }
}

@MainActor @Observable
final class LogLibrary {
    static let shared = LogLibrary(defaults: .standard)
    private static let key = "fileman.logAnalysis.v1"
    private let defaults: UserDefaults
    struct Saved: Codable, Identifiable {
        var id = UUID()
        var scheme: LogScheme
    }
    struct Settings: Codable {
        var activeName: String?
        var history: [String] = []
        var favorites: [String] = []
        var extra: [String: String] = [:]
        var schemes: [Saved] = []
    }
    private(set) var data: Settings {
        didSet { if let encoded = try? JSONEncoder().encode(data) { defaults.set(encoded, forKey: Self.key) } }
    }
    let presets = LogPresets.schemes.compactMap {
        try? Saved(scheme: JSONDecoder().decode(LogScheme.self, from: Data($0.utf8)))
    }
    let baseline = (try? JSONDecoder().decode([String: [String]].self, from: Data(LogPresets.vocabulary.utf8))) ?? [:]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        data = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) } ?? Settings()
    }

    var levels: [String: [String]] {
        var result = baseline
        for (key, extra) in data.extra {
            result[key, default: []] += extra.split { $0.isWhitespace || $0 == "," || $0 == "，" }.map(String.init)
        }
        return result
    }

    func updateLevels(_ extra: [String: String]) { data.extra = extra }

    func importFilters(_ items: [String]) {
        for item in items.prefix(100) where !item.isEmpty && item.count <= 4096 && !data.favorites.contains(item) {
            data.favorites.append(item)
        }
    }

    func importPreferences(history: [String], levels: [String]) {
        for term in history where !term.isEmpty && term.count <= 4096 && data.history.count < 30 && !data.history.contains(term) {
            data.history.append(term)
        }
        if data.extra["custom"] == nil && !levels.isEmpty {
            data.extra["custom"] = levels.prefix(200).filter { $0.count <= 128 }.joined(separator: ",")
        }
    }

    var activeID: UUID? { (presets + data.schemes).first { $0.scheme.name == data.activeName }?.id }
    func remember(_ id: UUID?) { data.activeName = item(id)?.scheme.name }

    func record(_ query: String) {
        guard !query.isEmpty, data.history.first != query else { return }
        data.history = [query] + data.history.filter { $0 != query }.prefix(29)
    }

    func toggle(_ query: String) {
        guard !query.isEmpty else { return }
        if data.favorites.contains(query) { data.favorites.removeAll { $0 == query } }
        else { data.favorites.insert(query, at: 0) }
    }

    func item(_ id: UUID?) -> Saved? { (presets + data.schemes).first { $0.id == id } }
    func custom(_ id: UUID?) -> Bool { data.schemes.contains { $0.id == id } }

    @discardableResult
    func save(_ scheme: LogScheme, replacing id: UUID? = nil) throws -> UUID {
        if id != nil && !custom(id) { throw CoreError.readOnlyPath(path: scheme.name) }
        var value = scheme
        let base = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.name = base
        var suffix = 2
        let names = Set((presets + data.schemes).filter { $0.id != id }.map(\.scheme.name))
        while names.contains(value.name) { value.name = "\(base) \(suffix)"; suffix += 1 }
        _ = try LogColors(json: value.json())
        if let index = data.schemes.firstIndex(where: { $0.id == id }) {
            data.schemes[index].scheme = value
            return data.schemes[index].id
        }
        let saved = Saved(scheme: value)
        data.schemes.append(saved)
        return saved.id
    }

    func remove(_ id: UUID) { data.schemes.removeAll { $0.id == id } }
}
