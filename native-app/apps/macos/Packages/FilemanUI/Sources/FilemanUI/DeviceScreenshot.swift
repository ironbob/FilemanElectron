import AppKit
import FilemanCoreFFI
import FilemanHost
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

extension WorkspaceViewController {
    func canCaptureScreen(_ id: String) -> Bool {
        !isClosed && !launchConfig.useMock && !hasOverlay && !showingTool && bootstrap.devices.contains {
            $0.id == id && $0.status == .connected && $0.capabilities.canCaptureScreenshot &&
                [.android, .ohos, .ios].contains($0.deviceType)
        }
    }

    func showDeviceScreen(_ id: String) {
        guard canCaptureScreen(id), let live = core as? LiveFilemanCore,
              let device = bootstrap.devices.first(where: { $0.id == id }),
              let parent = view.window, parent.attachedSheet == nil else { return }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.title = device.name + " · " + L10n.t("native.file.deviceScreenshot")
        let preview = DeviceScreenView(core: live, device: device, clipboard: clipboard,
                                       window: { [weak sheet] in sheet })
        sheet.contentViewController = NSHostingController(rootView: preview)
        sheet.setContentSize(NSSize(width: min(720, parent.frame.width * 0.8), height: min(660, parent.frame.height * 0.82)))
        parent.beginSheet(sheet)
    }
}

private struct ScreenCapture: Sendable {
    let bytes: Data
    let type: UTType
    let size: String
    let name: String

    @concurrent static func decode(_ data: Data) async throws -> ScreenCapture {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(src) == 1, CGImageSourceGetStatus(src) == .statusComplete,
              let format = CGImageSourceGetType(src), let type = UTType(format as String),
              [UTType.png, .jpeg, .tiff].contains(type),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 40_000_000 / height,
              CGImageSourceCreateImageAtIndex(src, 0, nil) != nil,
              CGImageSourceGetStatusAtIndex(src, 0) == .statusComplete
        else { throw CoreError.io("Invalid screenshot") }
        let stamp = Date.now.ISO8601Format().replacingOccurrences(of: ":", with: "-")
        return ScreenCapture(bytes: data, type: type, size: "\(width) × \(height)",
                             name: "Screenshot-\(stamp)." + (type.preferredFilenameExtension ?? "png"))
    }

    @concurrent func save(_ url: URL) async throws {
        try bytes.write(to: url, options: .atomic)
    }
}

private struct DeviceScreenView: View {
    let core: LiveFilemanCore
    let device: Device
    let clipboard: SystemPasteboardService
    let window: () -> NSWindow?
    @State private var shot: ScreenCapture?
    @State private var image: NSImage?
    @State private var generation = UUID()
    @State private var busy = true
    @State private var saving = false
    @State private var status = ""

    private func close() {
        if let sheet = window() { sheet.sheetParent?.endSheet(sheet) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                if let image {
                    Image(nsImage: image).resizable().scaledToFit().padding(12).opacity(busy ? 0.45 : 1)
                }
                if busy { ProgressView() }
                if !busy && image == nil {
                    Image(systemName: "iphone.slash").font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            Divider()
            if !status.isEmpty {
                Text(status).font(.callout).textSelection(.enabled).padding(.horizontal).padding(.top, 8)
            }
            HStack {
                Button(L10n.t("native.file.cancel")) { close() }.keyboardShortcut(.cancelAction).disabled(saving)
                Text(shot?.size ?? "").foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button(L10n.t("native.shot.retake")) { busy = true; generation = UUID() }
                    .disabled(busy || saving)
                Button(L10n.t("native.file.copy")) {
                    if let image { status = L10n.t(clipboard.copyImage(image) ? "native.structured.copied" : "native.shot.copyError") }
                }.keyboardShortcut("c").disabled(image == nil || busy || saving)
                Button(L10n.t("native.shot.save")) { save() }
                    .keyboardShortcut("s").disabled(shot == nil || busy || saving)
            }.padding(12)
        }
        .frame(minWidth: 460, minHeight: 330)
        .task(id: generation) {
            busy = true
            status = ""
            shot = nil
            image = nil
            defer { if !Task.isCancelled { busy = false } }
            do {
                let bytes = try await core.captureScreen(device.id)
                try Task.checkCancellation()
                let snapshot = try await ScreenCapture.decode(bytes)
                guard !Task.isCancelled else { return }
                guard let decoded = NSImage(data: bytes) else { throw CoreError.io("Invalid screenshot") }
                shot = snapshot
                image = decoded
            } catch {
                if !Task.isCancelled {
                    status = L10n.t(device.deviceType == .ios ? "native.shot.ios" : "native.shot.failed")
                }
            }
        }
    }

    private func save() {
        guard let sheet = window(), let shot else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [shot.type]
        panel.nameFieldStringValue = shot.name
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        saving = true
        panel.beginSheetModal(for: sheet) { response in
            guard response == .OK, let url = panel.url else { saving = false; return }
            Task {
                defer { saving = false }
                do {
                    try await shot.save(url)
                    close()
                } catch { status = error.localizedDescription }
            }
        }
    }
}
