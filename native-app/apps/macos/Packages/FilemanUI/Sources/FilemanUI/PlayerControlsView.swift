import AppKit
import FilemanCoreFFI
import Foundation
import SwiftUI

@MainActor
final class PlayerControlModel: ObservableObject {
    @Published var isPaused = true
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var speed: Double = 1.0
    @Published var volume: Double = 65
    @Published var isMuted = false
    @Published var isLooping = false
    @Published var isBuffering = false
    @Published var tracks: [MPVTrack] = []
    @Published var audioTrackID: Int?
    @Published var subtitleTrackID: Int?
    @Published var isPiPActive = false

    var onPlayPause: (() -> Void)?
    var onSkip: ((Double) -> Void)?
    var onStepFrame: ((Bool) -> Void)?
    var onSeek: ((Double) -> Void)?
    var onSetVolume: ((Double) -> Void)?
    var onToggleMute: (() -> Void)?
    var onSetSpeed: ((Double) -> Void)?
    var onSelectAudio: ((Int?) -> Void)?
    var onSelectSubtitle: ((Int?) -> Void)?
    var onToggleLoop: (() -> Void)?
    var onTogglePiP: (() -> Void)?
    var onToggleFullscreen: (() -> Void)?
    var onScreenshot: (() -> Void)?
}

struct PlayerControlsView: View {
    @ObservedObject private var appearance = AppearanceManager.shared
    @ObservedObject var model: PlayerControlModel
    @State private var dragTime: Double?

    private let speeds: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 9) {
                Text(Format.clock(dragTime ?? model.currentTime))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color(nsColor: appearance.theme.secondary))
                    .frame(width: 40, alignment: .trailing)

                ScrubberBar(
                    current: dragTime ?? model.currentTime,
                    duration: max(model.duration, 0.001),
                    isDragging: dragTime != nil,
                    onScrub: { value in dragTime = value },
                    onCommit: { value in
                        dragTime = nil
                        model.onSeek?(value)
                    }
                )

                Text(Format.clock(model.duration))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color(nsColor: appearance.theme.secondary))
                    .frame(width: 40, alignment: .leading)
            }

            HStack(spacing: 6) {
                Button {
                    model.onPlayPause?()
                } label: {
                    Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color(nsColor: appearance.theme.themed ? .white : .alternateSelectedControlTextColor))
                        .frame(width: 30, height: 30)
                        .background {
                            let theme = appearance.theme
                            RoundedRectangle(cornerRadius: theme.themed ? theme.radius : 15, style: .continuous)
                                .fill(Color(nsColor: theme.selection))
                        }
                }
                .buttonStyle(.plain)
                .help(L10n.t(model.isPaused ? "preview.video.playTip" : "preview.video.pauseTip"))
                .accessibilityLabel(L10n.t(model.isPaused ? "preview.video.playTip" : "preview.video.pauseTip"))

                iconButton("gobackward.5", tipKey: "native.media.back5") { model.onSkip?(-5) }
                iconButton("goforward.5", tipKey: "native.media.forward5") { model.onSkip?(5) }
                iconButton("backward.frame", tipKey: "native.media.prevFrame") { model.onStepFrame?(true) }
                iconButton("forward.frame", tipKey: "native.media.nextFrame") { model.onStepFrame?(false) }

                Spacer(minLength: 2)

                Button {
                    model.onToggleMute?()
                } label: {
                    Image(systemName: model.isMuted || model.volume < 0.5 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(nsColor: appearance.theme.ink))
                        .frame(width: 22, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.t("preview.video.muteTip"))
                .accessibilityLabel(L10n.t("preview.video.muteTip"))

                Slider(
                    value: Binding(
                        get: { model.volume },
                        set: { value in model.onSetVolume?(value) }
                    ),
                    in: 0...100
                )
                .controlSize(.mini)
                .tint(Color(nsColor: appearance.theme.accent))
                .frame(width: 54)
                .accessibilityLabel(L10n.t("preview.video.volumeAria"))

                Menu {
                    ForEach(speeds, id: \.self) { speed in
                        Button {
                            model.onSetSpeed?(speed)
                        } label: {
                            if abs(speed - model.speed) < 0.01 {
                                Label(speedLabel(speed), systemImage: "checkmark")
                            } else {
                                Text(speedLabel(speed))
                            }
                        }
                    }
                } label: {
                    Text(speedLabel(model.speed))
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color(nsColor: appearance.theme.ink))
                        .frame(minWidth: 38, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L10n.t("preview.video.speedTip"))
                .accessibilityLabel(L10n.t("preview.video.speedTip"))

                Menu {
                    Button {
                        model.onSelectAudio?(nil)
                    } label: {
                        if model.audioTrackID == nil {
                            Label(L10n.t("native.media.off"), systemImage: "checkmark")
                        } else {
                            Text(L10n.t("native.media.off"))
                        }
                    }
                    ForEach(model.tracks.filter { $0.type == "audio" }) { track in
                        Button {
                            model.onSelectAudio?(track.id)
                        } label: {
                            if model.audioTrackID == track.id {
                                Label(trackTitle(track), systemImage: "checkmark")
                            } else {
                                Text(trackTitle(track))
                            }
                        }
                    }
                } label: {
                    menuIcon("waveform", active: model.audioTrackID != nil)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L10n.t("native.media.audioTrack"))
                .accessibilityLabel(L10n.t("native.media.audioTrack"))

                Menu {
                    Button {
                        model.onSelectSubtitle?(nil)
                    } label: {
                        if model.subtitleTrackID == nil {
                            Label(L10n.t("native.media.subtitleOff"), systemImage: "checkmark")
                        } else {
                            Text(L10n.t("native.media.subtitleOff"))
                        }
                    }
                    ForEach(model.tracks.filter { $0.type == "sub" }) { track in
                        Button {
                            model.onSelectSubtitle?(track.id)
                        } label: {
                            if model.subtitleTrackID == track.id {
                                Label(trackTitle(track), systemImage: "checkmark")
                            } else {
                                Text(trackTitle(track))
                            }
                        }
                    }
                } label: {
                    menuIcon("captions.bubble", active: model.subtitleTrackID != nil)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L10n.t("native.media.subtitleTrack"))
                .accessibilityLabel(L10n.t("native.media.subtitleTrack"))

                iconButton("repeat", tipKey: "native.media.loop", active: model.isLooping) {
                    model.onToggleLoop?()
                }
                iconButton(model.isPiPActive ? "pip.exit" : "pip.enter", tipKey: "preview.video.pipTip", active: model.isPiPActive) {
                    model.onTogglePiP?()
                }
                iconButton("arrow.up.left.and.arrow.down.right", tipKey: "preview.video.fullscreenTip") {
                    model.onToggleFullscreen?()
                }
                iconButton("camera", tipKey: "native.media.screenshot") {
                    model.onScreenshot?()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(width: 660, height: 82)
    }

    private func speedLabel(_ speed: Double) -> String {
        let value: String
        if abs(speed - speed.rounded()) < 0.001 {
            value = String(format: "%.1f", speed)
        } else if abs(speed * 100 - (speed * 100).rounded()) < 0.001 {
            value = String(format: "%.2f", speed)
        } else {
            value = String(format: "%.1f", speed)
        }
        return L10n.t("native.media.speedValue", ["rate": value])
    }

    private func trackTitle(_ track: MPVTrack) -> String {
        if let title = track.title, !title.isEmpty { return title }
        if let lang = track.lang, !lang.isEmpty { return "\(L10n.t("native.media.track", ["id": "\(track.id)"])) · \(lang)" }
        return L10n.t("native.media.track", ["id": "\(track.id)"])
    }

    @ViewBuilder
    private func iconButton(
        _ symbol: String,
        tipKey: String,
        active: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(active ? Color(nsColor: appearance.theme.accent) : Color(nsColor: appearance.theme.ink))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.t(tipKey))
        .accessibilityLabel(L10n.t(tipKey))
    }

    private func menuIcon(_ symbol: String, active: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(active ? Color(nsColor: appearance.theme.accent) : Color(nsColor: appearance.theme.ink))
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
    }
}

private struct ScrubberBar: View {
    @ObservedObject private var appearance = AppearanceManager.shared
    let current: Double
    let duration: Double
    let isDragging: Bool
    let onScrub: (Double) -> Void
    let onCommit: (Double) -> Void

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let fraction = min(1, max(0, current / max(duration, 0.001)))
            let knobX = min(max(width * fraction, 5), width - 5)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color(nsColor: appearance.theme.ink).opacity(0.18))
                    .frame(height: 4)
                Capsule()
                    .fill(LinearGradient(colors: [Color(nsColor: appearance.theme.accent),
                                                  Color(nsColor: appearance.theme.end)],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(4, width * fraction), height: 4)
                Circle()
                    .fill(Color(nsColor: appearance.theme.accent))
                    .frame(width: isDragging ? 13 : 10, height: isDragging ? 13 : 10)
                    .position(x: knobX, y: proxy.size.height / 2)
                    .shadow(color: Color(nsColor: .shadowColor), radius: 1.5, y: 0.5)

                if isDragging {
                    Text(Format.clock(current))
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color(nsColor: appearance.theme.ink))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color(nsColor: appearance.theme.surface),
                                    in: RoundedRectangle(cornerRadius: appearance.theme.radius, style: .continuous))
                        .position(x: min(max(knobX, 30), width - 30), y: -12)
                        .zIndex(2)
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let fraction = min(1, max(0, value.location.x / width))
                        onScrub(fraction * duration)
                    }
                    .onEnded { value in
                        let fraction = min(1, max(0, value.location.x / width))
                        onCommit(fraction * duration)
                    }
            )
            .accessibilityElement()
            .accessibilityLabel(L10n.t("preview.video.progressAria"))
            .accessibilityValue("\(Format.clock(current)) / \(Format.clock(duration))")
        }
        .frame(height: 22)
    }
}
