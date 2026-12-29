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

    func applyColor(_ color: FileColorTag?, device: String, paths: [String]) {
        guard !paths.isEmpty else { return }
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
    private struct AppTarget {
        let file: URL
        let app: URL?
    }

    func addOpenWith(to menu: NSMenu) {
        guard state.deviceType == .local, !state.isArchive else { return }
        let target = state.primarySelection
        let file = URL(fileURLWithPath: target?.path ?? state.path, isDirectory: target?.isDirectory ?? true)
        let system = NSWorkspace.shared
        let preferred = system.urlForApplication(toOpen: file)
        var seen = Set<String>()
        var apps = system.urlsForApplications(toOpen: file)
        if let preferred { apps.insert(preferred, at: 0) }
        apps = apps.filter { seen.insert($0.standardizedFileURL.path).inserted }.sorted { a, b in
            if a == preferred { return b != preferred }
            if b == preferred { return false }
            return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
        }
        let tools = NSMenu()
        for app in apps {
            let suffix = app == preferred ? L10n.t("fileList.menu.openWithDefaultSuffix") : ""
            let title = app.deletingPathExtension().lastPathComponent + suffix
            let item = tools.addItem(withTitle: title, action: #selector(openUsing(_:)), keyEquivalent: "")
            item.representedObject = AppTarget(file: file, app: app)
            item.target = self
            item.toolTip = app.path
            item.image = system.icon(forFile: app.path).copy() as? NSImage
            item.image?.size = NSSize(width: 16, height: 16)
        }
        if apps.isEmpty {
            let item = tools.addItem(withTitle: L10n.t("fileList.menu.openWithDefault"),
                                     action: #selector(openUsing(_:)), keyEquivalent: "")
            item.representedObject = AppTarget(file: file, app: nil)
            item.target = self
        }
        menu.addItem(withTitle: L10n.t("native.file.openWith"), action: nil, keyEquivalent: "").submenu = tools
    }

    @objc private func openUsing(_ item: NSMenuItem) {
        guard let target = item.representedObject as? AppTarget else { return }
        guard let app = target.app else {
            NSWorkspace.shared.open(target.file)
            return
        }
        NSWorkspace.shared.open([target.file], withApplicationAt: app, configuration: .init()) { [weak self] _, error in
            if let error {
                Task { @MainActor in (self?.delegate as? WorkspaceViewController)?.showFailure(error) }
            }
        }
    }

    private struct TagTarget {
        let device: String
        let paths: [String]
        let color: FileColorTag?
    }

    func addTags(to menu: NSMenu) {
        let paths = state.selectedPaths
        guard !state.isArchive, !paths.isEmpty else { return }
        let colors = Set(state.selectedRows.flatMap { state.entries[$0].colorTags })
        let group = NSMenuItem(title: L10n.t("native.sidebar.tags"), action: nil, keyEquivalent: "")
        let tags = NSMenu()
        tags.autoenablesItems = false
        for tag in FileColorTag.allCases {
            let item = NSMenuItem(title: L10n.t("native.sidebar.tag." + tag.rawValue),
                                  action: #selector(setTag(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = TagTarget(device: state.deviceId, paths: paths, color: tag)
            item.state = colors.count == 1 && colors.contains(tag) ? .on : .off
            item.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
            item.image = item.image?.withSymbolConfiguration(.init(paletteColors: [tag.nsColor]))
            tags.addItem(item)
        }
        tags.addItem(.separator())
        let clear = NSMenuItem(title: L10n.t("native.file.clearTags"), action: #selector(setTag(_:)), keyEquivalent: "")
        clear.target = self
        clear.representedObject = TagTarget(device: state.deviceId, paths: paths, color: nil)
        clear.isEnabled = !colors.isEmpty
        tags.addItem(clear)
        group.submenu = tags
        menu.addItem(group)
    }

    @objc private func setTag(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? TagTarget else { return }
        delegate?.applyColor(target.color, device: target.device, paths: target.paths)
    }
}

extension FilePaneViewController {
    private struct SendTarget {
        let transfer: PaneTransfer
        let entry: SidebarEntry
    }

    func addDestinations(to menu: NSMenu) {
        guard let workspace = delegate as? WorkspaceViewController, state.capabilities.canCopyFrom else { return }
        let targets = NSMenu()
        let transfer = PaneTransfer(device: state.deviceId, paths: state.selectedPaths)
        for device in workspace.bootstrap.devices where device.deviceType != .local &&
            device.status == .connected && device.capabilities.canCopyTo {
            let group = NSMenu()
            for item in workspace.bootstrap.sections.flatMap(\.entries) where item.deviceId == device.id &&
                item.kind == .favorite && workspace.canWrite(to: device.id, path: item.path) &&
                transfer.allows(destination: item.path, on: device.id, moving: false) {
                let caption = item.titleKey.map { L10n.t($0) } ?? item.title ?? item.path
                let button = group.addItem(withTitle: caption, action: #selector(sendToFavorite(_:)), keyEquivalent: "")
                button.representedObject = SendTarget(transfer: transfer, entry: item)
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
        guard let target = sender.representedObject as? SendTarget, let workspace = delegate as? WorkspaceViewController,
              workspace.canWrite(to: target.entry.deviceId, path: target.entry.path) else { return }
        let item = target.entry
        workspace.submit(.init(.copy, deviceID: target.transfer.device, targetDeviceID: item.deviceId,
                               paths: target.transfer.paths, destination: item.path),
                         selectIn: workspace.destinationPane(device: item.deviceId, path: item.path))
    }
}
