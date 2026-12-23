import AppKit
import SwiftUI

private struct SettingsView: View {
    @AppStorage(AppearanceManager.defaultsKey) private var appearanceRaw = AppearanceMode.system.rawValue
    @AppStorage(LanguageStore.defaultsKey) private var languageRaw = AppLanguage.zhHans.rawValue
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
                Toggle(L10n.t("native.settings.alwaysShowTabs"), isOn: $alwaysShowTabBar)
            }

            Section {
                HStack {
                    Text(L10n.t("native.settings.about"))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("0.1.0")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .font(.system(size: 12))
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 390)
        .onChange(of: appearanceRaw) { _, newValue in
            guard let mode = AppearanceMode(rawValue: newValue) else { return }
            AppearanceManager.shared.apply(mode)
        }
        .onChange(of: languageRaw) { _, newValue in
            guard let language = AppLanguage(rawValue: newValue) else { return }
            languageStore.setLanguage(language)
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
