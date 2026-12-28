import AppKit
import FilemanCoreFFI
import UniformTypeIdentifiers

@MainActor
public enum ElectronImport {
    private static let offered = "fileman.import.offered"
    private static var running = false

    private static var source: URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return ["fileman-electron", "Fileman", "FilemanElectron"]
            .map { support.appending(path: $0 + "/config.json") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    public static func present(_ core: LiveFilemanCore, automatic: Bool) async -> Bool {
        guard !running else { return false }
        running = true
        defer { running = false }
        let defaults = UserDefaults.standard
        var url = source
        if automatic {
            guard url != nil, !defaults.bool(forKey: offered), await core.canOfferImport() else { return false }
        } else {
            let open = NSOpenPanel()
            open.allowedContentTypes = [.json]
            open.directoryURL = url?.deletingLastPathComponent()
            open.message = L10n.t("native.migrate.select")
            guard open.runModal() == .OK else { return false }
            url = open.url
        }
        guard let url else { return false }
        let confirm = NSAlert()
        confirm.messageText = L10n.t("native.migrate.title")
        confirm.informativeText = url.path + "\n\n" + L10n.t("native.migrate.note")
        confirm.addButton(withTitle: L10n.t("native.migrate.start"))
        confirm.addButton(withTitle: L10n.t("native.file.cancel"))
        confirm.showsSuppressionButton = automatic
        let accepted = confirm.runModal() == .alertFirstButtonReturn
        if confirm.suppressionButton?.state == .on { defaults.set(true, forKey: offered) }
        guard accepted else { return false }
        do {
            let json = try await core.importElectronConfig(at: url)
            guard let report = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
                throw CoreError.io("config.json")
            }
            defaults.set(true, forKey: offered)
            if let value = report["hidden"] as? Bool, defaults.object(forKey: "fileman.showHidden") == nil {
                defaults.set(value, forKey: "fileman.showHidden")
                NotificationCenter.default.post(name: .filemanHiddenChanged, object: nil)
            }
            if let value = report["permissions"] as? Bool, defaults.object(forKey: "fileman.showPermissions") == nil {
                defaults.set(value, forKey: "fileman.showPermissions")
                NotificationCenter.default.post(name: .filemanPermissionsChanged, object: nil)
            }
            if let value = report["refresh"] as? Bool, defaults.object(forKey: SettingsKeys.autoRefresh) == nil {
                defaults.set(value, forKey: SettingsKeys.autoRefresh)
            }
            if let value = report["view"] as? String, PaneViewMode(rawValue: value) != nil,
               defaults.object(forKey: "fileman.defaultView") == nil {
                defaults.set(value, forKey: "fileman.defaultView")
            }
            if let language = report["language"] as? String, defaults.object(forKey: LanguageStore.defaultsKey) == nil {
                LanguageStore.shared.setLanguage(language.hasPrefix("en") ? .en : .zhHans, notify: false)
            }
            if let value = report["theme"] as? String, let mode = AppearanceMode(rawValue: value),
               defaults.object(forKey: AppearanceManager.defaultsKey) == nil {
                AppearanceManager.shared.apply(mode)
            }
            if let incoming = report["searchHistory"] as? [String] {
                var queries = defaults.stringArray(forKey: "fileman.searchHistory") ?? []
                for term in incoming where queries.count < 20 && !term.isEmpty && term.count <= 512 && !queries.contains(term) {
                    queries.append(term)
                }
                defaults.set(queries, forKey: "fileman.searchHistory")
                NotificationCenter.default.post(name: .filemanHistoryChanged, object: nil)
            }
            var recent = defaults.array(forKey: "fileman.recentLocations") as? [[String: String]] ?? []
            for item in report["recent"] as? [[String: String]] ?? [] where !recent.contains(item) {
                recent.append(item)
            }
            defaults.set(Array(recent.prefix(50)), forKey: "fileman.recentLocations")
            let library = LogLibrary.shared
            library.importFilters(report["filters"] as? [String] ?? [])
            var schemes = 0
            var skipped = report["skipped"] as? Int ?? 0
            for var item in report["schemes"] as? [[String: Any]] ?? [] {
                item["version"] = 1
                item["type"] = "fileman-color-scheme"
                do {
                    let data = try JSONSerialization.data(withJSONObject: item)
                    let value = try JSONDecoder().decode(LogScheme.self, from: data)
                    if !library.data.schemes.contains(where: { $0.scheme == value }) {
                        try library.save(value)
                        schemes += 1
                    }
                } catch { skipped += 1 }
            }
            let result = NSAlert()
            result.messageText = L10n.t("native.migrate.finished")
            var values = ["schemes": String(schemes), "skipped": String(skipped)]
            for field in ["devices", "favorites", "tags"] { values[field] = String(report[field] as? Int ?? 0) }
            result.informativeText = L10n.t("native.migrate.results", values)
            if report["storageSkipped"] as? Bool == true { result.informativeText += "\n" + L10n.t("native.migrate.partial") }
            result.runModal()
            NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
            return true
        } catch {
            let alert = NSAlert()
            alert.messageText = L10n.t("native.migrate.failed")
            alert.informativeText = inspectionError(error)
            alert.runModal()
            return false
        }
    }
}
