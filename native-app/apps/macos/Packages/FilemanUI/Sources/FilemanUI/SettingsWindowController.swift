import AppKit
import SwiftUI
import FilemanHost

private struct SettingsView: View {
    @ObservedObject private var appearance = AppearanceManager.shared
    @AppStorage(LanguageStore.defaultsKey) private var languageRaw = AppLanguage.zhHans.rawValue
    @AppStorage(SettingsKeys.restoreTabs) private var restoreTabs = false
    @State private var cacheBytes: UInt64 = 0
    @AppStorage("fileman.showHidden") private var showHidden = false
    @AppStorage("fileman.showPermissions") private var showPermissions = false
    @AppStorage("fileman.defaultView") private var defaultView = PaneViewMode.list.rawValue
    @AppStorage("fileman.confirmTrash") private var confirmTrash = true
    @AppStorage(SettingsKeys.autoRefresh) private var autoRefresh = true
    @AppStorage(SettingsKeys.alwaysShowTabBar) private var alwaysShowTabBar = false
    @ObservedObject private var languageStore = LanguageStore.shared

    private func themeChoice(_ mode: AppearanceMode) -> some View {
        let theme = FilemanTheme(mode)
        let selected = appearance.theme.mode == mode
        let shape = RoundedRectangle(cornerRadius: theme.radius)
        return Button {
            appearance.apply(mode)
        } label: {
            VStack(spacing: 2) {
                if let image = ThemeAssets.shared.sample(mode) {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 34, height: 34)
                        .accessibilityHidden(true)
                }
                Text(L10n.t(mode.titleKey)).font(.caption).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(Color(nsColor: theme.ink))
            .frame(maxWidth: .infinity, minHeight: 62)
            .background(Color(nsColor: theme.chrome), in: shape)
            .overlay { shape.stroke(Color(nsColor: selected ? theme.accent : .separatorColor), lineWidth: selected ? 2 : 1) }
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(nsColor: theme.accent))
                        .padding(5).accessibilityHidden(true)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    var body: some View {
        Form {
            Section {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(AppearanceMode.allCases) { mode in
                        themeChoice(mode)
                    }
                }
            } header: {
                Text(L10n.t("settings.appearance"))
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
                Toggle(L10n.t("native.file.confirmTrashSetting"), isOn: $confirmTrash)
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
        .scrollContentBackground(.hidden)
        .themePanel()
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
