import AppKit
import FilemanCoreFFI
import FilemanHost
import Foundation
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

// Keep a solid enough backing for readable controls even over bright moving frames.
// In system mode the native glass and its inherited appearance take over.
@MainActor
final class PlayerGlass: NSGlassEffectView {
    private let systemRadius: CGFloat
    private let panel = NSView()

    init(radius: CGFloat) {
        systemRadius = radius
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        style = .regular
        panel.wantsLayer = true
        panel.autoresizingMask = [.width, .height]
        contentView = panel
        applyTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(applyTheme),
                                               name: .filemanAppearanceDidChange, object: nil)
    }

    required init?(coder: NSCoder) { nil }

    func host(_ child: NSView) {
        panel.frame = child.frame
        child.autoresizingMask = [.width, .height]
        panel.addSubview(child)
    }

    @objc private func applyTheme() {
        let theme = FilemanTheme.current
        appearance = theme.mode.nsAppearance
        cornerRadius = theme.themed ? min(systemRadius, theme.radius * 2) : systemRadius
        panel.layer?.cornerRadius = cornerRadius
        panel.layer?.cornerCurve = .continuous
        panel.layer?.backgroundColor = theme.themed ? theme.chrome.withAlphaComponent(0.96).cgColor : nil
        panel.layer?.borderWidth = theme.themed ? 1 : 0
        panel.layer?.borderColor = theme.end.withAlphaComponent(theme.illustrated ? 0.65 : 0.3).cgColor
    }
}

extension FilemanTheme {
    var videoMatte: NSColor { themed ? chrome : .black }
}

// MARK: - CAMetalLayer host

final class MPVKitMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if Int(newValue.width) > 1, Int(newValue.height) > 1 {
                super.drawableSize = newValue
            }
        }
    }
}

@MainActor
final class MPVCanvasView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        let layer = MPVKitMetalLayer()
        layer.framebufferOnly = true
        layer.backgroundColor = FilemanTheme.current.videoMatte.cgColor
        return layer
    }

    var metalLayer: MPVKitMetalLayer? {
        layer as? MPVKitMetalLayer
    }

    override func layout() {
        super.layout()
        updateDrawableMetrics()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableMetrics()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableMetrics()
    }

    func updateDrawableMetrics() {
        guard let metalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.frame = bounds
        let size = bounds.size
        if size.width > 1, size.height > 1 {
            metalLayer.drawableSize = CGSize(width: size.width * scale, height: size.height * scale)
        }
    }
}

// MARK: - Pointer / keyboard surface

private enum PlayerKeyCommand {
    case togglePlay
    case back
    case forward
}

@MainActor
private final class PlayerSurfaceView: NSView {
    var onPointerActivity: (() -> Void)?
    var onKeyCommand: ((PlayerKeyCommand) -> Void)?
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        onPointerActivity?()
    }

    override func mouseEntered(with event: NSEvent) {
        onPointerActivity?()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onPointerActivity?()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49:
            onKeyCommand?(.togglePlay)
        case 123:
            onKeyCommand?(.back)
        case 124:
            onKeyCommand?(.forward)
        default:
            super.keyDown(with: event)
        }
    }
}

@MainActor
protocol OverlayLifecycle: AnyObject {
    func overlayWillClose()
}

struct MediaPlaybackOptions: Sendable {
    var startPaused: Bool = false
    var startTime: Double?
    var muted: Bool = false
    var showControls: Bool = false
    var autoBenchmark: Bool = false
}

// MARK: - MediaPlayerViewController

@MainActor
final class MediaPlayerViewController: NSViewController, OverlayLifecycle {
    var onClose: (() -> Void)?
    var onReady: (() -> Void)?

    private let handle: PreviewFileHandle
    private let mediaTitle: String
    private let options: MediaPlaybackOptions

    private let surfaceView = PlayerSurfaceView()
    private let canvasView = MPVCanvasView()
    private let model = PlayerControlModel()
    private var engine: MPVEngine?

    private let controlsGlass = PlayerGlass(radius: 28)
    private let closeButton = NSButton()
    private let infoButton = NSButton()
    private let infoPopover = NSPopover()
    private let closeGlass = PlayerGlass(radius: 16)
    private let loadingGlass = PlayerGlass(radius: 14)
    private let loadingContent = NSView()
    private let loadingSpinner = NSProgressIndicator()
    private let loadingLabel = NSTextField(labelWithString: "")
    private let toastGlass = PlayerGlass(radius: 11)
    private let toastLabel = NSTextField(labelWithString: "")

    private var hideWorkItem: DispatchWorkItem?
    private var toastWorkItem: DispatchWorkItem?
    private var readyFallbackWork: DispatchWorkItem?
    private var loadingFallbackWork: DispatchWorkItem?
    private var didStart = false
    private var didStartedOnWindow = false
    private var didShutdown = false
    private var readyFired = false
    private(set) var hasVideoOutput = false
    private var pipController: PictureInPictureController?

    init(handle: PreviewFileHandle, title: String, options: MediaPlaybackOptions) {
        self.handle = handle
        self.mediaTitle = title
        self.options = options
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        surfaceView.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        view = surfaceView

        canvasView.translatesAutoresizingMaskIntoConstraints = false
        surfaceView.addSubview(canvasView)
        canvasView.pinEdges(to: surfaceView)

        setupControls()
        setupCloseButton()
        setupLoadingCard()
        setupToast()
        applyTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(applyTheme),
                                               name: .filemanAppearanceDidChange, object: nil)
        configureCallbacks()
        setControlsAlpha(options.showControls || options.startPaused ? 1 : 0)

        surfaceView.onPointerActivity = { [weak self] in
            self?.pointerMoved()
        }
        surfaceView.onKeyCommand = { [weak self] command in
            self?.handleKeyCommand(command)
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        overlayDidAttachToWindow()
    }

    func overlayDidAttachToWindow() {
        guard let window = view.window, !didStartedOnWindow else { return }
        didStartedOnWindow = true
        window.acceptsMouseMovedEvents = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.view.window === window else { return }
            window.makeFirstResponder(self.surfaceView)
            self.startPlaybackIfNeeded()
            if self.options.showControls || self.options.startPaused {
                self.setControlsAlpha(1)
            }
            if self.options.startPaused {
                self.showControlsTemporarily()
            } else {
                self.scheduleHideIfNeeded(after: 2.5)
            }
        }
    }

    // MARK: - Overlay setup

    @objc private func applyTheme() {
        let theme = FilemanTheme.current
        closeButton.contentTintColor = theme.ink
        infoButton.contentTintColor = theme.ink
        loadingLabel.textColor = theme.ink
        toastLabel.textColor = theme.ink
        canvasView.metalLayer?.backgroundColor = theme.videoMatte.cgColor
        engine?.setBackgroundColor(theme.videoMatte)
    }

    private func setupControls() {
        surfaceView.addSubview(controlsGlass)

        let hosting = NSHostingView(rootView: PlayerControlsView(model: model))
        hosting.frame = NSRect(x: 0, y: 0, width: 660, height: 82)
        controlsGlass.host(hosting)

        NSLayoutConstraint.activate([
            controlsGlass.centerXAnchor.constraint(equalTo: surfaceView.centerXAnchor),
            controlsGlass.bottomAnchor.constraint(equalTo: surfaceView.bottomAnchor, constant: -20),
            controlsGlass.widthAnchor.constraint(equalToConstant: 660),
            controlsGlass.heightAnchor.constraint(equalToConstant: 82)
        ])
    }

    private func setupCloseButton() {
        surfaceView.addSubview(closeGlass)

        let button = closeButton
        button.title = ""
        button.target = self
        button.action = #selector(closePressed)
        button.isBordered = false
        button.image = Symbol.image("xmark", pointSize: 12, weight: .semibold)
        button.imagePosition = .imageOnly
        button.toolTip = L10n.t("native.media.close")
        button.setAccessibilityLabel(L10n.t("native.media.close"))
        button.frame = NSRect(x: 0, y: 0, width: 32, height: 32)
        let group = NSView(frame: NSRect(x: 0, y: 0, width: 66, height: 32))
        group.addSubview(button)
        infoButton.frame = NSRect(x: 34, y: 0, width: 32, height: 32)
        infoButton.identifier = .init("playerInfo")
        infoButton.title = ""
        infoButton.image = Symbol.image("info.circle", pointSize: 16, weight: .medium)
        infoButton.imagePosition = .imageOnly
        infoButton.isBordered = false
        infoButton.target = self
        infoButton.action = #selector(showMediaInfo)
        infoButton.toolTip = L10n.t("native.info.media")
        infoButton.setAccessibilityLabel(L10n.t("native.info.media"))
        group.addSubview(infoButton)
        closeGlass.host(group)

        NSLayoutConstraint.activate([
            closeGlass.leadingAnchor.constraint(equalTo: surfaceView.leadingAnchor, constant: 14),
            closeGlass.topAnchor.constraint(equalTo: surfaceView.topAnchor, constant: 14),
            closeGlass.widthAnchor.constraint(equalToConstant: 66),
            closeGlass.heightAnchor.constraint(equalToConstant: 32)
        ])
    }

    private func setupLoadingCard() {
        surfaceView.addSubview(loadingGlass)

        loadingContent.frame = NSRect(x: 0, y: 0, width: 196, height: 44)
        loadingGlass.host(loadingContent)

        loadingSpinner.translatesAutoresizingMaskIntoConstraints = false
        loadingSpinner.style = .spinning
        loadingSpinner.controlSize = .small
        loadingSpinner.isDisplayedWhenStopped = false

        loadingLabel.translatesAutoresizingMaskIntoConstraints = false
        loadingLabel.stringValue = L10n.t("preview.video.loading")
        loadingLabel.font = .systemFont(ofSize: 12, weight: .medium)

        let stack = NSStackView(views: [loadingSpinner, loadingLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 9
        loadingContent.addSubview(stack)
        NSLayoutConstraint.activate([
            loadingGlass.centerXAnchor.constraint(equalTo: surfaceView.centerXAnchor),
            loadingGlass.centerYAnchor.constraint(equalTo: surfaceView.centerYAnchor),
            loadingGlass.widthAnchor.constraint(equalToConstant: 196),
            loadingGlass.heightAnchor.constraint(equalToConstant: 44),
            stack.centerXAnchor.constraint(equalTo: loadingContent.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: loadingContent.centerYAnchor)
        ])
        loadingSpinner.startAnimation(nil)
    }

    private func setupToast() {
        toastGlass.isHidden = true
        surfaceView.addSubview(toastGlass)

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 168, height: 28))
        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        toastLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        content.addSubview(toastLabel)
        NSLayoutConstraint.activate([
            toastLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            toastLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])
        toastGlass.host(content)
        NSLayoutConstraint.activate([
            toastGlass.centerXAnchor.constraint(equalTo: surfaceView.centerXAnchor),
            toastGlass.bottomAnchor.constraint(equalTo: controlsGlass.topAnchor, constant: -10),
            toastGlass.widthAnchor.constraint(equalToConstant: 168),
            toastGlass.heightAnchor.constraint(equalToConstant: 28)
        ])
    }

    private func configureCallbacks() {
        model.onPlayPause = { [weak self] in
            guard let self else { return }
            let next = !self.model.isPaused
            self.model.isPaused = next
            self.engine?.setPaused(next)
            if next {
                self.showControlsTemporarily()
            } else {
                self.scheduleHideIfNeeded(after: 2.5)
            }
        }
        model.onSkip = { [weak self] delta in
            self?.engine?.seek(relative: delta)
        }
        model.onStepFrame = { [weak self] backward in
            guard let self else { return }
            self.model.isPaused = true
            self.engine?.stepFrame(backward: backward)
            self.showControlsTemporarily()
        }
        model.onSeek = { [weak self] seconds in
            guard let self else { return }
            self.model.currentTime = seconds
            self.engine?.seek(to: seconds)
        }
        model.onSetVolume = { [weak self] value in
            guard let self else { return }
            self.model.volume = value
            if self.model.isMuted && value > 0.5 {
                self.model.isMuted = false
                self.engine?.setMuted(false)
            }
            self.engine?.setVolume(value)
        }
        model.onToggleMute = { [weak self] in
            guard let self else { return }
            self.model.isMuted.toggle()
            self.engine?.setMuted(self.model.isMuted)
        }
        model.onSetSpeed = { [weak self] speed in
            guard let self else { return }
            self.model.speed = speed
            self.engine?.setSpeed(speed)
        }
        model.onSelectAudio = { [weak self] id in
            guard let self else { return }
            self.model.audioTrackID = id
            self.engine?.setAudioTrack(id)
        }
        model.onSelectSubtitle = { [weak self] id in
            guard let self else { return }
            self.model.subtitleTrackID = id
            self.engine?.setSubtitleTrack(id)
        }
        model.onToggleLoop = { [weak self] in
            guard let self else { return }
            self.model.isLooping.toggle()
            self.engine?.setLoop(self.model.isLooping)
        }
        model.onTogglePiP = { [weak self] in
            self?.togglePiP()
        }
        model.onToggleFullscreen = { [weak self] in
            self?.view.window?.toggleFullScreen(nil)
        }
        model.onScreenshot = { [weak self] in
            self?.captureScreenshot()
        }
    }

    // MARK: - Playback

    private func startPlaybackIfNeeded() {
        guard !didStart, !didShutdown, view.window != nil else { return }
        canvasView.updateDrawableMetrics()
        guard let metalLayer = canvasView.metalLayer else { return }
        didStart = true

        if options.muted {
            model.isMuted = true
        }

        let snapshotHandler: @Sendable (MPVSnapshot) -> Void = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                self?.apply(snapshot)
            }
        }

        do {
            let engine = try MPVEngine(
                layer: metalLayer,
                startPaused: options.startPaused,
                onSnapshot: snapshotHandler
            )
            self.engine = engine
            engine.setBackgroundColor(FilemanTheme.current.videoMatte)
            engine.setVolume(model.volume)
            engine.setMuted(options.muted)
            if options.startPaused {
                engine.setPaused(true)
            }
            engine.load(
                url: handle.localPath,
                startTime: options.startTime,
                paused: options.startPaused
            )
            if options.showControls || options.startPaused {
                showControlsTemporarily()
            }
            scheduleLoadingFallbacks()
        } catch {
            loadingLabel.stringValue = L10n.t("preview.video.playbackFailed")
            loadingSpinner.stopAnimation(nil)
            loadingSpinner.isHidden = true
            print("[Fileman] MPVEngine init failed: \(error)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.fireReadyIfNeeded()
            }
        }
    }

    private func scheduleLoadingFallbacks() {
        let loadingFallback = DispatchWorkItem { [weak self] in
            self?.loadingGlass.isHidden = true
        }
        loadingFallbackWork = loadingFallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: loadingFallback)

        let readyFallback = DispatchWorkItem { [weak self] in
            self?.fireReadyIfNeeded()
        }
        readyFallbackWork = readyFallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: readyFallback)
    }

    private func apply(_ snapshot: MPVSnapshot) {
        guard !didShutdown else { return }
        hasVideoOutput = snapshot.voConfigured && snapshot.videoWidth > 0 && snapshot.videoHeight > 0
        model.isPaused = snapshot.isPaused
        model.isBuffering = snapshot.isBuffering
        if snapshot.duration > 0 {
            model.duration = snapshot.duration
        }
        if snapshot.isLoaded {
            model.currentTime = snapshot.isPaused ? snapshot.timePos : max(snapshot.timePos, model.currentTime - 0.4)
        }
        if snapshot.isLoaded, !snapshot.tracks.isEmpty {
            model.tracks = snapshot.tracks
            model.audioTrackID = snapshot.selectedAudioID
            model.subtitleTrackID = snapshot.selectedSubtitleID
        } else if snapshot.isLoaded {
            model.tracks = snapshot.tracks
        }
        if snapshot.isLoaded && (snapshot.voConfigured || snapshot.videoWidth > 0) {
            loadingGlass.isHidden = true
            loadingFallbackWork?.cancel()
        }

        if snapshot.isPaused {
            setControlsAlpha(1)
            hideWorkItem?.cancel()
        } else if controlsGlass.alphaValue > 0.5 {
            if hideWorkItem == nil { scheduleHideIfNeeded(after: 2.5) }
        }

        if !readyFired {
            let atTarget: Bool
            if let target = options.startTime {
                atTarget = snapshot.isLoaded && snapshot.voConfigured && abs(snapshot.timePos - target) < 0.7
            } else {
                atTarget = snapshot.isLoaded
                    && snapshot.voConfigured
                    && (snapshot.timePos > 0.08 || snapshot.isPaused)
            }
            if atTarget {
                fireReadyIfNeeded()
            }
        }
    }

    private func fireReadyIfNeeded() {
        guard !readyFired else { return }
        readyFired = true
        readyFallbackWork?.cancel()
        onReady?()
    }

    // MARK: - Controls visibility

    private func setControlsAlpha(_ alpha: CGFloat) {
        controlsGlass.alphaValue = alpha
        closeGlass.alphaValue = alpha
    }

    private func showControlsTemporarily() {
        hideWorkItem?.cancel()
        if controlsGlass.alphaValue < 0.99 {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || view.window == nil {
                setControlsAlpha(1)
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.2
                    controlsGlass.animator().alphaValue = 1
                    closeGlass.animator().alphaValue = 1
                }
            }
        }
        scheduleHideIfNeeded(after: 2.5)
    }

    private func scheduleHideIfNeeded(after delay: TimeInterval) {
        hideWorkItem?.cancel()
        guard !model.isPaused else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.hideControlsIfAllowed()
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func hideControlsIfAllowed() {
        guard !didShutdown, !model.isPaused else {
            hideWorkItem = nil
            return
        }
        if infoPopover.isShown || isPointerInsideControls() {
            scheduleHideIfNeeded(after: 1.0)
            return
        }
        hideWorkItem = nil
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || view.window == nil {
            setControlsAlpha(0)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                controlsGlass.animator().alphaValue = 0
                closeGlass.animator().alphaValue = 0
            }
        }
    }

    private func isPointerInsideControls() -> Bool {
        guard let window = view.window else { return false }
        let location = surfaceView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if controlsGlass.frame.contains(location) { return true }
        if closeGlass.frame.contains(location) { return true }
        return false
    }

    private func pointerMoved() {
        showControlsTemporarily()
    }

    private func handleKeyCommand(_ command: PlayerKeyCommand) {
        switch command {
        case .togglePlay:
            model.onPlayPause?()
        case .back:
            engine?.seek(relative: -5)
        case .forward:
            engine?.seek(relative: 5)
        }
    }

    // MARK: - Actions

    @objc private func showMediaInfo() {
        if infoPopover.isShown { infoPopover.close(); return }
        infoPopover.behavior = .transient
        infoPopover.contentViewController = NSHostingController(rootView: PlayerInfo(url: handle.localPath, title: mediaTitle))
        infoPopover.show(relativeTo: infoButton.bounds, of: infoButton, preferredEdge: .minY)
    }

    @objc private func closePressed() {
        shutdown()
        onClose?()
    }

    override func cancelOperation(_ sender: Any?) {
        shutdown()
        onClose?()
    }

    private func captureScreenshot() {
        guard let window = view.window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "Fileman Frame \(formatter.string(from: Date())).png"
        panel.title = L10n.t("native.media.screenshot")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.engine?.screenshot(to: url)
                self.showToast(L10n.t("native.media.screenshotSaved"))
            }
        }
    }

    private func showToast(_ text: String) {
        toastWorkItem?.cancel()
        toastLabel.stringValue = text
        toastGlass.isHidden = false
        toastGlass.alphaValue = 1
        let work = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                self?.toastGlass.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.toastGlass.isHidden = true
                }
            }
        }
        toastWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    private func togglePiP() {
        guard let window = view.window, !didShutdown else { return }
        if let pipController {
            self.pipController = nil
            let time = pipController.closeAndReturnTime()
            pipController.shutdown()
            model.isPiPActive = false
            engine?.setMuted(model.isMuted)
            engine?.seek(to: time)
            engine?.setPaused(false)
            model.isPaused = false
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(surfaceView)
            showControlsTemporarily()
            return
        }
        let startTime = model.currentTime
        let wasPaused = model.isPaused
        let controller = PictureInPictureController(
            handle: handle,
            startTime: startTime,
            muted: model.isMuted,
            onClose: { [weak self] in
                self?.closePiPWindow()
            }
        )
        pipController = controller
        engine?.setPaused(true)
        engine?.setMuted(true)
        model.isPaused = true
        model.isPiPActive = true
        controller.show()
        _ = wasPaused
    }

    private func closePiPWindow() {
        guard let pipController else { return }
        let time = pipController.closeAndReturnTime()
        pipController.shutdown()
        self.pipController = nil
        model.isPiPActive = false
        engine?.setMuted(model.isMuted)
        engine?.seek(to: time)
        engine?.setPaused(false)
        model.isPaused = false
        view.window?.makeKeyAndOrderFront(nil)
        if let window = view.window {
            window.makeFirstResponder(surfaceView)
        }
        showControlsTemporarily()
    }

    func overlayWillClose() {
        shutdown()
    }

    func shutdown() {
        guard !didShutdown else { return }
        didShutdown = true
        infoPopover.close()
        hideWorkItem?.cancel()
        toastWorkItem?.cancel()
        readyFallbackWork?.cancel()
        loadingFallbackWork?.cancel()
        pipController?.shutdown()
        pipController = nil
        engine?.shutdown()
        engine = nil
        displayLinkStopIfNeeded()
    }

    private func displayLinkStopIfNeeded() {
        loadingSpinner.stopAnimation(nil)
    }
}
