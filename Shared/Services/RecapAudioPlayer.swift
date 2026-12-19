import AVFoundation
import MediaPlayer
import Observation

// In-app player for The Bible Recap podcast. Keeps playing when the player sheet is
// closed, the app is switched to another tab, or the phone is locked (background
// audio), with lock-screen / Control Center controls. One shared instance so the
// Now Playing bar and the player sheet stay in sync from any tab.
@MainActor
@Observable
final class RecapAudioPlayer {
    static let shared = RecapAudioPlayer()

    struct Item: Equatable {
        let day: Int
        let date: String        // "Fri, Jan 1"
        let passages: String
        let audioURL: URL
    }

    private(set) var item: Item?
    private(set) var isPlaying = false
    private(set) var current: Double = 0
    private(set) var duration: Double = 0
    private(set) var rate: Float = UserDefaults.standard.object(forKey: "recap.rate") as? Float ?? 1
    var showPlayer = false

    static let rates: [Float] = [1, 1.25, 1.5, 2]

    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var statusObserver: NSKeyValueObservation?
    @ObservationIgnored private var remoteReady = false

    private init() {}

    // Start (or resume) a day's episode and show the player.
    func open(_ newItem: Item) {
        if item != newItem { load(newItem) }
        play()
        showPlayer = true
    }

    private func load(_ newItem: Item) {
        teardown()
        item = newItem
        current = 0
        duration = 0
        let p = AVPlayer(url: newItem.audioURL)
        p.automaticallyWaitsToMinimizeStalling = true
        player = p

        timeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
                                                 queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.current = t.seconds.isFinite ? t.seconds : 0
                if let d = self.player?.currentItem?.duration.seconds, d.isFinite, d > 0 { self.duration = d }
            }
        }
        // Reflect pauses we didn't start (phone call, AirPods removed, Siri…).
        statusObserver = p.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let playing = p.timeControlStatus != .paused
            Task { @MainActor in
                self?.isPlaying = playing
                self?.updateNowPlaying()
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: p.currentItem, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isPlaying = false
                self?.player?.seek(to: .zero)
                self?.current = 0
                self?.updateNowPlaying()
            }
        }
        setUpRemoteCommands()
    }

    func play() {
        guard let player else { return }
        // Claim audio for spoken-word playback (voice-message recording in Comms
        // switches the session while it records; re-claim it every time we play).
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .spokenAudio)
        try? s.setActive(true)
        player.playImmediately(atRate: rate)
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        player?.pause()
        isPlaying = false
        updateNowPlaying()
    }

    func toggle() { isPlaying ? pause() : play() }

    func seek(to seconds: Double) {
        let target = max(0, min(seconds, duration > 0 ? duration : seconds))
        current = target
        player?.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in self?.updateNowPlaying() }
        }
    }

    func skip(_ delta: Double) { seek(to: current + delta) }

    func cycleRate() {
        let i = (Self.rates.firstIndex(of: rate) ?? 0) + 1
        rate = Self.rates[i % Self.rates.count]
        UserDefaults.standard.set(rate, forKey: "recap.rate")
        if isPlaying { player?.rate = rate }
        updateNowPlaying()
    }

    // Stop and dismiss the Now Playing bar.
    func close() {
        teardown()
        item = nil
        showPlayer = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func teardown() {
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        statusObserver?.invalidate()
        timeObserver = nil; endObserver = nil; statusObserver = nil
        player = nil
        isPlaying = false
    }

    // MARK: Lock screen / Control Center

    private func updateNowPlaying() {
        guard let item else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: "Day \(item.day): \(item.passages)",
            MPMediaItemPropertyArtist: "The Bible Recap",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: current,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0,
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func setUpRemoteCommands() {
        guard !remoteReady else { return }
        remoteReady = true
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.play() }; return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }; return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.toggle() }; return .success
        }
        c.skipBackwardCommand.preferredIntervals = [15]
        c.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(-15) }; return .success
        }
        c.skipForwardCommand.preferredIntervals = [15]
        c.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(15) }; return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let e = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let t = e.positionTime
            Task { @MainActor in self?.seek(to: t) }; return .success
        }
    }
}
