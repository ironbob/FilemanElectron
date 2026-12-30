import AppKit
import Foundation
import Libmpv
import QuartzCore

struct MPVTrack: Sendable, Hashable, Identifiable {
    let id: Int
    let type: String
    let title: String?
    let lang: String?
    let selected: Bool
    let external: Bool
}

struct MPVSnapshot: Sendable {
    var isLoaded = false
    var voConfigured = false
    var isPaused = true
    var isBuffering = false
    var timePos = 0.0
    var duration = 0.0
    var speed = 1.0
    var volume = 70.0
    var isMuted = false
    var isLooping = false
    var tracks: [MPVTrack] = []
    var videoWidth = 0
    var videoHeight = 0

    var audioTracks: [MPVTrack] {
        tracks.filter { $0.type == "audio" }
    }

    var subtitleTracks: [MPVTrack] {
        tracks.filter { $0.type == "sub" }
    }

    var selectedAudioID: Int? {
        audioTracks.first(where: \.selected)?.id
    }

    var selectedSubtitleID: Int? {
        subtitleTracks.first(where: \.selected)?.id
    }
}

enum MPVEngineError: Error, Sendable {
    case createFailed
    case scriptOptionFailed(String, Int32)
    case initializeFailed(Int32)
}

/// Thread-isolated libmpv wrapper. The handle is created on the main thread
/// (required by macOS mpv builds) and then solely touched on `queue`; snapshots
/// are delivered as immutable values and never block the main thread.
final class MPVEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.fileman.mpv.engine", qos: .userInitiated)
    private let layer: CAMetalLayer
    private var mpv: OpaquePointer?
    private var timer: DispatchSourceTimer?
    private let onSnapshot: @Sendable (MPVSnapshot) -> Void
    private let debugLogs = ProcessInfo.processInfo.environment["FILEMAN_MPV_DEBUG"] == "1"
    private var loggedTrackSummary = false

    init(
        layer: CAMetalLayer,
        startPaused: Bool,
        onSnapshot: @escaping @Sendable (MPVSnapshot) -> Void
    ) throws {
        self.onSnapshot = onSnapshot
        self.layer = layer

        guard let handle = mpv_create() else {
            throw MPVEngineError.createFailed
        }
        // load-scripts only controls external scripts. MPVKit also starts built-in
        // LuaJIT scripts during initialization, which can terminate a hardened app.
        // Fileman supplies its own controls and does not need any of these scripts.
        for name in ["load-scripts", "osc", "ytdl", "load-stats-overlay", "load-console",
                     "load-auto-profiles", "load-select", "load-positioning", "load-commands", "load-context-menu"] {
            let result = mpv_set_option_string(handle, name, "no")
            guard result >= 0 else {
                mpv_destroy(handle)
                throw MPVEngineError.scriptOptionFailed(name, result)
            }
        }
        self.mpv = handle

        var layerRef = Int64(Int(bitPattern: Unmanaged.passUnretained(self.layer).toOpaque()))
        let widResult = mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &layerRef)
        Self.logOptionError("wid", widResult, debug: debugLogs)

        let options: [(String, String)] = [
            ("terminal", "no"),
            ("input-default-bindings", "no"),
            ("input-vo-keyboard", "no"),
            ("vo", "gpu-next"),
            ("gpu-api", "vulkan"),
            ("gpu-context", "moltenvk"),
            ("hwdec", "auto-safe"),
            ("keep-open", "yes"),
            ("audio-display", "no"),
            ("alang", "eng,und"),
            ("slang", "zho,chi,eng,und"),
            ("sub-auto", "no"),
            ("sub-pos", "82"),
            ("sub-font-size", "32"),
            ("volume", "65"),
            ("pause", startPaused ? "yes" : "no")
        ]
        for (name, value) in options {
            let result = mpv_set_option_string(handle, name, value)
            Self.logOptionError(name, result, debug: debugLogs)
        }

        let logLevel: String = debugLogs ? "info" : "no"
        _ = mpv_request_log_messages(handle, logLevel)

        let initResult = mpv_initialize(handle)
        guard initResult >= 0 else {
            mpv_terminate_destroy(handle)
            self.mpv = nil
            throw MPVEngineError.initializeFailed(initResult)
        }

        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .milliseconds(80), repeating: .milliseconds(100))
        source.setEventHandler { [weak self] in
            self?.poll()
        }
        source.resume()
        timer = source
    }

    // MARK: - Commands

    // mpv paints the unused part of the drawable itself, over the layer background.
    @MainActor
    func setBackgroundColor(_ color: NSColor) {
        guard let rgb = color.usingColorSpace(.sRGB) else { return }
        let value = String(format: "#%02X%02X%02X", Int((rgb.redComponent * 255).rounded()),
                           Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
        queue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            let result = mpv_set_property_string(mpv, "background-color", value)
            Self.logOptionError("background-color", result, debug: self.debugLogs)
        }
    }

    func load(url: URL, startTime: Double?, paused: Bool) {
        queue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            var args = ["loadfile", url.path, "replace", "-1"]
            var fileOptions: [String] = []
            if let startTime, startTime > 0 {
                fileOptions.append(String(format: "start=%.3f", startTime))
            }
            if paused {
                fileOptions.append("pause=yes")
            }
            if !fileOptions.isEmpty {
                args.append(fileOptions.joined(separator: ","))
            }
            let result = Self.command(mpv, args)
            if result < 0 {
                self.log("loadfile failed: \(result)")
            }
            if paused {
                var flag: Int32 = 1
                _ = mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &flag)
            }
        }
    }

    func setPaused(_ paused: Bool) {
        queue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            var flag: Int32 = paused ? 1 : 0
            _ = mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &flag)
        }
    }

    func setSpeed(_ speed: Double) {
        queue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            var value = speed
            _ = mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &value)
        }
    }

    func setVolume(_ volume: Double) {
        queue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            var value = volume
            _ = mpv_set_property(mpv, "volume", MPV_FORMAT_DOUBLE, &value)
        }
    }

    func setMuted(_ muted: Bool) {
        queue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            var flag: Int32 = muted ? 1 : 0
            _ = mpv_set_property(mpv, "mute", MPV_FORMAT_FLAG, &flag)
        }
    }

    func setLoop(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            let result = mpv_set_property_string(mpv, "loop-file", enabled ? "inf" : "no")
            if result < 0 { self.log("loop-file failed: \(result)") }
        }
    }

    func setAudioTrack(_ id: Int?) {
        selectTrack(property: "aid", id: id)
    }

    func setSubtitleTrack(_ id: Int?) {
        selectTrack(property: "sid", id: id)
    }

    private func selectTrack(property: String, id: Int?) {
        queue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            let value = id.map(String.init) ?? "no"
            let result = mpv_set_property_string(mpv, property, value)
            if result < 0 { self.log("\(property)=\(value) failed: \(result)") }
        }
    }

    func seek(to seconds: Double) {
        queue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            let result = Self.command(mpv, ["seek", String(format: "%.3f", seconds), "absolute+exact"])
            if result < 0 { self.log("seek absolute failed: \(result)") }
        }
    }

    func seek(relative delta: Double) {
        queue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            _ = Self.command(mpv, ["seek", String(format: "%.3f", delta), "relative"])
        }
    }

    func stepFrame(backward: Bool) {
        queue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            var pauseFlag: Int32 = 1
            _ = mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &pauseFlag)
            _ = Self.command(mpv, [backward ? "frame-back-step" : "frame-step"])
        }
    }

    func screenshot(to url: URL) {
        queue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            let result = Self.command(mpv, ["screenshot-to-file", url.path, "video"])
            if result < 0 { self.log("screenshot failed: \(result)") }
        }
    }

    func shutdown() {
        // The controller releases its engine immediately. Keep the engine and
        // the unretained wid layer alive until mpv has stopped rendering.
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            if let handle = self.mpv {
                self.mpv = nil
                mpv_terminate_destroy(handle)
            }
        }
    }

    // MARK: - Polling & properties

    private func poll() {
        guard let mpv else { return }
        drainEvents(mpv)
        var snapshot = MPVSnapshot()
        let duration = Self.getDouble(mpv, "duration")
        let idle = Self.getFlag(mpv, "idle-active")
        snapshot.duration = max(0, duration)
        snapshot.isLoaded = !idle && duration > 0
        snapshot.voConfigured = Self.getFlag(mpv, "vo-configured")
        snapshot.isPaused = Self.getFlag(mpv, "pause")
        snapshot.isBuffering = Self.getFlag(mpv, "paused-for-cache")
        snapshot.timePos = max(0, Self.getDouble(mpv, "time-pos"))
        let speed = Self.getDouble(mpv, "speed")
        snapshot.speed = speed > 0 ? speed : 1.0
        let volume = Self.getDouble(mpv, "volume")
        snapshot.volume = volume > 0 ? volume : 65
        snapshot.isMuted = Self.getFlag(mpv, "mute")
        let loopValue = Self.getString(mpv, "loop-file") ?? "no"
        snapshot.isLooping = loopValue != "no" && !loopValue.isEmpty
        snapshot.videoWidth = Int(Self.getInt64(mpv, "width"))
        snapshot.videoHeight = Int(Self.getInt64(mpv, "height"))
        snapshot.tracks = Self.parseTracks(Self.getString(mpv, "track-list"))
        if debugLogs, !loggedTrackSummary, snapshot.isLoaded, !snapshot.tracks.isEmpty {
            loggedTrackSummary = true
            let summary = snapshot.tracks
                .map { "\($0.type)#\($0.id)[\($0.title ?? "-")/\($0.lang ?? "-")] sel=\($0.selected)" }
                .joined(separator: " | ")
            fputs("[mpv] tracks: \(summary)\n", stderr)
        }
        onSnapshot(snapshot)
    }

    private func drainEvents(_ mpv: OpaquePointer) {
        while let event = mpv_wait_event(mpv, 0) {
            let id = event.pointee.event_id
            if id == MPV_EVENT_NONE { break }
            if debugLogs, id == MPV_EVENT_LOG_MESSAGE, let data = event.pointee.data {
                let message = UnsafePointer<mpv_event_log_message>(OpaquePointer(data))?.pointee
                if let message, let text = message.text, let prefix = message.prefix {
                    let line = "\(String(cString: prefix)): \(String(cString: text))"
                    fputs("[mpv] \(line)", stderr)
                }
            }
        }
    }

    private static func getDouble(_ mpv: OpaquePointer, _ name: String) -> Double {
        var value = 0.0
        guard mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &value) >= 0 else { return 0 }
        return value
    }

    private static func getFlag(_ mpv: OpaquePointer, _ name: String) -> Bool {
        var value: Int32 = 0
        guard mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &value) >= 0 else { return false }
        return value != 0
    }

    private static func getInt64(_ mpv: OpaquePointer, _ name: String) -> Int64 {
        var value: Int64 = 0
        guard mpv_get_property(mpv, name, MPV_FORMAT_INT64, &value) >= 0 else { return 0 }
        return value
    }

    private static func getString(_ mpv: OpaquePointer, _ name: String) -> String? {
        guard let pointer = mpv_get_property_string(mpv, name) else { return nil }
        defer { mpv_free(pointer) }
        return String(cString: pointer)
    }

    private static func parseTracks(_ json: String?) -> [MPVTrack] {
        guard let json, let data = json.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return raw.compactMap { dict in
            guard let id = (dict["id"] as? NSNumber)?.intValue else { return nil }
            let type = dict["type"] as? String ?? ""
            let title = dict["title"] as? String
            let lang = dict["lang"] as? String
            let selected = (dict["selected"] as? Bool) ?? ((dict["selected"] as? NSNumber)?.boolValue ?? false)
            let external = (dict["external"] as? Bool) ?? ((dict["external"] as? NSNumber)?.boolValue ?? false)
            return MPVTrack(id: id, type: type, title: title, lang: lang, selected: selected, external: external)
        }
    }

    @discardableResult
    private static func command(_ mpv: OpaquePointer, _ args: [String]) -> Int32 {
        var cArgs: [UnsafePointer<CChar>?] = args.map { arg in
            guard let duplicated = strdup(arg) else { return nil }
            return UnsafePointer(duplicated)
        }
        cArgs.append(nil)
        defer {
            for pointer in cArgs {
                if let pointer {
                    free(UnsafeMutablePointer(mutating: pointer))
                }
            }
        }
        return mpv_command(mpv, &cArgs)
    }

    private static func logOptionError(_ name: String, _ result: Int32, debug: Bool) {
        if debug, result < 0 {
            fputs("[mpv] option \(name) failed: \(result)\n", stderr)
        }
    }

    private func log(_ message: String) {
        if debugLogs {
            fputs("[mpv] \(message)\n", stderr)
        }
    }
}
