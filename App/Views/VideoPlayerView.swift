import AVFoundation
import AVKit
import MediaPlayer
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
}

// MARK: - iTorrent Liquid Glass Compatibility Modifiers

struct CompatibilityGlassContainer<Content: View>: View {
    let spacing: CGFloat
    let content: Content

    init(spacing: CGFloat = 0, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    @ViewBuilder
    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

private extension View {
    @ViewBuilder
    func compatibilityGlassEffect(isClear: Bool = false, interactive: Bool = false) -> some View {
        compatibilityGlassEffect(in: Capsule(), isClear: isClear, interactive: interactive)
    }

    @ViewBuilder
    func compatibilityGlassEffect<S: Shape>(
        in shape: S,
        isClear: Bool = false,
        interactive: Bool = false
    ) -> some View {
        if #available(iOS 26.0, *) {
            let glass = isClear ? Glass.clear : .regular
            if interactive {
                glassEffect(glass.interactive(), in: shape)
            } else {
                glassEffect(glass, in: shape)
            }
        } else {
            background(isClear ? .thinMaterial : .regularMaterial, in: shape)
        }
    }

    @ViewBuilder
    func compatibilityGlassTransition() -> some View {
        if #available(iOS 26.0, *) {
            glassEffectTransition(.materialize)
        } else {
            self
        }
    }

    @ViewBuilder
    func compatibilityGlassID<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> some View {
        if #available(iOS 26.0, *) {
            glassEffectID(id, in: namespace)
        } else {
            self
        }
    }
}

// MARK: - iTorrent Tracks & Playback Speed Menus

private struct TracksMenuView: View {
    let tracks: [SwiftVLC.Track]
    @Binding var selectedTrack: SwiftVLC.Track?
    let title: LocalizedStringKey
    let systemImage: String
    var allowDisable: Bool = false

    var body: some View {
        Menu {
            Section {
                if allowDisable {
                    Toggle("Off", isOn: .init(get: {
                        selectedTrack == nil
                    }, set: { value in
                        guard value else { return }
                        selectedTrack = nil
                    }))
                }
                ForEach(tracks) { track in
                    Toggle(track.formattedTitle, isOn: .init(get: {
                        selectedTrack?.id == track.id
                    }, set: { value in
                        guard value else { return }
                        selectedTrack = track
                    }))
                }
            } header: {
                Text(title)
            }
        } label: {
            Image(systemName: systemImage)
        }
        .menuOrder(.fixed)
        .labelStyle(.iconOnly)
        .imageScale(.medium)
        .disabled(tracks.isEmpty)
        .opacity(tracks.isEmpty ? 0.45 : 1)
        .accessibilityLabel(title)
    }
}

private struct PlaybackRateMenuView: View {
    let rates: [Float]
    @Binding var selectedRate: Float

    var body: some View {
        Menu {
            Section {
                ForEach(rates, id: \.self) { rate in
                    Toggle(rate.formattedRate, isOn: .init(get: {
                        abs(selectedRate - rate) < 0.01
                    }, set: { value in
                        guard value else { return }
                        selectedRate = rate
                    }))
                }
            } header: {
                Text("Playback Speed")
            }
        } label: {
            Image(systemName: "speedometer")
        }
        .menuOrder(.fixed)
        .labelStyle(.iconOnly)
        .imageScale(.medium)
        .accessibilityLabel("Playback Speed")
    }
}

private extension Float {
    var formattedRate: String {
        if self == floor(self) {
            return "\(Int(self))x"
        }
        return String(format: "%.2gx", self)
    }
}

private extension SwiftVLC.Track {
    var formattedTitle: String {
        let base = (trackDescription?.isEmpty == false ? trackDescription : nil) ?? (name.isEmpty ? id : name)
        let lang = (localizedLanguageName ?? language).map { "[\($0)]" }
        return [base, lang].compactMap { $0 }.joined(separator: " - ")
    }

    var localizedLanguageName: String? {
        guard let language, !language.isEmpty else { return nil }
        let locale = Bundle.main.preferredLocalizations.first.map { Locale(identifier: $0) } ?? .current
        return locale.localizedString(forLanguageCode: language)
    }
}

// MARK: - iTorrent Cast / Renderer Route Controller & Menu

@MainActor
private final class CastTrustResponder {
    static let shared = CastTrustResponder()

    private var handler: DialogHandler?
    private var task: Task<Void, Never>?

    func start() {
        guard handler == nil else { return }
        let handler = DialogHandler(instance: .shared)
        self.handler = handler
        let dialogs = handler.dialogs

        task = Task.detached {
            for await event in dialogs {
                guard case .question(let request) = event else { continue }
                if request.isCertificateTrustQuestion
                    || request.title.localizedCaseInsensitiveContains("performance")
                    || request.text.localizedCaseInsensitiveContains("performance") {
                    _ = request.post(action: 1)
                }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        handler = nil
    }
}

@MainActor
private final class RendererRouteController: ObservableObject {
    @Published private(set) var renderers: [RendererItem] = []
    @Published private(set) var selectedRenderer: RendererItem?
    @Published private(set) var isRecasting = false
    @Published private(set) var statusMessage: String?

    private var discoverers: [RendererDiscoverer] = []
    private var observationTasks: [Task<Void, Never>] = []
    private var recastTask: Task<Void, Never>?
    private var isStarted = false

    var selectedRendererID: RendererItem.ID? { selectedRenderer?.id }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        CastTrustResponder.shared.start()
        startDiscovery()
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        recastTask?.cancel()
        recastTask = nil
        observationTasks.forEach { $0.cancel() }
        observationTasks.removeAll()
        discoverers.forEach { $0.stop() }
        discoverers.removeAll()
        renderers.removeAll()
        CastTrustResponder.shared.stop()
        selectedRenderer = nil
        isRecasting = false
        statusMessage = nil
    }

    func recast(to renderer: RendererItem?, on player: SwiftVLC.Player) {
        guard !isRecasting else { return }
        let previous = selectedRenderer
        isRecasting = true
        statusMessage = renderer == nil ? nil : "Connecting…"
        selectedRenderer = renderer

        recastTask?.cancel()
        recastTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isRecasting = false }
            do {
                try await player.recast(to: renderer)
                self.statusMessage = nil
            } catch {
                self.selectedRenderer = previous
                self.statusMessage = error.localizedDescription
            }
        }
    }

    func handlePlaybackFailure(on player: SwiftVLC.Player) {
        guard selectedRenderer != nil, !isRecasting else { return }
        recast(to: nil, on: player)
    }

    private func startDiscovery() {
        let services = RendererDiscoverer.availableServices()
        guard !services.isEmpty else {
            statusMessage = "No cast services available"
            return
        }
        statusMessage = "Searching…"
        var started: [RendererDiscoverer] = []
        for service in services {
            guard let disc = try? RendererDiscoverer(name: service.name) else { continue }
            if (try? disc.start()) != nil {
                started.append(disc)
                let events = disc.events
                observationTasks.append(Task { @MainActor [weak self] in
                    for await event in events {
                        guard let self, !Task.isCancelled else { return }
                        if let added = event.itemAdded {
                            if !self.renderers.contains(added) { self.renderers.append(added) }
                            self.statusMessage = nil
                        } else if let deleted = event.itemDeleted {
                            self.renderers.removeAll { $0 == deleted }
                        }
                    }
                })
            }
        }
        discoverers = started
        if started.isEmpty {
            statusMessage = nil
        }
    }
}

private struct RendererRouteMenuView: View {
    let player: SwiftVLC.Player
    @ObservedObject var routeController: RendererRouteController
    let shareURL: URL

    var body: some View {
        Menu {
            Section("Play on") {
                Button {
                    routeController.recast(to: nil, on: player)
                } label: {
                    Label(
                        "This iPhone",
                        systemImage: routeController.selectedRendererID == nil ? "checkmark" : "iphone"
                    )
                }
                .disabled(routeController.isRecasting)

                ForEach(routeController.renderers) { renderer in
                    Button {
                        routeController.recast(to: renderer, on: player)
                    } label: {
                        Label(
                            renderer.name,
                            systemImage: routeController.selectedRendererID == renderer.id ? "checkmark" : "tv"
                        )
                    }
                    .disabled(routeController.isRecasting || !renderer.canVideo)
                }

                if routeController.renderers.isEmpty, let status = routeController.statusMessage {
                    Text(status)
                }
            }

            Section {
                ShareLink(item: shareURL) {
                    Label("Share / Open Externally…", systemImage: "square.and.arrow.up")
                }
            }
        } label: {
            Image(systemName: routeController.selectedRendererID == nil ? "airplayvideo" : "airplayvideo.circle.fill")
        }
        .menuOrder(.fixed)
        .labelStyle(.iconOnly)
        .imageScale(.medium)
        .accessibilityLabel("Video Output")
    }
}

// MARK: - iTorrent Drag-Scrub Glass Capsule TimelineView

private struct DragScrubState {
    var playbackTime: TimeInterval
    var translationX: Double
}

private struct VLCScrubTimelineView: View {
    let mediaLengthTime: TimeInterval
    @Binding var currentPlaybackTime: TimeInterval
    @Binding var isSeeking: Bool
    let onScrubChanged: (TimeInterval) -> Void
    let onScrubEnded: (TimeInterval) -> Void
    @State private var dragScrubState: DragScrubState?

    var body: some View {
        GeometryReader { geometry in
            timelineContent(width: geometry.size.width)
        }
        .frame(height: 44)
    }

    private var dragActivationDistance: Double { 4 }

    @ViewBuilder
    private func timelineContent(width: Double) -> some View {
        HStack(spacing: 10) {
            Text(played)
            VLCProgressBar(value: progress)
            Text("-\(timeLeft)")
        }
        .foregroundStyle(.secondary)
        .font(.footnote.bold())
        .fontDesign(.monospaced)
        .padding(.horizontal, 16)
        .frame(height: 44)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: dragActivationDistance)
                .onChanged { gesture in
                    guard var scrubState = dragScrubState else {
                        dragScrubState = DragScrubState(
                            playbackTime: currentPlaybackTime,
                            translationX: gesture.translation.width
                        )
                        isSeeking = true
                        return
                    }
                    let deltaX = gesture.translation.width - scrubState.translationX
                    scrubState.translationX = gesture.translation.width
                    scrubState.playbackTime = playbackTime(
                        currentTime: scrubState.playbackTime,
                        translationDeltaX: deltaX,
                        width: width
                    )
                    dragScrubState = scrubState
                    currentPlaybackTime = scrubState.playbackTime
                    onScrubChanged(scrubState.playbackTime)
                }
                .onEnded { _ in
                    let target = dragScrubState?.playbackTime ?? currentPlaybackTime
                    dragScrubState = nil
                    isSeeking = false
                    onScrubEnded(target)
                }
        )
        .compatibilityGlassEffect(interactive: true)
        .compatibilityGlassTransition()
    }

    private var progress: Double {
        guard mediaLengthTime > 0 else { return 0 }
        return min(max(currentPlaybackTime / mediaLengthTime, 0), 1)
    }

    private func playbackTime(currentTime: TimeInterval, translationDeltaX: Double, width: Double) -> TimeInterval {
        guard width > 0, mediaLengthTime > 0 else { return currentPlaybackTime }
        let secondsPerPoint = mediaLengthTime / width
        return min(max(currentTime + translationDeltaX * secondsPerPoint, 0), mediaLengthTime)
    }

    private var played: String {
        formattedTime(currentPlaybackTime, maxTime: mediaLengthTime)
    }

    private var timeLeft: String {
        formattedTime(max(mediaLengthTime - currentPlaybackTime, 0), maxTime: mediaLengthTime)
    }

    private func formattedTime(_ time: TimeInterval, maxTime: TimeInterval) -> String {
        let totalSeconds = max(Int(time.rounded(.down)), 0)
        let maxTotalSeconds = max(Int(maxTime.rounded(.down)), 0)

        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60

        let maxHours = maxTotalSeconds / 3600
        let maxMinutes = maxTotalSeconds / 60
        let paddedSeconds = String(format: "%02d", seconds)

        if maxHours > 0 {
            let hourWidth = max(String(maxHours).count, 1)
            let paddedHours = String(format: "%0*d", hourWidth, hours)
            let paddedMinutes = String(format: "%02d", minutes)
            return "\(paddedHours):\(paddedMinutes):\(paddedSeconds)"
        } else {
            let minuteWidth = max(String(maxMinutes).count, 1)
            let paddedMinutes = String(format: "%0*d", minuteWidth, minutes)
            return "\(paddedMinutes):\(paddedSeconds)"
        }
    }
}

private struct VLCProgressBar: View {
    var value: Double
    var height: Double = 8

    var body: some View {
        let clampedValue = min(max(value, 0), 1)
        let trackColor = Color(.label).opacity(0.28)

        GeometryReader { geometry in
            let progressWidth = max(geometry.size.width, 0) * clampedValue

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(trackColor)
                    .frame(height: height)

                Rectangle()
                    .fill(Color(.label).opacity(0.62))
                    .frame(width: progressWidth, height: height)
            }
            .clipShape(.capsule)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: 16)
    }
}

// MARK: - iTorrent Center Glass Transport Button

private struct VLCPlayerButton: View {
    enum Size {
        case small
        case big

        var dimension: Double {
            switch self {
            case .small: 62
            case .big: 92
            }
        }

        var fontSize: Double {
            switch self {
            case .small: 32
            case .big: 46
            }
        }
    }

    let size: Size
    let imageName: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: imageName)
                .frame(width: size.dimension, height: size.dimension)
                .font(.system(size: size.fontSize, weight: .medium))
                .foregroundStyle(Color.white)
                .contentTransition(.symbolEffect(.replace.downUp, options: .speed(3)))
        }
        .compatibilityGlassEffect(isClear: true, interactive: true)
        .compatibilityGlassTransition()
    }
}

// MARK: - Lock Screen / Control Center Remote Commands

private final class VideoRemoteCommandController {
    private var targets: [Any] = []
    private let center = MPRemoteCommandCenter.shared()
    private let nowPlaying = MPNowPlayingInfoCenter.default()

    func configure(
        supportedRates: [Float],
        play: @escaping @MainActor @Sendable () -> Void,
        pause: @escaping @MainActor @Sendable () -> Void,
        toggle: @escaping @MainActor @Sendable () -> Void,
        seek: @escaping @MainActor @Sendable (TimeInterval) -> Void,
        skip: @escaping @MainActor @Sendable (TimeInterval) -> Void,
        rate: @escaping @MainActor @Sendable (Float) -> Void
    ) {
        guard targets.isEmpty else { return }

        targets = [
            center.playCommand.addTarget { _ in Self.perform(play) },
            center.pauseCommand.addTarget { _ in Self.perform(pause) },
            center.togglePlayPauseCommand.addTarget { _ in Self.perform(toggle) },
            center.changePlaybackPositionCommand.addTarget { event in
                guard let ev = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
                let pos = ev.positionTime
                return Self.perform { seek(pos) }
            },
            center.skipForwardCommand.addTarget { _ in Self.perform { skip(10) } },
            center.skipBackwardCommand.addTarget { _ in Self.perform { skip(-10) } },
            center.changePlaybackRateCommand.addTarget { event in
                guard let ev = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
                let r = Float(ev.playbackRate)
                return Self.perform { rate(r) }
            },
        ]

        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = true
        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [10]
        center.changePlaybackRateCommand.isEnabled = true
        center.changePlaybackRateCommand.supportedPlaybackRates = supportedRates.map(NSNumber.init(value:))
    }

    func tearDown() {
        for target in targets {
            center.playCommand.removeTarget(target)
            center.pauseCommand.removeTarget(target)
            center.togglePlayPauseCommand.removeTarget(target)
            center.changePlaybackPositionCommand.removeTarget(target)
            center.skipBackwardCommand.removeTarget(target)
            center.skipForwardCommand.removeTarget(target)
            center.changePlaybackRateCommand.removeTarget(target)
        }
        targets.removeAll()
        nowPlaying.nowPlayingInfo = nil
        nowPlaying.playbackState = .stopped
    }

    private static func perform(_ action: @escaping @MainActor @Sendable () -> Void) -> MPRemoteCommandHandlerStatus {
        Task { @MainActor in action() }
        return .success
    }
}

private extension Duration {
    var timeIntervalSeconds: TimeInterval {
        TimeInterval(milliseconds) / 1_000
    }
}

// MARK: - Main iTorrent-Style VLC Video Player Sheet

struct VideoPlayerSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var player = SwiftVLC.Player()
    @State private var pipController: PiPController?
    @StateObject private var rendererRouteController = RendererRouteController()
    @State private var remoteCommands = VideoRemoteCommandController()

    @State private var showOverlay = true
    @State private var fillsVideoViewport = false
    @State private var videoAspectRatio: CGFloat?

    @State private var currentPlaybackTime: TimeInterval = 0
    @State private var mediaTimeDuration: TimeInterval = 0
    @State private var isSeeking = false

    @State private var audioTracks: [SwiftVLC.Track] = []
    @State private var textTracks: [SwiftVLC.Track] = []
    @State private var selectedAudioTrack: SwiftVLC.Track?
    @State private var selectedTextTrack: SwiftVLC.Track?
    @State private var playbackRate: Float = 1.0

    @State private var didStartPlayback = false
    @State private var isRestoringPlayback = false
    @State private var pendingPausedSeekRefreshTime: TimeInterval?
    @State private var startError: String?

    @Namespace private var glassNamespace
    private let playbackRates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]
    private let nowPlayingCenter = MPNowPlayingInfoCenter.default()

    private var showsPlayingState: Bool {
        isRestoringPlayback ? false : player.isPlaying
    }

    var body: some View {
        ZStack {
            zoomableVideoOutput
                .overlay { playerTapSurface }

            if showOverlay {
                Color.black.opacity(0.32)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            if let errorMsg = startError ?? failureMessage {
                errorCard(message: errorMsg)
            } else {
                playerOverlay
            }
        }
        .background(.black)
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .statusBarHidden(!showOverlay)
        .simultaneousGesture(
            MagnificationGesture(minimumScaleDelta: 0.05)
                .onEnded { magnification in
                    guard videoAspectRatio != nil else { return }
                    if magnification < 0.9 {
                        fillsVideoViewport = false
                    } else if magnification > 1.1 {
                        fillsVideoViewport = true
                    }
                }
        )
        .task {
            await preparePlaybackIfNeeded()
        }
        .task {
            await observePlayerEvents()
        }
        .onAppear {
            OrientationManager.shared.allowLandscape(true)
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, options: [])
                try AVAudioSession.sharedInstance().setActive(true)
            } catch {}
            rendererRouteController.start()
            configureRemoteCommands()
        }
        .onDisappear {
            tearDownPlayback()
            OrientationManager.shared.allowLandscape(false)
            if BackgroundKeeper.shared.isRunning {
                BackgroundKeeper.shared.start(forceRestart: true)
            }
        }
        .onChange(of: playbackRate) { _, newRate in
            setPlaybackRate(newRate)
        }
        .onChange(of: selectedAudioTrack) { _, track in
            if player.selectedAudioTrack?.id != track?.id {
                player.selectedAudioTrack = track
            }
        }
        .onChange(of: selectedTextTrack) { _, track in
            if player.selectedSubtitleTrack?.id != track?.id {
                player.selectedSubtitleTrack = track
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            restorePlaybackAfterForeground()
        }
    }

    private var failureMessage: String? {
        guard let failure = player.failure else { return nil }
        return "Playback failed (\(String(describing: failure)))."
    }

    // MARK: - Video Surface & Pinch Zoom

    private var zoomableVideoOutput: some View {
        GeometryReader { geometry in
            PiPVideoView(player, controller: $pipController, startsAutomaticallyFromInline: true)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .scaleEffect(videoScale(in: geometry.size))
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: fillsVideoViewport)
        }
        .clipped()
    }

    private func videoScale(in size: CGSize) -> CGFloat {
        guard fillsVideoViewport, let videoAspectRatio, videoAspectRatio > 0,
              size.width > 0, size.height > 0 else { return 1 }
        let viewportAspect = size.width / size.height
        return max(viewportAspect / videoAspectRatio, videoAspectRatio / viewportAspect)
    }

    private func updateVideoAspectRatio() {
        guard let vSize = player.videoSize, vSize.width > 0, vSize.height > 0 else { return }
        let ratio = vSize.width / vSize.height
        if videoAspectRatio != ratio {
            videoAspectRatio = ratio
        }
    }

    private var playerTapSurface: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                if videoAspectRatio != nil {
                    fillsVideoViewport.toggle()
                }
            }
            .onTapGesture(count: 1) {
                withAnimation(.easeInOut(duration: 0.28)) {
                    showOverlay.toggle()
                }
            }
    }

    // MARK: - iTorrent Liquid Glass Overlay Layout

    private var playerOverlay: some View {
        ZStack {
            CompatibilityGlassContainer(spacing: 24) {
                VStack {
                    if rendererRouteController.selectedRenderer != nil {
                        Label(
                            "Casting to \(rendererRouteController.selectedRenderer?.name ?? "TV")",
                            systemImage: "tv.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .compatibilityGlassEffect(isClear: true)
                    }

                    if showOverlay {
                        overlayButtons
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .background { playerTapSurface }

            VStack(spacing: 0) {
                if showOverlay {
                    playerHeader
                        .padding(.horizontal, 20)
                        .padding(.top, 14)
                        .transition(.opacity)
                }

                Spacer(minLength: 0)

                if showOverlay {
                    playerFooter
                        .padding(.horizontal, 20)
                        .padding(.bottom, 18)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaPadding()
        }
    }

    private var playerHeader: some View {
        CompatibilityGlassContainer(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close")
                .compatibilityGlassEffect(interactive: true)
                .compatibilityGlassID("close", in: glassNamespace)

                Text(url.lastPathComponent)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.center)
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .frame(height: 44)

                Button {
                    pipController?.toggle()
                } label: {
                    Image(systemName: "pip")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Picture in Picture")
                .disabled(pipController?.isPossible != true)
                .opacity(pipController?.isPossible == true ? 1 : 0.5)
                .compatibilityGlassEffect(interactive: true)
                .compatibilityGlassID("pip", in: glassNamespace)
            }
            .font(.title3.weight(.semibold))
            .foregroundStyle(.white)
        }
    }

    private var overlayButtons: some View {
        HStack(spacing: 32) {
            VLCPlayerButton(size: .small, imageName: "10.arrow.trianglehead.counterclockwise") {
                skip(by: -10)
            }
            .compatibilityGlassID("backward", in: glassNamespace)

            VLCPlayerButton(size: .big, imageName: showsPlayingState ? "pause.fill" : "play.fill") {
                guard !isRestoringPlayback else { return }
                togglePlayback()
            }
            .compatibilityGlassID("playPause", in: glassNamespace)

            VLCPlayerButton(size: .small, imageName: "10.arrow.trianglehead.clockwise") {
                skip(by: 10)
            }
            .compatibilityGlassID("forward", in: glassNamespace)
        }
    }

    private var playerFooter: some View {
        CompatibilityGlassContainer(spacing: 16) {
            VStack(alignment: .trailing, spacing: 14) {
                controlsBar

                VLCScrubTimelineView(
                    mediaLengthTime: mediaTimeDuration,
                    currentPlaybackTime: $currentPlaybackTime,
                    isSeeking: $isSeeking,
                    onScrubChanged: { time in
                        seek(to: time, fast: true)
                    },
                    onScrubEnded: { time in
                        seek(to: time, fast: false)
                    }
                )
                .compatibilityGlassID("timeline", in: glassNamespace)
                .compatibilityGlassTransition()
            }
        }
    }

    private var controlsBar: some View {
        HStack {
            HStack(spacing: 16) {
                PlaybackRateMenuView(
                    rates: playbackRates,
                    selectedRate: $playbackRate
                )

                RendererRouteMenuView(
                    player: player,
                    routeController: rendererRouteController,
                    shareURL: url
                )
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .compatibilityGlassEffect(interactive: true)
            .compatibilityGlassID("controlsLeft", in: glassNamespace)
            .compatibilityGlassTransition()

            Spacer()

            HStack(spacing: 16) {
                TracksMenuView(
                    tracks: audioTracks,
                    selectedTrack: $selectedAudioTrack,
                    title: "Audio",
                    systemImage: "waveform",
                    allowDisable: false
                )

                TracksMenuView(
                    tracks: textTracks,
                    selectedTrack: $selectedTextTrack,
                    title: "Subtitles",
                    systemImage: "text.alignleft",
                    allowDisable: true
                )
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .compatibilityGlassEffect(interactive: true)
            .compatibilityGlassID("controlsRight", in: glassNamespace)
            .compatibilityGlassTransition()
        }
        .tint(Color.secondary)
        .foregroundStyle(.white)
        .font(.title3.weight(.semibold))
    }

    private func errorCard(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 42))
                .foregroundStyle(.orange)
            Text(url.lastPathComponent)
                .font(.headline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)

            HStack(spacing: 12) {
                Button("Retry") {
                    startError = nil
                    didStartPlayback = false
                    Task { await preparePlaybackIfNeeded() }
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
        }
        .padding(24)
        .compatibilityGlassEffect(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(24)
    }

    // MARK: - Playback Lifecycle & Event Stream (Matches iTorrent VLCPlayerView)

    private func preparePlaybackIfNeeded() async {
        guard !didStartPlayback else { return }
        didStartPlayback = true
        configureNowPlayingMetadata()

        do {
            let media = try Media(url: url)
            if let metadata = try? await media.parse(timeout: .seconds(1)),
               let duration = metadata.duration {
                mediaTimeDuration = max(duration.timeIntervalSeconds, 0)
                updateNowPlaying(duration: mediaTimeDuration)
            }
            try Task.checkCancellation()
            player.aspectRatio = .default
            try player.play(media)
            setPlaybackRate(playbackRate)
            syncTracksFromPlayer()
            updateNowPlayingPlaybackState()
        } catch is CancellationError {
            player.stop()
        } catch {
            didStartPlayback = false
            startError = error.localizedDescription
        }
    }

    private func observePlayerEvents() async {
        for await event in player.events {
            switch event {
            case let .timeChanged(time):
                updateVideoAspectRatio()
                guard !isSeeking else { continue }
                let newTime = max(time.timeIntervalSeconds, 0)
                if abs(currentPlaybackTime - newTime) > 0.05 {
                    currentPlaybackTime = newTime
                }
                updateNowPlaying()

            case let .lengthChanged(duration):
                let sec = max(duration.timeIntervalSeconds, 0)
                if mediaTimeDuration != sec {
                    mediaTimeDuration = sec
                    updateNowPlaying(duration: sec)
                }

            case .tracksChanged, .mediaChanged:
                syncTracksFromPlayer()

            case .voutChanged:
                updateVideoAspectRatio()

            case .stateChanged:
                updateNowPlayingPlaybackState()
                updateVideoAspectRatio()

            case .encounteredError:
                rendererRouteController.handlePlaybackFailure(on: player)
                updateNowPlayingPlaybackState()

            case .endReached:
                currentPlaybackTime = mediaTimeDuration
                updateNowPlayingPlaybackState()

            default:
                break
            }
        }
    }

    private func syncTracksFromPlayer() {
        audioTracks = player.audioTracks
        textTracks = player.subtitleTracks

        if let selected = player.selectedAudioTrack {
            selectedAudioTrack = selected
        } else if selectedAudioTrack == nil {
            selectedAudioTrack = audioTracks.first
        }

        selectedTextTrack = player.selectedSubtitleTrack
    }

    private func tearDownPlayback() {
        rendererRouteController.stop()
        player.stop()
        remoteCommands.tearDown()
    }

    // MARK: - Transport & Seeking

    private func setPlaybackRate(_ rate: Float) {
        try? player.setPlaybackRate(PlaybackRate(rate))
        updateNowPlayingPlaybackState()
    }

    private func togglePlayback() {
        if player.didReachEnd {
            didStartPlayback = false
            currentPlaybackTime = 0
            Task { await preparePlaybackIfNeeded() }
            return
        }
        player.togglePlayPause()
        refreshVideoAfterPausedSeekIfNeeded()
        updateNowPlayingPlaybackState()
    }

    private func refreshVideoAfterPausedSeekIfNeeded() {
        guard let time = pendingPausedSeekRefreshTime else { return }
        Task { @MainActor in
            for _ in 0..<5 {
                try? await Task.sleep(for: .milliseconds(80))
                guard pendingPausedSeekRefreshTime == time else { return }
                guard player.isPlaying else { continue }
                pendingPausedSeekRefreshTime = nil
                seek(to: time)
                return
            }
        }
    }

    private func seek(to time: TimeInterval, fast: Bool = false) {
        let duration = max(mediaTimeDuration, player.duration?.timeIntervalSeconds ?? 0)
        let clamped = duration > 0 ? min(max(time, 0), duration) : max(time, 0)
        let wasPlaying = player.isPlaying
        currentPlaybackTime = clamped

        guard player.isSeekable || player.duration != nil else {
            updateNowPlaying()
            return
        }

        try? player.seek(to: .milliseconds(Int64((clamped * 1_000).rounded())), fast: fast)
        if wasPlaying {
            pendingPausedSeekRefreshTime = nil
        } else if !fast {
            pendingPausedSeekRefreshTime = clamped
        }
        updateNowPlaying()
    }

    private func skip(by interval: TimeInterval) {
        seek(to: currentPlaybackTime + interval)
    }

    private func restorePlaybackAfterForeground() {
        guard didStartPlayback, !player.isPlaying, !isRestoringPlayback else { return }
        let savedTime = currentPlaybackTime
        isRestoringPlayback = true
        Task { @MainActor in
            defer {
                isRestoringPlayback = false
                updateNowPlayingPlaybackState()
            }
            await player.stopAndWait()
            try? player.play()
            try? await Task.sleep(for: .milliseconds(200))
            seek(to: savedTime)
            if mediaTimeDuration > 0 {
                let nudge = savedTime + 0.05 <= mediaTimeDuration ? savedTime + 0.05 : max(0, savedTime - 0.05)
                try? await Task.sleep(for: .milliseconds(80))
                seek(to: nudge, fast: true)
                try? await Task.sleep(for: .milliseconds(80))
                seek(to: savedTime)
            }
            player.pause()
            currentPlaybackTime = savedTime
        }
    }

    // MARK: - Lock Screen / Control Center Now Playing

    private func configureRemoteCommands() {
        remoteCommands.configure(
            supportedRates: playbackRates,
            play: {
                try? player.play()
                refreshVideoAfterPausedSeekIfNeeded()
                updateNowPlayingPlaybackState()
            },
            pause: {
                player.pause()
                updateNowPlayingPlaybackState()
            },
            toggle: {
                togglePlayback()
            },
            seek: { time in
                seek(to: time)
            },
            skip: { interval in
                skip(by: interval)
            },
            rate: { rate in
                playbackRate = rate
                setPlaybackRate(rate)
            }
        )
    }

    private func configureNowPlayingMetadata() {
        var info = nowPlayingCenter.nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = url.deletingPathExtension().lastPathComponent
        info[MPMediaItemPropertyPlaybackDuration] = max(mediaTimeDuration, 0)
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.video.rawValue
        nowPlayingCenter.nowPlayingInfo = info
        updateNowPlayingPlaybackState()
    }

    private func updateNowPlaying(duration: TimeInterval? = nil) {
        var info = nowPlayingCenter.nowPlayingInfo ?? [:]
        if let duration {
            info[MPMediaItemPropertyPlaybackDuration] = max(duration, 0)
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(currentPlaybackTime, 0)
        info[MPNowPlayingInfoPropertyPlaybackRate] = player.isPlaying ? Double(playbackRate) : 0
        nowPlayingCenter.nowPlayingInfo = info
    }

    private func updateNowPlayingPlaybackState() {
        nowPlayingCenter.playbackState = player.isPlaying ? .playing : .paused
        updateNowPlaying()
    }
}
