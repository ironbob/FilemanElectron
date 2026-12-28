import AppKit
import FilemanCoreFFI

struct RecentComparison: Codable, Equatable {
    struct Side: Codable, Equatable {
        let device: String
        let type: DeviceType
        let path: String
        let kind: FileKind

        init(_ source: ComparisonSource) {
            device = source.file.deviceID
            type = source.type
            path = source.file.path
            kind = source.kind
        }

        func resolve(_ devices: [Device]) -> ComparisonSource? {
            guard let current = devices.first(where: { $0.id == device && $0.deviceType == type }),
                  current.status == .connected, current.capabilities.canRead,
                  kind == .file || (kind == .dir && current.capabilities.canList) else { return nil }
            return ComparisonSource(file: ToolFile(deviceID: device, path: path), deviceName: current.name,
                                    type: type, kind: kind)
        }
    }
    let left: Side
    let right: Side
}

@MainActor
final class ComparisonHistory {
    static let shared = ComparisonHistory(defaults: .standard)
    private let defaults: UserDefaults
    private let key = "native.recentComparisons"
    private let disabledKey = "native.comparisonHistoryDisabled"

    init(defaults: UserDefaults) { self.defaults = defaults }

    var enabled: Bool {
        get { !defaults.bool(forKey: disabledKey) }
        set {
            defaults.set(!newValue, forKey: disabledKey)
            if !newValue { clear() }
        }
    }

    var recent: [RecentComparison] {
        guard enabled, let bytes = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([RecentComparison].self, from: bytes)) ?? []
    }

    func clear() { defaults.removeObject(forKey: key) }

    func record(_ a: ComparisonSource, _ b: ComparisonSource) {
        guard enabled else { return }
        let pair = RecentComparison(left: .init(a), right: .init(b))
        let next = [pair] + recent.filter { $0 != pair }.prefix(11)
        if let bytes = try? JSONEncoder().encode(next) { defaults.set(bytes, forKey: key) }
    }
}

extension WorkspaceViewController {
    func reopen(_ recent: RecentComparison) {
        guard !hasOverlay, !isClosed else { return }
        guard let a = recent.left.resolve(bootstrap.devices), let b = recent.right.resolve(bootstrap.devices),
              a.kind == b.kind else { showFailure(CoreError.io(cmp("reconnect"))); return }
        beginComparison(a, b)
    }

    func showComparisonHistory() {
        guard !hasOverlay, let window = view.window, window.attachedSheet == nil else { return }
        let list = comparisonHistory.recent
        let alert = NSAlert()
        alert.messageText = cmp("recent")
        alert.informativeText = cmp("historyInfo")
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 460, height: 28), pullsDown: false)
        picker.cell?.lineBreakMode = .byTruncatingMiddle
        let devices = bootstrap.devices
        func source(_ side: RecentComparison.Side) -> String {
            (devices.first { $0.id == side.device }?.name ?? side.type.rawValue) + " · " + side.path
        }
        for item in list {
            let title = source(item.left) + " ↔ " + source(item.right)
            // Keep different paths distinct even if disconnected devices have the same label.
            let option = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            option.toolTip = title
            picker.menu?.addItem(option)
        }
        if list.isEmpty { picker.addItem(withTitle: cmp("noHistory")); picker.isEnabled = false }
        picker.selectItem(at: 0)
        alert.accessoryView = picker
        alert.addButton(withTitle: L10n.t("native.file.cancel"))
        alert.addButton(withTitle: cmp("openRecent")).isEnabled = !list.isEmpty
        alert.addButton(withTitle: cmp("clearHistory")).isEnabled = !list.isEmpty
        alert.addButton(withTitle: cmp(comparisonHistory.enabled ? "disableHistory" : "enableHistory"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response.rawValue {
            case 1001 where list.indices.contains(picker.indexOfSelectedItem): reopen(list[picker.indexOfSelectedItem])
            case 1002: comparisonHistory.clear()
            case 1003: comparisonHistory.enabled.toggle()
            default: break
            }
        }
    }
}
