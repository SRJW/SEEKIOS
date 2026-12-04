import SwiftUI
import SwiftVLC
import UIKit

enum VideoFileSupport {
    static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "webm", "ts", "3gp", "flv", "wmv", "mpg", "mpeg", "ogv", "vob"
    ]

    static func isVideo(_ url: URL) -> Bool {
        videoExtensions.contains(url.pathExtension.lowercased())
    }

    static func isVideoExtension(_ ext: String) -> Bool {
        videoExtensions.contains(ext.lowercased())
    }
}

struct VideoPlaybackItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// Manages portrait lock for the main app while allowing full landscape rotation inside the video player.
@MainActor
final class OrientationManager {
    static let shared = OrientationManager()
    var supportedOrientations: UIInterfaceOrientationMask = .portrait

    func allowLandscape(_ allow: Bool) {
        supportedOrientations = allow ? .allButUpsideDown : .portrait
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        if !allow {
            let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: .portrait)
            scene.requestGeometryUpdate(prefs) { _ in }
        }
    }

    func toggleLandscape() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        let currentlyLandscape = scene.interfaceOrientation.isLandscape
        let target: UIInterfaceOrientationMask = currentlyLandscape ? .portrait : .landscapeRight
        let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: target)
        scene.requestGeometryUpdate(prefs) { _ in }
    }
}

/// Universal SwiftVLC video player with native iOS-style floating controls, Picture-in-Picture,
/// MKV/AVI/WebM/MP4 hardware decoding, audio/subtitle track pickers, playback speed, and landscape rotation.
struct VideoPlayerSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    @State private var player = SwiftVLC.Player()
    @State private var pipController: PiPController?
    @State private var showControls = true
    @State private var autoHideTask: Task<Void, Never>?
    @State private var isScrubbing = false
    @State private var scrubFraction: Double = 0
    @State private var startError: String?
    @State private var seekToast: String?
    @State private var seekToastTask: Task<Void, Never>?

    private static let speedChoices: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    private var displayedProgress: Double {
        isScrubbing ? scrubFraction : min(max(player.position, 0), 1)
    }

    private var isBuffering: Bool {
        switch player.state {
        case .opening, .buffering: return true
        default: return false
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            PiPVideoView(player, controller: $pipController, startsAutomaticallyFromInline: true)
                .ignoresSafeArea()

            // Gesture layer: single tap toggles HUD, double-tap left/right seeks ±10s.
            GeometryReader { geo in
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { location in
                        let isRight = location.x >= geo.size.width / 2
                        jump(seconds: isRight ? 10 : -10)
                    }
                    .onTapGesture(count: 1) {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            showControls.toggle()
                        }
                        if showControls { scheduleAutoHide() }
                    }
            }
            .ignoresSafeArea()

            if let seekToast {
                Text(seekToast)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }

            if let errorMessage = startError ?? failureMessage {
                errorOverlay(message: errorMessage)
            } else if showControls {
                controlsOverlay
                    .transition(.opacity)
            } else if isBuffering {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(!showControls)
        .onAppear {
            OrientationManager.shared.allowLandscape(true)
            startPlayback()
        }
        .onDisappear {
            autoHideTask?.cancel()
            seekToastTask?.cancel()
            player.stop()
            OrientationManager.shared.allowLandscape(false)
            if BackgroundKeeper.shared.isRunning {
                BackgroundKeeper.shared.start(forceRestart: true)
            }
        }
    }

    private var failureMessage: String? {
        guard let failure = player.failure else { return nil }
        return "Playback failed (\(String(describing: failure)))."
    }

    // MARK: - Native-Style Floating Controls Overlay

    private var controlsOverlay: some View {
        VStack(spacing: 0) {
            topBar
            Spacer()
            centerTransport
            Spacer()
            bottomBar
        }
        .background(
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.68), location: 0),
                    .init(color: .clear, location: 0.28),
                    .init(color: .clear, location: 0.72),
                    .init(color: .black.opacity(0.75), location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
        )
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("Close Video")

            Text(url.lastPathComponent)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if let pip = pipController, pip.isPossible {
                    Button {
                        pip.toggle()
                    } label: {
                        Image(systemName: pip.isActive ? "pip.exit" : "pip.enter")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                    }
                    .accessibilityLabel("Picture in Picture")
                }

                // Aspect Ratio toggle (Fit / Fill)
                Button {
                    player.aspectRatio = (player.aspectRatio == .fill) ? .default : .fill
                    scheduleAutoHide()
                } label: {
                    Image(systemName: player.aspectRatio == .fill
                          ? "arrow.down.right.and.arrow.up.left"
                          : "arrow.up.left.and.arrow.down.right")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                }
                .accessibilityLabel("Toggle Aspect Ratio")

                // Audio Tracks menu
                if !player.audioTracks.isEmpty {
                    Menu {
                        Section("Audio Track") {
                            ForEach(player.audioTracks) { track in
                                Button {
                                    player.selectedAudioTrack = track
                                    scheduleAutoHide()
                                } label: {
                                    HStack {
                                        Text(trackLabel(track))
                                        if player.selectedAudioTrack?.id == track.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "waveform")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                    }
                    .accessibilityLabel("Audio Tracks")
                }

                // Subtitles menu
                if !player.subtitleTracks.isEmpty {
                    Menu {
                        Section("Subtitles") {
                            Button {
                                player.selectedSubtitleTrack = nil
                                scheduleAutoHide()
                            } label: {
                                HStack {
                                    Text("Off")
                                    if player.selectedSubtitleTrack == nil {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                            ForEach(player.subtitleTracks) { track in
                                Button {
                                    player.selectedSubtitleTrack = track
                                    scheduleAutoHide()
                                } label: {
                                    HStack {
                                        Text(trackLabel(track))
                                        if player.selectedSubtitleTrack?.id == track.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: player.selectedSubtitleTrack != nil ? "captions.bubble.fill" : "captions.bubble")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                    }
                    .accessibilityLabel("Subtitles")
                }

                // Speed & Share overflow menu
                Menu {
                    Section("Playback Speed") {
                        ForEach(Self.speedChoices, id: \.self) { speed in
                            Button {
                                try? player.setPlaybackRate(PlaybackRate(speed))
                                scheduleAutoHide()
                            } label: {
                                HStack {
                                    Text(speed == 1.0 ? "1x (Normal)" : String(format: "%gx", speed))
                                    if abs(player.rate - speed) < 0.05 {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                    Divider()
                    ShareLink(item: url) {
                        Label("Share / Open Externally…", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                }
                .accessibilityLabel("More Options")
            }
            .padding(.horizontal, 6)
            .background(.ultraThinMaterial, in: Capsule())
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private var centerTransport: some View {
        HStack(spacing: 42) {
            Button {
                jump(seconds: -10)
            } label: {
                Image(systemName: "gobackward.10")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("Rewind 10 Seconds")

            Button {
                if player.didReachEnd {
                    startPlayback()
                } else {
                    player.togglePlayPause()
                }
                scheduleAutoHide()
            } label: {
                ZStack {
                    Circle()
                        .fill(.ultraThinMaterial)
                        .frame(width: 70, height: 70)
                    if isBuffering {
                        ProgressView()
                            .controlSize(.regular)
                            .tint(.white)
                    } else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 32, weight: .semibold))
                            .foregroundStyle(.white)
                            .offset(x: player.isPlaying ? 0 : 2)
                    }
                }
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

            Button {
                jump(seconds: 10)
            } label: {
                Image(systemName: "goforward.10")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("Forward 10 Seconds")
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            Slider(
                value: Binding(
                    get: { displayedProgress },
                    set: { scrubFraction = $0 }
                ),
                in: 0...1,
                onEditingChanged: { editing in
                    isScrubbing = editing
                    if editing {
                        autoHideTask?.cancel()
                    } else {
                        _ = player.seek(toPosition: PlaybackPosition(scrubFraction), fast: true)
                        scheduleAutoHide()
                    }
                }
            )
            .tint(.white)
            .disabled(!player.isSeekable && player.duration == nil)

            HStack {
                Text(scrubTimeLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.9))

                Spacer()

                if abs(player.rate - 1.0) >= 0.05 {
                    Text(String(format: "%gx", player.rate))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.2), in: Capsule())
                }

                Text(durationLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))

                Button {
                    player.isMuted.toggle()
                    scheduleAutoHide()
                } label: {
                    Image(systemName: player.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(.leading, 10)
                }

                Button {
                    OrientationManager.shared.toggleLandscape()
                    scheduleAutoHide()
                } label: {
                    Image(systemName: "rectangle.portrait.rotate")
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(.leading, 8)
                }
                .accessibilityLabel("Rotate Orientation")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    private func errorOverlay(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.orange)
            Text(url.lastPathComponent)
                .font(.headline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.78))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            HStack(spacing: 12) {
                Button("Retry") {
                    startError = nil
                    startPlayback()
                }
                .buttonStyle(.borderedProminent)

                ShareLink(item: url) {
                    Label("Open Externally…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }

            Button("Close") { dismiss() }
                .foregroundStyle(.white.opacity(0.8))
                .padding(.top, 4)
        }
        .padding(24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(24)
    }

    // MARK: - Helpers

    private var scrubTimeLabel: String {
        if isScrubbing, let total = player.duration {
            let ms = Int64(Double(total.milliseconds) * scrubFraction)
            return Duration.milliseconds(ms).formatted
        }
        return player.currentTime.formatted
    }

    private var durationLabel: String {
        player.duration?.formatted ?? "--:--"
    }

    private func trackLabel(_ track: SwiftVLC.Track) -> String {
        if let lang = track.language, !lang.isEmpty,
           !track.name.localizedCaseInsensitiveContains(lang) {
            return "\(track.name) (\(lang.uppercased()))"
        }
        return track.name.isEmpty ? track.id : track.name
    }

    private func startPlayback() {
        startError = nil
        do {
            try player.play(url: url)
            scheduleAutoHide()
        } catch {
            startError = error.localizedDescription
        }
    }

    private func jump(seconds: Int) {
        _ = player.jump(by: .seconds(seconds))
        showToast(seconds > 0 ? "+\(seconds)s" : "\(seconds)s")
        scheduleAutoHide()
    }

    private func showToast(_ text: String) {
        seekToastTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) { seekToast = text }
        seekToastTask = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) { seekToast = nil }
        }
    }

    private func scheduleAutoHide() {
        autoHideTask?.cancel()
        autoHideTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            if player.isPlaying && !isScrubbing {
                withAnimation(.easeInOut(duration: 0.25)) {
                    showControls = false
                }
            }
        }
    }
}
