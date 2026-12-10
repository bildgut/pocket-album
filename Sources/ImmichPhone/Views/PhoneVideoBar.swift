import AVKit
import SwiftUI
import UIKit

/// Steuerleiste für Videos im iOS-Viewer als Liquid-Glass-Kapsel:
/// Play/Pause, 10-Keyframe-Strip mit weißem Playhead & Scrub-Zeitblase,
/// Mute-Taste und weißem AirPlay/Audio-Route-Picker.
struct PhoneVideoBar: View {
    let playback: PhoneVideoPlayback
    /// Wird aufgerufen, sobald Play gestartet wird (z. B. zum verzögerten Ausblenden der Chrome-Leisten).
    var onPlayed: () -> Void = {}

    var body: some View {
        HStack(spacing: 0) {
            Button {
                let starting = !playback.isPlaying
                playback.togglePlay()
                if starting {
                    onPlayed()
                }
            } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: 48)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: playback.isPlaying ? Self.pauseLabel : Self.playLabel))

            PhoneVideoStrip(playback: playback)
                .padding(.vertical, 8)

            Button {
                playback.toggleMute()
            } label: {
                Image(systemName: playback.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: 48)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: playback.isMuted ? Self.unmuteLabel : Self.muteLabel))

            PhoneRoutePicker()
                .frame(width: 40, height: 48)
                .accessibilityLabel(Text(verbatim: Self.airPlayLabel))
        }
        .padding(.horizontal, 4)
        .disabled(playback.itemID == nil)
        .frame(height: 48)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("Video Bar")
    }

    /// `"0:42"` oder `"1:02:05"` ab einer Stunde.
    static func formattedTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let whole = Int(seconds.rounded(.down))
        let hours = whole / 3600
        let minutes = (whole % 3600) / 60
        let rest = whole % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }

    private static let playLabel = String(localized: "Play")
    private static let pauseLabel = String(localized: "Pause")
    private static let muteLabel = String(localized: "Mute")
    private static let unmuteLabel = String(localized: "Unmute")
    private static let airPlayLabel = String(localized: "AirPlay and Audio Output")
}

/// 10-Keyframe-Filmstreifen mit weißem Playhead und Scrub-Zeitblase während des Ziehens.
private struct PhoneVideoStrip: View {
    let playback: PhoneVideoPlayback

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            let shown = playback.scrubbing ?? playback.elapsed
            let progress = playback.duration > 0 ? min(1, max(0, shown / playback.duration)) : 0
            let playheadX = min(max(2, width * progress), max(2, width - 2))
            let bubbleX = min(max(24, playheadX), max(24, width - 24))

            ZStack {
                HStack(spacing: 0) {
                    if playback.frames.isEmpty {
                        Rectangle().fill(.white.opacity(0.18))
                    } else {
                        let frames = playback.frames
                        ForEach(Array(frames.enumerated()), id: \.offset) { _, frame in
                            Image(decorative: frame, scale: 1)
                                .resizable()
                                .scaledToFill()
                                .frame(width: width / CGFloat(frames.count), height: height)
                                .clipped()
                        }
                    }
                }
                .frame(width: width, height: height)
                .clipShape(.rect(cornerRadius: 6))
                .position(x: width / 2, y: height / 2)

                Capsule()
                    .fill(.white)
                    .frame(width: 4, height: height + 8)
                    .shadow(color: .black.opacity(0.45), radius: 2)
                    .position(x: playheadX, y: height / 2)

                if let scrubbing = playback.scrubbing {
                    Text(verbatim: PhoneVideoBar.formattedTime(scrubbing))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .glassEffect(.regular, in: .capsule)
                        .fixedSize()
                        .position(x: bubbleX, y: height / 2 - 34)
                }
            }
            .frame(width: width, height: height)
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if playback.scrubbing == nil {
                            playback.beginScrub()
                        }
                        let fraction = min(1, max(0, value.location.x / max(width, 1)))
                        playback.scrub(to: fraction * playback.duration)
                    }
                    .onEnded { _ in
                        playback.endScrub()
                    }
            )
        }
        .padding(.horizontal, 6)
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: Self.positionLabel))
        .accessibilityValue(Text(verbatim: PhoneVideoBar.formattedTime(playback.scrubbing ?? playback.elapsed)))
        .accessibilityAdjustableAction { direction in
            let step = max(1, playback.duration / 20)
            let raw = playback.elapsed + (direction == .increment ? step : -step)
            let target = min(max(0, raw), max(0, playback.duration))
            playback.beginScrub()
            playback.scrub(to: target)
            playback.endScrub()
        }
    }

    private static let positionLabel = String(localized: "Playback Position")
}

/// System-AirPlay/Audio-Routenwahl mit explizit weißer Einfärbung über dem Video.
private struct PhoneRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = true
        picker.tintColor = .white
        picker.activeTintColor = .white
        return picker
    }

    func updateUIView(_ picker: AVRoutePickerView, context: Context) {
        if picker.tintColor != .white {
            picker.tintColor = .white
        }
        if picker.activeTintColor != .white {
            picker.activeTintColor = .white
        }
    }
}
