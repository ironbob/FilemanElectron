import AppKit
import Darwin
import SwiftUI

private struct DiskAttribute: Identifiable, Sendable {
    let id: String
    let count: Int
    let text: String?
}

private struct AttributeFile: Sendable {
    let path: String
    enum Action: Sendable {
        case load, remove(String), write(String, String, Bool)
    }

    @concurrent func perform(_ action: Action) async throws -> [DiskAttribute] {
        func failure() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw failure() }
        defer { Darwin.close(fd) }
        switch action {
        case .load: break
        case .remove(let key):
            guard fremovexattr(fd, key, 0) == 0 || errno == ENOATTR else { throw failure() }
        case let .write(key, value, replace):
            guard !key.isEmpty, !key.utf8.contains(0) else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)) }
            let status = Data(value.utf8).withUnsafeBytes { bytes in
                fsetxattr(fd, key, bytes.baseAddress, bytes.count, 0, replace ? XATTR_REPLACE : XATTR_CREATE)
            }
            guard status == 0 else { throw failure() }
        }
        let count = flistxattr(fd, nil, 0, 0)
        guard count >= 0 else { throw failure() }
        guard count > 0 else { return [] }
        var buffer = [CChar](repeating: 0, count: count)
        let used = flistxattr(fd, &buffer, count, 0)
        guard used >= 0, used <= count else { throw failure() }
        var list = [DiskAttribute]()
        for bytes in buffer.prefix(used).split(separator: 0) {
            guard let key = String(bytes: bytes.map({ UInt8(bitPattern: $0) }), encoding: .utf8) else { continue }
            let size = fgetxattr(fd, key, nil, 0, 0, 0)
            guard size >= 0 else { continue }
            var text: String?
            if size <= 65536 {
                var data = Data(count: size)
                let n = data.withUnsafeMutableBytes { fgetxattr(fd, key, $0.baseAddress, size, 0, 0) }
                if n == size && !data.contains(0) { text = String(data: data, encoding: .utf8) }
            }
            list.append(.init(id: key, count: size, text: text))
        }
        return list.sorted { $0.id < $1.id }
    }
}

private struct AttributeEditor: View {
    let file: AttributeFile
    let dismiss: () -> Void
    @State private var entries = [DiskAttribute]()
    @State private var key = ""
    @State private var value = ""
    @State private var selected: String?
    @State private var removing: DiskAttribute?
    @State private var busy = false
    @State private var issue = ""

    private func run(_ action: AttributeFile.Action) {
        busy = true
        issue = ""
        Task {
            defer { busy = false }
            do {
                entries = try await file.perform(action)
                selected = nil
                key = ""
                value = ""
            } catch { issue = error.localizedDescription }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(file.path).lineLimit(1).truncationMode(.middle).font(.headline)
            if !busy && entries.isEmpty { Text(L10n.t("dialogs.fileInfo.xattrsEmpty")) }
            List(entries) { entry in
                HStack {
                    VStack(alignment: .leading) {
                        Text(entry.id).font(.headline).textSelection(.enabled)
                        Text(entry.text ?? Format.bytes(UInt64(entry.count)))
                            .lineLimit(2).textSelection(.enabled).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let text = entry.text {
                        Button(L10n.t("dialogs.fileInfo.xattrEdit")) {
                            selected = entry.id
                            key = entry.id
                            value = text
                        }
                    }
                    Button(L10n.t("dialogs.fileInfo.xattrRemove")) { removing = entry }
                }
            }
            TextField(L10n.t("dialogs.fileInfo.xattrAddName"), text: $key).disabled(selected != nil)
            TextField(L10n.t("dialogs.fileInfo.xattrAddValue"), text: $value, axis: .vertical).lineLimit(1...4)
            if !issue.isEmpty { Text(issue).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button(L10n.t("native.file.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.t("native.file.refresh")) { run(.load) }
                Button(L10n.t(selected == nil ? "dialogs.fileInfo.xattrAdd" : "dialogs.fileInfo.xattrSave")) {
                    run(.write(key, value, selected != nil))
                }.disabled(key.isEmpty)
            }
        }.padding(16).frame(width: 560, height: 440).disabled(busy)
        .onAppear { run(.load) }
        .alert(L10n.t("dialogs.fileInfo.xattrRemove"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { item in
            Button(L10n.t("dialogs.fileInfo.xattrRemove"), role: .destructive) { run(.remove(item.id)) }
            Button(L10n.t("native.file.cancel"), role: .cancel) {}
        } message: { Text($0.id + "\n" + file.path) }
    }
}

extension FileInfoWindow {
    @objc func editAttributes(_ sender: NSButton) {
        guard let window, let url = window.representedURL else { return }
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = sender.title
        panel.contentViewController = NSHostingController(rootView: AttributeEditor(file: .init(path: url.path)) {
            [weak panel] in
            if let panel { panel.sheetParent?.endSheet(panel) }
        })
        window.beginSheet(panel)
    }
}
