import FilemanCoreFFI
import Foundation

/// Discovery IDs are transient. Remember the transport and hardware identifier.
@MainActor
public enum RememberedPhones {
    private static let defaultsKey = "fileman.rememberedPhones"
    private static var attempted = Set<String>()
    private static var keys: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: defaultsKey) }
    }

    private static func key(_ device: Device) -> String? {
        guard [.android, .ios, .ohos].contains(device.deviceType),
              let host = device.config?.host, !host.isEmpty else { return nil }
        return "\(device.deviceType.rawValue):\(device.config?.port ?? (device.deviceType == .android ? 5037 : 0)):\(host)"
    }

    static func enabled(_ device: Device) -> Bool { key(device).map { keys.contains($0) } ?? false }

    static func set(_ device: Device, enabled: Bool) {
        guard let id = key(device) else { return }
        if enabled {
            keys.insert(id)
            attempted.remove(id)
        } else {
            keys.remove(id)
            attempted.insert(id)
        }
    }

    static func disconnect(_ core: LiveFilemanCore, id: String, forget: Bool = false) async throws {
        let current = try await core.listDevices().first { $0.id == id }
        if let current, let token = key(current) { attempted.insert(token) }
        try await core.disconnect(id, forget: forget)
        if forget, let current { set(current, enabled: false) }
    }

    public static func connectAvailable(_ core: LiveFilemanCore) async -> Bool {
        guard !keys.isEmpty, let devices = try? await core.listDevices() else { return false }
        let present = devices.filter { $0.pairingStatus == .paired || $0.deviceType == .ohos || $0.status == .connected }
        attempted.formIntersection(Set(present.compactMap { key($0) }))
        var changed = false
        for device in present {
            guard !Task.isCancelled, let token = key(device), keys.contains(token),
                  attempted.insert(token).inserted, device.status == .disconnected else { continue }
            do {
                try await core.connect(device.id)
                changed = true
            } catch {
                // No automatic pairing or credential prompts. The user can
                // retry from the sidebar, or reconnect the physical device.
            }
        }
        return changed
    }
}
