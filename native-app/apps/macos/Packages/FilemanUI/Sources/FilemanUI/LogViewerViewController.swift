import AppKit
import CodeEditTextView
import FilemanCoreFFI
import FilemanHost
import Foundation
import QuartzCore

private final class LogBackgroundView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        FilemanTheme.current.surface.setFill()
        bounds.fill()
    }
}

@MainActor
final class LogViewerViewController: NSViewController, OverlayLifecycle {
    var onClose: (() -> Void)?
    var onReady: (() -> Void)?

    private let core: DemoCoreClient
    private let fileName: String
    private let targetBytes: Int
    private let autoBenchmark: Bool

    private let scrollView = NSScrollView()
    private var textView: TextView!
    private let toolbarGlass = NSGlassEffectView()
    private let toolbarContent = NSView()
    private let closeButton = NSButton(title: "", target: nil, action: nil)
    private let fileIconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let linesLabel = NSTextField(labelWithString: "")
    private let chunksLabel = NSTextField(labelWithString: "")
    private let loadLabel = NSTextField(labelWithString: "")
    private let fpsLabel = NSTextField(labelWithString: "")
    private let wrapButton = NSButton(title: "", target: nil, action: nil)
    private let testButton = NSButton(title: "", target: nil, action: nil)

    private let loadingGlass = NSGlassEffectView()
    private let loadingContent = NSView()
    private let loadingSpinner = NSProgressIndicator()
    private let loadingLabel = NSTextField(labelWithString: "")

    private var loadTask: Task<Void, Never>?
    private var plan: LogDocumentPlan?
    private var loadStart: CFTimeInterval = 0
    private var loadedChunks = 0
    private var totalChunks = 0
    private var loadedLines = 0
    private var loadedBytes = 0
    private var loadDurationMs = 0
    private var pendingChunkText = ""
    private var pendingChunkCount = 0

    private var displayLink: CADisplayLink?
    private var frameCount = 0
    private var lastFPSSample: CFTimeInterval = 0
    private var currentFPS: Double = 0
    private var displayRefreshHz: Double = 0
    private var isBenchmarking = false
    private var benchmarkFrames = 0
    private var benchmarkStartTime: CFTimeInterval = 0
    private var benchmarkMaxGap: CFTimeInterval = 0
    private var lastFrameTickTime: CFTimeInterval = 0
    private var pendingAutoBenchmark = false
    private var readyNotified = false

    init(core: DemoCoreClient, fileName: String, targetBytes: Int, autoBenchmark: Bool) {
        self.core = core
        self.fileName = fileName
        self.targetBytes = targetBytes
        self.autoBenchmark = autoBenchmark
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - View lifecycle

    override func loadView() {
        let root = LogBackgroundView()
        root.wantsLayer = true
        view = root

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = true
        scrollView.backgroundColor = FilemanTheme.current.surface
        NotificationCenter.default.addObserver(self, selector: #selector(refreshTheme),
                                               name: .filemanAppearanceDidChange, object: nil)
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 64, left: 0, bottom: 16, right: 0)

        textView = TextView(
            string: "",
            font: .monospacedSystemFont(ofSize: 11.5, weight: .regular),
            textColor: .labelColor,
            lineHeightMultiplier: 1.34,
            wrapLines: false,
            isEditable: true,
            isSelectable: true,
            letterSpacing: 1.0,
            useSystemCursor: true,
            delegate: nil
        )
        textView.allowsUndo = false
        textView.edgeInsets = HorizontalEdgeInsets(left: 16, right: 20)
        textView.setAccessibilityLabel(fileName)
        scrollView.documentView = textView
        root.addSubview(scrollView)
        scrollView.pinEdges(to: root)

        setupToolbar(in: root)
        setupLoadingCard(in: root)

        loadTask = Task { @MainActor [weak self] in
            await self?.loadDocument()
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        startDisplayLink()
        if pendingAutoBenchmark {
            pendingAutoBenchmark = false
            runScrollBenchmark(auto: true)
        }
    }

    func overlayDidAttachToWindow() {
        guard view.window != nil else { return }
        startDisplayLink()
        if pendingAutoBenchmark {
            pendingAutoBenchmark = false
            DispatchQueue.main.async { [weak self] in
                self?.runScrollBenchmark(auto: true)
            }
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        overlayWillClose()
    }

    func overlayWillClose() {
        loadTask?.cancel()
        displayLink?.invalidate()
        displayLink = nil
    }

    private func setupToolbar(in root: NSView) {
        toolbarGlass.translatesAutoresizingMaskIntoConstraints = false
        toolbarGlass.style = .regular
        toolbarGlass.cornerRadius = 12
        toolbarGlass.tintColor = nil
        root.addSubview(toolbarGlass)

        toolbarContent.frame = NSRect(x: 0, y: 0, width: 780, height: 44)
        toolbarContent.autoresizingMask = [.width, .height]
        toolbarGlass.contentView = toolbarContent

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.isBordered = false
        closeButton.image = Symbol.image("xmark", pointSize: 11, weight: .semibold)
        closeButton.imagePosition = .imageOnly
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closePressed)
        closeButton.toolTip = L10n.t("native.log.close")
        closeButton.setAccessibilityLabel(L10n.t("native.log.close"))

        fileIconView.translatesAutoresizingMaskIntoConstraints = false
        fileIconView.imageScaling = .scaleProportionallyDown
        fileIconView.image = Symbol.image("doc.text", pointSize: 14)
        fileIconView.setContentHuggingPriority(.required, for: .horizontal)

        Task { @MainActor [weak self, iconProvider = SystemIconProvider.shared] in
            guard let self else { return }
            let icon = await iconProvider.icon(forExtension: "log")
            self.fileIconView.image = icon
        }

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.stringValue = fileName
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.stringValue = L10n.t("native.log.renderedWith")
        subtitleLabel.font = .systemFont(ofSize: 10.5)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let titleStack = NSStackView(views: [titleLabel, subtitleLabel])
        titleStack.translatesAutoresizingMaskIntoConstraints = false
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 1
        titleStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for label in [linesLabel, chunksLabel, loadLabel, fpsLabel] {
            label.translatesAutoresizingMaskIntoConstraints = false
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentHuggingPriority(.required, for: .horizontal)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        let badges = NSStackView()
        badges.translatesAutoresizingMaskIntoConstraints = false
        badges.orientation = .horizontal
        badges.alignment = .centerY
        badges.spacing = 8
        let badgeViews: [NSView] = [linesLabel, Self.dotLabel(), chunksLabel, Self.dotLabel(), loadLabel, Self.dotLabel(), fpsLabel]
        for badge in badgeViews { badges.addArrangedSubview(badge) }

        wrapButton.translatesAutoresizingMaskIntoConstraints = false
        wrapButton.isBordered = false
        wrapButton.setButtonType(.toggle)
        wrapButton.image = Symbol.image("text.alignleft", pointSize: 12.5, weight: .regular)
        wrapButton.imagePosition = .imageOnly
        wrapButton.contentTintColor = .secondaryLabelColor
        wrapButton.target = self
        wrapButton.action = #selector(toggleWrap)
        wrapButton.toolTip = L10n.t("native.log.wrap")
        wrapButton.setAccessibilityLabel(L10n.t("native.log.wrap"))

        testButton.translatesAutoresizingMaskIntoConstraints = false
        testButton.isBordered = false
        testButton.image = Symbol.image("speedometer", pointSize: 12.5, weight: .regular)
        testButton.imagePosition = .imageOnly
        testButton.contentTintColor = .secondaryLabelColor
        testButton.target = self
        testButton.action = #selector(runScrollTestAction)
        testButton.toolTip = L10n.t("native.log.runScrollTest")
        testButton.setAccessibilityLabel(L10n.t("native.log.runScrollTest"))

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [closeButton, fileIconView, titleStack, spacer, badges, wrapButton, testButton])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 9
        stack.setCustomSpacing(10, after: closeButton)
        stack.setCustomSpacing(12, after: badges)
        toolbarContent.addSubview(stack)

        NSLayoutConstraint.activate([
            toolbarGlass.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            toolbarGlass.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            toolbarGlass.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            toolbarGlass.heightAnchor.constraint(equalToConstant: 44),

            stack.leadingAnchor.constraint(equalTo: toolbarContent.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: toolbarContent.trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: toolbarContent.centerYAnchor),

            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),
            fileIconView.widthAnchor.constraint(equalToConstant: 18),
            fileIconView.heightAnchor.constraint(equalToConstant: 18),
            titleStack.widthAnchor.constraint(lessThanOrEqualToConstant: 200),
            wrapButton.widthAnchor.constraint(equalToConstant: 24),
            wrapButton.heightAnchor.constraint(equalToConstant: 24),
            testButton.widthAnchor.constraint(equalToConstant: 24),
            testButton.heightAnchor.constraint(equalToConstant: 24)
        ])
        updateBadges()
    }

    private static func dotLabel() -> NSTextField {
        let label = NSTextField(labelWithString: "·")
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 11, weight: .bold)
        label.textColor = .tertiaryLabelColor
        label.setContentHuggingPriority(.required, for: .horizontal)
        return label
    }

    private func setupLoadingCard(in root: NSView) {
        loadingGlass.translatesAutoresizingMaskIntoConstraints = false
        loadingGlass.style = .regular
        loadingGlass.cornerRadius = 14
        root.addSubview(loadingGlass)

        loadingContent.frame = NSRect(x: 0, y: 0, width: 340, height: 48)
        loadingContent.autoresizingMask = [.width, .height]
        loadingGlass.contentView = loadingContent

        loadingSpinner.translatesAutoresizingMaskIntoConstraints = false
        loadingSpinner.style = .spinning
        loadingSpinner.controlSize = .small
        loadingSpinner.isDisplayedWhenStopped = false

        loadingLabel.translatesAutoresizingMaskIntoConstraints = false
        loadingLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        loadingLabel.textColor = .labelColor
        loadingLabel.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [loadingSpinner, loadingLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        loadingContent.addSubview(stack)

        NSLayoutConstraint.activate([
            loadingGlass.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            loadingGlass.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            loadingGlass.widthAnchor.constraint(equalToConstant: 340),
            loadingGlass.heightAnchor.constraint(equalToConstant: 48),
            stack.centerXAnchor.constraint(equalTo: loadingContent.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: loadingContent.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: loadingContent.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: loadingContent.trailingAnchor, constant: -14)
        ])
        loadingSpinner.startAnimation(nil)
        updateLoadingCard()
    }

    // MARK: - Loading

    private func loadDocument() async {
        loadStart = CACurrentMediaTime()
        let plan = await core.makeLogPlan(targetBytes: targetBytes, chunkBytes: 1024 * 1024)
        guard !Task.isCancelled else { return }
        self.plan = plan
        totalChunks = plan.chunkCount
        updateLoadingCard()
        updateBadges()

        // Feed the mock core's 1 MB chunks one by one; each chunk is generated off
        // the main thread and appended through CodeEditTextView's edit pipeline.
        for index in 0..<plan.chunkCount {
            if Task.isCancelled { return }
            let chunk = await core.logChunk(for: plan, index: index)
            if Task.isCancelled { return }
            pendingChunkText += chunk.text
            pendingChunkCount += 1
            loadedChunks = index + 1
            loadedBytes += chunk.byteCount
            loadedLines += chunk.lineCount
            // Coalesce a few mock chunks per edit while still streaming rows in;
            // this keeps UIKit-style layout passes off the critical path.
            if pendingChunkCount >= 5 || index == plan.chunkCount - 1 {
                append(pendingChunkText)
                pendingChunkText = ""
                pendingChunkCount = 0
            }
            updateLoadingCard()
            updateBadges()
            await Task.yield()
        }
        finishLoading()
    }

    private func append(_ text: String) {
        let range = NSRange(location: textView.documentRange.length, length: 0)
        textView.replaceCharacters(in: range, with: text, skipUpdateSelection: true)
    }

    private func updateLoadingCard() {
        let total = max(1, totalChunks)
        let fraction = min(1, Double(loadedChunks) / Double(total))
        loadingLabel.stringValue = L10n.t("native.log.loading", [
            "done": "\(loadedChunks)",
            "total": "\(totalChunks)",
            "percent": Format.percent(fraction)
        ])
    }

    private func finishLoading() {
        loadDurationMs = max(1, Int(((CACurrentMediaTime() - loadStart) * 1000).rounded()))
        textView.isEditable = false
        textView.updateFrameIfNeeded()
        scrollToTop()
        loadingSpinner.stopAnimation(nil)
        loadingGlass.isHidden = true
        updateBadges()
        startDisplayLink()
        if autoBenchmark {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.view.window == nil {
                    self.pendingAutoBenchmark = true
                } else {
                    self.runScrollBenchmark(auto: true)
                }
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.notifyReadyIfNeeded()
            }
        }
    }

    private func scrollToTop() {
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: -scrollView.contentInsets.top))
        scrollView.reflectScrolledClipView(clip)
    }

    // MARK: - Badges & actions

    private func updateBadges() {
        linesLabel.stringValue = L10n.t("native.log.linesHud", ["lines": Format.integer(loadedLines)])
        chunksLabel.stringValue = L10n.t("native.log.chunksHud", [
            "done": "\(loadedChunks)",
            "total": "\(totalChunks)"
        ])
        loadLabel.stringValue = loadDurationMs > 0
            ? L10n.t("native.log.loadHud", ["ms": Format.integer(loadDurationMs)])
            : "—"
        let fpsText = currentFPS > 0 ? "\(Int(currentFPS.rounded()))" : "—"
        fpsLabel.stringValue = L10n.t("native.log.fpsHud", ["fps": fpsText])
        fpsLabel.toolTip = L10n.t("native.log.runScrollTest")
    }

    @objc private func closePressed() {
        onClose?()
    }

    @objc private func refreshTheme() {
        let theme = FilemanTheme.current
        scrollView.backgroundColor = theme.surface
        wrapButton.contentTintColor = wrapButton.state == .on ? theme.accent : theme.secondary
        view.needsDisplay = true
    }

    @objc private func toggleWrap() {
        textView.wrapLines.toggle()
        textView.updateFrameIfNeeded()
        refreshTheme()
        wrapButton.setAccessibilityValue(wrapButton.state == .on ? L10n.t("common.on") : L10n.t("common.off"))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    @objc private func runScrollTestAction() {
        runScrollBenchmark(auto: false)
    }

    // MARK: - Frame monitoring / benchmark

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = view.displayLink(target: self, selector: #selector(displayLinkFired(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        lastFPSSample = CACurrentMediaTime()
        frameCount = 0
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        frameCount += 1
        let duration = link.duration
        if duration > 0 {
            let hz = 1.0 / duration
            if hz > displayRefreshHz { displayRefreshHz = hz }
        }
        if isBenchmarking {
            benchmarkFrames += 1
            if benchmarkStartTime > 0, lastFrameTickTime > 0 {
                let gap = now - lastFrameTickTime
                if gap > benchmarkMaxGap { benchmarkMaxGap = gap }
            }
            lastFrameTickTime = now
        }
        let elapsed = now - lastFPSSample
        if elapsed >= 0.5 {
            currentFPS = Double(frameCount) / elapsed
            frameCount = 0
            lastFPSSample = now
            updateBadges()
        }
    }

    private func runScrollBenchmark(auto: Bool) {
        guard !isBenchmarking, plan != nil, textView.frame.height > 0 else { return }
        if view.window == nil {
            if auto { pendingAutoBenchmark = true }
            return
        }
        if displayLink == nil { startDisplayLink() }

        isBenchmarking = true
        let clip = scrollView.contentView
        let topY = -scrollView.contentInsets.top
        let viewportHeight = max(1, clip.bounds.height)
        let maxScroll = max(0, textView.frame.height - viewportHeight + scrollView.contentInsets.top + scrollView.contentInsets.bottom)
        let distance = max(1, maxScroll * 0.35)
        scrollToTop()
        benchmarkFrames = 0
        benchmarkMaxGap = 0
        benchmarkStartTime = CACurrentMediaTime()
        lastFrameTickTime = benchmarkStartTime
        lastFPSSample = benchmarkStartTime
        frameCount = 0

        let steps = 96
        Task { @MainActor [weak self] in
            guard let self else { return }
            for step in 0...steps {
                if Task.isCancelled { break }
                let t = Double(step) / Double(steps)
                let eased = t * t * (3 - 2 * t)
                let y = min(topY + maxScroll, topY + distance * eased)
                clip.scroll(to: NSPoint(x: 0, y: y))
                self.scrollView.reflectScrolledClipView(clip)
                try? await Task.sleep(for: .milliseconds(16))
            }
            let elapsed = max(0.001, CACurrentMediaTime() - self.benchmarkStartTime)
            let averageFPS = Double(self.benchmarkFrames) / elapsed
            let summary = String(
                format: "avg_fps=%.1f frames=%d elapsed_ms=%.0f max_frame_gap_ms=%.1f display_hz=%.0f",
                averageFPS,
                self.benchmarkFrames,
                elapsed * 1000,
                self.benchmarkMaxGap * 1000,
                self.displayRefreshHz
            )
            self.currentFPS = averageFPS
            self.isBenchmarking = false
            self.benchmarkStartTime = 0
            self.lastFPSSample = CACurrentMediaTime()
            self.frameCount = 0
            clip.scroll(to: NSPoint(x: 0, y: topY + min(distance * 0.08, 360)))
            self.scrollView.reflectScrolledClipView(clip)
            self.updateBadges()
            let metricsLine = "FILEMAN_LOG_METRICS bytes=\(self.loadedBytes) lines=\(self.loadedLines) chunks=\(self.loadedChunks) load_ms=\(self.loadDurationMs) " + summary
            print(metricsLine)
            fflush(stdout)
            LaunchConfiguration.current.writeMetrics(metricsLine)
            self.notifyReadyIfNeeded()
        }
    }

    private func notifyReadyIfNeeded() {
        guard !readyNotified else { return }
        readyNotified = true
        onReady?()
    }
}
