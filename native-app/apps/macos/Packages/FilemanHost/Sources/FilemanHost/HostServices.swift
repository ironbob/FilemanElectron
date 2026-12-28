import AppKit
import FilemanCoreFFI
import Foundation
import Security
import os

public enum HostServiceError: Error, Sendable {
    case keychain(OSStatus)
    case toolMissing(BundledTool)
    case trashFailed(String)
}

/// Native `HostBridge` used by `init_core`. Credentials are stored exclusively in
/// the login Keychain; the core only ever receives opaque values through this bridge.
public final class FilemanHostBridge: HostBridge {
    private let active = OSAllocatedUnfairLock(initialState: true)
    private let service: String

    public init(service: String = "com.fileman.native") {
        self.service = service
    }

    public func keychainGet(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func keychainSet(key: String, value: String) throws {
        let data = Data(value.utf8)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery.merge(attributes) { _, new in new }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw HostServiceError.keychain(addStatus) }
        } else if updateStatus != errSecSuccess {
            throw HostServiceError.keychain(updateStatus)
        }
    }

    public func keychainDelete(key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw HostServiceError.keychain(status)
        }
    }

    public func resolveBundledTool(_ tool: BundledTool) -> String? {
        let fileName = Self.toolFileName(tool)
        if tool == .smbLibrary || tool == .iosLibrary {
            // Never load executable code from PATH or a saved connection.
            return Bundle.main.privateFrameworksURL?.appendingPathComponent(fileName).path
        }
        let fileManager = FileManager.default
        let embedded = Bundle.main.bundleURL.appending(path: "Contents/Helpers/\(fileName)").path
        if tool == .hdc {
            #if arch(arm64)
            if fileManager.isExecutableFile(atPath: embedded) { return embedded }
            #endif
            let sdk = "/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc"
            return fileManager.isExecutableFile(atPath: sdk) ? sdk : nil
        }
        if tool == .sevenZip || tool == .adb || tool == .ffmpeg { return fileManager.isExecutableFile(atPath: embedded) ? embedded : nil }
        var candidates = [embedded]
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("tools/\(fileName)").path)
            candidates.append(resources.appendingPathComponent(fileName).path)
        }
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            for component in path.split(separator: ":") where component.hasPrefix("/") {
                candidates.append(String(component) + "/" + fileName)
            }
        }
        candidates.append("/opt/homebrew/bin/\(fileName)")
        candidates.append("/usr/local/bin/\(fileName)")
        if tool == .ffprobe {
            candidates.append("/opt/homebrew/bin/ffmpeg-static/\(fileName)")
        }
        return candidates.first { fileManager.isExecutableFile(atPath: $0) }
    }

    public func moveToOSTrash(localPath: String) throws -> String {
        var resultingURL: NSURL?
        do {
            try FileManager.default.trashItem(
                at: URL(fileURLWithPath: localPath),
                resultingItemURL: &resultingURL
            )
        } catch {
            throw HostServiceError.trashFailed(error.localizedDescription)
        }
        return (resultingURL as URL?)?.path ?? localPath
    }

    public func isAppActive() -> Bool {
        active.withLock { $0 }
    }

    public func setActive(_ value: Bool) {
        active.withLock { $0 = value }
    }

    private static func toolFileName(_ tool: BundledTool) -> String {
        switch tool {
        case .adb: "adb"
        case .hdc: "hdc"
        case .sevenZip: "7zz"
        case .ripgrep: "rg"
        case .ffmpeg: "ffmpeg"
        case .ffprobe: "ffprobe"
        case .smbLibrary: "libsmb2.7.dylib"
        case .iosLibrary: "libimobiledevice-1.0.6.dylib"
        }
    }
}
