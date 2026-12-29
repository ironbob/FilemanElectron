import AppKit
import Darwin
import SwiftUI

private struct DiskAttribute: Identifiable, Sendable {
    let id: String
    let count: Int
    let text: String?

    @MainActor var summary: String {
        guard let text else { return Format.bytes(UInt64(count)) }
        if id == "com.apple.quarantine" {
            let fields = text.split(separator: ";", omittingEmptySubsequences: false)
            if fields.count >= 3, let seconds = UInt32(fields[1], radix: 16) {
                let date = Date(timeIntervalSince1970: TimeInterval(seconds))
                return "\(fields[2]) · \(date.formatted())\n\(text)"
            }
        }
        return text
    }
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
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFDIR) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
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
                        Text(entry.summary)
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

private struct BatchAttributeEditor: View {
    let paths: [String]
    let dismiss: () -> Void
    @State private var entries = [String: [DiskAttribute]]()
    @State private var key = ""
    @State private var value = ""
    @State private var busy = false
    @State private var deleting = false
    @State private var confirming = false
    @State private var issues = [String]()
    @State private var completed = 0

    private var matches: [String] {
        paths.filter { entries[$0]?.contains(where: { $0.id == key }) == true }
    }

    private func run(update: Bool = false) {
        busy = true
        issues = []
        completed = 0
        Task {
            defer { busy = false }
            var next = entries
            for path in paths {
                let file = AttributeFile(path: path)
                do {
                    let action: AttributeFile.Action
                    if !update {
                        action = .load
                    } else {
                        guard let original = entries[path] else { continue }
                        let existing = original.first { $0.id == key }
                        if deleting {
                            guard existing != nil else { continue }
                            action = .remove(key)
                        } else {
                            action = .write(key, value, existing != nil)
                        }
                    }
                    next[path] = try await file.perform(action)
                    completed += 1
                } catch {
                    issues.append(path + " · " + error.localizedDescription)
                    next[path] = try? await file.perform(.load)
                }
            }
            entries = next
            if update {
                NotificationCenter.default.post(name: .filemanMetadataChanged, object: nil)
                key = ""
                value = ""
            }
        }
    }

    var body: some View {
        let all = entries.values.flatMap { $0 }
        let names = Set(all.map(\.id)).sorted()
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("native.info.selection", ["count": String(paths.count)])).font(.headline)
            Text(L10n.t("native.info.attributesScope")).foregroundStyle(.secondary)
            List(names, id: \.self) { name in
                let values = all.filter { $0.id == name }
                let same = Set(values.map(\.text)).count == 1
                HStack {
                    VStack(alignment: .leading) {
                        Text(name).font(.headline).textSelection(.enabled)
                        Text(same ? values.first?.summary ?? "" : L10n.t("native.info.valuesDiffer"))
                            .lineLimit(2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(values.count) / \(paths.count)").monospacedDigit()
                    Button(L10n.t("dialogs.fileInfo.xattrEdit")) {
                        key = name
                        value = same ? values.first?.text ?? "" : ""
                    }.disabled(values.contains { $0.text == nil })
                    Button(L10n.t("dialogs.fileInfo.xattrRemove")) {
                        key = name
                        deleting = true
                        confirming = true
                    }
                }
            }
            TextField(L10n.t("dialogs.fileInfo.xattrAddName"), text: $key)
            TextField(L10n.t("dialogs.fileInfo.xattrAddValue"), text: $value, axis: .vertical).lineLimit(1...4)
            if !issues.isEmpty {
                ScrollView { Text(issues.joined(separator: "\n")).textSelection(.enabled).foregroundStyle(.red) }
                    .frame(maxHeight: 76)
            }
            HStack {
                Button(L10n.t("native.file.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                if busy { ProgressView().controlSize(.small) }
                Text(L10n.t("native.info.attributesDone", ["count": String(completed)]))
                Spacer()
                Button(L10n.t("native.file.refresh")) { run() }
                Button(L10n.t("dialogs.fileInfo.xattrSave")) {
                    deleting = false
                    confirming = true
                }.disabled(key.isEmpty || key.utf8.contains(0) || entries.isEmpty ||
                           all.contains { $0.id == key && $0.text == nil })
            }
        }.padding(16).frame(width: 620, height: 480).themePanel().disabled(busy)
        .onAppear { run() }
        .alert(L10n.t(deleting ? "dialogs.fileInfo.xattrRemove" : "dialogs.fileInfo.xattrSave"), isPresented: $confirming) {
            Button(L10n.t("native.file.confirm"), role: .destructive) { run(update: true) }
            Button(L10n.t("native.file.cancel"), role: .cancel) {}
        } message: {
            Text(key + "\n" + L10n.t("native.info.attributeConfirm",
                 ["count": String(deleting ? matches.count : entries.count), "existing": String(matches.count)]))
        }
    }
}

extension FileInfoWindow {
    @objc func editSelectedAttributes(_ sender: NSButton) {
        guard let window, window.attachedSheet == nil, !attributePaths.isEmpty else { return }
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = sender.title
        panel.contentViewController = NSHostingController(rootView: BatchAttributeEditor(paths: attributePaths) {
            [weak panel] in
            if let panel { panel.sheetParent?.endSheet(panel) }
        })
        window.beginSheet(panel)
    }
}
