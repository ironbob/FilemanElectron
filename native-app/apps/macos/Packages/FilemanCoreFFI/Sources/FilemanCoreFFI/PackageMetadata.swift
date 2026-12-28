import Foundation
@preconcurrency import FilemanRust

public struct PackageMetadata: Sendable {
    public let package: String
    public let label: String?
    public let versionName: String?
    public let versionCode: UInt32?
    public let minSDK: UInt32?
    public let targetSDK: UInt32?
    public let icon: Data?

    public static func inspect(path: String, locale: String) async -> PackageMetadata? {
        guard let value = try? await FilemanRust.inspectApk(path: path, locale: locale) else { return nil }
        return PackageMetadata(package: value.package, label: value.label, versionName: value.versionName,
                               versionCode: value.versionCode, minSDK: value.minSdk,
                               targetSDK: value.targetSdk, icon: value.icon)
    }

    public var version: String {
        switch (versionName, versionCode) {
        case let (name?, code?): "\(name) (\(code))"
        case let (name?, nil): name
        case let (nil, code?): String(code)
        case (nil, nil): "—"
        }
    }
}
