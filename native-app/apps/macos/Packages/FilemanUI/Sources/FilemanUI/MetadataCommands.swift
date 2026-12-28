import AppKit
import FilemanCoreFFI
import SwiftUI

extension WorkspaceViewController {
    var isFavorite: Bool {
        bootstrap.sections.flatMap(\.entries).contains {
            $0.id.hasPrefix("pinned.") && $0.path == activeState.path && $0.deviceId == activeState.deviceId
        }
    }

    func changeMetadata(_ operation: @escaping @MainActor (any FileMetadataClient) async throws -> Void) {
        guard let metadata = core.metadata else { return }
        Task { [weak self] in
            do { try await operation(metadata) }
            catch { self?.showFailure(error) }
            NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
        }
    }

    func applyColor(_ color: FileColorTag?) {
        guard !activeState.isArchive else { return }
        let paths = activeState.selectedPaths
        let device = activeState.deviceId
        changeMetadata { try await $0.setTags(deviceID: device, paths: paths, tags: color.map { [$0] } ?? []) }
    }

    func createLink() {
        guard let window = view.window, let metadata = core.metadata else { return }
        let device = activeState.deviceId
        let path = activeState.path
        let selected = activeState.primarySelection?.path ?? ""
        let sheet = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = L10n.t("native.file.symlink")
        let form = LinkForm(target: selected, close: { [weak sheet] in
            if let sheet { sheet.sheetParent?.endSheet(sheet) }
        }, apply: { name, target in
            try await metadata.symlink(deviceID: device, directory: path, name: name, target: target)
        })
        let content = NSHostingView(rootView: form)
        sheet.contentView = content
        sheet.setContentSize(content.fittingSize)
        window.beginSheet(sheet) { [weak self] _ in self?.refreshVisible() }
    }

    func editPermissions() {
        guard let entry = activeState.primarySelection, let window = view.window,
              let metadata = core.metadata, entry.kind != .symlink, let mode = entry.mode else { return }
        let device = activeState.deviceId
        let sheet = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = L10n.t("native.file.permissions") + " — " + entry.name
        let form = PermissionForm(octal: String(format: "%03o", mode & 0o777), directory: entry.isDirectory,
                                  close: { [weak sheet] in
            if let sheet { sheet.sheetParent?.endSheet(sheet) }
        }, apply: { bits, recursive in
            try await metadata.chmod(deviceID: device, path: entry.path, mode: bits, recursive: recursive)
        })
        let content = NSHostingView(rootView: form)
        sheet.contentView = content
        sheet.setContentSize(content.fittingSize)
        window.beginSheet(sheet) { [weak self] _ in self?.refreshVisible() }
    }
}

private struct LinkForm: View {
    @State var target: String
    @State private var name = ""
    @State private var failure = ""
    @State private var busy = false
    let close: () -> Void
    let apply: (String, String) async throws -> Void

    var body: some View {
        VStack {
            Form {
                TextField(L10n.t("fileList.columns.name"), text: $name)
                TextField(L10n.t("native.file.target"), text: $target)
            }.formStyle(.grouped)
            if !failure.isEmpty {
                Text(failure).foregroundStyle(.red).lineLimit(2).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button(L10n.t("native.file.cancel"), action: close).keyboardShortcut(.cancelAction)
                Button(L10n.t("native.file.confirm")) {
                    busy = true
                    Task {
                        do { try await apply(name, target); close() }
                        catch { failure = String(describing: error) }
                        busy = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || name.contains("/") || [".", ".."].contains(name) || target.isEmpty)
            }
            .disabled(busy).padding([.horizontal, .bottom])
        }.frame(width: 450, height: 226)
    }
}

private struct PermissionForm: View {
    @State var octal: String
    @State private var recursive = false
    @State private var busy = false
    @State private var failures = [String]()
    let directory: Bool
    let close: () -> Void
    let apply: (UInt32, Bool) async throws -> [String]

    var bits: UInt32? {
        guard (3...4).contains(octal.count), octal.allSatisfy({ "01234567".contains($0) }),
              let number = UInt32(octal, radix: 8) else { return nil }
        return number & 0o777
    }

    private func toggle(_ index: Int) -> Binding<Bool> {
        let mask = UInt32(1 << (8 - index))
        return Binding(get: { (bits ?? 0) & mask != 0 }, set: { value in
            let current = bits ?? 0
            octal = String(format: "%03o", value ? current | mask : current & ~mask)
        })
    }

    var body: some View {
        VStack(spacing: 16) {
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 10) {
                GridRow {
                    Color.clear.frame(width: 1, height: 1)
                    ForEach(["read", "write", "execute"], id: \.self) { label in
                        Text(L10n.t("native.file." + label)).foregroundStyle(.secondary)
                    }
                }
                ForEach(0..<3, id: \.self) { row in
                    GridRow {
                        let owner = L10n.t("native.file." + ["owner", "group", "other"][row])
                        Text(owner)
                        ForEach(0..<3, id: \.self) { col in
                            Toggle(owner + " " + ["r", "w", "x"][col], isOn: toggle(row * 3 + col))
                                .toggleStyle(.checkbox).labelsHidden()
                        }
                    }
                }
            }
            Divider()
            HStack {
                Text(L10n.t("native.file.octal"))
                TextField("755", text: $octal).frame(width: 60).monospacedDigit()
                Spacer()
                if directory { Toggle(L10n.t("native.file.recursive"), isOn: $recursive) }
            }
            if !failures.isEmpty {
                ScrollView { Text(failures.joined(separator: "\n")).textSelection(.enabled).foregroundStyle(.red) }
                    .frame(height: 64)
            }
            Spacer(minLength: 0)
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.t("native.file.cancel"), action: close).keyboardShortcut(.cancelAction)
                Button(L10n.t("native.file.confirm")) {
                    guard let bits else { return }
                    busy = true
                    Task {
                        do {
                            failures = try await apply(bits, recursive)
                            if failures.isEmpty { close() }
                        } catch { failures = [String(describing: error)] }
                        busy = false
                    }
                }.keyboardShortcut(.defaultAction).disabled(bits == nil)
            }
        }
        .disabled(busy).padding(22).frame(width: 432, height: 365)
    }
}

extension FilePaneViewController {
    private static let tools: [URL] = [
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.googlecode.iterm2",
        "com.sublimetext.4", "dev.zed.Zed", "com.apple.dt.Xcode", "com.apple.TextEdit", "com.apple.Terminal"
    ].compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }

    func addOpenWith(to menu: NSMenu) {
        guard !Self.tools.isEmpty else { return }
        let group = NSMenuItem(title: L10n.t("native.file.openWith"), action: nil, keyEquivalent: "")
        let tools = NSMenu()
        for app in Self.tools {
            let item = NSMenuItem(title: app.deletingPathExtension().lastPathComponent,
                                  action: #selector(openUsing(_:)), keyEquivalent: "")
            item.representedObject = app
            item.target = self
            item.image = NSWorkspace.shared.icon(forFile: app.path)
            item.image?.size = NSSize(width: 16, height: 16)
            tools.addItem(item)
        }
        group.submenu = tools
        menu.addItem(group)
    }

    @objc private func openUsing(_ item: NSMenuItem) {
        guard let app = item.representedObject as? URL else { return }
        let urls = state.selectedEntries.map { URL(fileURLWithPath: $0.path) }
        NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: .init()) { _, error in
            if let error { NSLog("Open with: %@", error.localizedDescription) }
        }
    }

    func addTags(to menu: NSMenu) {
        let group = NSMenuItem(title: L10n.t("native.sidebar.tags"), action: nil, keyEquivalent: "")
        let tags = NSMenu()
        for tag in FileColorTag.allCases {
            let item = NSMenuItem(title: L10n.t("native.sidebar.tag." + tag.rawValue),
                                  action: #selector(setTag(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = tag.rawValue
            item.state = state.selectedRows.allSatisfy { state.entries[$0].colorTags.contains(tag) } ? .on : .off
            item.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
            item.image = item.image?.withSymbolConfiguration(.init(paletteColors: [tag.nsColor]))
            tags.addItem(item)
        }
        tags.addItem(.separator())
        let clear = NSMenuItem(title: L10n.t("native.file.clearTags"), action: #selector(setTag(_:)), keyEquivalent: "")
        clear.target = self
        tags.addItem(clear)
        group.submenu = tags
        menu.addItem(group)
    }

    @objc private func setTag(_ sender: NSMenuItem) {
        delegate?.applyColor((sender.representedObject as? String).flatMap(FileColorTag.init(rawValue:)))
    }
}

extension FilePaneViewController {
    func addDestinations(to menu: NSMenu) {
        guard let workspace = delegate as? WorkspaceViewController, state.capabilities.canCopyFrom else { return }
        let targets = NSMenu()
        for device in workspace.bootstrap.devices where device.status == .connected && device.capabilities.canCopyTo {
            let group = NSMenu()
            for item in workspace.bootstrap.sections.flatMap(\.entries) where item.deviceId == device.id &&
                item.kind == .favorite && workspace.canWrite(to: device.id, path: item.path) {
                let caption = item.titleKey.map { L10n.t($0) } ?? item.title ?? item.path
                let button = group.addItem(withTitle: caption, action: #selector(sendToFavorite(_:)), keyEquivalent: "")
                button.representedObject = item
                button.target = self
                button.toolTip = item.path
            }
            if group.items.isEmpty { continue }
            targets.addItem(withTitle: device.name, action: nil, keyEquivalent: "").submenu = group
        }
        if !targets.items.isEmpty {
            menu.addItem(withTitle: L10n.t("fileList.menu.sendTo"), action: nil, keyEquivalent: "").submenu = targets
        }
    }

    @objc private func sendToFavorite(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? SidebarEntry, let workspace = delegate as? WorkspaceViewController,
              !state.selectedRows.isEmpty, !state.isArchive, workspace.canWrite(to: item.deviceId, path: item.path) else { return }
        workspace.submit(.init(.copy, deviceID: state.deviceId, targetDeviceID: item.deviceId,
                               paths: state.selectedPaths, destination: item.path))
    }
}
