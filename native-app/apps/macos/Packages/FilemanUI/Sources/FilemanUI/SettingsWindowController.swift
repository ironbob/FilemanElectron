import AppKit
import SwiftUI
import FilemanHost

private struct SettingsView: View {
    @AppStorage(AppearanceManager.defaultsKey) private var appearanceRaw = AppearanceMode.system.rawValue
    @AppStorage(LanguageStore.defaultsKey) private var languageRaw = AppLanguage.zhHans.rawValue
    @AppStorage(SettingsKeys.restoreTabs) private var restoreTabs = false
    @State private var cacheBytes: UInt64 = 0
    @AppStorage("fileman.showHidden") private var showHidden = false
    @AppStorage("fileman.showPermissions") private var showPermissions = false
    @AppStorage("fileman.defaultView") private var defaultView = PaneViewMode.list.rawValue
    @AppStorage(SettingsKeys.autoRefresh) private var autoRefresh = true
    @AppStorage(SettingsKeys.alwaysShowTabBar) private var alwaysShowTabBar = false
    @ObservedObject private var languageStore = LanguageStore.shared

    var body: some View {
        Form {
            Section {
                Picker(L10n.t("settings.appearance"), selection: $appearanceRaw) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(L10n.t(mode.titleKey)).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)
            } footer: {
                Text(L10n.t("native.settings.accentHint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker(L10n.t("settings.language"), selection: $languageRaw) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.displayName).tag(language.rawValue)
                    }
                }
                .pickerStyle(.segmented)
            } footer: {
                Text(L10n.t("native.settings.languageNote"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(L10n.t("native.settings.tabs")) {
                Picker(L10n.t("native.settings.defaultView"), selection: $defaultView) {
                    Text(L10n.t("native.menu.list")).tag(PaneViewMode.list.rawValue)
                    Text(L10n.t("native.menu.grid")).tag(PaneViewMode.grid.rawValue)
                    Text(L10n.t("native.settings.columns")).tag(PaneViewMode.columns.rawValue)
                }.pickerStyle(.segmented)
                Toggle(L10n.t("settings.showHidden"), isOn: $showHidden)
                Toggle(L10n.t("native.settings.showPermissions"), isOn: $showPermissions)
                Toggle(L10n.t("native.settings.alwaysShowTabs"), isOn: $alwaysShowTabBar)
                Toggle(L10n.t("native.file.restoreTabs"), isOn: $restoreTabs)
                Toggle(L10n.t("native.file.autoRefresh"), isOn: $autoRefresh)
            }

            Section {
                HStack {
                    VStack(alignment: .leading) {
                        Text(L10n.t("settings.thumbnailCache"))
                        Text(L10n.t("native.settings.cacheUsage", ["size": Format.bytes(cacheBytes)]))
                            .foregroundStyle(.secondary).font(.caption)
                    }
                    Spacer()
                    Button(L10n.t("settings.clear")) {
                        ThumbnailCache.clear()
                        cacheBytes = ThumbnailCache.used
                    }
                }
                Button(L10n.t("native.settings.clearHistory")) {
                    UserDefaults.standard.removeObject(forKey: "fileman.recentLocations")
                    UserDefaults.standard.set([String](), forKey: "fileman.searchHistory")
                    NotificationCenter.default.post(name: .filemanHistoryChanged, object: nil)
                    NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
                }
            }
            Section {
                HStack {
                    Text(L10n.t("native.settings.about"))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .font(.system(size: 12))
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 604)
        .onAppear { cacheBytes = ThumbnailCache.used }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            cacheBytes = ThumbnailCache.used
        }
        .onChange(of: showHidden) { _, _ in
            NotificationCenter.default.post(name: .filemanHiddenChanged, object: nil)
        }
        .onChange(of: showPermissions) { _, _ in
            NotificationCenter.default.post(name: .filemanPermissionsChanged, object: nil)
        }
        .onChange(of: appearanceRaw) { _, newValue in
            guard let mode = AppearanceMode(rawValue: newValue) else { return }
            AppearanceManager.shared.apply(mode)
        }
        .onChange(of: languageRaw) { _, newValue in
            guard let language = AppLanguage(rawValue: newValue) else { return }
            languageStore.setLanguage(language)
        }
        .onChange(of: restoreTabs) { _, enabled in
            if !enabled { UserDefaults.standard.removeObject(forKey: SettingsKeys.savedWindow) }
        }
        .onChange(of: autoRefresh) { _, _ in
            NotificationCenter.default.post(name: .filemanRefreshChanged, object: nil)
        }
        .onChange(of: alwaysShowTabBar) { _, _ in
            NotificationCenter.default.post(name: .filemanShowTabBarDidChange, object: nil)
        }
    }
}

@MainActor
public final class SettingsWindowController: NSWindowController {
    public init() {
        let hosting = NSHostingController(rootView: SettingsView())
        let window = NSWindow(contentViewController: hosting)
        window.title = L10n.t("settings.title")
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func refreshTitle() {
        window?.title = L10n.t("settings.title")
    }
}
