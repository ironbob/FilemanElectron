import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import FilemanCoreFFI
import FilemanHost

@MainActor
private final class InfoStack: NSStackView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
        super.draw(dirtyRect)
    }
}

@MainActor
final class FileInfoWindow: NSWindowController, NSWindowDelegate {
    var attributePaths = [String]()
    var onClose: (() -> Void)?
    private var inspection: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private(set) var packageLoaded = false
    private(set) var package: PackageMetadata?

    init(entries: [FileEntry], directory: String, device: String, deviceName: String, core: LiveFilemanCore) {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = L10n.t("native.info.selection", ["count": String(entries.count)])
        window.isReleasedWhenClosed = false
        window.delegate = self
        let stack = InfoStack()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 20, right: 20)
        func label(_ value: String) -> NSTextField {
            let text = NSTextField(wrappingLabelWithString: value)
            text.isSelectable = true
            text.widthAnchor.constraint(equalToConstant: 395).isActive = true
            stack.addArrangedSubview(text)
            return text
        }
        let folders = entries.filter { $0.kind == .dir }
        let heading = L10n.t("native.info.items", ["files": String(entries.count - folders.count),
                                                   "folders": String(folders.count)])
        label(heading).font = .preferredFont(forTextStyle: .headline)
        label(deviceName + " · " + directory).lineBreakMode = .byCharWrapping
        label(entries.prefix(6).map(\.name).joined(separator: "\n") + (entries.count > 6 ? "\n…" : ""))
            .lineBreakMode = .byTruncatingMiddle
        let status = label(L10n.t("native.info.scanning"))
        status.heightAnchor.constraint(equalToConstant: 54).isActive = true
        if device == "local", entries.allSatisfy({ ($0.kind == .file || $0.kind == .dir) && !$0.path.contains("::") }) {
            attributePaths = entries.map(\.path)
            stack.addArrangedSubview(NSButton(title: L10n.t("native.info.batchAttributes"), target: self,
                                             action: #selector(editSelectedAttributes(_:))))
        }
        stack.addArrangedSubview(NSButton(title: L10n.t("native.info.copy"), target: self, action: #selector(copyInformation)))
        window.setContentSize(stack.fittingSize)
        window.contentView = stack
        window.center()
        inspection = Task { [weak status] in
            var bytes = entries.reduce(UInt64(0)) { $0 + ($1.kind == .dir ? 0 : $1.size) }
            var files = UInt64(entries.count - folders.count)
            var directories = UInt64(folders.count)
            var skipped: UInt64 = 0
            var failures = [String]()
            for folder in folders {
                guard !Task.isCancelled else { return }
                status?.stringValue = Format.bytes(bytes) + " · " + L10n.t("native.info.scanning") + " " + folder.name
                do {
                    let tool = try core.beginTool()
                    let report = try await tool.analyzeSpace(in: .init(deviceID: device, path: folder.path))
                    bytes += report.usage.bytes
                    files += report.usage.files
                    directories += report.usage.directories
                    skipped += report.skipped
                    if failures.count < 10 { failures.append(contentsOf: report.examples.prefix(10 - failures.count)) }
                } catch {
                    if Task.isCancelled { return }
                    skipped += 1
                    if failures.count < 10 { failures.append(folder.path + " · " + inspectionError(error)) }
                }
            }
            let summary = L10n.t("native.info.usage", ["size": Format.bytes(bytes), "files": String(files),
                                                       "folders": String(directories)])
            status?.stringValue = summary + (skipped > 0 ? "\n" + L10n.t("native.dupes.skipped", ["count": String(skipped)]) : "")
            status?.toolTip = failures.joined(separator: "\n")
        }
    }

    @objc private func copyInformation() {
        guard let stack = window?.contentView as? InfoStack else { return }
        let rows = stack.arrangedSubviews.compactMap { item -> String? in
            if let text = item as? NSTextField { return text.stringValue }
            guard let row = item as? NSStackView else { return nil }
            return row.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "  ")
        }
        SystemPasteboardService.shared.copyString(rows.joined(separator: "\n"))
    }

    init(entry: FileEntry, device: String = "local", core: LiveFilemanCore? = nil,
         thumbnail: MediaThumbnails.Request? = nil) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 410, height: 300),
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = entry.name + " — " + L10n.t("native.file.info")
        window.isReleasedWhenClosed = false
        window.delegate = self
        let local = device == "local"
        if local { window.representedURL = URL(fileURLWithPath: entry.path) }
        let stack = InfoStack()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 20, right: 20)
        let icon = NSImageView(image: local ? NSWorkspace.shared.icon(forFile: entry.path) :
            NSWorkspace.shared.icon(for: entry.kind == .dir ? .folder : .data))
        icon.identifier = .init("infoThumbnail")
        if let thumbnail {
            thumbnailTask = Task { [weak icon] in
                guard let frame = await thumbnail(), !Task.isCancelled else { return }
                icon?.image = frame
            }
        }
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 48).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 48).isActive = true
        let name = NSTextField(wrappingLabelWithString: entry.name)
        name.font = .preferredFont(forTextStyle: .headline)
        name.isSelectable = true
        name.widthAnchor.constraint(equalToConstant: 308).isActive = true
        stack.addArrangedSubview(NSStackView(views: [icon, name]))
        func row(_ key: String, _ value: String) {
            let title = L10n.t(key.hasPrefix("apk") ? "dialogs.fileInfo." + key : "native.info." + key)
            let label = NSTextField(wrappingLabelWithString: title)
            label.alignment = .right
            label.textColor = .secondaryLabelColor
            label.widthAnchor.constraint(equalToConstant: 108).isActive = true
            let text = NSTextField(wrappingLabelWithString: value)
            text.isSelectable = true
            text.lineBreakMode = .byCharWrapping
            text.maximumNumberOfLines = 4
            text.widthAnchor.constraint(equalToConstant: 278).isActive = true
            let pair = NSStackView(views: [label, text])
            pair.alignment = .firstBaseline
            stack.addArrangedSubview(pair)
        }
        row("path", local ? entry.path : device + " · " + entry.path)
        row("kind", Format.fileKind(entry))
        if let target = entry.symlinkTarget { row("target", target) }
        if entry.kind == .file { row("size", Format.fileSize(entry)) }
        if let date = entry.createdTime { row("created", date.formatted()) }
        row("modified", entry.modifiedTime.formatted())
        if let mode = entry.mode { row("mode", String(format: "%04o", mode & 0o7777)) }
        stack.addArrangedSubview(NSButton(title: L10n.t("native.info.copy"), target: self, action: #selector(copyInformation)))
        if local && entry.kind != .symlink {
            stack.addArrangedSubview(NSButton(title: L10n.t("dialogs.fileInfo.xattrs") + "…",
                                             target: self, action: #selector(editAttributes(_:))))
        }
        if entry.kind == .dir, let core {
            let status = NSTextField(wrappingLabelWithString: L10n.t("native.info.scanning"))
            status.widthAnchor.constraint(equalToConstant: 382).isActive = true
            status.maximumNumberOfLines = 2
            status.isSelectable = true
            stack.addArrangedSubview(status)
            inspection = Task { [weak status] in
                do {
                    let tool = try core.beginTool()
                    let report = try await tool.analyzeSpace(in: .init(deviceID: device, path: entry.path)) { [weak status] usage, _ in
                        Task { @MainActor [weak status] in
                            guard let status, status.tag == 0 else { return }
                            status.stringValue = Self.describe(usage)
                        }
                    }
                    status?.tag = 1
                    status?.stringValue = Self.describe(report.usage) + (report.skipped == 0 ? "" :
                        " · " + L10n.t("native.dupes.skipped", ["count": String(report.skipped)]))
                    status?.toolTip = report.examples.joined(separator: "\n")
                } catch {
                    status?.tag = 1
                    status?.stringValue = inspectionError(error)
                }
            }
        }
        window.setContentSize(stack.fittingSize)
        window.contentView = stack
        window.center()
        guard local, entry.kind == .file, let ext = entry.fileExtension?.lowercased() else { return }
        if let type = UTType(filenameExtension: ext), type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .audio) {
            inspection = Task { [weak window] in
                let values = await Self.media(URL(fileURLWithPath: entry.path), type)
                guard let window, !Task.isCancelled else { return }
                for (key, value) in values { row(key, value) }
                let top = window.frame.maxY
                window.setContentSize(stack.fittingSize)
                window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
            }
            return
        }
        guard ext == "apk" else { return }
        let language = L10n.language == .zhHans ? "zh-CN" : "en-US"
        inspection = Task { [weak self, weak window] in
            let package = await PackageMetadata.inspect(path: entry.path, locale: language)
            guard let self, let window, !Task.isCancelled else { return }
            self.package = package
            let section = NSTextField(labelWithString: L10n.t("dialogs.fileInfo.apk"))
            section.font = .preferredFont(forTextStyle: .headline)
            stack.addArrangedSubview(section)
            if let package {
                if let image = package.icon.flatMap({ NSImage(data: $0) }) { icon.image = image }
                row("apkAppName", package.label ?? entry.name)
                row("apkPackage", package.package)
                row("apkVersion", package.version)
                row("apkMinSdk", Self.androidVersion(package.minSDK))
                row("apkTargetSdk", Self.androidVersion(package.targetSDK))
            } else {
                let message = NSTextField(labelWithString: L10n.t("dialogs.fileInfo.apkParseFailed"))
                message.textColor = .secondaryLabelColor
                stack.addArrangedSubview(message)
            }
            stack.layoutSubtreeIfNeeded()
            let top = window.frame.maxY
            window.setContentSize(stack.fittingSize)
            window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
            self.packageLoaded = true
        }
    }

    private static func describe(_ usage: SpaceUsage) -> String {
        L10n.t("native.info.usage", ["size": Format.bytes(usage.bytes), "files": String(usage.files),
                                     "folders": String(usage.directories)])
    }

    @concurrent static func media(_ url: URL, _ type: UTType) async -> [(String, String)] {
        if type.conforms(to: .image) {
            guard let image = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let meta = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
                  let w = meta[kCGImagePropertyPixelWidth], let h = meta[kCGImagePropertyPixelHeight] else { return [] }
            return [("dimensions", "\(w) × \(h)")]
        }
        let asset = AVURLAsset(url: url)
        var rows = [(String, String)]()
        if let time = try? await asset.load(.duration), time.seconds.isFinite {
            rows.append(("duration", String(format: "%.2f s", time.seconds)))
        }
        if let tracks = try? await asset.load(.tracks) {
            for track in tracks {
                if track.mediaType == .video, let size = try? await track.load(.naturalSize),
                   let transform = try? await track.load(.preferredTransform) {
                    let dimensions = size.applying(transform)
                    rows.append(("dimensions", "\(Int(abs(dimensions.width))) × \(Int(abs(dimensions.height)))"))
                    if let fps = try? await track.load(.nominalFrameRate) {
                        rows.append(("frameRate", String(format: "%.2f fps", fps)))
                    }
                }
                if let rate = try? await track.load(.estimatedDataRate), rate > 0 {
                    rows.append((track.mediaType == .audio ? "audio" : "video", String(format: "%.0f kb/s", rate / 1000)))
                }
            }
        }
        return rows
    }

    private static func androidVersion(_ level: UInt32?) -> String {
        guard let level else { return "—" }
        let names = ["5.0", "5.1", "6.0", "7.0", "7.1", "8.0", "8.1", "9", "10", "11", "12", "12L", "13", "14", "15", "16"]
        let index = Int(level) - 21
        guard names.indices.contains(index) else {
            return L10n.t("dialogs.fileInfo.apkApiLevelOnly", ["level": String(level)])
        }
        return L10n.t("dialogs.fileInfo.apkApiLevel", ["name": names[index], "level": String(level)])
    }

    required init?(coder: NSCoder) { nil }
    func windowWillClose(_ notification: Notification) {
        thumbnailTask?.cancel()
        inspection?.cancel()
        onClose?()
    }
}
