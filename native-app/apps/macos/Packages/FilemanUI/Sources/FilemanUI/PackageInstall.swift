import AppKit
import FilemanCoreFFI
import SwiftUI

final class PackagePreview: Sendable {
    let origin: NavigationLocation
    let handle: PreviewFileHandle
    let core: LiveFilemanCore

    init(origin: NavigationLocation, handle: PreviewFileHandle, core: LiveFilemanCore) {
        self.origin = origin
        self.handle = handle
        self.core = core
    }

    deinit {
        Task { [core, handle] in await core.releasePreviewFile(handle) }
    }
}

@MainActor
enum InstallIssue {
    static func message(_ code: String) -> String {
        let key: String
        switch code {
        case "INSTALL_FAILED_UPDATE_INCOMPATIBLE": key = "SignatureMismatch"
        case "INSTALL_FAILED_VERSION_DOWNGRADE": key = "Downgrade"
        case "INSTALL_FAILED_INSUFFICIENT_STORAGE": key = "Storage"
        case "INSTALL_FAILED_NO_MATCHING_ABIS": key = "Abi"
        case "INSTALL_FAILED_OLDER_SDK": key = "OlderSdk"
        case "INSTALL_FAILED_MIN_SDK", "INSTALL_FAILED_NEWER_SDK": key = "NewerSdk"
        case "INSTALL_FAILED_TEST_ONLY": key = "TestOnly"
        case "DEVICE_OFFLINE": key = "DeviceUnavailable"
        case "DEVICE_UNAUTHORIZED": return L10n.t("dialogs.apkInstall.unauthorizedHint")
        case "HAP_INSTALL_FAILED": return L10n.t("native.hap.failed")
        case "PACKAGE_CHANGED": return L10n.t("native.install.changed")
        case "PACKAGE_COPY_FAILED": return L10n.t("native.install.copy")
        default:
            key = code == "INSTALL_FAILED_INVALID_APK" || code.hasPrefix("INSTALL_PARSE_FAILED") ? "Invalid" : "Failed"
        }
        return L10n.t("errors.main.apkInstall" + key, ["code": code])
    }
}

struct InstallSheet: View {
    @ObservedObject private var appearance = AppearanceManager.shared
    let entries: [FileEntry]
    let fixed: String?
    let names: [String: String]
    let fetch: () async -> [MobileTarget]
    let done: (MobileTarget?, String?) -> Void
    @State var targets: [MobileTarget]
    @State var selected: String
    @State private var packages = [String: PackageMetadata]()
    @State private var refreshing = false

    static func preferred(_ targets: [MobileTarget], fixed: String?, last: String?) -> String {
        let valid = targets.filter(\.authorized).map(\.id)
        if let fixed { return valid.contains(fixed) ? fixed : "" }
        if let last, valid.contains(last) { return last }
        return valid.count == 1 ? valid[0] : ""
    }

    var harmony: Bool { entries.first?.fileExtension?.lowercased() == "hap" }

    var selectable: MobileTarget? {
        targets.first { $0.id == selected && $0.authorized && (fixed == nil || $0.id == fixed) }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    ForEach(entries) { entry in
                        HStack {
                            let info = packages[entry.path]
                            if let bytes = info?.icon, let image = NSImage(data: bytes) {
                                Image(nsImage: image).resizable().scaledToFit().frame(width: 34, height: 34)
                            } else {
                                Image(systemName: "shippingbox").font(.title2).frame(width: 34, height: 34)
                            }
                            VStack(alignment: .leading) {
                                Text(info?.label ?? entry.name).lineLimit(1).truncationMode(.middle)
                                if let info {
                                    Text(info.package + " · " + info.version)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }.help(entry.name)
                            Spacer()
                            Text(Format.bytes(entry.size)).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(L10n.t("dialogs.apkInstall.subtitle", [
                        "count": String(entries.count), "size": Format.bytes(entries.reduce(0) { $0 + $1.size })
                    ]))
                }
                Section {
                    if targets.isEmpty { Text(L10n.t(harmony ? "native.hap.none" : "dialogs.apkInstall.noDevices")).foregroundStyle(.secondary) }
                    ForEach(targets) { target in
                        Button { selected = target.id } label: {
                            HStack {
                                Image(systemName: target.id == selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(target.id == selected ? Color(nsColor: appearance.theme.accent) : Color.secondary)
                                Text(names[target.id] ?? target.name).lineLimit(1)
                                if let name = names[target.id], name != target.name {
                                    Text(target.name).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(target.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                                if !target.authorized { Text(L10n.t("dialogs.apkInstall.unauthorized")) }
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(!target.authorized)
                    }
                    if targets.contains(where: { !$0.authorized }) {
                        Text(L10n.t("dialogs.apkInstall.unauthorizedHint")).foregroundStyle(.secondary)
                    }
                } header: {
                    if let fixed {
                        Text(L10n.t("dialogs.apkInstall.fixedTarget", ["device": names[fixed] ?? fixed]))
                    } else {
                        Text(L10n.t("dialogs.apkInstall.targetLabel"))
                    }
                } footer: {
                    Text(L10n.t(harmony ? "native.hap.note" : "dialogs.apkInstall.note")).fixedSize(horizontal: false, vertical: true)
                }
            }.formStyle(.grouped)
            Divider()
            HStack {
                Button(L10n.t("native.install.retry")) {
                    refreshing = true
                    Task {
                        targets = await fetch()
                        selected = Self.preferred(targets, fixed: fixed, last: selected)
                        refreshing = false
                    }
                }.disabled(refreshing)
                Spacer()
                Button(L10n.t("dialogs.apkInstall.cancel")) { done(nil, nil) }.keyboardShortcut(.cancelAction)
                Button(L10n.t("dialogs.apkInstall.confirm", ["count": String(entries.count)])) {
                    if let target = selectable {
                        done(target, entries.count == 1 ? packages[entries[0].path]?.label : nil)
                    }
                }.keyboardShortcut(.defaultAction).disabled(selectable == nil || refreshing)
            }.padding(14)
        }.frame(width: 505, height: 427).themePanel()
        .task {
            guard fixed == nil, !harmony else { return }
            for entry in entries {
                if Task.isCancelled { break }
                packages[entry.path] = await PackageMetadata.inspect(
                    path: entry.path, locale: L10n.language == .zhHans ? "zh-CN" : "en-US")
            }
        }
    }
}

extension WorkspaceViewController {
    func previewRemotePackage(_ entry: FileEntry, in state: PaneState) {
        guard let live = core as? LiveFilemanCore else { return }
        let origin = state.currentLocation
        packageLookup?.cancel()
        packageLookup = Task { [weak self] in
            do {
                let handle = try await live.resolvePreviewFile(deviceId: origin.deviceId, path: entry.path)
                let lease = PackagePreview(origin: origin, handle: handle, core: live)
                try await live.prepareArchive(handle.localPath.path, password: nil)
                let root = try live.archiveRoot(handle.localPath.path)
                guard let self, !isClosed, !Task.isCancelled, activeState === state, state.currentLocation == origin else { return }
                state.packagePreviews[root] = lease
                navigate(state: state, to: .init(deviceId: "local", path: root, title: entry.name, sidebarID: nil),
                         recordHistory: true)
            } catch {
                if !Task.isCancelled, state.currentLocation == origin { self?.showFailure(error) }
            }
        }
    }

    func offerInstallation(_ entries: [FileEntry], in state: PaneState, browseIfUnavailable: Bool,
                           discover: (@MainActor () async -> [MobileTarget])? = nil) {
        guard let live = core as? LiveFilemanCore, !state.isArchive,
              let ext = entries.first?.fileExtension?.lowercased(), ["apk", "hap"].contains(ext),
              entries.allSatisfy({ $0.kind == .file && $0.fileExtension?.lowercased() == ext }) else { return }
        let harmony = ext == "hap"
        let platform: DeviceType = harmony ? .ohos : .android
        guard state.deviceType == .local || state.deviceType == platform else { return }
        let location = state.currentLocation
        let phone = bootstrap.devices.first { $0.id == state.deviceId && $0.deviceType == platform }
        let fixed = phone?.config?.host
        if state.deviceType == platform && fixed == nil { return }
        let port = phone?.config?.port ?? installationPort
        var names = [String: String]()
        for device in bootstrap.devices where device.deviceType == platform {
            if let serial = device.config?.host { names[serial] = device.name }
        }
        let fetch: @MainActor () async -> [MobileTarget] = {
            let all: [MobileTarget]
            if let discover { all = await discover() }
            else if harmony { all = (try? await live.ohosDevices()) ?? [] }
            else { all = (try? await live.androidDevices(port: port)) ?? [] }
            return all.filter { fixed == nil || $0.id == fixed }
        }
        packageLookup?.cancel()
        packageLookup = Task { [weak self] in
            let targets = await fetch()
            guard let self, !isClosed, !Task.isCancelled, activeState === state, state.currentLocation == location,
                  let window = view.window, window.attachedSheet == nil else { return }
            if browseIfUnavailable && fixed == nil && !targets.contains(where: \.authorized) {
                accessArchive(entries[0], in: state, extract: false, newTab: true)
                return
            }
            let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
            sheet.title = L10n.t(harmony ? "native.hap.title" : "dialogs.apkInstall.title")
            sheet.isReleasedWhenClosed = false
            let lastKey = harmony ? "fileman.install.lastHarmony" : "fileman.install.lastAndroid"
            let selected = InstallSheet.preferred(targets, fixed: fixed,
                                                  last: UserDefaults.standard.string(forKey: lastKey))
            let form = InstallSheet(entries: entries, fixed: fixed, names: names, fetch: fetch, done: {
                [weak self, weak sheet] target, label in
                if let sheet { sheet.sheetParent?.endSheet(sheet) }
                guard let self, let target, state.currentLocation == location else { return }
                if fixed == nil && self.installationPort == nil { UserDefaults.standard.set(target.id, forKey: lastKey) }
                self.taskCenter.submit { [weak self] in
                    do {
                        if harmony {
                            _ = try await live.installHAP(source: location.deviceId, target: target.id, paths: entries.map(\.path))
                        } else {
                            _ = try await live.installAPK(source: location.deviceId, serial: target.id,
                                                          port: port, paths: entries.map(\.path))
                        }
                        let name = entries.count == 1 ? (label ?? entries[0].name) :
                            L10n.t("native.install.count", ["count": String(entries.count)])
                        self?.showInstalled(name, on: names[target.id] ?? (harmony ? target.id : target.name))
                    } catch CoreError.cancelled { return }
                    catch CoreError.io(let code) { self?.showFailure(CoreError.io(InstallIssue.message(code))) }
                    catch { self?.showFailure(error) }
                }
            }, targets: targets, selected: selected)
            sheet.contentViewController = NSHostingController(rootView: form)
            window.beginSheet(sheet, completionHandler: nil)
        }
    }

    private func showInstalled(_ name: String, on device: String) {
        guard !isClosed else { return }
        installationNotice?.removeFromSuperview()
        let glass = NSGlassEffectView()
        glass.cornerRadius = 14
        glass.translatesAutoresizingMaskIntoConstraints = false
        let label = NSTextField(labelWithString: L10n.t("native.install.done", ["app": name, "device": device]))
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(label)
        glass.contentView = content
        view.addSubview(glass)
        NSLayoutConstraint.activate([
            glass.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            glass.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -42),
            glass.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.8),
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10)
        ])
        installationNotice = glass
        Task { [weak self, weak glass] in
            try? await Task.sleep(for: .seconds(4))
            glass?.removeFromSuperview()
            if self?.installationNotice === glass { self?.installationNotice = nil }
        }
    }
}
