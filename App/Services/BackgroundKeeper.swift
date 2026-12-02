import AVFoundation
import Foundation

/// Keeps the sideloaded app alive in the background while Soulseek transfers or Seeding Mode run,
/// by looping an in-memory silent WAV with `.mixWithOthers` so external music apps (Apple Music,
/// Spotify, Foobar, etc.) continue playing uninterrupted.
@MainActor
final class BackgroundKeeper {
    static let shared = BackgroundKeeper()

    private var silence: AVAudioPlayer?
    private(set) var isRunning = false
    private var wantsKeepAlive = false
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated {
                guard let self, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                if type == .ended, self.wantsKeepAlive {
                    self.start(forceRestart: true)
                }
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.silence?.stop()
                self.silence = nil
                self.isRunning = false
                if self.wantsKeepAlive {
                    self.start(forceRestart: true)
                }
            }
        })
    }

    var isActivelyPlaying: Bool {
        silence?.isPlaying ?? false
    }

    func setKeepAliveNeeded(_ needed: Bool) {
        wantsKeepAlive = needed
        if needed {
            if !isRunning || !isActivelyPlaying {
                start(forceRestart: true)
            }
        } else {
            stop()
        }
    }

    func start(forceRestart: Bool = false) {
        if isRunning && !forceRestart && isActivelyPlaying { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
        if silence == nil {
            silence = try? AVAudioPlayer(data: Self.silentWAV())
            silence?.numberOfLoops = -1
            silence?.volume = 0
            silence?.prepareToPlay()
        }
        isRunning = silence?.play() ?? false
    }

    func stop() {
        guard isRunning || isActivelyPlaying else { return }
        silence?.stop()
        isRunning = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// One second of 8 kHz, 16-bit mono silence as an in-memory WAV file.
    private static func silentWAV() -> Data {
        let sampleRate: UInt32 = 8000
        let dataSize: UInt32 = sampleRate * 2
        var data = Data()
        func append(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        append("RIFF"); append32(36 + dataSize); append("WAVE")
        append("fmt "); append32(16); append16(1); append16(1)
        append32(sampleRate); append32(sampleRate * 2); append16(2); append16(16)
        append("data"); append32(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
