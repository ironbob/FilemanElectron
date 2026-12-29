import AppKit
import FilemanCoreFFI
import Foundation
import SwiftUI

// MARK: - Notifications

public extension Notification.Name {
    static let filemanLanguageDidChange = Notification.Name("fileman.languageDidChange")
    static let filemanAppearanceDidChange = Notification.Name("fileman.appearanceDidChange")
    static let filemanShowTabBarDidChange = Notification.Name("fileman.showTabBarDidChange")
    static let filemanHiddenChanged = Notification.Name("fileman.showHidden")
    static let filemanHistoryChanged = Notification.Name("fileman.searchHistory")
    static let filemanPermissionsChanged = Notification.Name("fileman.showPermissions")
    static let filemanRefreshChanged = Notification.Name("fileman.autoRefresh")
    static let filemanMetadataChanged = Notification.Name("fileman.metadata")
    static let filemanWorkspaceStateDidChange = Notification.Name("fileman.workspaceStateDidChange")
}

// MARK: - Language

public enum AppLanguage: String, CaseIterable, Sendable, Identifiable {
    case zhHans = "zh-Hans"
    case en = "en"

    public var id: String { rawValue }

    public var locale: Locale {
        switch self {
        case .zhHans: Locale(identifier: "zh_CN")
        case .en: Locale(identifier: "en_US")
        }
    }

    public var displayName: String {
        switch self {
        case .zhHans: "简体中文"
        case .en: "English"
        }
    }
}

@MainActor
public enum L10n {
    public static var language: AppLanguage = .zhHans

    public static func configure(language: AppLanguage) {
        self.language = language
        LiveFilemanCore.setDuplicateWord(t("tasks.duplicateWord"))
    }

    public static func t(_ key: String, _ args: [String: String] = [:]) -> String {
        var value = rawValue(for: key, language: language)
        if value == nil {
            let fallback: AppLanguage = language == .en ? .zhHans : .en
            value = rawValue(for: key, language: fallback)
        }
        var result = value ?? key
        if result.contains(" | ") {
            let parts = result.components(separatedBy: " | ")
            if parts.count == 2, let countText = args["count"], let count = Int(countText) {
                result = (count == 1 || language == .zhHans) ? parts[0] : parts[1]
            }
        }
        for (name, replacement) in args {
            result = result.replacingOccurrences(of: "{\(name)}", with: replacement)
        }
        return result
    }

    private static func rawValue(for key: String, language: AppLanguage) -> String? {
        let bundle = bundle(for: language)
        let value = bundle.localizedString(forKey: key, value: nil, table: "Localizable")
        if value == key { return nil }
        return value
    }

    private static var bundleCache: [AppLanguage: Bundle] = [:]

    private static func bundle(for language: AppLanguage) -> Bundle {
        if let cached = bundleCache[language] { return cached }
        let candidates = [language.rawValue, language == .en ? "en" : "zh-Hans", language == .en ? "en-US" : "zh-CN"]
        for code in candidates {
            if let path = Bundle.main.path(forResource: code, ofType: "lproj"), let bundle = Bundle(path: path) {
                bundleCache[language] = bundle
                return bundle
            }
        }
        bundleCache[language] = .main
        return .main
    }
}

@MainActor
public final class LanguageStore: ObservableObject {
    public static let shared = LanguageStore()
    public static let defaultsKey = "fileman.language"

    @Published public private(set) var language: AppLanguage

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.defaultsKey) ?? AppLanguage.zhHans.rawValue
        let resolved = AppLanguage(rawValue: raw) ?? .zhHans
        self.language = resolved
        L10n.configure(language: resolved)
    }

    public func setLanguage(_ language: AppLanguage, notify: Bool = true) {
        UserDefaults.standard.set(language.rawValue, forKey: Self.defaultsKey)
        self.language = language
        L10n.configure(language: language)
        if notify {
            NotificationCenter.default.post(name: .filemanLanguageDidChange, object: nil)
        }
    }
}

// MARK: - Appearance

public enum AppearanceMode: String, CaseIterable, Sendable, Identifiable {
    case system, light, dark, magic, mech, fox

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .system: "settings.themeSystem"
        default: "native.theme.\(rawValue)"
        }
    }

    public var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light, .magic, .fox: NSAppearance(named: .aqua)
        case .dark, .mech: NSAppearance(named: .darkAqua)
        }
    }
}

@MainActor
public final class AppearanceManager: ObservableObject {
    @Published private(set) var theme = FilemanTheme(.system)
    public static let shared = AppearanceManager()
    public static let defaultsKey = "fileman.appearance"

    private init() {}

    public var current: AppearanceMode {
        AppearanceMode(rawValue: UserDefaults.standard.string(forKey: Self.defaultsKey) ?? "") ?? .system
    }

    public func apply(_ mode: AppearanceMode, notify: Bool = true) {
        UserDefaults.standard.set(mode.rawValue, forKey: Self.defaultsKey)
        install(mode, notify: notify)
    }

    func install(_ mode: AppearanceMode, notify: Bool) {
        let changed = theme.mode != mode
        if changed {
            ThemeAssets.shared.reset()
            theme = FilemanTheme(mode)
        }
        NSApp.appearance = mode.nsAppearance
        if notify && changed {
            NotificationCenter.default.post(name: .filemanAppearanceDidChange, object: nil)
        }
    }

    public func applyCurrent() {
        install(current, notify: true)
    }
}

// MARK: - Formatters

@MainActor
public enum Format {
    private static var dateCacheKey: String = ""
    private static var mediumDateFormatter = DateFormatter()
    private static var yearDateFormatter = DateFormatter()
    private static var timeFormatter = DateFormatter()
    private static var shortDateTimeFormatter = DateFormatter()
    private static var longDateTimeFormatter = DateFormatter()
    private static var integerFormatter = NumberFormatter()
    private static var sizeNumberFormatter = NumberFormatter()

    private static func refreshFormattersIfNeeded() {
        let key = L10n.language.rawValue
        guard key != dateCacheKey else { return }
        dateCacheKey = key
        let locale = L10n.language.locale

        timeFormatter = DateFormatter()
        timeFormatter.locale = locale
        timeFormatter.setLocalizedDateFormatFromTemplate("HHmm")

        mediumDateFormatter = DateFormatter()
        mediumDateFormatter.locale = locale
        mediumDateFormatter.setLocalizedDateFormatFromTemplate("MMMdd")

        yearDateFormatter = DateFormatter()
        yearDateFormatter.locale = locale
        yearDateFormatter.dateStyle = .medium
        yearDateFormatter.timeStyle = .none

        shortDateTimeFormatter = DateFormatter()
        shortDateTimeFormatter.locale = locale
        shortDateTimeFormatter.dateStyle = .medium
        shortDateTimeFormatter.timeStyle = .short

        longDateTimeFormatter = DateFormatter()
        longDateTimeFormatter.locale = locale
        longDateTimeFormatter.dateStyle = .long
        longDateTimeFormatter.timeStyle = .short

        integerFormatter = NumberFormatter()
        integerFormatter.locale = locale
        integerFormatter.numberStyle = .decimal
        integerFormatter.usesGroupingSeparator = true

        sizeNumberFormatter = NumberFormatter()
        sizeNumberFormatter.locale = locale
        sizeNumberFormatter.numberStyle = .decimal
        sizeNumberFormatter.usesGroupingSeparator = false
        sizeNumberFormatter.minimumFractionDigits = 0
        sizeNumberFormatter.maximumFractionDigits = 2
    }

    public static func integer(_ value: Int) -> String {
        refreshFormattersIfNeeded()
        return integerFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    public static func bytes(_ count: UInt64) -> String {
        refreshFormattersIfNeeded()
        if count < 1024 {
            if L10n.language == .en {
                return count == 1 ? "1 byte" : "\(count) bytes"
            }
            return "\(count) 字节"
        }
        let units = ["KB", "MB", "GB", "TB", "PB"]
        var value = Double(count) / 1024.0
        var unitIndex = 0
        while value >= 1024, unitIndex < units.count - 1 {
            value /= 1024.0
            unitIndex += 1
        }
        sizeNumberFormatter.maximumFractionDigits = value >= 100 ? 0 : (value >= 10 ? 1 : 2)
        let formatted = sizeNumberFormatter.string(from: NSNumber(value: value)) ?? String(format: "%.1f", value)
        return "\(formatted) \(units[unitIndex])"
    }

    public static func fileSize(_ entry: FileEntry) -> String {
        entry.kind == .dir ? "—" : bytes(entry.size)
    }

    public static func date(_ date: Date) -> String {
        refreshFormattersIfNeeded()
        let calendar = Calendar.current
        let time = timeFormatter.string(from: date)
        if calendar.isDateInToday(date) {
            return "\(L10n.t("tasks.group.today")) \(time)"
        }
        if calendar.isDateInYesterday(date) {
            let label = L10n.t("tasks.group.yesterday")
            return L10n.language == .en ? label : "\(label) \(time)"
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: Date()) {
            return mediumDateFormatter.string(from: date)
        }
        return yearDateFormatter.string(from: date)
    }

    public static func longDate(_ date: Date) -> String {
        refreshFormattersIfNeeded()
        return longDateTimeFormatter.string(from: date)
    }

    public static func fileKind(_ entry: FileEntry) -> String {
        switch entry.kind {
        case .dir:
            return L10n.t("fileList.kind.folder")
        case .symlink:
            return L10n.t("native.kind.symlink")
        case .file:
            if let ext = entry.fileExtension, !ext.isEmpty {
                if L10n.language == .en {
                    return ext.uppercased()
                }
                if ext.count > 4 {
                    return L10n.t("fileList.kind.document")
                }
                return L10n.t("fileList.kind.extDocument", ["ext": ext.uppercased()])
            }
            return L10n.t("fileList.kind.document")
        }
    }

    public static func percent(_ fraction: Double) -> String {
        let clamped = min(1, max(0, fraction))
        return "\(Int((clamped * 100).rounded()))%"
    }

    public static func speed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 0 else { return "0 B/s" }
        return bytes(UInt64(bytesPerSecond)) + "/s"
    }

    public static func eta(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else {
            return L10n.t("tasks.line.etaUnknown")
        }
        if seconds < 20 { return L10n.t("tasks.line.soon") }
        let total = Int(seconds.rounded())
        let minutes = total / 60
        let secs = total % 60
        if minutes >= 60 {
            let hours = minutes / 60
            let mins = minutes % 60
            return "\(hours)h \(mins)m"
        }
        if L10n.language == .zhHans {
            return "\(minutes) 分 \(secs) 秒"
        }
        return "\(minutes)m \(secs)s"
    }

    public static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}

// MARK: - Design helpers (semantic colors and SF Symbols only)

public extension FileColorTag {
    var nsColor: NSColor {
        switch self {
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .blue: .systemBlue
        case .purple: .systemPurple
        case .gray: .systemGray
        case .teal: .systemTeal
        }
    }

    var swiftUIColor: Color { Color(nsColor: nsColor) }
}

@MainActor
public enum Symbol {
    public static func image(
        _ name: String,
        pointSize: CGFloat = 14,
        weight: NSFont.Weight = .regular,
        description: String? = nil
    ) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: description) else {
            return NSImage(size: NSSize(width: pointSize, height: pointSize))
        }
        let configured = base.withSymbolConfiguration(configuration) ?? base
        configured.isTemplate = true
        return configured
    }

    public static func coloredImage(
        _ name: String,
        color: NSColor,
        pointSize: CGFloat = 13,
        weight: NSFont.Weight = .regular
    ) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) ?? image(name, pointSize: pointSize, weight: weight)
    }
}

public extension NSFont {
    static func digit(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        .monospacedDigitSystemFont(ofSize: size, weight: weight)
    }

    static func code(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        .monospacedSystemFont(ofSize: size, weight: weight)
    }
}

public extension NSView {
    func pinEdges(to other: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: other.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: other.trailingAnchor, constant: -insets.right),
            topAnchor.constraint(equalTo: other.topAnchor, constant: insets.top),
            bottomAnchor.constraint(equalTo: other.bottomAnchor, constant: -insets.bottom)
        ])
    }
}

public enum UITuning {
    public static let windowDefaultSize = NSSize(width: 1360, height: 860)
    public static let windowMinSize = NSSize(width: 1120, height: 640)
    public static let sidebarMinWidth: CGFloat = 230
    public static let sidebarMaxWidth: CGFloat = 304
    public static let sidebarPreferredWidth: CGFloat = 234
    public static let inspectorWidth: CGFloat = 290
    public static let tabStripHeight: CGFloat = 28
    public static let paneRowHeight: CGFloat = 28
    public static let statusBarHeight: CGFloat = 30
}

public enum SettingsKeys {
    public static let restoreTabs = "fileman.restoreTabs"
    public static let savedWindow = "fileman.lastWindow.v1"
    public static let autoRefresh = "fileman.autoRefresh"
    public static let alwaysShowTabBar = "fileman.alwaysShowTabBar"
}

// MARK: - Launch configuration (POC / QA harness only)

public struct LaunchConfiguration: Sendable {
    public var useMock = false
    public var initialDirectory: URL?
    public var windowSession: Data?
    public var appearance: AppearanceMode?
    public var language: AppLanguage?
    public var inspectorOpen: Bool?
    public var openTabs: Int
    public var gridInitially: Bool
    public var openMedia: Bool
    public var mediaPaused: Bool
    public var mediaTime: Double?
    public var mediaMuted: Bool
    public var openLog: Bool
    public var openStress: Bool
    public var selectRow: Int?
    public var selectName: String?
    public var showQuickJump: Bool
    public var openSettings: Bool
    public var readyFile: String?
    public var metricsFile: String?

    public var screenshotMode: Bool { readyFile != nil }

    public func writeMetrics(_ line: String) {
        guard let metricsFile else { return }
        let existing = (try? String(contentsOfFile: metricsFile, encoding: .utf8)) ?? ""
        try? (existing + line + "\n").write(toFile: metricsFile, atomically: true, encoding: .utf8)
    }

    public static let current: LaunchConfiguration = LaunchConfiguration(arguments: CommandLine.arguments)

    public init(arguments: [String]) {
        var appearance: AppearanceMode?
        var language: AppLanguage?
        var inspectorOpen: Bool?
        var openTabs = 1
        var gridInitially = false
        var openMedia = false
        var mediaPaused = false
        var mediaTime: Double?
        var mediaMuted = false
        var openLog = false
        var openStress = false
        var selectRow: Int?
        var selectName: String?
        var showQuickJump = false
        var openSettings = false
        var readyFile: String?
        var metricsFile: String?

        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            func nextValue() -> String? {
                guard index + 1 < arguments.count else { return nil }
                index += 1
                return arguments[index]
            }
            switch arg {
            case "--mock":
                self.useMock = true
            case "--path":
                if let path = nextValue() { self.initialDirectory = URL(fileURLWithPath: path, isDirectory: true) }
            case "--appearance":
                if let value = nextValue() { appearance = AppearanceMode(rawValue: value) }
            case "--language":
                if let value = nextValue() { language = AppLanguage(rawValue: value) }
            case "--inspector":
                if let value = nextValue() { inspectorOpen = value != "closed" }
            case "--tabs":
                if let value = nextValue(), let parsed = Int(value) { openTabs = max(1, parsed) }
            case "--grid":
                gridInitially = true
            case "--open-media":
                openMedia = true
            case "--media-paused":
                mediaPaused = true
            case "--media-time":
                if let value = nextValue() { mediaTime = Double(value) }
            case "--media-muted":
                mediaMuted = true
            case "--open-log":
                openLog = true
            case "--open-stress":
                openStress = true
            case "--select-row":
                if let value = nextValue() { selectRow = Int(value) }
            case "--select-name":
                selectName = nextValue()
            case "--quickjump":
                showQuickJump = true
            case "--open-settings":
                openSettings = true
            case "--ready-file":
                readyFile = nextValue()
            case "--metrics-file":
                metricsFile = nextValue()
            default:
                break
            }
            index += 1
        }

        self.appearance = appearance
        self.language = language
        self.inspectorOpen = inspectorOpen
        self.openTabs = openTabs
        self.gridInitially = gridInitially
        self.openMedia = useMock && openMedia
        self.mediaPaused = mediaPaused
        self.mediaTime = mediaTime
        self.mediaMuted = mediaMuted
        self.openLog = useMock && openLog
        self.openStress = useMock && openStress
        self.selectRow = selectRow
        self.selectName = selectName
        self.showQuickJump = showQuickJump
        self.openSettings = openSettings
        self.readyFile = readyFile
        self.metricsFile = metricsFile
    }

    /// Applies launch overrides before any UI controller is constructed.
    @MainActor
    public func applyEnvironment() {
        if let language {
            UserDefaults.standard.set(language.rawValue, forKey: LanguageStore.defaultsKey)
            L10n.configure(language: language)
            _ = LanguageStore.shared
        }
        if let appearance {
            UserDefaults.standard.set(appearance.rawValue, forKey: AppearanceManager.defaultsKey)
        }
        AppearanceManager.shared.applyCurrent()
    }
}
