import SwiftUI
import CoreVideo
import Combine
import MediaPlayer
import AVFoundation
import Darwin.Mach

// MARK: - Now Playing Manager

private final class NowPlayingManager {
    static let shared = NowPlayingManager()

    /// With every start: KSPlayer takes all targets away when one of its players goes.
    func setupRemoteCommands(vm: PlayerViewModel) {
        removeRemoteCommands()
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak vm] _ in
            guard let vm else { return .noActionableNowPlayingItem }
            Task { @MainActor in vm.togglePlayPause() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak vm] _ in
            guard let vm else { return .noActionableNowPlayingItem }
            Task { @MainActor in vm.togglePlayPause() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak vm] _ in
            guard let vm else { return .noActionableNowPlayingItem }
            Task { @MainActor in vm.togglePlayPause() }
            return .success
        }

        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [30]
        center.skipForwardCommand.addTarget { [weak vm] event in
            guard let vm, let e = event as? MPSkipIntervalCommandEvent else { return .noActionableNowPlayingItem }
            Task { @MainActor in vm.skip(seconds: Int(e.interval)) }
            return .success
        }

        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.addTarget { [weak vm] event in
            guard let vm, let e = event as? MPSkipIntervalCommandEvent else { return .noActionableNowPlayingItem }
            Task { @MainActor in vm.skip(seconds: -Int(e.interval)) }
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak vm] event in
            guard let vm, let e = event as? MPChangePlaybackPositionCommandEvent else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                let total = vm.totalSeconds
                guard total > 0 else { return }
                vm.seek(to: Float(e.positionTime / total))
            }
            return .success
        }
    }

    func updateNowPlaying(title: String, artist: String?, duration: Double, elapsed: Double, rate: Float, artwork: MPMediaItemArtwork?) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: rate
        ]
        if let artist { info[MPMediaItemPropertyArtist] = artist }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func clearNowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        removeRemoteCommands()
    }

    private func removeRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.togglePlayPauseCommand.removeTarget(nil)
        center.skipForwardCommand.removeTarget(nil)
        center.skipBackwardCommand.removeTarget(nil)
        center.changePlaybackPositionCommand.removeTarget(nil)
    }
}

extension Notification.Name {
    static let playbackStopped = Notification.Name("playbackStopped")
}

// MARK: - ViewModel

final class PlayerViewModel: ObservableObject, PlayerEngineDelegate {
    /// Plays now. The screen shows another surface when this changes.
    private var engine: PlayerEngineBackend { willSet { if newValue !== engine { objectWillChange.send() } } }
#if canImport(KSPlayer)
    private lazy var appleEngine = AppleEngine()
    private lazy var ffmpegEngine = KSEngine()
#endif
    /// What the engine was last told to play, in case another one has to take over.
    private var stream: (url: URL, options: [String: Any])?

    /// Values that change several times a second while playing. They live in their own
    /// object so a change redraws only the views that show them (progress bar, time label,
    /// stats panel) instead of the whole player screen; see `PlayerLiveState`.
    let live = PlayerLiveState()

    @Published var isLoading = true {
        didSet {
            guard !isLoading else { return }
            heldPicture = nil
#if canImport(KSPlayer)
            // AirPlay may have come or gone meanwhile.
            if oldValue { DispatchQueue.main.async { self.airPlayChanged() } }
#endif
        }
    }
    /// The last picture, kept on screen while the same item starts again in another quality.
    @Published private(set) var heldPicture: UIView?
    /// Set while Apple's own screen shows the film; see `PlayerEngine.apple`.
    @Published private(set) var applePlayer: AVPlayer?
    /// Something Apple's player could not open is playing in the app's screen. It stays there when the
    /// quality or the sound changes: Apple's screen has a quality menu only for some films.
    @Published private(set) var keepsOwnScreen = false
    var usesAppleScreen: Bool { !keepsOwnScreen && appState?.playerEngine == .apple }
    @Published var isPlaying = false
    @Published var error: String?
    var position: Float { get { live.position } set { live.position = newValue } }
    @Published var selectedQuality: VideoQuality = .auto
    @Published var playbackSpeed: Float = 1.0

    func setPlaybackSpeed(_ speed: Float) {
        playbackSpeed = speed
        engine.setRate(speed)
    }

    /// Audio volume boost (100 = normal, 200 = 2× boost).
    @Published var volumeBoost: Int32 = 100

    func setVolumeBoost(_ value: Int32) {
        let clamped = max(100, min(200, value))
        guard clamped != volumeBoost else { return }
        volumeBoost = clamped
        engine.setVolume(clamped)
    }

    /// Video brightness boost via gamma correction (1.0 = normal, 1.5 = max boost).
    @Published var brightnessBoost: Float = 1.0

    func setBrightnessBoost(_ value: Float) {
        let clamped = max(1.0, min(1.5, value))
        guard abs(clamped - brightnessBoost) > 0.001 else { return }
        brightnessBoost = clamped
        engine.setBrightnessBoost(clamped)
    }

    @Published var isPipActive = false { didSet { if isPipActive != oldValue { updatePipSubtitle() } } }
    @Published var isLocal = false
    /// When true, engine subtitle rendering is disabled at media load (JellyGo player manages its own).
    var disableEngineSubtitlesFlag = false
    /// Source shown in the HUD; external channels use their own stream URL.
    var statsBitrateMbps: Double { get { live.statsBitrateMbps } set { live.statsBitrateMbps = newValue } }
    var statsDecodedFrames: Int32 { get { live.statsDecodedFrames } set { live.statsDecodedFrames = newValue } }
    var statsDroppedFrames: Int32 { get { live.statsDroppedFrames } set { live.statsDroppedFrames = newValue } }
    @Published var statsVideoCodec: String = "\u{2014}"
    @Published var statsVideoProfile: String = ""
    @Published var statsVideoResolution: String = ""
    @Published var statsVideoBitDepth: String = ""
    @Published var statsVideoRange: String = "SDR"
    @Published var statsAudioCodec: String = "\u{2014}"
    @Published var statsAudioLabel: String = ""
    @Published var statsContainer: String = "\u{2014}"
    /// Where the stream comes from, also when it is repackaged on this device.
    @Published private(set) var statsAddress = ""
    /// True only when the server re-encodes the video (not for a container-only remux).
    @Published var statsIsTranscoding: Bool = false
    /// How the stream reaches us; drives the playback badge in the stats HUD.
    @Published var statsPlayMethod: PlaybackMethod = .directPlay
    /// Player and decoder the engine really uses (filled in once playback starts).
    @Published var statsRoute = EngineRouteInfo()
    @Published var statsTranscodeReasons: [String] = []
    /// Audio codec of the source file ("DTS"); compared with the decoded audio to tell
    /// whether a server stream converts the sound.
    @Published var statsSourceAudioCodec: String = ""
    /// Bitrate of the source file (video + audio), from PlaybackInfo.
    var statsSourceBitrateMbps: Double = 0
    /// Bit depth of the source video ("10-bit"), from PlaybackInfo.
    var statsSourceBitDepth: String = ""
    @Published var statsIsManualQuality: Bool = false
    var statsReadBytes: Int { get { live.statsReadBytes } set { live.statsReadBytes = newValue } }
    var statsDisplayedPictures: Int32 { get { live.statsDisplayedPictures } set { live.statsDisplayedPictures = newValue } }
    var statsLostAudioBuffers: Int32 { get { live.statsLostAudioBuffers } set { live.statsLostAudioBuffers = newValue } }
    var statsDemuxBitrateMbps: Double { get { live.statsDemuxBitrateMbps } set { live.statsDemuxBitrateMbps = newValue } }
    @Published var statsEngineLabel: String = ""
    var statsCpuUsage: Double { get { live.statsCpuUsage } set { live.statsCpuUsage = newValue } }
    var statsFps: Double { get { live.statsFps } set { live.statsFps = newValue } }
    var statsThermal: ProcessInfo.ThermalState { get { live.statsThermal } set { live.statsThermal = newValue } }
    var bufferedPosition: Double { get { live.bufferedPosition } set { live.bufferedPosition = newValue } }

    @Published var videoSize: CGSize = .zero
    @Published var subtitleTracks: [(index: Int32, name: String)] = []
    @Published var audioTracks: [(index: Int32, name: String)] = []
    @Published private(set) var serverAudioStreams: [JellyfinMediaStream] = []
    @Published private(set) var usesServerAudioTracks = false
    /// AVPlayer plays the original file, which also has audio it cannot play (DTS, TrueHD): the menu
    /// lists every track of the file, and picking one of those makes the server convert it.
    private var picksAudioInFile = false
    @Published var currentSubtitleIndex: Int32 = -1 { didSet { if isPipActive || isOnTelevision { updatePipSubtitle() } } }
    @Published var currentAudioIndex: Int32 = -1

    private(set) var item: JellyfinItem?
    private var appState: AppState?
    private var positionTimer: Task<Void, Never>?
    private var metricsTimer: Task<Void, Never>?
    private var resumeMs: Int32 = 0
    private var didSeekToResume = false
    private var reachedResumePoint = false
    private var lastPositionUpdate: CFTimeInterval = 0
    /// For KSPlayer transcode: HLS stream starts from this offset (ms).
    /// KSPlayer reports time relative to stream start, we add this to get real video time.
    private var transcodeOffsetMs: Int32 = 0
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private var playSessionId: String?
    /// The channel the server keeps open for us. Written down, because nobody closes it if the app is
    /// quit while watching, and many providers allow only one.
    private var liveStreamId: String? {
        didSet {
            guard liveStreamId != oldValue else { return }
            UserDefaults.standard.set(liveStreamId.map { [$0, appState?.serverURL ?? ""] }, forKey: Self.openChannelKey)
            UserDefaults.standard.set(Date(), forKey: Self.openChannelKey + ".seen")
        }
    }
    private static let openChannelKey = "jellygo.openChannel"
    /// Left open by the last run of the app: stream and server. Not if that was a while ago: the
    /// server has noticed by then, and the stream may be someone else's.
    private static var channelLeftOpen: [String]? = {
        guard let seen = UserDefaults.standard.object(forKey: openChannelKey + ".seen") as? Date,
              Date().timeIntervalSince(seen) < 300 else { return nil }
        return UserDefaults.standard.stringArray(forKey: openChannelKey)
    }()
    /// Plays a channel now; another player that wants one stops it first.
    private static weak var channelPlayer: PlayerViewModel?
    /// Changes with every start and stop: a start that sees another value was overtaken.
    private var currentStart = UUID()
    /// The server is still closing the channel watched before.
    private var closingChannel: Task<Void, Never>?
    /// How long to keep asking for a channel whose stream turns out to be dead.
    private var channelDeadline: Date?
    private var mediaSourceId: String?
#if canImport(KSPlayer)
    /// Repackages the MKV being played for AVPlayer on this device.
    private var localRemux: LocalRemux?
    /// A server stream with subtitles added for Apple's screen.
    private var subtitledStream: SubtitledStream?
    private var liveRemux: LiveRemux?
#endif
    /// Items whose local remux failed; they go through the server.
    private var localRemuxFailed: Set<String> = []
    /// A channel whose connection broke, which says nothing about its format: FFmpeg goes on with it,
    /// and the next time it is opened AVPlayer gets it again.
    private var brokenChannel: String?
    /// The picture is on a television.
    @Published private(set) var isOnTelevision = false
    /// The film or channel comes as a stream that an AirPlay receiver can fetch from this device and play itself.
    private var streamsForAirPlay = false
    /// The server converts the picture of that stream, which this device plays as it is.
    private var convertsForTelevision = false
    /// The download being played.
    private var localFile: URL?
    private var airPlayObserver: AnyCancellable?
    private var foregroundObserver: AnyCancellable?
    private var headphonesObserver: AnyCancellable?

    init() {
        _ = Self.channelLeftOpen // before this run writes its own
        if AppState.storedEngine == .vlc {
            engine = VLCEngine()
        } else {
            let ffmpeg = KSEngine()
            engine = ffmpeg
            ffmpegEngine = ffmpeg
        }
        connect(engine)
        // AVPlayer pauses by itself when the headphones go; FFmpeg and VLC would go on through the speaker.
        headphonesObserver = NotificationCenter.default
            .publisher(for: AVAudioSession.routeChangeNotification)
            .filter { $0.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in if let self, self.engine.isPlaying { self.togglePlayPause() } }
#if canImport(KSPlayer)
        airPlayObserver = NotificationCenter.default
            .publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.airPlayChanged() }
        foregroundObserver = NotificationCenter.default
            .publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in self?.localRemux?.appCameBack(); self?.subtitledStream?.appCameBack(); self?.liveRemux?.appCameBack() }
#endif
    }

    private func connect(_ engine: PlayerEngineBackend) {
        engine.delegate = self
        engine.onPipStopped = { [weak self] in
            DispatchQueue.main.async {
                self?.handlePipStopped()
            }
        }
        engine.onPipStarted = { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.isPipActive else { return }
                self.isPipActive = true
            }
        }
#if canImport(KSPlayer)
        (engine as? AppleEngine)?.onExternalPlayback = { [weak self] isActive in
            guard let self else { return }
            if self.isOnTelevision != isActive { self.isOnTelevision = isActive }
            self.airPlayChanged()
            // Drawn there, and by us again afterwards.
            if self.streamsForAirPlay { self.updatePipSubtitle() }
        }
#endif
    }

    // MARK: - Choosing the engine

    /// The setting changed. Only the player of the channels lives long enough to notice.
    func engineSettingChanged() {
        forceStop()
        let wantsVLC = AppState.storedEngine == .vlc
        if wantsVLC != (engine is VLCEngine) { use(wantsVLC ? VLCEngine() : ffmpegEngine) }
    }

    /// Plays with AVPlayer what it can open, and the rest with FFmpeg. VLC plays everything itself.
    private func play(_ url: URL, from startMs: Int32, options: [String: Any]) {
        var options = options
#if canImport(KSPlayer)
        if let hybrid = engine as? HybridEngine {
            let range = options["videoRange"] as? String ?? item?.mediaStreams?.first(where: \.isVideo)?.videoRangeType ?? ""
            let isRepackaged = options["isLiveRemux"] as? Bool == true || options["localRemux"] is LocalRemux
            let isTranscoding = options["isTranscoding"] as? Bool == true
            // A channel the server converts comes as plain HLS: AVPlayer decodes it in hardware with
            // much less work than FFmpeg reading the same stream.
            let opensInAVPlayer = isRepackaged || options["isLiveTV"] as? Bool == true && isTranscoding
                || options["isLiveTV"] as? Bool != true
                && options["avPlayerCannotPlay"] as? Bool != true
                && AVPlayerCompatibility.mayOpen(url, container: options["container"] as? String)
                // FFmpeg does not find its place in a server's stream.
                && (!hybrid.alwaysUsesFFmpeg || isTranscoding || hybrid.needsAVPlayer(videoRange: range))
            options["usesAppleScreen"] = usesAppleScreen
            options["startsWithSubtitles"] = appState?.subtitlesEnabledByDefault
            options["subtitleLanguages"] = appState?.subtitleLanguages
            options["itemId"] = item?.id
            use(opensInAVPlayer ? appleEngine : ffmpegEngine)
        }
#endif
        statsAddress = LiveTvURLMasker.shortAddress(options["source"] as? URL ?? url)
        stream = (url, options)
        engine.play(url: url, startTimeMs: startMs, options: options)
        // Opening another stream closes the window without a word.
        if isPipActive, !engine.isPipActive, !usesAppleScreen { isPipActive = false }
    }

    // MARK: - AirPlay

    private static var isAirPlayRoute: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
    }

    private static var televisionError: String {
        String(localized: "The TV couldn't play this. It must be on the same network as this device.", bundle: AppState.currentBundle)
    }

    /// The name of the television.
    var televisionName: String? {
        AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }?.portName
    }

    /// VLC has no way to a television.
    var canUseAirPlay: Bool {
#if canImport(KSPlayer)
        engine is HybridEngine && item != nil
#else
        false
#endif
    }

#if canImport(KSPlayer)
    /// An AirPlay receiver fetches the film itself, as HLS, and FFmpeg's picture does not get there at all.
    /// So the film opens anew in AVPlayer, from an address of this device in the local network: repackaged
    /// here (`LocalRemux`), or as the server converts it (`SubtitledStream`). Channels do the same with
    /// `LiveRemux`; one it cannot repackage stays with FFmpeg. Back on this device AVPlayer goes on with
    /// the same stream, unless the server converts the picture only for the television.
    private func airPlayChanged() {
        // AVPlayer alone gets along with a speaker.
        let comes = !streamsForAirPlay && (isOnTelevision || !isLoading && engine === ffmpegEngine && Self.isAirPlayRoute)
        let goes = convertsForTelevision && !isLoading && !isOnTelevision && !Self.isAirPlayRoute
        guard canUseAirPlay, error == nil, let item, comes || goes else { return }
        let position = placeToGoOn, wasPlaying = engine.isPlaying || isLoading
#if DEBUG
        routeLog("airplay \(comes ? "begins" : "ended") at \(position / 1000)s")
#endif
        streamsForAirPlay = comes
        convertsForTelevision = false
        positionTimer?.cancel()
        isLoading = true
        isPlaying = false
        // Now: what a television cannot open would be reported as a failure.
        engine.stop()
        closeLocalRemux()
        Task {
            // A channel: closes the connection first, many providers allow only one.
            if item.isChannel { await changeQuality(to: selectedQuality); return }
            if let localFile, let appState {
                LocalPlaybackStore.savePosition(Double(position) / 1000, for: item.id)
                await loadLocal(url: localFile, item: item, appState: appState)
            } else {
                await startPlayback(jellyfinStartTicks: Int64(position) * 10_000, seekMs: position)
            }
            if !wasPlaying, self.item?.id == item.id, engine.isPlaying { togglePlayPause() }
        }
    }
#endif

    private func use(_ next: PlayerEngineBackend) {
        guard next !== engine else { return }
        engine.stop()
        engine.delegate = nil
        engine.onPipStarted = nil
        engine.onPipStopped = nil
        connect(next)
        engine = next
    }

    /// Goes on in another way from the same place. False if there is none left.
    private func recover(from error: String) -> Bool {
        leaveLocalRemux(because: error) || playWithFFmpeg(because: error)
    }

    private var placeToGoOn: Int32 { resumeMs > 0 && !reachedResumePoint ? resumeMs : engine.currentTimeMs }

    /// AVPlayer could not play a stream that FFmpeg opens as well.
    private func playWithFFmpeg(because reason: String) -> Bool {
#if canImport(KSPlayer)
        guard engine === appleEngine, let stream, let item else { return false }
#if DEBUG
        routeLog("AVPlayer given up: \(reason)")
#endif
        let position = placeToGoOn
        resumeMs = position
        didSeekToResume = false
        reachedResumePoint = false
        if position > 0 { isLoading = true }
        var options = stream.options
        options["fellBackFromAVPlayer"] = true
        options["useStartTime"] = position > 0 && options["isTranscoding"] as? Bool != true
        Task {
            // Not from inside the engine's own callback.
            guard self.item?.id == item.id, self.stream?.url == stream.url else { return }
            use(ffmpegEngine)
            engine.play(url: stream.url, startTimeMs: position, options: options)
            if playbackSpeed != 1 { engine.setRate(playbackSpeed) }
        }
        return true
#else
        return false
#endif
    }

    // MARK: - PlayerEngineDelegate

    func engineStateChanged(isPlaying: Bool, isBuffering: Bool, error: String?) {
        // FFmpeg could only go on here, with the sound on the television.
        if error != nil, streamsForAirPlay, isOnTelevision {
            self.error = Self.televisionError
            isLoading = false
            self.isPlaying = false
            return
        }
        if let error, recover(from: error) { return }
        self.isPlaying = isPlaying
        if let error { self.error = error }

        // Update Now Playing rate on play/pause
        updateNowPlayingPlaybackState()

        if isPlaying {
            // Go to the resume position on first play
            if !didSeekToResume && resumeMs > 0 {
                didSeekToResume = true
                if engine.needsManualResumeSeek {
                    engine.seekTime(ms: resumeMs)
                    Task { await hideLoadingOncePlaying(near: resumeMs) }
                } else if engine.isOpeningAtResumePosition {
                    Task { await hideLoadingOncePlaying(near: resumeMs) }
                } else {
                    // The engine already opened at the resume position (KSMEPlayer startPlayTime);
                    // seeking there again cost one more network round trip and ~5 s of waiting.
                    isLoading = false
                }
            }
        }
    }

    /// Keeps the loading overlay until playback moves at the resume position. Seeks land on the
    /// nearest keyframe or HLS segment, seconds away from the target, so "close to the target"
    /// alone left the overlay over a film that was already playing.
    private func hideLoadingOncePlaying(near target: Int32) async {
        let itemId = item?.id
        var last: Int32?
        var waited = 0
        while waited < engine.resumeSeekTimeoutMs {
            try? await Task.sleep(for: .milliseconds(100))
            waited += 100
            guard item?.id == itemId, error == nil else { return }
            let current = engine.currentTimeMs
            guard current > 0, abs(Int(current) - Int(target)) < 15_000 else { last = nil; continue }
            if let last, current > last { break }
            last = current
        }
        let settle = engine.resumeSeekSettleDelay
        if settle > 0 { try? await Task.sleep(for: .seconds(settle)) }
        guard item?.id == itemId else { return }
        isLoading = false
    }

    func enginePositionChanged(position: Float, currentMs: Int32, durationMs: Int32) {
        let now = CACurrentMediaTime()
        guard now - lastPositionUpdate >= 0.25 else { return }
        lastPositionUpdate = now

        if durationMs > 0 && live.durationMs != durationMs {
            live.durationMs = durationMs
        }

        // While opening at a resume point the engine first reports ~0 (before its first
        // frame), which made the time label show 00:00 and then jump. Keep the preset
        // resume position until the engine actually reports a time near it.
        if resumeMs > 0 && !reachedResumePoint {
            guard abs(Int(currentMs) - Int(resumeMs)) < 15_000 else { return }
            reachedResumePoint = true
        }
        self.position = position
    }

    func engineTracksUpdated(subtitles: [(Int32, String)], audio: [(Int32, String)]) {
        subtitleTracks = subtitles
        audioTracks = audio
        if disableEngineSubtitlesFlag && !isPipActive {
            engine.setSubtitleTrack(-1)
        } else {
            currentSubtitleIndex = engine.currentSubtitleTrackIndex
        }
        if !usesServerAudioTracks || picksAudioInFile {
            if let selectedAudioStreamIndex, let track = engineAudioTrack(for: selectedAudioStreamIndex),
               engine.currentAudioTrackIndex != track {
                engine.setAudioTrack(track)
            }
            if !usesServerAudioTracks { currentAudioIndex = engine.currentAudioTrackIndex }
        }
    }

    /// Engine indexes and Jellyfin stream indexes are different namespaces, so match by place.
    /// AVPlayer leaves out some of the tracks it cannot play.
    private func engineAudioTrack(for streamIndex: Int) -> Int32? {
        let tracks = audioTracks.filter { $0.index >= 0 }
        var streams = serverAudioStreams
        if picksAudioInFile, tracks.count != streams.count {
            streams = streams.filter(AVPlayerCompatibility.canPlay(audio:))
            guard tracks.count == streams.count else { return nil }
        }
        guard let place = streams.firstIndex(where: { $0.index == streamIndex }), tracks.indices.contains(place) else { return nil }
        return tracks[place].index
    }

    func engineVideoSizeChanged(_ size: CGSize) {
        if size.width > 0 && size.height > 0 {
            if size != videoSize { videoSize = size }
            let resolution = "\(Int(size.width))×\(Int(size.height))"
            if statsVideoResolution != resolution { statsVideoResolution = resolution }
        }
    }

    func engineStatsUpdated(_ stats: EngineStats) {
        // A server stream guessed as remux: the decoder now tells whether the video was copied.
        if let check = pendingCopyCheck, let video = stats.videoInfo, !video.codec.isEmpty {
            pendingCopyCheck = nil
            let width = Int(video.resolution.split(separator: "×").first ?? "") ?? 0
            let method = PlaybackMethod.confirmed(sourceCodec: check.codec, sourceWidth: check.width,
                                                  decodedCodec: video.codec, decodedWidth: width)
#if DEBUG
            routeLog("decoded \(video.codec) \(video.resolution) vs source \(check.codec) \(check.width) → \(method)")
#endif
            if statsPlayMethod != method { statsPlayMethod = method }
            if statsIsTranscoding != (method == .transcode) { statsIsTranscoding = method == .transcode }
        }
        // What the player actually decodes (a transcode's AAC, not the source's TrueHD).
        if !stats.audioInfo.isEmpty && statsAudioCodec != stats.audioInfo { statsAudioCodec = stats.audioInfo }
        if let video = stats.videoInfo {
            if !video.codec.isEmpty && statsVideoCodec != video.codec { statsVideoCodec = video.codec }
            if statsVideoProfile != video.profile { statsVideoProfile = video.profile }
            if !video.resolution.isEmpty && statsVideoResolution != video.resolution {
                statsVideoResolution = video.resolution
            }
            // A copied stream has the source's bit depth; AVPlayer's track reports 8-bit for
            // 10-bit HEVC, so trust PlaybackInfo unless the server re-encoded the video.
            let bitDepth = statsPlayMethod != .transcode && !statsSourceBitDepth.isEmpty
                ? statsSourceBitDepth : video.bitDepth
            if statsVideoBitDepth != bitDepth { statsVideoBitDepth = bitDepth }
            if statsVideoRange != video.range { statsVideoRange = video.range }
        }
        if abs(statsBitrateMbps - stats.inputBitrateMbps) > 0.01 { statsBitrateMbps = stats.inputBitrateMbps }
        // The stream's bitrate; until the engine measures it, use the file's own bitrate for
        // streams the server does not re-encode.
        let mediaMbps = stats.demuxBitrateMbps > 0 ? stats.demuxBitrateMbps
            : (statsPlayMethod == .transcode ? 0 : statsSourceBitrateMbps)
        if abs(statsDemuxBitrateMbps - mediaMbps) > 0.01 { statsDemuxBitrateMbps = mediaMbps }
        if statsReadBytes != stats.readBytes { statsReadBytes = stats.readBytes }
        if statsDroppedFrames != stats.droppedFrames { statsDroppedFrames = stats.droppedFrames }
        if statsDecodedFrames != stats.decodedFrames { statsDecodedFrames = stats.decodedFrames }
        if statsDisplayedPictures != stats.displayedPictures { statsDisplayedPictures = stats.displayedPictures }
        if statsLostAudioBuffers != stats.lostAudioBuffers { statsLostAudioBuffers = stats.lostAudioBuffers }
        if statsFps != stats.fps.rounded() { statsFps = stats.fps.rounded() }
        // Buffer position: playableTime is absolute (seconds into video the buffer reaches)
        if stats.bufferedSeconds > 0, totalSeconds > 0 {
            let bufPos = min(1, stats.bufferedSeconds / totalSeconds)
            if abs(bufferedPosition - bufPos) > 0.005 { bufferedPosition = bufPos }
        }
    }

    func engineRouteUpdated(_ route: EngineRouteInfo) {
#if DEBUG
        routeLog("engine \(route.label) decoder=\(route.decoder) fellBackFrom=\(route.fellBackFrom ?? "-")")
#endif
        if statsRoute != route { statsRoute = route }
        if statsEngineLabel != route.label { statsEngineLabel = route.label }
        let player = engine.applePlayer
        if applePlayer !== player { applePlayer = player }
    }

    // MARK: - Video Surface

    /// True if engine doesn't handle brightness internally — view should apply visual modifier.
    var needsViewBrightnessBoost: Bool { !engine.handlesBrightnessBoost }

    @MainActor func makeVideoSurface() -> AnyView {
        AnyView(engine.makeVideoSurface().id(ObjectIdentifier(engine)))
    }

    /// Frame for the ambient light behind the video (nil when nothing new / unsupported).
    func ambientFrame() -> CVPixelBuffer? { engine.ambientFrame() }
    var supportsAmbientLight: Bool { engine.supportsAmbientFrames }

    // MARK: - Picture-in-Picture

    var isPipSupported: Bool { engine.isPipSupported }

    func applePipChanged(_ isActive: Bool) {
        engine.isApplePipActive = isActive
        isPipActive = isActive
    }

    func togglePip() {
        if engine.isPipActive {
            isPipActive = false
            engine.stopPip()
        } else {
            isPipActive = true
            engine.startPip()
        }
    }

    /// Called when PiP ends externally (user dismissed PiP or restored to full player).
    /// Don't stop playback here — if user restored, video continues in full player.
    /// If user dismissed, the player view's onDisappear will call stop().
    private func handlePipStopped() {
        guard isPipActive else { return }
        isPipActive = false
    }

    // MARK: - Disable Engine Subtitles

    func disableEngineSubtitles() {
        disableEngineSubtitlesFlag = true
        engine.disableEngineSubtitles()
    }

    /// The app's screen draws the subtitles itself, but iOS takes only the video into the picture in
    /// picture window. While that is open AVPlayer draws them, from the stream.
    private func updatePipSubtitle() {
#if canImport(KSPlayer)
        guard !usesAppleScreen else { return }
        localRemux?.delaySubtitles(-subtitleDelaySecs)
        subtitledStream?.delaySubtitles(-subtitleDelaySecs)
        let shows = (isPipActive || isOnTelevision) && currentSubtitleIndex >= 0 && (localRemux == nil || remuxKnowsSubtitles)
        engine.showPipSubtitle(shows ? currentSubtitleIndex : nil)
#endif
    }

    /// Add CATextLayer subtitle overlay to the video layer for PiP rendering.
    func addPipSubtitleLayer() {
        engine.addPipSubtitleLayer()
    }

    /// Remove CATextLayer subtitle overlay from the video layer after PiP ends.
    func removePipSubtitleLayer() {
        engine.removePipSubtitleLayer()
    }

    /// Update the PiP subtitle text on the CATextLayer.
    func updatePipSubtitleText(_ text: String) {
        engine.updatePipSubtitleText(text)
    }


    // MARK: - Load Local

    /// The server's resume point for a downloaded item, in seconds: fresh from the server when
    /// it can be reached, otherwise what was saved with the download.
    private func serverResumePoint(for item: JellyfinItem, appState: AppState) async -> (seconds: Double, played: Bool, lastPlayed: Date?) {
        var userData = item.userData
        if NetworkMonitor.shared.isConnected, !appState.manualOffline,
           let fresh = try? await JellyfinAPI.shared.getItemDetails(
               serverURL: appState.serverURL, itemId: item.id,
               userId: appState.userId, token: appState.token) {
            userData = fresh.userData
        }
        return (Double(userData?.playbackPositionTicks ?? 0) / 10_000_000, userData?.played == true, userData?.lastPlayed)
    }

    /// "Play from Beginning": the saved place is left alone until the new playback passes it on.
    private var startsOver = false

    func loadLocal(url: URL, item: JellyfinItem, appState: AppState, fromStart: Bool = false) async {
        let start = UUID()
        currentStart = start
        closeLocalRemux()
        let isOpening = self.item?.id != item.id
        if isOpening {
            position = 0
            resumeMs = 0
        }
        localFile = url
        startsOver = fromStart
        self.item = item
        keepsOwnScreen = false
        self.appState = appState
        DispatchQueue.main.async {
            self.isLoading = true
            self.error = nil
            self.isLocal = true
            self.live.durationMs = 0
            self.statsPlayMethod = .local
            self.statsIsTranscoding = false
        }

#if canImport(KSPlayer)
        streamsForAirPlay = canUseAirPlay && (isOnTelevision || Self.isAirPlayRoute)
        convertsForTelevision = false
        if streamsForAirPlay {
            // Watched to the end: start over, as below. Not when the same playback only moves to the television.
            if isOpening, item.userData?.played == true { startsOver = true }
            await playDownloadForAirPlay(url, item: item, appState: appState)
            return
        }
#endif

        play(url, from: 0, options: [
            "appState": appState,
            "disableSubs": disableEngineSubtitlesFlag,
            "useStartTime": false
        ])

        if NetworkMonitor.shared.isConnected {
            await JellyfinAPI.shared.reportPlaybackStart(
                serverURL: appState.serverURL, itemId: item.id, token: appState.token)
        }

        guard currentStart == start else { return }
        // Add external subtitle files (.srt) saved next to the video
        if !disableEngineSubtitlesFlag {
            let downloadsDir = DownloadManager.downloadsDirectory
            let prefix = "\(item.id)_"
            if let files = try? FileManager.default.contentsOfDirectory(atPath: downloadsDir.path) {
                for file in files where file.hasPrefix(prefix) && file.hasSuffix(".srt") {
                    let srtURL = downloadsDir.appendingPathComponent(file)
                    engine.addExternalSubtitle(url: srtURL)
                }
            }
        }

        await waitForPlaying()
        guard currentStart == start else { return }
        if playbackSpeed != 1.0 { engine.setRate(playbackSpeed) }

        // If runTimeTicks is missing (old downloads), read duration from the media file
        if item.runTimeTicks == nil || item.runTimeTicks == 0 {
            let ms = engine.duration
            if ms > 0 {
                let ticks = Int64(ms) * 10_000
                let patched = JellyfinItem(
                    id: item.id, name: item.name, type: item.type,
                    overview: item.overview, productionYear: item.productionYear,
                    communityRating: item.communityRating, criticRating: item.criticRating,
                    runTimeTicks: ticks,
                    seriesName: item.seriesName, seriesId: item.seriesId,
                    seasonName: item.seasonName, indexNumber: item.indexNumber,
                    parentIndexNumber: item.parentIndexNumber,
                    userData: item.userData, imageBlurHashes: item.imageBlurHashes,
                    primaryImageAspectRatio: item.primaryImageAspectRatio,
                    genres: item.genres, officialRating: item.officialRating,
                    taglines: item.taglines, people: item.people,
                    premiereDate: item.premiereDate, mediaStreams: item.mediaStreams,
                    mediaSources: item.mediaSources, childCount: item.childCount,
                    providerIds: item.providerIds,
                    endDate: item.endDate, productionLocations: item.productionLocations, imageTags: item.imageTags, backdropImageTags: item.backdropImageTags,
                    channelNumber: item.channelNumber, currentProgram: item.currentProgram
                )
                self.item = patched
            }
        } else {
            self.item = item
        }

        // Go on from where the user left off: the place saved on this device (offline
        // watching) or the server's, whichever is further. Starting at 0 used to overwrite the
        // server's place, so the item fell out of Continue Watching.
        let savedSecs = LocalPlaybackStore.position(for: item.id)
        let server = await serverResumePoint(for: item, appState: appState)
        guard currentStart == start else { return }
        // Played on this device since: its place counts even if it is an earlier one.
        let watchedHere = LocalPlaybackStore.watchedDates()[item.id].map(Date.init(timeIntervalSince1970:))
        let isNewerHere = savedSecs > 0 && watchedHere.map { $0 > server.lastPlayed ?? .distantFuture } == true
        // Watched to the end (here or anywhere): start over.
        let resumeSecs = startsOver || server.played ? 0 : isNewerHere ? savedSecs : max(savedSecs, server.seconds)
        if resumeSecs > 2 {
            resumeMs = Int32(resumeSecs * 1000)
            engine.seekTime(ms: resumeMs)
            didSeekToResume = true
        }

        DispatchQueue.main.async { self.isLoading = false; self.isPlaying = self.engine.isPlaying }
        startPositionTimer()
        startMetricsTimer()
        setupNowPlaying()
    }

#if canImport(KSPlayer)
    /// A television cannot read a file on this device: it gets it as HLS, or what the server has of the film.
    private func playDownloadForAirPlay(_ file: URL, item: JellyfinItem, appState: AppState) async {
        let start = currentStart
        let seekMs = startsOver ? 0 : Int32(LocalPlaybackStore.position(for: item.id) * 1000)
        let details = DownloadManager.loadItemDetails(itemId: item.id) ?? item
        let source = details.mediaSources?.first
        let streams = (source?.mediaStreams ?? details.mediaStreams ?? []).sorted { $0.index < $1.index }
        // Only a download in original quality has all the tracks and colours the server tells of.
        let isOriginal = DownloadManager.shared.downloads.first { $0.id == item.id }?.quality == VideoQuality.direct.rawValue
        let audio = streams.filter { $0.isAudio && $0.isExternal != true }
        let wanted = audio.first { $0.isDefault == true } ?? audio.first
        let playable = wanted.flatMap { AVPlayerCompatibility.audioToPlay(instead: $0, of: audio, wasChosen: false) }
        let track = isOriginal ? playable.flatMap { playable in audio.firstIndex { $0.index == playable.index } } ?? 0 : 0
        let subtitles = source.map { appleSubtitles(source: $0, item: item, appState: appState, readsFile: false, downloaded: true) } ?? []
        engine.stop()
        let opened = await LocalRemux.open(LocalRemux.Source(
            url: file, audioTrack: track, startSeconds: Double(seekMs) / 1000,
            videoRange: isOriginal ? streams.first(where: \.isVideo)?.videoRangeType ?? "" : "",
            subtitles: subtitles, forAirPlay: true))
        guard currentStart == start else { opened?.stop(); return }
        guard let opened else {
            if NetworkMonitor.shared.isConnected {
                await startPlayback(jellyfinStartTicks: Int64(seekMs) * 10_000, seekMs: seekMs)
            } else {
                error = String(localized: "No playable source found", bundle: AppState.currentBundle)
                isLoading = false
            }
            return
        }
        localRemux = opened
        remuxKnowsSubtitles = true
        opened.onFailure { [weak self] in
            Task { @MainActor in _ = self?.leaveLocalRemux(because: "download unreadable") }
        }
        didSeekToResume = false
        reachedResumePoint = false
        resumeMs = seekMs > 2000 ? Int32(opened.start(for: Double(seekMs) / 1000) * 1000) : 0
        presetPosition(ms: resumeMs)
        play(opened.masterURL, from: resumeMs, options: [
            "appState": appState,
            "disableSubs": disableEngineSubtitlesFlag,
            "useStartTime": resumeMs > 0,
            "source": file,
            "localRemux": opened,
        ])
        await waitForPlaying()
        guard currentStart == start else { return }
        if !engine.isPlaying, error == nil {
            error = Self.televisionError
            isLoading = false
            return
        }
        if playbackSpeed != 1 { engine.setRate(playbackSpeed) }
        if resumeMs <= 0 { isLoading = false }
        isPlaying = engine.isPlaying
        startPositionTimer()
        startMetricsTimer()
        setupNowPlaying()
    }
#endif

    // MARK: - Load Streaming

    func load(item: JellyfinItem, appState: AppState, qualityOverride: VideoQuality? = nil, fromStart: Bool = false) async {
#if DEBUG
        if item.isChannel {
            print("[ZAP] load channel=\(item.name) external=\(ExternalLiveTvID.isExternal(item.id))")
        }
#endif
        self.item = item
        self.appState = appState
        keepsOwnScreen = false
        localFile = nil
        position = 0
        appleSubtitleDelay = 0
        let quality = qualityOverride ?? appState.currentVideoQuality
        selectedQuality = VideoQuality.choices(for: item).contains(quality) ? quality : .auto
        selectedAudioStreamIndex = nil
        usesServerAudioTracks = false
        channelDeadline = nil
        if let brokenChannel { localRemuxFailed.remove(brokenChannel) }
        brokenChannel = nil
        serverAudioStreams = (item.mediaStreams ?? item.mediaSources?.first?.mediaStreams ?? []).filter(\.isAudio)
        mediaSourceId = item.mediaSources?.first?.id
        await MainActor.run {
            self.isLoading = true
            self.error = nil
            self.isLocal = false
            self.live.durationMs = 0
            self.statsReadBytes = 0
        }

        guard !item.isSeries && !item.isSeason else {
            DispatchQueue.main.async { self.error = String(localized: "Select an episode to play", bundle: AppState.currentBundle); self.isLoading = false }
            return
        }

        let resumeTicks = item.isChannel || fromStart ? 0 : (item.userData?.playbackPositionTicks ?? 0)
        let seekMs = Int32(resumeTicks / 10_000)
        await startPlayback(jellyfinStartTicks: resumeTicks, seekMs: seekMs)
    }

    private var selectedAudioStreamIndex: Int? = nil
    /// Source video of a server stream whose remux guess still waits for the decoder's view.
    private var pendingCopyCheck: (codec: String, width: Int)?

    /// Ends the server's stream of the current play session (see `JellyfinAPI.stopEncoding`).
    /// Called before another stream replaces it: new quality, audio track or item.
    private func endServerEncoding() {
        guard let session = playSessionId else { return }
        playSessionId = nil
        guard let appState, NetworkMonitor.shared.isConnected else { return }
        let (serverURL, token) = (appState.serverURL, appState.token)
        Task { await JellyfinAPI.shared.stopEncoding(serverURL: serverURL, playSessionId: session, token: token) }
    }

    // MARK: - Local remux

    private func closeLocalRemux() {
#if canImport(KSPlayer)
        localRemux?.stop()
        localRemux = nil
        subtitledStream?.stop()
        subtitledStream = nil
        liveRemux?.stop()
        liveRemux = nil
#endif
    }

    /// The local remux (or AVPlayer on it) failed: plays on from the same place through the server.
    /// False if nothing was being repackaged here.
    private func leaveLocalRemux(because reason: String) -> Bool {
#if canImport(KSPlayer)
        // Opened for AirPlay it would come back the same way.
        guard localRemux != nil || subtitledStream != nil && !streamsForAirPlay || liveRemux != nil, let item else { return false }
#if DEBUG
        routeLog("local remux given up: \(reason)")
#endif
        // FFmpeg's picture does not reach the television: the channel is opened the same way again.
        if !(item.isChannel && streamsForAirPlay && (isOnTelevision || Self.isAirPlayRoute)) { localRemuxFailed.insert(item.id) }
        let position = placeToGoOn
        positionTimer?.cancel()
        closeLocalRemux()
        isLoading = true
        isPlaying = false
        Task {
            // Not from inside the engine's own callback.
            guard self.item?.id == item.id else { return }
            // A channel: lets the server close its stream first.
            if item.isChannel { await changeQuality(to: selectedQuality); return }
            engine.stop()
            await startPlayback(jellyfinStartTicks: Int64(position) * 10_000, seekMs: position)
        }
        return true
#else
        return false
#endif
    }

#if canImport(KSPlayer)
    /// Starts repackaging a channel on this device. Nil if it has to be played by FFmpeg.
    private func openLiveRemux(_ source: LiveRemux.Source, item: JellyfinItem,
                               deadline: Date = Date().addingTimeInterval(12)) async -> URL? {
        // "Direct" plays the stream untouched, as it does with files.
        guard engine.usesLocalRemux && !selectedQuality.forceDirectPlay || streamsForAirPlay,
              !localRemuxFailed.contains(item.id) else { return nil }
        var source = source
        source.forAirPlay = streamsForAirPlay
        if streamsForAirPlay { source.showsLive = true }
        // Gives back the connection of the channel before: many providers allow only one.
        engine.stop()
        let remux = LiveRemux(source: source)
        liveRemux = remux
        remux.onFailure { [weak self, weak remux] in
            Task { @MainActor in
                guard let self, let remux, self.liveRemux === remux else { return }
                self.brokenChannel = self.localRemuxFailed.contains(item.id) ? nil : item.id
                _ = self.leaveLocalRemux(because: "channel unreadable")
            }
        }
        if await remux.open() { return remux.playlistURL }
        guard liveRemux === remux else { return nil }
        liveRemux = nil
        if remux.didConnect {
            localRemuxFailed.insert(item.id)
        } else if ExternalLiveTvID.isExternal(item.id), Date() < deadline {
            // The provider may not have noticed yet that the last channel was closed.
            try? await Task.sleep(for: .seconds(1))
            guard self.item?.id == item.id, liveRemux == nil else { return nil }
            return await openLiveRemux(source, item: item, deadline: deadline)
        }
        return nil
    }

    /// The file has the subtitle tracks the server told us of, so they can be found by their place.
    private var remuxKnowsSubtitles = false

    /// The text subtitles of a film for Apple's menu, or for picture in picture from the app's screen: there
    /// they go by their stream index and none is on. `readsFile`: those inside the film come from
    /// the data being played, not from the server.
    private func appleSubtitles(source: JellyfinMediaSource, item: JellyfinItem, appState: AppState,
                                readsFile: Bool, downloaded: Bool = false) -> [HLSSubtitle] {
        // "{item}_{language}_{index}.srt"
        let files = downloaded ? (try? FileManager.default.contentsOfDirectory(at: DownloadManager.downloadsDirectory, includingPropertiesForKeys: nil)) ?? [] : []
        func file(_ stream: JellyfinMediaStream) -> URL? {
            files.first { $0.lastPathComponent.hasPrefix("\(item.id)_") && $0.lastPathComponent.hasSuffix("_\(stream.index).srt") }
        }
        let streams = (source.mediaStreams ?? []).filter { $0.isSubtitle && (!downloaded || file($0) != nil) }.sorted { $0.index < $1.index }
        let inFile = streams.filter { $0.isExternal != true }
        let chosen = appState.preferredSubtitles(in: streams).first { !$0.isImageSubtitle }
        var names: [String: Int] = [:]
        return streams.filter { !$0.isImageSubtitle }.map { stream in
            let label = usesAppleScreen ? stream.languageName ?? String(localized: "Subtitles", bundle: AppState.currentBundle) : "\(stream.index)"
            names[label, default: 0] += 1
            let language = usesAppleScreen ? stream.language.map { Locale.LanguageCode($0) } : nil
            let track = readsFile ? inFile.firstIndex { $0.index == stream.index } : nil
            return HLSSubtitle(
                name: names[label]! > 1 ? "\(label) \(names[label]!)" : label,
                language: language.flatMap { $0.identifier == "und" ? nil : $0.identifier(.alpha2) ?? $0.identifier },
                isHearingImpaired: stream.isSDH, isChosen: usesAppleScreen && stream.index == chosen?.index, fileTrack: track,
                requests: track != nil ? [] : downloaded ? file(stream).map { [URLRequest(url: $0)] } ?? [] : ["srt", "vtt", "ass"].compactMap { format in
                    guard let url = DownloadManager.subtitleURL(
                        serverURL: appState.serverURL, itemId: item.id, mediaSourceId: source.id,
                        streamIndex: stream.index, token: appState.token, format: format) else { return nil }
                    var request = URLRequest(url: JellyfinMediaRequestBuilder.strippingTokens(url))
                    request.timeoutInterval = 600
                    request.setValue(JellyfinMediaRequestBuilder.authorizationHeaderValue(token: appState.token),
                                     forHTTPHeaderField: "Authorization")
                    return request
                })
        }
    }

    /// Sound track, quality and subtitle delay for Apple's menu; see `AppleMenu`.
    private func appleMenu(_ streams: [JellyfinMediaStream], playing: Int?, item: JellyfinItem, hasSubtitles: Bool) -> AppleMenu? {
        guard let playing = streams.first(where: { $0.index == playing }) else { return nil }
        let bundle = AppState.currentBundle
        func language(_ stream: JellyfinMediaStream) -> String? {
            stream.language.map { Locale.LanguageCode($0) }.flatMap { $0.identifier == "und" ? nil : $0.identifier(.alpha2) ?? $0.identifier }
        }
        var selectors: [AppleMenu.Selector] = []
        if streams.count > 1 {
            var names: [String: Int] = [:]
            selectors.append(AppleMenu.Selector(
                key: "audio", title: String(localized: "Audio", bundle: bundle),
                choices: streams.map { stream in
                    let label = stream.languageName ?? String(localized: "Audio", bundle: bundle)
                    names[label, default: 0] += 1
                    return AppleMenu.Choice(id: "\(stream.index)", name: names[label]! > 1 ? "\(label) \(names[label]!)" : label,
                                            language: language(stream))
                }, current: "\(playing.index)"))
        }
        // "Direct" is FFmpeg's, which has no place in Apple's screen.
        let qualities = VideoQuality.choices(for: item).filter { !$0.forceDirectPlay }
        selectors.append(AppleMenu.Selector(
            key: "quality", title: String(localized: "Quality", bundle: bundle),
            choices: qualities.map { AppleMenu.Choice(id: $0.rawValue, name: $0.displayName) },
            current: (qualities.contains(selectedQuality) ? selectedQuality : .auto).rawValue))
        if hasSubtitles {
            let locale = locale(appState)
            selectors.append(AppleMenu.Selector(
                key: "delay", title: String(localized: "Subtitle Delay", bundle: bundle),
                choices: AppleMenu.delays.map { delay in
                    let time = Measurement(value: abs(delay), unit: UnitDuration.seconds)
                        .formatted(.measurement(width: .abbreviated, usage: .asProvided).locale(locale))
                    return AppleMenu.Choice(id: "\(Int(delay * 1000))", name: delay == 0 ? String(localized: "Off", bundle: bundle)
                        : delay < 0 ? String(localized: "\(time) earlier", bundle: bundle) : String(localized: "\(time) later", bundle: bundle))
                }, current: "\(Int(appleSubtitleDelay * 1000))"))
        }
        let locales = ["en"] + ([locale(appState)] + Locale.preferredLanguages.map { Locale(identifier: $0) })
            .compactMap { $0.language.languageCode?.identifier }
        return AppleMenu(selectors: selectors, language: language(playing), locales: locales)
    }

    private func locale(_ appState: AppState?) -> Locale { appState?.currentLocale ?? .current }

    private func pickedInApple(_ itemId: String) -> @MainActor (AppleMenu.Pick) -> Void {
        { [weak self] pick in
            guard let self, self.item?.id == itemId, !self.isLoading else { return }
            switch pick {
            case .audio(let index): if self.selectedAudioStreamIndex != index { self.setAudio(index: Int32(index)) }
            case .quality(let name):
                guard let quality = VideoQuality(rawValue: name), quality != self.selectedQuality else { return }
                Task { await self.changeQuality(to: quality) }
            case .delay(let seconds):
                self.appleSubtitleDelay = seconds
                self.localRemux?.delaySubtitles(seconds)
                self.subtitledStream?.delaySubtitles(seconds)
            }
        }
    }

    /// Opens the original file for repackaging on this device. Nil if it has to go through the
    /// server: another container, audio AVPlayer cannot decode, AirPlay, an unusable file.
    private func openLocalRemux(source: JellyfinMediaSource, item: JellyfinItem, appState: AppState,
                                video: JellyfinMediaStream?, audio: JellyfinMediaStream?, audioWasChosen: Bool,
                                seekMs: Int32) async -> (remux: LocalRemux, audio: JellyfinMediaStream)? {
        let containers = (source.container ?? "").lowercased().split(separator: ",")
        guard engine.usesLocalRemux || streamsForAirPlay, !localRemuxFailed.contains(item.id), AVPlayerCompatibility.canPlayRepackaged(video),
              containers.contains("mkv") || containers.contains("webm") || AVPlayerCompatibility.opens(container: source.container),
              !streamsForAirPlay || !AVPlayerCompatibility.mustConvertForTelevision(video),
              let audio, let url = JellyfinAPI.shared.streamURL(
                serverURL: appState.serverURL, itemId: item.id, mediaSourceId: source.id, token: appState.token)
        else { return nil }

        let inFile = (source.mediaStreams ?? []).filter { $0.isAudio && $0.isExternal != true }.sorted { $0.index < $1.index }
        // Fewer than AVPlayer plays from a file: no PCM.
        let copied = Set(JellyfinMediaRequestBuilder.avPlayerAudioCodecs.split(separator: ",").map(String.init))
        guard let track = AVPlayerCompatibility.audioToPlay(
                instead: audio, of: inFile, wasChosen: audioWasChosen,
                isPlayable: { copied.contains($0.codec?.lowercased() ?? "") }),
              let ordinal = inFile.firstIndex(where: { $0.index == track.index }) else { return nil }

        let subtitles = appleSubtitles(source: source, item: item, appState: appState, readsFile: true)
        guard let remux = await LocalRemux.open(LocalRemux.Source(
            url: url, audioTrack: ordinal, startSeconds: Double(seekMs) / 1000,
            videoRange: video?.videoRangeType ?? video?.videoRange ?? "",
            subtitles: subtitles,
            menu: usesAppleScreen ? appleMenu(inFile, playing: track.index, item: item, hasSubtitles: !subtitles.isEmpty) : nil,
            forAirPlay: streamsForAirPlay))
        else { return nil }
        let inFileSubtitles = (source.mediaStreams ?? []).filter { $0.isSubtitle && $0.isExternal != true }.sorted { $0.index < $1.index }
        remuxKnowsSubtitles = remux.subtitleTracks == inFileSubtitles.map(\.isImageSubtitle)
        if usesAppleScreen, !remuxKnowsSubtitles {
            remux.stop()
            return nil
        }
        remux.onFailure { [weak self] in
            Task { @MainActor in _ = self?.leaveLocalRemux(because: "source unreadable") }
        }
        return (remux, track)
    }
#endif

    private func startPlayback(jellyfinStartTicks: Int64, seekMs wantedMs: Int32) async {
        var seekMs = wantedMs
        guard let item, let appState else { return }
        endServerEncoding()
        closeLocalRemux()
        picksAudioInFile = false
        let start = UUID()
        currentStart = start
        if let replaced = liveStreamId {
            // Nobody stopped the channel before, for example because it was in Picture in Picture.
            liveStreamId = nil
            closingChannel = Task {
                await JellyfinAPI.shared.closeLiveStream(
                    serverURL: appState.serverURL, liveStreamId: replaced, token: appState.token)
            }
        }
        if item.isChannel {
            if let other = Self.channelPlayer, other !== self {
                other.forceStop()
                await other.closingChannel?.value
                guard currentStart == start else { return }
            }
            Self.channelPlayer = self
        }

#if canImport(KSPlayer)
        streamsForAirPlay = canUseAirPlay && (isOnTelevision || Self.isAirPlayRoute)
        convertsForTelevision = false
#endif

        // External playlist channel: no PlaybackInfo, no Jellyfin session at all.
        if ExternalLiveTvID.isExternal(item.id) {
            await startExternalPlayback(item: item, appState: appState)
            return
        }

        didSeekToResume = false
        reachedResumePoint = false
        resumeMs = wantedMs
        transcodeOffsetMs = 0
        pendingCopyCheck = nil

        // Pure Dolby Vision (profile 5) has no fallback layer: a raw file in FFmpeg or VLC shows
        // wrong colours. VLC needs the server to re-encode it; KSPlayer lets the server copy it
        // to AVPlayer, which renders DV. Either way it must go through PlaybackInfo, even in Direct.
        let doviRange = item.mediaStreams?.first(where: { $0.isVideo })?.videoRangeType
            ?? item.mediaSources?.first?.mediaStreams?.first(where: { $0.isVideo })?.videoRangeType
        let pureDolbyVision = doviRange == "DOVI"
        let doviNeedsTranscode = pureDolbyVision && engine.needsDoviTranscode

        let isLiveTV = item.isChannel

        // Direct mode: skip PlaybackInfo, stream the file as-is
        // Live TV always uses PlaybackInfo (needs AutoOpenLiveStream)
        if selectedQuality.resolved.forceDirectPlay && !pureDolbyVision && !isLiveTV && !streamsForAirPlay {
            usesServerAudioTracks = false
            guard let directURL = JellyfinAPI.shared.streamURL(
                serverURL: appState.serverURL,
                itemId: item.id,
                // The version the user picked (multi-version items); single-version items
                // use the item id as their media source id.
                mediaSourceId: item.mediaSources?.first?.id ?? item.id,
                token: appState.token
            ) else {
                DispatchQueue.main.async { self.error = String(localized: "No playable source found", bundle: AppState.currentBundle); self.isLoading = false }
                return
            }
            let dpVideo = item.mediaStreams?.first(where: \.isVideo)
            let dpAudio = item.mediaStreams?.first(where: \.isAudio)
            DispatchQueue.main.async {
                self.statsVideoCodec = dpVideo?.codec?.uppercased() ?? "\u{2014}"
                self.statsVideoProfile = dpVideo?.profile ?? ""
                self.statsVideoResolution = "\(dpVideo?.width ?? 0)\u{00D7}\(dpVideo?.height ?? 0)"
                self.statsVideoBitDepth = dpVideo?.bitDepth.map { "\($0)-bit" } ?? ""
                self.statsVideoRange = dpVideo?.videoRangeType ?? dpVideo?.videoRange ?? "SDR"
                self.statsAudioCodec = dpAudio?.codec?.uppercased() ?? "\u{2014}"
                self.statsAudioLabel = dpAudio?.audioLabel ?? dpAudio?.language ?? ""
                self.statsContainer = AVPlayerCompatibility.name(of: item.mediaSources?.first?.container)
                self.statsIsTranscoding = false
                self.statsPlayMethod = .originalFile
                self.statsTranscodeReasons = []
            }

            if seekMs > 0 {
                resumeMs = seekMs
                presetPosition(ms: seekMs)
            } else {
                resumeMs = 0
            }

            play(directURL, from: seekMs, options: [
                "appState": appState,
                "disableSubs": disableEngineSubtitlesFlag,
                "useStartTime": seekMs > 0,
                // Lets the engine skip AVPlayer for containers it cannot open (MKV...).
                "container": item.mediaSources?.first?.container ?? "",
                "avPlayerCannotPlay": AVPlayerCompatibility.cannotPlay(
                    video: dpVideo, audio: item.mediaStreams?.first(where: { $0.isAudio && $0.isDefault == true }) ?? dpAudio)
            ])

            if NetworkMonitor.shared.isConnected {
                await JellyfinAPI.shared.reportPlaybackStart(
                    serverURL: appState.serverURL, itemId: item.id, token: appState.token)
            }
            await waitForPlaying()
            guard currentStart == start else { return }
            if playbackSpeed != 1.0 { engine.setRate(playbackSpeed) }
            if disableEngineSubtitlesFlag { engine.setSubtitleTrack(-1) }
            DispatchQueue.main.async {
                if self.resumeMs <= 0 { self.isLoading = false }
                self.isPlaying = self.engine.isPlaying
            }
            startPositionTimer()
        startMetricsTimer()
            setupNowPlaying()
            return
        }

        if isLiveTV {
            // Providers often allow one connection: the channel before has to give it back first.
            await closingChannel?.value
            if let left = Self.channelLeftOpen {
                Self.channelLeftOpen = nil
                if left.last == appState.serverURL, let id = left.first {
#if DEBUG
                    routeLog("closing the channel the last run left open")
#endif
                    await JellyfinAPI.shared.closeLiveStream(serverURL: appState.serverURL, liveStreamId: id, token: appState.token)
                }
            }
            guard currentStart == start else { return }
            if channelDeadline == nil { channelDeadline = Date().addingTimeInterval(25) }
        }

        do {
            let audioIdx = selectedAudioStreamIndex
            let info = try await JellyfinAPI.shared.getPlaybackInfo(
                serverURL: appState.serverURL,
                itemId: item.id,
                userId: appState.userId,
                token: appState.token,
                startTimeTicks: jellyfinStartTicks,
                maxBitrate: selectedQuality.resolved.maxBitrate,
                externalSubtitles: disableEngineSubtitlesFlag,
                audioStreamIndex: audioIdx,
                mediaSourceId: audioIdx == nil ? nil : self.mediaSourceId,
                forceTranscode: doviNeedsTranscode,
                isLiveTV: isLiveTV,
                videoCodecs: JellyfinMediaRequestBuilder.transcodingVideoCodecs(allowAV1: engine.allowsAV1Transcode && !streamsForAirPlay),
                directPlayProfiles: isLiveTV ? JellyfinMediaRequestBuilder.liveTVDirectPlayProfiles : streamsForAirPlay ? [] : engine.directPlayProfiles,
                codecProfiles: isLiveTV ? [] : streamsForAirPlay ? JellyfinMediaRequestBuilder.eightBitH264CodecProfiles : engine.codecProfiles
            )
            guard currentStart == start else {
                // Closed or replaced meanwhile, and nobody else knows this channel's stream.
                if let opened = info.mediaSources.first?.liveStreamId {
                    await JellyfinAPI.shared.closeLiveStream(
                        serverURL: appState.serverURL, liveStreamId: opened, token: appState.token)
                }
                return
            }
            self.playSessionId = info.playSessionId
            if isLiveTV {
                print("[LIVETV] playSessionId=\(info.playSessionId ?? "nil") mediaSources count: \(info.mediaSources.count)")
                for (i, src) in info.mediaSources.enumerated() {
                    print("[LIVETV] source[\(i)] id=\(src.id) container=\(src.container ?? "nil") liveStreamId=\(src.liveStreamId ?? "nil") transcodingUrl=\(src.transcodingUrl.map { JellyfinMediaRequestBuilder.masked($0).prefix(200) } ?? "nil") supportsDirectPlay=\(src.supportsDirectPlay ?? false) supportsDirectStream=\(src.supportsDirectStream ?? false)")
                }
            }
            guard let source = info.mediaSources.first else {
                DispatchQueue.main.async { self.error = String(localized: "No playable source found", bundle: AppState.currentBundle); self.isLoading = false }
                return
            }

            self.liveStreamId = source.liveStreamId
            self.mediaSourceId = source.id

            let transcodeURL = source.transcodingUrl.flatMap { path in
                path.isEmpty ? nil : JellyfinMediaRequestBuilder.resolve(serverURL: appState.serverURL, pathOrURL: path)
            }
            // Only a manual bitrate or Dolby Vision must come back as a server stream; in
            // Auto the server may answer with direct play (no TranscodingUrl).
            let requiresTranscode = doviNeedsTranscode || selectedQuality.isManualBitrate
            if requiresTranscode && transcodeURL == nil {
                // Do not silently ignore the selected bitrate by playing the original.
                if let lsid = source.liveStreamId {
                    await JellyfinAPI.shared.closeLiveStream(
                        serverURL: appState.serverURL, liveStreamId: lsid, token: appState.token)
                    self.liveStreamId = nil
                }
                self.error = String(localized: "Selected playback quality is unavailable", bundle: AppState.currentBundle)
                self.isLoading = false
                return
            }

            var url: URL

            // Live TV with no TranscodingUrl: direct stream via Jellyfin proxy
            let channelURL = isLiveTV ? Self.channelURL(of: source, item: item, appState: appState) : nil
            if isLiveTV, source.transcodingUrl == nil {
                guard let channelURL else {
                    DispatchQueue.main.async { self.error = String(localized: "No playable source found", bundle: AppState.currentBundle); self.isLoading = false }
                    return
                }
                url = channelURL
                print("[LIVETV] Direct stream URL: \(JellyfinMediaRequestBuilder.masked(url))")
            } else if let transURL = transcodeURL {
                var adjusted = transURL
                // Strip embedded subtitles from transcode URL when we manage subs externally
                if disableEngineSubtitlesFlag,
                   var comps = URLComponents(url: transURL, resolvingAgainstBaseURL: false) {
                    var items = comps.percentEncodedQueryItems ?? []
                    items.removeAll { $0.name == "SubtitleStreamIndex" }
                    // Without a subtitle there is nothing to burn in, so the server can copy the video.
                    items.removeAll { $0.name.caseInsensitiveCompare("SubtitleMethod") == .orderedSame }
                    items.append(URLQueryItem(name: "SubtitleStreamIndex", value: "-1"))
                    comps.percentEncodedQueryItems = items
                    adjusted = comps.url ?? transURL
                }
                // The live-open path can reset AllowVideoStreamCopy. Dolby Vision must be
                // re-encoded (engines cannot render it), so keep copying switched off.
                // A manual bitrate may still copy a source that already fits the cap.
                if doviNeedsTranscode,
                   var comps = URLComponents(url: adjusted, resolvingAgainstBaseURL: false) {
                    var items = comps.percentEncodedQueryItems ?? []
                    items.removeAll { $0.name.caseInsensitiveCompare("AllowVideoStreamCopy") == .orderedSame }
                    items.append(URLQueryItem(name: "AllowVideoStreamCopy", value: "false"))
                    comps.percentEncodedQueryItems = items
                    adjusted = comps.url ?? adjusted
                }
                // Player engines (and HLS segment requests) cannot send our auth header, so the
                // token goes in the query as `ApiKey`. The server-issued URL normally already has
                // one; it is kept as-is, legacy `api_key` is dropped, and foreign origins get none.
                url = JellyfinMediaRequestBuilder.authorizedURL(adjusted, serverURL: appState.serverURL,
                                                                token: appState.token)
            } else if let directURL = JellyfinAPI.shared.streamURL(
                serverURL: appState.serverURL,
                itemId: item.id,
                mediaSourceId: source.id,
                token: appState.token
            ) {
                url = directURL
            } else {
                DispatchQueue.main.async { self.error = String(localized: "No playable source found", bundle: AppState.currentBundle); self.isLoading = false }
                return
            }

            // Jellyfin reports a channel as open even if its source refused it, for example because
            // the provider has not noticed yet that the last channel was closed. If it never saw the
            // channel before, it does not know the codecs then and offers to convert the stream.
            // (Not asked when the server has no stream of its own: that would open a second one.)
            let mayBeDead = transcodeURL == nil || source.path?.contains("/LiveStreamFiles/") == true
                || source.mediaStreams?.contains { $0.isVideo && $0.codec != nil } != true
            if let channelURL, mayBeDead, !(await Self.hasStream(channelURL)) {
                guard currentStart == start else { return }
#if DEBUG
                routeLog("channel has no stream, asking again")
#endif
                if let lsid = source.liveStreamId {
                    self.liveStreamId = nil
                    await JellyfinAPI.shared.closeLiveStream(
                        serverURL: appState.serverURL, liveStreamId: lsid, token: appState.token)
                }
                try? await Task.sleep(for: .milliseconds(300))
                guard currentStart == start else { return }
                if let channelDeadline, Date() < channelDeadline {
                    await startPlayback(jellyfinStartTicks: 0, seekMs: 0)
                } else {
                    self.error = String(localized: "No playable source found", bundle: AppState.currentBundle)
                    self.isLoading = false
                }
                return
            }

            var sourceURL = url
            let streams = source.mediaStreams ?? []
            let videoStream = streams.first(where: { $0.isVideo })
            let sourceAudio = streams.filter(\.isAudio)
            if !sourceAudio.isEmpty { serverAudioStreams = sourceAudio }
            let isTranscoding = transcodeURL != nil
            usesServerAudioTracks = isTranscoding && !serverAudioStreams.isEmpty
            if usesServerAudioTracks {
                let selected = audioIdx ?? source.defaultAudioStreamIndex
                    ?? serverAudioStreams.first(where: { $0.isDefault == true })?.index
                    ?? serverAudioStreams.first?.index
                selectedAudioStreamIndex = selected
                currentAudioIndex = selected.map(Int32.init) ?? -1
            }
            var audioStream = serverAudioStreams.first(where: { $0.index == selectedAudioStreamIndex })
                ?? sourceAudio.first

            // Get transcode reasons from source field or parse from URL
            var reasons = source.transcodeReasons ?? []
            if reasons.isEmpty, let transcodePath = source.transcodingUrl,
               let comps = URLComponents(string: transcodePath),
               let reasonParam = comps.queryItems?.first(where: { $0.name == "TranscodeReasons" })?.value {
                reasons = reasonParam.components(separatedBy: ",")
            }
            // Calculate displayed resolution
            var displayRes = "\(videoStream?.width ?? 0)\u{00D7}\(videoStream?.height ?? 0)"
            if isTranscoding {
                if let transcodePath = source.transcodingUrl,
                   let comps = URLComponents(string: transcodePath) {
                    let params = comps.queryItems ?? []
                    let maxW = params.first(where: { $0.name == "MaxWidth" })?.value.flatMap(Int.init)
                    let maxH = params.first(where: { $0.name == "MaxHeight" })?.value.flatMap(Int.init)
                    let srcW = videoStream?.width ?? 0
                    let srcH = videoStream?.height ?? 0
                    if let maxW, let maxH {
                        displayRes = "\(maxW)\u{00D7}\(maxH)"
                    } else if let maxW, srcW > 0, srcH > 0 {
                        let outW = min(maxW, srcW)
                        let outH = Int(Double(outW) * Double(srcH) / Double(srcW)) & ~1
                        displayRes = "\(outW)\u{00D7}\(outH)"
                    } else if let maxH, srcW > 0, srcH > 0 {
                        let outH = min(maxH, srcH)
                        let outW = Int(Double(outH) * Double(srcW) / Double(srcH)) & ~1
                        displayRes = "\(outW)\u{00D7}\(outH)"
                    }
                }
            }
            let isManual = self.selectedQuality.isManualBitrate
            let capBitrate = self.selectedQuality.maxBitrate
            let exceedsCap = capBitrate.map { cap in (videoStream?.bitRate ?? 0) > cap } ?? false
            // Judge the URL we actually play: it has the server's subtitle burn-in stripped.
            let playedServerURL = isTranscoding ? url.absoluteString : nil
            var method = PlaybackMethod.fromServer(transcodingURL: playedServerURL, reasons: reasons,
                                                   sourceExceedsBitrateCap: exceedsCap)
            pendingCopyCheck = PlaybackMethod.needsDecoderCheck(
                transcodingURL: playedServerURL, reasons: reasons, sourceExceedsBitrateCap: exceedsCap)
                ? (videoStream?.codec ?? "", videoStream?.width ?? 0) : nil
#if canImport(KSPlayer)
            // AVPlayer needs another container: change it here, from the original file. If that fails, the server
            // does it. An MP4 AVPlayer opens as it is
            // needs it too for Apple's screen: quality, subtitle delay and external subtitles are part of the
            // stream. So are the subtitles for picture in picture.
            let opensAsItIs = AVPlayerCompatibility.opens(container: source.container)
                && !AVPlayerCompatibility.cannotPlay(video: videoStream, audio: audioStream)
            let hasTextSubtitles = (source.mediaStreams ?? []).contains { $0.isSubtitle && !$0.isImageSubtitle }
            if method == .remux || method == .directPlay && (!opensAsItIs || usesAppleScreen || hasTextSubtitles), !isManual, !isLiveTV,
               let opened = await openLocalRemux(source: source, item: item, appState: appState, video: videoStream,
                                                 audio: audioStream, audioWasChosen: audioIdx != nil, seekMs: seekMs) {
                guard currentStart == start else { opened.remux.stop(); return }
                localRemux = opened.remux
                sourceURL = JellyfinAPI.shared.streamURL(
                    serverURL: appState.serverURL, itemId: item.id, mediaSourceId: source.id, token: appState.token) ?? url
                url = opened.remux.masterURL
                if seekMs > 0 { seekMs = Int32(opened.remux.start(for: Double(seekMs) / 1000) * 1000) }
                method = .deviceRemux
                usesServerAudioTracks = true
                pendingCopyCheck = nil
                reasons = []
                audioStream = opened.audio
                selectedAudioStreamIndex = opened.audio.index
                currentAudioIndex = Int32(opened.audio.index)
            }
#endif
#if canImport(KSPlayer)
            guard currentStart == start else { return }
            let appleSubtitles = engine is HybridEngine && !isLiveTV
                ? appleSubtitles(source: source, item: item, appState: appState, readsFile: localRemux != nil) : []
            let appleMenu = usesAppleScreen && !isLiveTV
                ? appleMenu(sourceAudio, playing: audioStream?.index, item: item, hasSubtitles: !appleSubtitles.isEmpty) : nil
            if isTranscoding, localRemux == nil, streamsForAirPlay || !localRemuxFailed.contains(item.id) && !Self.isAirPlayRoute,
               let stream = SubtitledStream(
                master: url, subtitles: appleSubtitles, menu: appleMenu,
                duration: Double(item.runTimeTicks ?? 0) / 10_000_000,
                startSeconds: Double(seekMs) / 1000, forAirPlay: streamsForAirPlay) {
                convertsForTelevision = streamsForAirPlay && !exceedsCap
                    && (!AVPlayerCompatibility.canPlayRepackaged(videoStream)
                        || AVPlayerCompatibility.mustConvertForTelevision(videoStream))
                subtitledStream = stream
                url = stream.masterURL
            }
            // The server's own address carries the token.
            if streamsForAirPlay, isTranscoding, !isLiveTV, localRemux == nil, subtitledStream == nil {
                self.error = Self.televisionError
                isLoading = false
                return
            }
#endif
            // The same for an MP4 the server lets us play as it is.
            if method == .directPlay, !isLiveTV, engine.usesLocalRemux, let audio = audioStream,
               sourceAudio.contains(where: { !AVPlayerCompatibility.canPlay(audio: $0) }),
               let track = AVPlayerCompatibility.audioToPlay(instead: audio, of: sourceAudio, wasChosen: audioIdx != nil),
               AVPlayerCompatibility.opens(container: source.container),
               !AVPlayerCompatibility.cannotPlay(video: videoStream, audio: track) {
                picksAudioInFile = true
                usesServerAudioTracks = true
                audioStream = track
                selectedAudioStreamIndex = track.index
                currentAudioIndex = Int32(track.index)
            }
#if DEBUG
            routeLog("caps hevc=\(DeviceDecodeCapabilities.hevc) av1=\(DeviceDecodeCapabilities.av1) vp9=\(DeviceDecodeCapabilities.vp9) quality=\(self.selectedQuality.rawValue)")
            routeLog("profiles=\(engine.directPlayProfiles)")
            routeLog("source container=\(source.container ?? "-") video=\(videoStream?.codec ?? "-")/\(videoStream?.codecTag ?? "-") \(videoStream?.width ?? 0)x\(videoStream?.height ?? 0) \(videoStream?.bitRate ?? 0)bps range=\(videoStream?.videoRangeType ?? "-") audio=\(sourceAudio.map { $0.codec ?? "?" })")
            routeLog("server directPlay=\(source.supportsDirectPlay ?? false) directStream=\(source.supportsDirectStream ?? false) reasons=\(reasons) guess=\(method)")
            if let t = source.transcodingUrl { routeLog("transcodingUrl=\(JellyfinMediaRequestBuilder.masked(t))") }
            if let played = playedServerURL { routeLog("playedUrl=\(JellyfinMediaRequestBuilder.masked(played))") }
            if isTranscoding {
                // The master playlist's variant lines say what the server really sends
                // (CODECS, VIDEO-RANGE, SUPPLEMENTAL-CODECS for Dolby Vision). URI lines carry
                // the token and are not logged.
                let playlistURL = url
                Task.detached {
                    guard let (data, _) = try? await URLSession.shared.data(from: playlistURL),
                          let text = String(data: data, encoding: .utf8) else { return }
                    for line in text.split(separator: "\n") where line.hasPrefix("#EXT-X-STREAM-INF") {
                        await MainActor.run { routeLog("playlist \(line)") }
                    }
                }
            }
#endif
            // Remux copies the video, so the source's video metadata is what gets decoded.
            let videoReencoded = method == .transcode
            let vProfile = videoStream?.profile ?? ""
            let vBitDepth = videoStream?.bitDepth.map { "\($0)-bit" } ?? ""
            let vRange = videoStream?.videoRangeType ?? videoStream?.videoRange ?? "SDR"
            let aLabel = audioStream?.audioLabel ?? audioStream?.language ?? ""
            DispatchQueue.main.async {
                // PlaybackInfo describes the original file, not the encoded output.
                // Wait for decoder metadata instead of displaying source HDR/codec as output.
                self.statsVideoCodec = videoReencoded ? "\u{2014}" : (videoStream?.codec?.uppercased() ?? "\u{2014}")
                self.statsVideoProfile = videoReencoded ? "" : vProfile
                self.statsVideoResolution = videoReencoded ? "" : displayRes
                self.statsVideoBitDepth = videoReencoded ? "" : vBitDepth
                self.statsVideoRange = videoReencoded ? "" : vRange
                // Transcoded audio is re-encoded: show the decoder's codec once known, and drop
                // source-only details like "(Atmos)" from the label.
                self.statsAudioCodec = isTranscoding ? "\u{2014}" : (audioStream?.codec?.uppercased() ?? "\u{2014}")
                self.statsAudioLabel = isTranscoding
                    ? (audioStream?.languageName ?? audioStream?.displayTitle ?? audioStream?.language ?? "")
                    : aLabel
                // "MKV → MP4": the container is changed on this device.
                let container = AVPlayerCompatibility.name(of: source.container)
                self.statsContainer = container + (method == .deviceRemux && container != "MP4" ? " → MP4" : "")
                self.statsIsTranscoding = videoReencoded
                self.statsPlayMethod = method
                self.statsTranscodeReasons = reasons
                self.statsSourceAudioCodec = audioStream?.codec?.uppercased() ?? ""
                self.statsSourceBitrateMbps = Double((videoStream?.bitRate ?? 0) + (audioStream?.bitRate ?? 0)) / 1_000_000
                self.statsSourceBitDepth = vBitDepth
                self.statsIsManualQuality = isManual
            }

            let useStartTime = !isTranscoding && seekMs > 0
            if seekMs > 0 {
                resumeMs = seekMs
                presetPosition(ms: seekMs)
            } else {
                resumeMs = 0
            }
            // KSPlayer transcode: HLS starts from seekMs, engine reports 0-based time
            // transcodeOffsetMs reserved for engines that report HLS time as 0-based
            // Currently disabled — KSPlayer appears to report absolute time on transcode

            if isLiveTV { print("[LIVETV] Playing URL: \(JellyfinMediaRequestBuilder.masked(url))") }
            var isLiveRemux = false
#if canImport(KSPlayer)
            if isLiveTV, !isTranscoding {
                let opened = await openLiveRemux(LiveRemux.Source(url: url, showsLive: usesAppleScreen), item: item)
                guard currentStart == start else { return }
                if let opened {
                    url = opened
                    isLiveRemux = true
                    DispatchQueue.main.async { self.statsPlayMethod = .deviceRemux; self.statsContainer += " → MP4" }
                }
            }
#endif

            var options: [String: Any] = [
                "appState": appState,
                "disableSubs": disableEngineSubtitlesFlag,
                "useStartTime": !isLiveTV && useStartTime,
                "isTranscoding": isTranscoding,
                "isLiveTV": isLiveTV,
                "isLiveRemux": isLiveRemux,
                "source": sourceURL,
                // Lets the engine skip AVPlayer for containers it cannot open (MKV...).
                "container": isTranscoding ? "" : (source.container ?? ""),
                // ...and for files AVPlayer rejects anyway (hev1 HEVC, DTS audio...).
                "avPlayerCannotPlay": !isTranscoding && AVPlayerCompatibility.cannotPlay(video: videoStream, audio: audioStream)
            ]
#if canImport(KSPlayer)
            options["videoRange"] = videoStream?.videoRangeType ?? ""
            if let localRemux { options["localRemux"] = localRemux }
            if usesAppleScreen, !isLiveTV, localRemux != nil || subtitledStream != nil { options["onApplePick"] = pickedInApple(item.id) }
#endif
            play(url, from: isLiveTV ? 0 : seekMs, options: options)
        } catch {
            print("[LIVETV] PlaybackInfo error: \(error)")
            guard currentStart == start else { return }
            DispatchQueue.main.async { self.error = error.localizedDescription; self.isLoading = false }
            return
        }

        if NetworkMonitor.shared.isConnected {
            // Not awaited: a slow answer must not keep the loading overlay over a playing film.
            let (session, live, media) = (playSessionId, liveStreamId, mediaSourceId)
            Task {
                await JellyfinAPI.shared.reportPlaybackStart(
                    serverURL: appState.serverURL, itemId: item.id,
                    playSessionId: session, token: appState.token)
                // Live TV: also send progress with all session IDs to keep transcode alive
                if isLiveTV {
                    await JellyfinAPI.shared.reportLivePlaybackProgress(
                        serverURL: appState.serverURL, itemId: item.id,
                        playSessionId: session, liveStreamId: live,
                        mediaSourceId: media, token: appState.token)
                }
            }
        }

        if disableEngineSubtitlesFlag { engine.setSubtitleTrack(-1) }
        await waitForPlaying()
        guard currentStart == start else { return }
#if canImport(KSPlayer)
        // Neither playing nor failed after all that time. A server may need longer to convert.
        if !engine.isPlaying, isLoading, localRemux != nil || liveRemux != nil, leaveLocalRemux(because: "did not start") { return }
#endif
        if playbackSpeed != 1.0 { engine.setRate(playbackSpeed) }
        if disableEngineSubtitlesFlag { engine.setSubtitleTrack(-1) }
        DispatchQueue.main.async {
            if self.resumeMs <= 0 { self.isLoading = false }
            self.isPlaying = self.engine.isPlaying
        }
        startPositionTimer()
        startMetricsTimer()
        setupNowPlaying()
    }

    // MARK: - External (M3U) channels

    /// Plays an external list's stream URL directly. Nothing is sent to the Jellyfin server
    /// (no PlaybackInfo, no progress/stop reports) and no Jellyfin token is attached.
    private func startExternalPlayback(item: JellyfinItem, appState: AppState) async {
        let start = currentStart
        playSessionId = nil
        liveStreamId = nil
        mediaSourceId = nil
        resumeMs = 0
        guard let playback = ExternalLiveTvStore.shared.playback(forItemId: item.id) else {
            DispatchQueue.main.async {
                self.error = String(localized: "This channel is no longer in your lists.", bundle: AppState.currentBundle)
                self.isLoading = false
            }
            return
        }
        print("[LIVETV] external stream: \(LiveTvURLMasker.mask(playback.url.absoluteString))")
        await MainActor.run {
            self.statsIsTranscoding = false
            self.statsPlayMethod = .directPlay
            self.statsTranscodeReasons = []
        }

        var options: [String: Any] = [
            "appState": appState,
            "disableSubs": disableEngineSubtitlesFlag,
            "useStartTime": false,
            "isTranscoding": false,
            "isLiveTV": true,
            "source": playback.url
        ]
        // Both engines read these: KSPlayer (FFmpeg user_agent / referer), VLC (:http-user-agent / :http-referrer).
        if let ua = playback.userAgent { options["httpUserAgent"] = ua }
        if let ref = playback.referrer { options["httpReferrer"] = ref }
        var url = playback.url
#if canImport(KSPlayer)
        let opened = await openLiveRemux(LiveRemux.Source(url: url, userAgent: playback.userAgent, referrer: playback.referrer, showsLive: usesAppleScreen), item: item)
        guard currentStart == start else { return }
        if let opened {
            url = opened
            options["isLiveRemux"] = true
            statsPlayMethod = .deviceRemux
        }
#endif
        play(url, from: 0, options: options)

        await waitForPlaying()
        guard currentStart == start else { return }
        DispatchQueue.main.async {
            self.isLoading = false
            self.isPlaying = self.engine.isPlaying
        }
        startPositionTimer()
        startMetricsTimer()
        setupNowPlaying()
    }

    /// Address of a channel's stream as the server receives it.
    private static func channelURL(of source: JellyfinMediaSource, item: JellyfinItem, appState: AppState) -> URL? {
        guard let url = JellyfinAPI.shared.streamURL(
            serverURL: appState.serverURL, itemId: item.id, mediaSourceId: source.id, token: appState.token)
        else { return nil }
        // LiveStreamId keeps the session alive.
        guard let id = source.liveStreamId,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "LiveStreamId", value: id)]
        return components.url ?? url
    }

    /// Whether the server really sends something at this address.
    private static func hasStream(_ url: URL) async -> Bool {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        guard let (bytes, response) = try? await URLSession.shared.bytes(for: request) else { return false }
        bytes.task.cancel()
        return ((response as? HTTPURLResponse)?.statusCode ?? 200) < 400
    }

    private func waitForPlaying() async {
        let timeout = (item?.isChannel == true) ? 30_000 : 15_000
        var waited = 0
        while !engine.isPlaying && error == nil && waited < timeout {
            try? await Task.sleep(for: .milliseconds(200))
            waited += 200
        }
    }

    func changeQuality(to quality: VideoQuality) async {
        guard let item else { return }
        let start = UUID()
        currentStart = start
        selectedQuality = quality
        channelDeadline = nil

        // Live TV restarts at the live edge, never at the previous player's clock.
        let currentMs: Int32 = item.isChannel ? 0 : engine.currentTimeMs

        positionTimer?.cancel()
        await MainActor.run {
            if !isLoading {
                if applePlayer == nil { keepsOwnScreen = true }
                heldPicture = engine.stillPicture()
            }
            isLoading = true
            isPlaying = false
            error = nil
        }
        engine.stop()
        closeLocalRemux()

        if item.isChannel, let appState, let lsid = liveStreamId {
            liveStreamId = nil
            await JellyfinAPI.shared.closeLiveStream(
                serverURL: appState.serverURL, liveStreamId: lsid, token: appState.token)
        }

        try? await Task.sleep(for: .milliseconds(500))
        guard currentStart == start else { return }

        let startTicks = Int64(currentMs) * 10_000
        await startPlayback(jellyfinStartTicks: startTicks, seekMs: currentMs)
    }

    func togglePlayPause() {
        if engine.isPlaying {
            engine.pause()
            isPlaying = false
        } else {
            engine.resume()
            isPlaying = true
        }
    }

    func seek(to pos: Float) {
        reachedResumePoint = true
        engine.seek(to: pos)
        DispatchQueue.main.async { self.position = pos }
    }

    /// Jumps to an exact time, as the server's marks give it.
    func seek(seconds: Double) {
        reachedResumePoint = true
        engine.seekTime(ms: Int32(max(0, seconds) * 1000))
        if totalSeconds > 0 {
            let newPos = Float(min(1, max(0, seconds / totalSeconds)))
            DispatchQueue.main.async { self.position = newPos }
        }
    }

    func skip(seconds: Int) {
        reachedResumePoint = true
        let currentMs = Int(engine.currentTimeMs)
        let newMs = max(0, currentMs + seconds * 1000)
        engine.seekTime(ms: Int32(newMs))
        if totalSeconds > 0 {
            let newPos = Float(min(1, max(0, Double(newMs) / 1000.0 / totalSeconds)))
            DispatchQueue.main.async { self.position = newPos }
        }
    }

    @Published var subtitleDelaySecs: Double = 0
    /// Picked in Apple's menu; positive is later. Kept while the film opens anew.
    private var appleSubtitleDelay = 0.0

    func setSubtitle(index: Int32) {
        currentSubtitleIndex = index
        engine.setSubtitleTrack(index)
    }

    func setEngineSubtitleTrack(_ index: Int32) {
        engine.setSubtitleTrack(index)
    }

    func adjustSubtitleDelay(by delta: Double) {
        setSubtitleDelay(subtitleDelaySecs + delta)
    }

    func setSubtitleDelay(_ secs: Double) {
        subtitleDelaySecs = max(-10, min(10, secs))
        if isPipActive || isOnTelevision { updatePipSubtitle() }
    }

    func setAudio(index: Int32) {
        if !usesServerAudioTracks {
            currentAudioIndex = index
            let playable = audioTracks.filter { $0.index >= 0 }
            if let offset = playable.firstIndex(where: { $0.index == index }),
               serverAudioStreams.indices.contains(offset) {
                selectedAudioStreamIndex = serverAudioStreams[offset].index
            }
            engine.setAudioTrack(index)
            return
        }
        guard serverAudioStreams.contains(where: { $0.index == Int(index) }) else { return }
        currentAudioIndex = index
        selectedAudioStreamIndex = Int(index)
        if picksAudioInFile, serverAudioStreams.contains(where: { $0.index == Int(index) && AVPlayerCompatibility.canPlay(audio: $0) }),
           let track = engineAudioTrack(for: Int(index)) {
            engine.setAudioTrack(track)
            return
        }
        Task {
            // Re-negotiate the same quality and source with the selected server audio index.
            await changeQuality(to: selectedQuality)
        }
    }

    // MARK: - Subtitle sources

    /// True once the picture of this item is moving; false if it never starts (or another item
    /// takes its place). A subtitle inside the file waits for this: the server has to read the
    /// whole file to extract it, from the same disk that is feeding the player.
    func waitUntilPlaying(itemId: String) async -> Bool {
        for _ in 0..<600 {
            if Task.isCancelled || error != nil { return false }
            if let item, item.id != itemId { return false }
            if item?.id == itemId, !isLoading { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Gives the player a head start before the server is asked to extract a subtitle.
    func waitForBuffer() async {
        for _ in 0..<20 {
            if Task.isCancelled || bufferedPosition * totalSeconds - currentSeconds >= 20 { return }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    /// Reads a subtitle from the file being played. Nil when the engine cannot (AVPlayer, VLC,
    /// a server stream): then it has to come from the server.
    func embeddedSubtitleReader(for stream: JellyfinMediaStream,
                                in streams: [JellyfinMediaStream]) -> ((Double) -> [SubtitleEntry])? {
        // Jellyfin counts external files too, so match by place among the file's own tracks.
        let own = streams.filter { $0.isSubtitle && $0.isExternal != true }.sorted { $0.index < $1.index }
        guard !stream.isImageSubtitle, let track = own.firstIndex(where: { $0.index == stream.index }) else { return nil }
#if canImport(KSPlayer)
        if let localRemux {
            guard localRemux.subtitleTracks == own.map(\.isImageSubtitle) else { return nil }
            return { [weak localRemux] seconds in
                (localRemux?.subtitleLines(track: track, at: seconds) ?? []).compactMap { line in
                    SubtitleEntry.plainText(line.text).map { SubtitleEntry(index: 0, start: line.start, end: line.end, text: $0) }
                }
            }
        }
#endif
        guard engine.embeddedSubtitleTracks == own.map(\.isImageSubtitle) else { return nil }
        return { [weak self] seconds in self?.engine.embeddedSubtitleLines(track: track, at: seconds) ?? [] }
    }

    /// Force stop playback, killing PiP if active. Used by the close (X) button.
    func forceStop() {
        if isPipActive || engine.isPipActive {
            isPipActive = false
            engine.stopPip()
        }
        stopInternal()
    }

    func stop() {
        // If PiP is active, don't tear down — playback continues in PiP window
        if engine.isPipActive { return }
        stopInternal()
    }

    private func stopInternal() {
        positionTimer?.cancel()
        metricsTimer?.cancel()
        currentStart = UUID()
        engine.stop()
        closeLocalRemux()
        isOnTelevision = false
        NowPlayingManager.shared.clearNowPlaying()
        guard let item, let appState else { return }
        self.item = nil

        let isLive = item.isChannel
        let ticks: Int64
        if isLive {
            ticks = 0
        } else if isLoading && resumeMs > 0 && !reachedResumePoint {
            ticks = Int64(resumeMs) * 10_000
        } else {
            ticks = Int64(Double(position) * Double(effectiveRunTimeTicks))
        }

        let savedSeconds = !isLive && currentSeconds > 2 ? currentSeconds : nil
        if let savedSeconds { LocalPlaybackStore.savePosition(savedSeconds, for: item.id) }

        if ExternalLiveTvID.isExternal(item.id) {
            // External list channel: nothing was opened on the Jellyfin server.
            Task { @MainActor in
                NotificationCenter.default.post(name: .playbackStopped, object: nil)
            }
            return
        }

        let capturedLiveStreamId = self.liveStreamId
        let capturedPlaySessionId = self.playSessionId
        self.playSessionId = nil
        self.liveStreamId = nil
        if isLive, let lsid = capturedLiveStreamId {
            // Releases the tuner. The next channel waits for it.
            closingChannel = Task {
                await JellyfinAPI.shared.closeLiveStream(
                    serverURL: appState.serverURL, liveStreamId: lsid, token: appState.token)
            }
        }
        Task {
            if NetworkMonitor.shared.isConnected {
                let reported = await JellyfinAPI.shared.reportPlaybackStopped(
                    serverURL: appState.serverURL, itemId: item.id,
                    positionTicks: ticks, playSessionId: capturedPlaySessionId, token: appState.token)
                if reported, let savedSeconds { LocalPlaybackStore.markSynced(item.id, seconds: savedSeconds) }
                if let session = capturedPlaySessionId {
                    await JellyfinAPI.shared.stopEncoding(
                        serverURL: appState.serverURL, playSessionId: session, token: appState.token)
                }
            }
            await MainActor.run {
                NotificationCenter.default.post(name: .playbackStopped, object: item.id)
            }
        }
    }

    private func startPositionTimer() {
        positionTimer?.cancel()
        let interval: UInt64 = (item?.isChannel == true) ? 5 : 10
        positionTimer = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let item, let appState else { continue }

                // Live TV: send keepalive progress to prevent server from closing transcode session
                if item.isChannel {
                    self.updateNowPlayingPlaybackState()
                    if NetworkMonitor.shared.isConnected && !ExternalLiveTvID.isExternal(item.id) {
                        UserDefaults.standard.set(Date(), forKey: Self.openChannelKey + ".seen")
                        await JellyfinAPI.shared.reportLivePlaybackProgress(
                            serverURL: appState.serverURL, itemId: item.id,
                            playSessionId: self.playSessionId, liveStreamId: self.liveStreamId,
                            mediaSourceId: self.mediaSourceId, token: appState.token)
                    }
                    continue
                }

                let ticks = Int64(Double(position) * Double(effectiveRunTimeTicks))
                guard ticks > 0 else { continue }
                let secs = Double(ticks) / 10_000_000
                if secs > 2 { LocalPlaybackStore.savePosition(secs, for: item.id) }
                self.updateNowPlayingPlaybackState()
                if NetworkMonitor.shared.isConnected {
                    let reported = await JellyfinAPI.shared.reportPlaybackProgress(
                        serverURL: appState.serverURL, itemId: item.id,
                        positionTicks: ticks, isPaused: !isPlaying,
                        playSessionId: self.playSessionId, token: appState.token)
                    if reported { LocalPlaybackStore.markSynced(item.id, seconds: secs) }
                }
            }
        }
    }

    private func startMetricsTimer() {
        metricsTimer?.cancel()
        metricsTimer = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { break }
                let cpu = PlayerViewModel.processCpuUsage()
                let thermal = ProcessInfo.processInfo.thermalState
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if abs(self.statsCpuUsage - cpu) > 0.5 { self.statsCpuUsage = cpu }
                    if self.statsThermal != thermal { self.statsThermal = thermal }
                }
            }
        }
    }

    /// Returns total CPU usage of this process (all threads) as a percentage.
    private static func processCpuUsage() -> Double {
        var threadList: thread_act_array_t?
        var threadCount = mach_msg_type_number_t(0)
        guard task_threads(mach_task_self_, &threadList, &threadCount) == KERN_SUCCESS,
              let threads = threadList else { return 0 }
        var totalUsage: Double = 0
        for i in 0..<Int(threadCount) {
            var info = thread_basic_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { raw in
                    thread_info(threads[i], thread_flavor_t(THREAD_BASIC_INFO), raw, &count)
                }
            }
            if kr == KERN_SUCCESS && info.flags & TH_FLAGS_IDLE == 0 {
                totalUsage += Double(info.cpu_usage) / Double(TH_USAGE_SCALE) * 100
            }
        }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: threads), vm_size_t(threadCount) * vm_size_t(MemoryLayout<thread_t>.size))
        return totalUsage
    }

    /// Total duration in Jellyfin ticks (10,000 ticks/ms). Prefers item metadata and falls back
    /// to the player engine's reported duration when the source item omitted `RunTimeTicks`
    /// (e.g. search results or lightweight list payloads).
    private var effectiveRunTimeTicks: Int64 {
        if let ticks = item?.runTimeTicks, ticks > 0 { return ticks }
        let engMs = live.durationMs > 0 ? live.durationMs : engine.duration
        return engMs > 0 ? Int64(engMs) * 10_000 : 0
    }

    /// Shows the resume point on the progress bar / time label right away. The engine opens
    /// at that position, but reports its first time only after buffering, so the UI showed
    /// 00:00 for a couple of seconds and then jumped.
    func presetPosition(ms: Int32) {
        let ticks = effectiveRunTimeTicks
        guard ticks > 0, ms > 0 else { return }
        let totalMs = Double(ticks) / 10_000
        position = Float(min(1, Double(ms) / totalMs))
    }

    var currentSeconds: Double {
        let total = totalSeconds
        guard total > 0 else { return 0 }
        return Double(position) * total
    }
    var totalSeconds: Double {
        let ticks = effectiveRunTimeTicks
        guard ticks > 0 else { return 0 }
        return Double(ticks) / 10_000_000
    }
    var itemTitle: String { item?.name ?? "" }

    // MARK: - Now Playing

    func setupNowPlaying() {
        guard let item else { return }
        NowPlayingManager.shared.setupRemoteCommands(vm: self)

        // Build title: "S1 · E3 Episode Name" for episodes, plain name for movies
        let title: String
        let artist: String?
        if item.isEpisode {
            let prefix = EpisodeLabel.tag(season: item.parentIndexNumber, episode: item.indexNumber)
            title = prefix.isEmpty ? item.name : "\(prefix) \(item.name)"
            artist = item.seriesName
        } else {
            title = item.name
            artist = item.productionYear.map { "\($0)" }
        }

        NowPlayingManager.shared.updateNowPlaying(
            title: title,
            artist: artist,
            duration: totalSeconds,
            elapsed: currentSeconds,
            rate: isPlaying ? playbackSpeed : 0,
            artwork: nowPlayingArtwork
        )

        // Fetch artwork asynchronously
        if nowPlayingArtwork == nil, let appState {
            let itemId = item.seriesId ?? item.id
            let serverURL = appState.serverURL
            // External channels use the list's logo; everything else the Jellyfin image API.
            let artworkURL = ExternalLiveTvID.isExternal(item.id)
                ? ExternalLiveTvStore.shared.logoURL(forItemId: item.id)
                : JellyfinAPI.shared.imageURL(serverURL: serverURL, itemId: itemId, maxWidth: 600)
            Task.detached(priority: .utility) { [weak self] in
                guard let url = artworkURL else { return }
                let (data, _) = try await URLSession.shared.data(from: url)
                guard let image = UIImage(data: data) else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                await MainActor.run { [weak self] in
                    self?.nowPlayingArtwork = artwork
                    self?.updateNowPlayingPlaybackState()
                }
            }
        }
    }

    private func updateNowPlayingPlaybackState() {
        guard let item, totalSeconds > 0 else { return }
        let title: String
        let artist: String?
        if item.isEpisode {
            let prefix = EpisodeLabel.tag(season: item.parentIndexNumber, episode: item.indexNumber)
            title = prefix.isEmpty ? item.name : "\(prefix) \(item.name)"
            artist = item.seriesName
        } else {
            title = item.name
            artist = item.productionYear.map { "\($0)" }
        }
        NowPlayingManager.shared.updateNowPlaying(
            title: title,
            artist: artist,
            duration: totalSeconds,
            elapsed: currentSeconds,
            rate: isPlaying ? playbackSpeed : 0,
            artwork: nowPlayingArtwork
        )
    }
}

// MARK: - Live playback values

/// Playback position and running stats. Kept out of `PlayerViewModel`'s own `@Published`
/// properties on purpose: the player screen observes the view model, and these change up to
/// ~10 times a second, which used to re-evaluate the entire player view (profiled: the main
/// thread spent most of its time in SwiftUI updates during playback).
@MainActor
final class PlayerLiveState: ObservableObject {
    @Published var position: Float = 0
    @Published var durationMs: Int32 = 0
    @Published var statsBitrateMbps: Double = 0
    @Published var statsDecodedFrames: Int32 = 0
    @Published var statsDroppedFrames: Int32 = 0
    @Published var statsReadBytes: Int = 0
    @Published var statsDisplayedPictures: Int32 = 0
    @Published var statsLostAudioBuffers: Int32 = 0
    @Published var statsDemuxBitrateMbps: Double = 0  /// Engine info for HUD display (e.g. "VLC · MobileVLCKit" or "KSPlayer · KSMEPlayer · FFmpeg HW")
    @Published var statsCpuUsage: Double = 0  // process CPU % (0–100+)
    @Published var statsFps: Double = 0  // render FPS
    @Published var statsThermal: ProcessInfo.ThermalState = .nominal
    @Published var bufferedPosition: Double = 0  // 0–1 how far buffer extends
}

/// Redraws `content` when the live playback values change, without involving the parent.
struct LivePlaybackView<Content: View>: View {
    @ObservedObject var live: PlayerLiveState
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}
