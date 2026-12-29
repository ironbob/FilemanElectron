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

    @MainActor
    private static func importTabs(_ rows: [[String: Any]], devices: [Device]) -> Data? {
        var tabs = [TabSession]()
        var active = 0
        for row in rows {
            let panes = row["panes"] as? [[String: Any]] ?? []
            func make(_ i: Int, side: PaneSide) -> PaneState? {
                guard panes.indices.contains(i), let path = panes[i]["path"] as? String,
                      let id = panes[i]["device"] as? String,
                      let device = devices.first(where: { $0.id == id }) else { return nil }
                let pane = PaneState(side: side, location: .init(deviceId: id, path: path),
                                     deviceName: device.name, deviceType: device.deviceType,
                                     capabilities: device.capabilities, sidebarID: nil)
                pane.viewMode = PaneViewMode(rawValue: panes[i]["view"] as? String ?? "") ?? .list
                let sizes: [String: CGFloat] = ["small": 40, "medium": 64, "large": 96, "xlarge": 128]
                pane.iconPoints = sizes[panes[i]["grid"] as? String ?? ""] ?? 64
                func history(_ key: String) -> [NavigationLocation] {
                    (panes[i][key] as? [String] ?? []).suffix(100).map { .init(deviceId: id, path: $0, title: nil, sidebarID: nil) }
                }
                pane.backStack = history("back")
                pane.forwardStack = history("forward")
                return pane
            }
            guard let left = make(0, side: .left), let right = make(1, side: .right) ?? make(0, side: .right) else { continue }
            let tab = TabSession(left: left, right: right)
            tab.rightPaneVisible = panes.count > 1 && panes[1]["device"] as? String == right.deviceId
            tab.activeSide = tab.rightPaneVisible && panes[1]["active"] as? Bool == true ? .right : .left
            tab.alias = row["alias"] as? String
            tab.pinned = row["pinned"] as? Bool ?? false
            if row["active"] as? Bool == true { active = tabs.count }
            tabs.append(tab)
        }
        guard let session = WindowSession(tabs: tabs, index: active) else { return nil }
        return try? JSONEncoder().encode(session)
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
            for field in ["sidebarWidth", "inspectorWidth"] {
                let key = "fileman." + field
                if let width = report[field] as? Double, width.isFinite && width > 0,
                   defaults.object(forKey: key) == nil {
                    defaults.set(width, forKey: key)
                }
            }
            if let hex = report["hexPrefs"] as? [String: Any] {
                for field in ["bprPref", "fontSize", "inspectorWidth", "showAscii", "inspectorCollapsed"] {
                    let key = "fileman.hex." + field
                    guard defaults.object(forKey: key) == nil, let value = hex[field] as? NSNumber else { continue }
                    defaults.set(value, forKey: key)
                }
            }
            if let widths = report["columnWidths"] as? [String: Any] {
                for column in ["modified", "size", "kind", "permissions"] {
                    let key = "fileman.column." + column
                    if let width = widths[column] as? Double, width.isFinite && width > 0,
                       defaults.object(forKey: key) == nil {
                        defaults.set(width, forKey: key)
                    }
                }
            }
            for (field, prefix) in [("lastAndroid", "android:"), ("lastHarmony", "ohos:")] {
                let key = "fileman.install." + field
                if let id = report[field] as? String, defaults.object(forKey: key) == nil {
                    defaults.set(id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : id, forKey: key)
                }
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
            if let confirm = report["confirmDelete"] as? Bool, defaults.object(forKey: "fileman.confirmTrash") == nil {
                defaults.set(confirm, forKey: "fileman.confirmTrash")
            }
            if let tabs = report["tabs"] as? [[String: Any]], !tabs.isEmpty,
               let devices = try? await core.listDevices(), let session = importTabs(tabs, devices: devices) {
                if automatic && defaults.data(forKey: SettingsKeys.savedWindow) == nil &&
                    (defaults.object(forKey: SettingsKeys.restoreTabs) == nil || defaults.bool(forKey: SettingsKeys.restoreTabs)) {
                    defaults.set(session, forKey: SettingsKeys.savedWindow)
                    if defaults.object(forKey: SettingsKeys.restoreTabs) == nil { defaults.set(true, forKey: SettingsKeys.restoreTabs) }
                } else {
                    defaults.set(session, forKey: "fileman.pendingLegacyTabs")
                }
            }
            let library = LogLibrary.shared
            library.importPreferences(history: report["filterHistory"] as? [String] ?? [], levels: report["levels"] as? [String] ?? [])
            let selected = report["activeScheme"] as? String
            if library.data.activeName == nil, let selected,
               let i = ["builtin-log-levels", "builtin-enhanced"].firstIndex(of: selected), library.presets.indices.contains(i) {
                library.remember(library.presets[i].id)
            }
            library.importFilters(report["filters"] as? [String] ?? [])
            var schemes = 0
            var skipped = report["skipped"] as? Int ?? 0
            for var item in report["schemes"] as? [[String: Any]] ?? [] {
                item["version"] = 1
                item["type"] = "fileman-color-scheme"
                do {
                    let data = try JSONSerialization.data(withJSONObject: item)
                    let value = try JSONDecoder().decode(LogScheme.self, from: data)
                    let importedID: UUID
                    if let existing = library.data.schemes.first(where: { $0.scheme == value }) {
                        importedID = existing.id
                    } else {
                        importedID = try library.save(value)
                        schemes += 1
                    }
                    if let selected, selected == item["id"] as? String, library.data.activeName == nil {
                        library.remember(importedID)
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
