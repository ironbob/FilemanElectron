import AppKit
import FilemanCoreFFI
import FilemanHost
import Foundation

@MainActor
final class PictureInPictureController: NSWindowController, NSWindowDelegate {
    private let handle: PreviewFileHandle
    private let startTime: Double
    private let muted: Bool
    private var onClose: (() -> Void)?

    private var canvasView: MPVCanvasView!
    private var engine: MPVEngine?
    private let controlsGlass = PlayerGlass(radius: 14)
    private let playButton = NSButton(title: "", target: nil, action: nil)
    private let timeLabel = NSTextField(labelWithString: "00:00 / 00:00")

    private var currentTime: Double = 0
    private var duration: Double = 0
    private var isPaused = false
    private var isTearingDown = false

    init(handle: PreviewFileHandle, startTime: Double, muted: Bool, onClose: @escaping () -> Void) {
        self.handle = handle
        self.startTime = max(0, startTime)
        self.muted = muted
        self.onClose = onClose
        super.init(window: nil)
        buildWindow()
        applyTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(applyTheme),
                                               name: .filemanAppearanceDidChange, object: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildWindow() {
        let size = NSSize(width: 360, height: 203)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = L10n.t("native.media.pipActive")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .managed]
        panel.minSize = NSSize(width: 300, height: 170)
        panel.aspectRatio = NSSize(width: 16, height: 9)
        panel.delegate = self
        panel.isMovableByWindowBackground = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        self.window = panel

        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        panel.contentView = root

        canvasView = MPVCanvasView(frame: root.bounds)
        canvasView.autoresizingMask = [.width, .height]
        root.addSubview(canvasView)

        root.addSubview(controlsGlass)

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 140, height: 28))
        controlsGlass.host(content)

        playButton.translatesAutoresizingMaskIntoConstraints = false
        playButton.isBordered = false
        playButton.image = Symbol.image("pause.fill", pointSize: 11, weight: .semibold)
        playButton.imagePosition = .imageOnly
        playButton.target = self
        playButton.action = #selector(togglePlay)
        playButton.setAccessibilityLabel(L10n.t("preview.video.pauseTip"))

        timeLabel.translatesAutoresizingMaskIntoConstraints = false
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        timeLabel.alignment = .center
        timeLabel.stringValue = "00:00 / 00:00"

        content.addSubview(playButton)
        content.addSubview(timeLabel)
        NSLayoutConstraint.activate([
            playButton.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            playButton.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            playButton.widthAnchor.constraint(equalToConstant: 18),
            playButton.heightAnchor.constraint(equalToConstant: 20),
            timeLabel.leadingAnchor.constraint(equalTo: playButton.trailingAnchor, constant: 4),
            timeLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            timeLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])

        NSLayoutConstraint.activate([
            controlsGlass.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            controlsGlass.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
            controlsGlass.widthAnchor.constraint(equalToConstant: 140),
            controlsGlass.heightAnchor.constraint(equalToConstant: 28)
        ])
    }

    @objc private func applyTheme() {
        let theme = FilemanTheme.current
        window?.backgroundColor = theme.videoMatte
        canvasView.metalLayer?.backgroundColor = theme.videoMatte.cgColor
        engine?.setBackgroundColor(theme.videoMatte)
        playButton.contentTintColor = theme.accent
        timeLabel.textColor = theme.ink
    }

    func show() {
        guard let window else { return }
        positionWindow(window)
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self] in
            self?.startEngineIfNeeded()
        }
    }

    private func positionWindow(_ window: NSWindow) {
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width: CGFloat = 360
        let height: CGFloat = 203
        let x = min(screenFrame.maxX - width - 28, screenFrame.maxX - width - 20)
        let y = screenFrame.minY + 64
        window.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }

    private func startEngineIfNeeded() {
        guard engine == nil, let metalLayer = canvasView.metalLayer else { return }
        canvasView.updateDrawableMetrics()
        let handler: @Sendable (MPVSnapshot) -> Void = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                self?.apply(snapshot)
            }
        }
        do {
            let engine = try MPVEngine(layer: metalLayer, startPaused: false, onSnapshot: handler)
            self.engine = engine
            engine.setBackgroundColor(FilemanTheme.current.videoMatte)
            engine.setMuted(muted)
            engine.load(url: handle.localPath, startTime: startTime, paused: false)
        } catch {
            print("[Fileman] PiP MPVEngine init failed: \(error)")
        }
    }

    private func apply(_ snapshot: MPVSnapshot) {
        if snapshot.isLoaded {
            currentTime = snapshot.timePos
            duration = snapshot.duration
            isPaused = snapshot.isPaused
        }
        timeLabel.stringValue = "\(Format.clock(currentTime)) / \(Format.clock(max(duration, 0)))"
        playButton.image = Symbol.image(isPaused ? "play.fill" : "pause.fill", pointSize: 11, weight: .semibold)
        playButton.setAccessibilityLabel(L10n.t(isPaused ? "preview.video.playTip" : "preview.video.pauseTip"))
    }

    @objc private func togglePlay() {
        isPaused.toggle()
        engine?.setPaused(isPaused)
    }

    func closeAndReturnTime() -> Double {
        isTearingDown = true
        return max(0, currentTime)
    }

    func shutdown() {
        isTearingDown = true
        engine?.shutdown()
        engine = nil
        window?.delegate = nil
        window?.orderOut(nil)
        window?.close()
        window = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard !isTearingDown else { return }
        let closeHandler = onClose
        onClose = nil
        closeHandler?()
    }
}
