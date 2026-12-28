import AppKit
import FilemanCoreFFI
import SwiftUI

struct ByteDraft: Sendable {
    static let limit = 64 * 1024 * 1024
    let url: URL
    let id: UInt64
    let original: Data
    let remote: RemoteFileDraft?

    static func hex(_ value: String) -> Data? {
        let digits = value.filter { !$0.isWhitespace }
        guard !digits.isEmpty, digits.count <= 131072, digits.count.isMultiple(of: 2) else { return nil }
        var data = Data()
        var high: UInt8?
        for char in digits {
            guard let byte = char.hexDigitValue else { return nil }
            if let top = high { data.append(top * 16 + UInt8(byte)); high = nil }
            else { high = UInt8(byte) }
        }
        return data
    }

    private static func identity(_ url: URL) throws -> UInt64 {
        let meta = try FileManager.default.attributesOfItem(atPath: url.path)
        guard meta[.type] as? FileAttributeType == .typeRegular, (meta[.referenceCount] as? NSNumber)?.intValue == 1,
              let id = meta[.systemFileNumber] as? NSNumber else { throw CoreError.readOnlyPath(path: url.path) }
        return id.uint64Value
    }

    @concurrent static func load(_ file: ToolFile) async throws -> Self {
        let url = URL(fileURLWithPath: file.path)
        if file.deviceID == "local" { return try snapshot(url) }
        let draft = try await RemoteFileDraft(file)
        return Self(url: url, id: 0, original: draft.original, remote: draft)
    }

    private static func snapshot(_ url: URL) throws -> Self {
        let id = try identity(url)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CoreError.readOnlyPath(path: url.path) }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var item = stat()
        guard fstat(fd, &item) == 0, item.st_mode & S_IFMT == S_IFREG, item.st_ino == id, item.st_nlink == 1 else {
            throw CoreError.readOnlyPath(path: url.path)
        }
        let size = try input.seekToEnd()
        guard size <= limit else { throw CoreError.fileTooLarge(maxBytes: UInt64(limit)) }
        try input.seek(toOffset: 0)
        let bytes = try input.read(upToCount: limit + 1) ?? Data()
        guard bytes.count == size, try identity(url) == id else { throw CoreError.io("File changed") }
        return Self(url: url, id: id, original: bytes, remote: nil)
    }

    @concurrent func commit(_ bytes: Data) async throws -> URL {
        guard bytes.count <= Self.limit else { throw CoreError.fileTooLarge(maxBytes: UInt64(Self.limit)) }
        if let remote { return URL(fileURLWithPath: try await remote.commit(bytes)) }
        let fm = FileManager.default
        let directory = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? fm.removeItem(at: directory) }
        let stage = directory.appending(path: "Fileman")
        try bytes.write(to: stage, options: .withoutOverwriting)
        let backup = "Fileman-\(UUID().uuidString).bak"
        var failed: NSError?
        var result: Result<URL, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &failed) { target in
            result = Result {
                guard target.standardizedFileURL == url.standardizedFileURL else {
                    throw CoreError.io("File moved during editing")
                }
                let current = try Self.snapshot(target)
                guard current.id == id, current.original == original, try Self.identity(url) == id else {
                    throw CoreError.io("File changed during editing")
                }
                _ = try fm.replaceItemAt(url, withItemAt: stage, backupItemName: backup, options: .withoutDeletingBackupItem)
                return url.deletingLastPathComponent().appending(path: backup)
            }
        }
        if let failed { throw failed }
        guard let result else { throw CoreError.cancelled }
        return try result.get()
    }
}

struct ByteEditor: View {
    @ObservedObject private var appearance = AppearanceManager.shared
    let file: ToolFile
    let initial: Int
    let done: (Int?, URL?) -> Void
    private struct Change {
        let start: Int
        let old: Data
        let new: Data
    }
    @State private var draft: ByteDraft?
    @State private var bytes = Data()
    @State private var undo = [Change]()
    @State private var redo = [Change]()
    @State private var offset = "0"
    @State private var input = ""
    @State private var count = 1
    @State private var mode = 0
    @State private var message = ""
    @State private var busy = false
    @State private var discarding = false
    @State private var confirming = false
    private var cursor: Int? {
        let raw = offset.lowercased()
        guard let n = Int(raw.hasPrefix("0x") ? String(raw.dropFirst(2)) : raw, radix: 16),
              n >= 0, n <= bytes.count else { return nil }
        return n
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.t("preview.hex.offset"))
                TextField("0x", text: $offset).frame(width: 115)
                Picker("", selection: $mode) {
                    ForEach(0..<3) { i in Text(L10n.t(["native.hex.overwrite","native.hex.insert","native.hex.delete"][i])).tag(i) }
                }.pickerStyle(.segmented)
                Button { replay(false) } label: { Image(systemName:"arrow.uturn.backward") }
                    .keyboardShortcut("z").disabled(undo.isEmpty)
                Button { replay(true) } label: { Image(systemName:"arrow.uturn.forward") }
                    .keyboardShortcut("z", modifiers:[.command,.shift]).disabled(redo.isEmpty)
            }
            HStack {
                if mode == 2 {
                    Stepper("\(count) B", value: $count, in: 1...65536)
                } else {
                    TextField("FF 00 A1", text: $input)
                }
                Button(L10n.t("native.hex.apply")) { apply() }.disabled(draft == nil || cursor == nil)
            }
            let start = max(0, ((cursor ?? 0) / 16 - 5) * 16)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(0..<15, id: \.self) { row in
                    let base = start + row * 16
                    HStack(spacing: 4) {
                        Text(HexGrid.address(UInt64(base))).foregroundStyle(.secondary).frame(width: 83)
                        ForEach(0..<16, id: \.self) { index in
                            let pos = base + index
                            Text(pos < bytes.count ? HexGrid.hex[Int(bytes[pos])] : "  ")
                                .frame(width: 23)
                                .background(cursor == pos ? Color(nsColor: appearance.theme.accent).opacity(0.35) : Color.clear)
                                .contentShape(Rectangle())
                                .onTapGesture { if pos <= bytes.count { offset = String(pos, radix: 16) } }
                        }
                    }
                }
            }.font(.system(.body, design:.monospaced)).padding(10).background(Color(nsColor: appearance.theme.surface))
            if !message.isEmpty { Text(message).foregroundStyle(.red).lineLimit(3).help(message) }
            HStack {
                Text(Format.bytes(UInt64(bytes.count)))
                Spacer()
                Button(L10n.t("native.file.cancel")) {
                    if bytes != draft?.original && draft != nil { discarding = true } else { done(nil,nil) }
                }.keyboardShortcut(.cancelAction)
                Button(L10n.t("native.hex.save")) { confirming = true }.disabled(draft == nil || bytes == draft?.original)
            }
        }.padding(16).frame(width: 570).disabled(busy).themePanel()
        .interactiveDismissDisabled()
        .confirmationDialog(L10n.t("native.hex.confirm"), isPresented: $confirming, titleVisibility: .visible) {
            Button(L10n.t("native.hex.save")) { save() }
        }
        .confirmationDialog(L10n.t("native.hex.discard"), isPresented: $discarding, titleVisibility: .visible) {
            Button(L10n.t("native.file.cancel"), role: .destructive) { done(nil,nil) }
        }
        .task {
            do {
                let snapshot = try await ByteDraft.load(file)
                draft = snapshot
                bytes = snapshot.original
                offset = String(min(bytes.count, initial), radix: 16)
            } catch { message = inspectionError(error) }
        }
    }

    private func apply() {
        guard let cursor, let value = mode == 2 ? Data() : ByteDraft.hex(input) else {
            message = L10n.t("native.hex.invalidEdit")
            return
        }
        let n = mode == 2 ? count : mode == 0 ? value.count : 0
        guard n <= bytes.count - cursor, bytes.count - n + value.count <= ByteDraft.limit else {
            message = L10n.t("native.hex.invalidEdit")
            return
        }
        let range = cursor..<(cursor+n)
        undo.append(Change(start: cursor, old: bytes.subdata(in: range), new: value))
        if undo.count > 200 { undo.removeFirst() }
        redo.removeAll()
        bytes.replaceSubrange(range, with: value)
        message = ""
        input = ""
        offset = String(cursor + value.count, radix: 16)
    }

    private func replay(_ forward: Bool) {
        guard let change = forward ? redo.popLast() : undo.popLast() else { return }
        let old = forward ? change.old : change.new
        bytes.replaceSubrange(change.start..<(change.start + old.count), with: forward ? change.new : change.old)
        if forward { undo.append(change) } else { redo.append(change) }
        offset = String(change.start, radix: 16)
        message = ""
    }

    private func save() {
        guard let draft else { return }
        busy = true
        Task {
            defer { busy = false }
            do { done(bytes.count, try await draft.commit(bytes)) }
            catch { message = inspectionError(error) }
        }
    }
}
