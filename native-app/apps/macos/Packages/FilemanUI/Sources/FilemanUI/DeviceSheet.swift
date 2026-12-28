import AppKit
import FilemanCoreFFI
import SwiftUI

@MainActor private func label(_ key: String) -> String { L10n.t("native.devices." + key) }

@MainActor
enum DeviceSheet {
    static func present(core: LiveFilemanCore, on parent: NSWindow, selected: Device? = nil) {
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 790, height: 556),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = label("title")
        sheet.contentViewController = NSHostingController(rootView: DeviceEditor(core: core, selected: selected) { [weak sheet] in
            if let sheet { sheet.sheetParent?.endSheet(sheet) }
        })
        parent.beginSheet(sheet)
    }
}

struct ConnectionForm {
    var id = UUID().uuidString
    var type = DeviceType.ssh
    var name = ""
    var host = ""
    var port = "22"
    var share = ""
    var domain = ""
    var user = ""
    var password = ""
    var root = "/"
    var key = ""
    var fingerprint = ""
    var verified = false

    init(type: DeviceType) {
        self.type = type
        if type == .smb { port = "445" }
        if type == .android { root = "/sdcard" }
        if type == .ohos { root = "/storage/media/100/local/files" }
    }

    init(_ connection: RemoteConnection? = nil) {
        guard let connection else { return }
        id = connection.id
        name = connection.name
        type = connection.type
        host = connection.config.url ?? connection.config.host ?? ""
        port = String(connection.config.port ?? (type == .smb ? 445 : 22))
        share = connection.config.share ?? ""
        domain = connection.config.domain ?? ""
        user = connection.config.username ?? ""
        root = connection.config.rootPath ?? "/"
        key = connection.privateKeyPath ?? ""
        fingerprint = connection.fingerprint ?? ""
        verified = !fingerprint.isEmpty
    }

    var ready: Bool {
        guard !name.clean.isEmpty, !host.clean.isEmpty, root.hasPrefix("/") else { return false }
        switch type {
        case .ssh:
            return verified && !fingerprint.isEmpty && !user.clean.isEmpty && (!password.isEmpty || !key.isEmpty)
        case .smb:
            return (UInt16(port) ?? 0) > 0 && !share.clean.isEmpty &&
                (user.clean.isEmpty ? password.isEmpty && domain.clean.isEmpty : !password.isEmpty)
        case .webdav: return password.isEmpty || !user.clean.isEmpty
        case .android, .ohos, .ios: return true
        default: return false
        }
    }

    var connection: RemoteConnection {
        var path = root
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        let config = DeviceConfig(host: type == .webdav ? nil : host.clean,
                                  port: type == .ssh || type == .smb ? UInt16(port) : nil,
                                  username: user.clean.isEmpty ? nil : user.clean, rootPath: path,
                                  share: type == .smb ? share.clean : nil,
                                  domain: type == .smb && !domain.clean.isEmpty ? domain.clean : nil,
                                  url: type == .webdav ? host.clean : nil)
        return .init(id: id, type: type, name: name.clean, config: config,
                     fingerprint: type == .ssh ? fingerprint : nil,
                     privateKeyPath: key.isEmpty ? nil : (key as NSString).expandingTildeInPath)
    }
}

private extension String {
    var clean: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

private struct DeviceEditor: View {
    let core: LiveFilemanCore
    let selected: Device?
    let close: () -> Void
    @State private var form = ConnectionForm()
    @State private var connections = [RemoteConnection]()
    @State private var online = Set<String>()
    @State private var phones = [MobileTarget]()
    @State private var message = ""
    @State private var busy = false
    @State private var removing = false
    @State private var pairing = false

    private var editing: Bool { connections.contains { $0.id == form.id } }
    private var connected: Bool { online.contains(form.id) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar
                Divider()
                Form {
                    if !editing {
                        Picker(label("kind"), selection: Binding(get: { form.type }, set: { type in
                            form = ConnectionForm(type: type)
                            phones = []
                            message = ""
                        })) {
                            Text("SFTP").tag(DeviceType.ssh)
                            Text("SMB").tag(DeviceType.smb)
                            Text("WebDAV").tag(DeviceType.webdav)
                            Text("Android").tag(DeviceType.android)
                            Text("HarmonyOS").tag(DeviceType.ohos)
                            Text("iOS").tag(DeviceType.ios)
                        }.pickerStyle(.segmented)
                    }
                    Section {
                        TextField(label("name"), text: $form.name)
                        if mobile { phoneFields } else { server }
                        if form.type != .webdav && form.type != .ios { TextField(label("root"), text: $form.root) }
                    }
                    if form.type == .ssh { trust }
                    if !mobile {
                        Section {
                            if form.type == .smb { TextField(label("domain"), text: $form.domain) }
                            TextField(label("username"), text: $form.user)
                            SecureField(label("password"), text: $form.password)
                            if form.type == .ssh {
                                TextField(label("privateKey"), text: $form.key, prompt: Text("~/.ssh/id_ed25519"))
                            }
                        } footer: { Text(label("secret")) }
                    }
                }.formStyle(.grouped)
            }
            if !message.isEmpty {
                Text(message).foregroundStyle(.red).textSelection(.enabled).lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            Divider()
            HStack {
                if editing {
                    Button(label("remove"), role: .destructive) { removing = true }
                        .confirmationDialog(label("confirm"), isPresented: $removing, titleVisibility: .visible) {
                            Button(label("remove"), role: .destructive) {
                                perform {
                                    try await RememberedPhones.disconnect(core, id: form.id, forget: true)
                                    form = ConnectionForm()
                                    try await refresh()
                                }
                            }
                            Button(L10n.t("native.file.cancel"), role: .cancel) {}
                        }
                    Button(label(connected ? "disconnect" : "connect")) {
                        perform {
                            if connected { try await RememberedPhones.disconnect(core, id: form.id) }
                            else { try await core.connect(form.id) }
                            try await refresh()
                        }
                    }
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(label("done"), action: close).keyboardShortcut(.cancelAction)
                Button(label("save")) {
                    perform {
                        try await core.saveConnection(form.connection, password: form.password)
                        form.password = ""
                        try await refresh()
                    }
                }.keyboardShortcut(.defaultAction).disabled(!form.ready)
            }.padding(14)
        }
        .disabled(busy)
        .frame(width: 790, height: 556)
        .themePanel()
        .task {
            perform {
                try await refresh(notify: false)
                if let selected, let config = selected.config {
                    let saved = connections.first { $0.id == selected.id }
                    form = ConnectionForm(saved ?? RemoteConnection(id: selected.id, type: selected.deviceType,
                                                                     name: selected.name, config: config))
                    if selected.deviceType == .ios { phones = try await core.iosDevices() }
                }
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            List(selection: Binding<String?>(get: { editing ? form.id : nil }, set: { id in
                guard let connection = connections.first(where: { $0.id == id }) else { return }
                phones = []
                form = ConnectionForm(connection)
                message = ""
            })) {
                ForEach(connections) { device in
                    HStack {
                        Image(systemName: [.android, .ohos, .ios].contains(device.type) ? "smartphone" : "externaldrive.connected.to.line.below")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(device.name).lineLimit(1)
                            Text(device.type.rawValue.uppercased()).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if online.contains(device.id) {
                            Circle().fill(.green).frame(width: 7, height: 7).accessibilityLabel(label("connected"))
                        }
                    }.tag(device.id)
                }
            }.listStyle(.sidebar)
            Button { form = ConnectionForm(); phones = []; message = "" } label: {
                Label(label("new"), systemImage: "plus")
            }.padding([.leading, .bottom], 12)
        }.frame(width: 205)
    }

    @ViewBuilder private var server: some View {
        if form.type == .webdav {
            TextField("URL", text: $form.host, prompt: Text("https://example.org/dav/"))
            Text(label("davHint")).font(.caption).foregroundStyle(.secondary)
        } else {
            TextField(label("host"), text: endpoint(\.host))
            TextField(label("port"), text: endpoint(\.port))
            if form.type == .smb {
                TextField(label("share"), text: $form.share)
                Text(label("smbHint")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func endpoint(_ key: WritableKeyPath<ConnectionForm, String>) -> Binding<String> {
        Binding(get: { form[keyPath: key] }, set: { value in
            guard form[keyPath: key] != value else { return }
            form[keyPath: key] = value
            form.verified = false
            form.fingerprint = ""
        })
    }

    private var trust: some View {
        Section {
            Button(label("fingerprint")) {
                guard let port = UInt16(form.port) else { return }
                form.verified = false
                form.fingerprint = ""
                perform { form.fingerprint = try await core.fingerprint(host: form.host.clean, port: port) }
            }.disabled(form.host.clean.isEmpty || (UInt16(form.port) ?? 0) == 0)
            if !form.fingerprint.isEmpty {
                Text(form.fingerprint).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Toggle(label("verified"), isOn: $form.verified)
            }
        }
    }

    private var mobile: Bool { [.android, .ohos, .ios].contains(form.type) }
    private var hint: String {
        switch form.type {
        case .ios: label(pairing ? "pairing" : "iosHint")
        case .ohos: label("hdcHint")
        default: label("adbHint")
        }
    }

    private func scan(startADB: Bool = false) {
        perform {
            phones = []
            if form.type == .ios {
                phones = try await core.iosDevices()
            } else if form.type == .ohos {
                phones = try await core.ohosDevices()
            } else {
                if startADB { try await core.startADB() }
                do { phones = try await core.androidDevices() }
                catch { message = label("adbFail"); return }
            }
            if phones.isEmpty { message = label("noDevices") }
            if phones.count == 1 && form.host.isEmpty && (form.type == .ios || phones[0].authorized) {
                form.host = phones[0].id
            }
        }
    }

    @ViewBuilder private var phoneFields: some View {
        HStack {
            Button(label("adb")) { scan() }
            if form.type == .android {
                Button(label("startAdb")) { scan(startADB: true) }
            } else if form.type == .ios {
                Button(label("pair")) {
                    perform {
                        pairing = true
                        defer { pairing = false }
                        try await core.pairIOS(form.host)
                        phones = try await core.iosDevices()
                        try await refresh()
                    }
                }.disabled(form.host.isEmpty)
            }
        }
        Picker(label("select"), selection: $form.host) {
            Text("—").tag("")
            if !form.host.isEmpty && !phones.contains(where: { $0.id == form.host }) { Text(form.host).tag(form.host) }
            ForEach(phones) { phone in
                Text(phone.name + " · " + phone.id + (phone.authorized ? "" : " · " + label(form.type == .ios ? "unpaired" : "untrusted")))
                    .tag(phone.id).disabled(!phone.authorized && form.type != .ios)
            }
        }.onChange(of: form.host) { _, id in
            if form.name.isEmpty, let phone = phones.first(where: { $0.id == id }) {
                form.name = form.type != .android ? phone.name + " · " + phone.id : phone.name
            }
        }
        Text(hint).font(.caption).foregroundStyle(.secondary)
    }

    private func refresh(notify: Bool = true) async throws {
        connections = try await core.connections()
        online = Set(try await core.listDevices().filter { $0.status == .connected }.map(\.id))
        if notify { NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil) }
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = ""
        Task {
            defer { busy = false }
            do { try await work() }
            catch CoreError.authRequired { message = label("auth") }
            catch CoreError.deviceOffline { message = label("offline") }
            catch CoreError.pairingRequired { message = hint }
            catch CoreError.toolMissing { message = label(form.type == .ios ? "iosMissing" : (form.type == .ohos ? "hdcMissing" : "adbFail")) }
            catch CoreError.protocolError(let text) { message = text }
            catch CoreError.io(let text) { message = text }
            catch CoreError.permissionDenied(let text) { message = text }
            catch { message = error.localizedDescription }
        }
    }
}
