import SwiftUI
import MobileVLCKit

// MARK: - VLC Delegate Bridge

private final class VLCDelegateBridge: NSObject, VLCMediaPlayerDelegate {
    var onStateChanged: ((VLCMediaPlayerState) -> Void)?
    var onPositionChanged: ((Float) -> Void)?

    func mediaPlayerStateChanged(_ notification: Notification) {
        guard let p = notification.object as? VLCMediaPlayer else { return }
        onStateChanged?(p.state)
    }
    func mediaPlayerTimeChanged(_ notification: Notification) {
        guard let p = notification.object as? VLCMediaPlayer else { return }
        onPositionChanged?(p.position)
    }
}

// MARK: - VLC Engine

final class VLCEngine: PlayerEngineBackend {
    let player = VLCMediaPlayer()
    weak var delegate: PlayerEngineDelegate?
    var onPipStopped: (() -> Void)?
    var onPipStarted: (() -> Void)?

    private let bridge = VLCDelegateBridge()
    private let logSniffer = VLCDecoderLogSniffer()
    private var tracksLoaded = false
    private var didDisableSubs = false
    private var shouldDisableSubs = false
    private var didReportInfo = false
    private var isLiveTV = false
    private var liveURL: URL?
    /// Bumped by every play and stop, so a reconnect queued for an earlier stream never fires.
    private var streamGeneration = 0
#if DEBUG
    private var debugOpenStartedAt: CFTimeInterval = 0
    private var debugDidLogPosition = false
#endif

    init() {
        player.delegate = bridge
        VLCLibrary.shared().loggers = [logSniffer]

        bridge.onStateChanged = { [weak self] state in
            DispatchQueue.main.async {
                guard let self else { return }
#if DEBUG
                if self.isLiveTV {
                    print("[ZAP-VLC] state=\(state.rawValue) elapsed=\(CACurrentMediaTime() - self.debugOpenStartedAt)s")
                }
#endif

                // Live TV: reconnect on error or ended
                if self.isLiveTV && (state == .error || state == .ended || state == .stopped) {
                    print("[LIVETV-VLC] state=\(state.rawValue) — reconnecting...")
                    self.delegate?.engineStateChanged(isPlaying: true, isBuffering: true, error: nil)
                    let generation = self.streamGeneration
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                        guard let self, self.isLiveTV, self.streamGeneration == generation else { return }
                        self.player.play()
                    }
                    return
                }

                let playing = self.player.isPlaying
                let error = state == .error ? String(localized: "Playback error", bundle: AppState.currentBundle) : nil
                self.delegate?.engineStateChanged(isPlaying: playing, isBuffering: false, error: error)

                if state == .playing {
                    self.updateTracks()
                    // Force-disable VLC subtitles once after tracks first load
                    if self.shouldDisableSubs && self.tracksLoaded && !self.didDisableSubs {
                        self.didDisableSubs = true
                        self.player.currentVideoSubTitleIndex = -1
                    }
                    // Report engine info once
                    if !self.didReportInfo {
                        self.didReportInfo = true
                        self.delegate?.engineRouteUpdated(self.currentRoute())
                        VLCLibrary.shared().loggers = nil
                    }
                }
            }
        }

        bridge.onPositionChanged = { [weak self] pos in
            DispatchQueue.main.async {
                guard let self else { return }
                let currentMs = self.player.time.intValue
#if DEBUG
                if self.isLiveTV, !self.debugDidLogPosition, currentMs > 0 {
                    self.debugDidLogPosition = true
                    print("[ZAP-VLC] first-position elapsed=\(CACurrentMediaTime() - self.debugOpenStartedAt)s")
                }
#endif
                let durationMs = self.player.media?.length.intValue ?? 0
                self.delegate?.enginePositionChanged(position: pos, currentMs: currentMs, durationMs: durationMs)

                // Stats
                if let media = self.player.media {
                    let s = media.statistics
                    var stats = EngineStats()
                    stats.videoInfo = self.decodedVideoInfo()
                    let inputBitrate = Double(s.inputBitrate)
                    let demuxBitrate = Double(s.demuxBitrate)
                    stats.inputBitrateMbps = inputBitrate * 8 / 1_000_000
                    stats.demuxBitrateMbps = demuxBitrate * 8 / 1_000_000
                    stats.readBytes = max(0, max(Int(s.readBytes), Int(s.demuxReadBytes)))
                    stats.droppedFrames = s.lostPictures
                    stats.decodedFrames = s.decodedVideo
                    stats.displayedPictures = s.displayedPictures
                    stats.lostAudioBuffers = s.lostAudioBuffers
                    // VLC does not expose buffer/playable time — buffer bar unavailable
                    self.delegate?.engineStatsUpdated(stats)
                }
            }
        }
    }

    // MARK: - Playback

    func play(url: URL, startTimeMs: Int32, options: [String: Any]) {
#if DEBUG
        debugOpenStartedAt = CACurrentMediaTime()
        debugDidLogPosition = false
#endif
        tracksLoaded = false
        didDisableSubs = false
        // Each stream picks its own decoder: listen to the log again until it is known.
        didReportInfo = false
        logSniffer.reset()
        VLCLibrary.shared().loggers = [logSniffer]
        delegate?.engineRouteUpdated(EngineRouteInfo(engine: "VLC", player: "libVLC"))
        streamGeneration += 1
        isLiveTV = options["isLiveTV"] as? Bool ?? false
        liveURL = isLiveTV ? url : nil
        let media = VLCMedia(url: url)

        // Apply media options passed from ViewModel
        if let appState = options["appState"] as? AppState,
           let disableSubs = options["disableSubs"] as? Bool {
            applySubtitleAppearance(to: media, appState: appState, disableSubs: disableSubs)
            shouldDisableSubs = disableSubs
        }

        if startTimeMs > 0, options["useStartTime"] as? Bool == true {
            media.addOption(":start-time=\(Double(startTimeMs) / 1000.0)")
        }
        if shouldDisableSubs {
            media.addOption(":sub-track-id=-1")
        }

        // External Live TV lists may require their own User-Agent / Referer.
        if let ua = options["httpUserAgent"] as? String, !ua.isEmpty { media.addOption(":http-user-agent=\(ua)") }
        if let ref = options["httpReferrer"] as? String, !ref.isEmpty { media.addOption(":http-referrer=\(ref)") }

        if isLiveTV {
            media.addOption(":network-caching=3000")
            media.addOption(":live-caching=3000")
            media.addOption(":clock-jitter=0")
        }

        player.media = media
        player.play()
    }

    func stop() {
        // Our own stop is not a dropped stream: no reconnect for it, nor for one already queued.
        // (It used to restart the channel two seconds after closing, and kept the player open.)
        streamGeneration += 1
        isLiveTV = false
        liveURL = nil
        player.stop()
        player.media = nil
    }

    func pause() {
        player.pause()
    }

    func resume() {
        player.play()
    }

    func seek(to position: Float) {
        player.position = position
    }

    func seekTime(ms: Int32) {
        player.time = VLCTime(int: ms)
    }

    func setRate(_ rate: Float) {
        player.rate = rate
    }

    func setVolume(_ value: Int32) {
        player.audio?.volume = value
    }

    func setBrightnessBoost(_ value: Float) {
        let isActive = value > 1.001
        player.adjustFilter.isEnabled = isActive
        if isActive {
            let t = (value - 1.0) / 0.5
            let gamma = 1.0 + t * 2.0
            player.adjustFilter.gamma.value = NSNumber(value: gamma)
        } else {
            player.adjustFilter.gamma.value = NSNumber(value: 1.0)
        }
    }

    // MARK: - Properties

    var currentTimeMs: Int32 { player.time.intValue }
    var duration: Int32 { player.media?.length.intValue ?? 0 }
    var position: Float { player.position }
    var isPlaying: Bool { player.isPlaying }
    var videoSize: CGSize { player.videoSize }

    // MARK: - Tracks

    var subtitleTracks: [(index: Int32, name: String)] {
        let indexes = player.videoSubTitlesIndexes as? [NSNumber] ?? []
        let names = player.videoSubTitlesNames as? [String] ?? []
        return zip(indexes, names).map { (Int32($0.intValue), $1) }
    }

    var audioTracks: [(index: Int32, name: String)] {
        let indexes = player.audioTrackIndexes as? [NSNumber] ?? []
        let names = player.audioTrackNames as? [String] ?? []
        return zip(indexes, names).map { (Int32($0.intValue), $1) }
    }

    var currentSubtitleTrackIndex: Int32 { player.currentVideoSubTitleIndex }
    var currentAudioTrackIndex: Int32 { player.currentAudioTrackIndex }

    func setSubtitleTrack(_ index: Int32) {
        Task.detached { [player] in
            player.currentVideoSubTitleIndex = index
        }
    }

    func setAudioTrack(_ index: Int32) {
        Task.detached { [player] in
            player.currentAudioTrackIndex = index
        }
    }

    func disableEngineSubtitles() {
        shouldDisableSubs = true
        player.currentVideoSubTitleIndex = -1
    }

    func setSubtitleDelay(ms: Int) {
        // VLC subtitle delay is managed externally by SubtitleManager
    }

    func addExternalSubtitle(url: URL) {
        player.addPlaybackSlave(url, type: .subtitle, enforce: false)
    }

    // MARK: - Subtitle Appearance

    func applySubtitleAppearance(appState: AppState, disableSubs: Bool) {
        // This variant is called from PlayerViewModel; the actual VLC media options
        // are applied in the private method when play() is called
    }

    private func applySubtitleAppearance(to media: VLCMedia, appState: AppState, disableSubs: Bool) {
        media.addOption("--file-caching=3000")
        media.addOption("--network-caching=10000")
        if disableSubs {
            media.addOption(":sub-track-id=-1")
            media.addOption("--no-sub-autodetect-file")
            return
        }
        media.addOption(":sub-text-renderer=freetype")
        media.addOption(":freetype-rel-fontsize=\(appState.subtitleFontSize)")
        media.addOption("--freetype-rel-fontsize=\(appState.subtitleFontSize)")
        if appState.subtitleBold {
            media.addOption(":freetype-bold=1")
            media.addOption("--freetype-bold=1")
        }
        let colorInt = appState.subtitleColor == "yellow" ? 0xFFFF00 : 0xFFFFFF
        media.addOption(":freetype-color=\(colorInt)")
        media.addOption("--freetype-color=\(colorInt)")
        if appState.subtitleBackgroundEnabled {
            media.addOption(":freetype-background-opacity=200")
            media.addOption("--freetype-background-opacity=200")
            media.addOption(":freetype-background-color=0")
        }
        media.addOption(":ass-override=2")
    }

    // MARK: - Track Updates

    private func updateTracks() {
        let size = player.videoSize
        if size.width > 0 {
            delegate?.engineVideoSizeChanged(size)
        }

        guard !tracksLoaded else { return }

        let subs = subtitleTracks
        let auds = audioTracks

        if !subs.isEmpty || !auds.isEmpty {
            tracksLoaded = true
        }

        delegate?.engineTracksUpdated(subtitles: subs, audio: auds)
    }

    // MARK: - Engine Label

    private func decodedVideoInfo() -> EngineVideoInfo? {
        guard let tracks = player.media?.tracksInformation as? [[String: Any]],
              let track = tracks.first(where: {
                  ($0[VLCMediaTracksInformationType] as? String) == VLCMediaTracksInformationTypeVideo
              }) else { return nil }
        var info = EngineVideoInfo()
        if let fourcc = track[VLCMediaTracksInformationCodec] as? UInt32 {
            info.codec = VLCMedia.codecName(forFourCC: fourcc, trackType: VLCMediaTracksInformationTypeVideo)
        }
        if let profile = track[VLCMediaTracksInformationCodecProfile] as? Int, profile > 0,
           let level = track[VLCMediaTracksInformationCodecLevel] as? Int, level > 0 {
            info.profile = "P\(profile)/L\(level)"
        }
        let size = player.videoSize
        if size.width > 0 && size.height > 0 {
            info.resolution = "\(Int(size.width))×\(Int(size.height))"
        }
        // VLC does not expose reliable bit-depth/HDR metadata here; leave it unknown.
        return info
    }

    private func currentRoute() -> EngineRouteInfo {
        var info = EngineRouteInfo(engine: "VLC", player: "libVLC")
        switch logSniffer.decoderModule {
        case nil: info.decoder = .unknown
        case "videotoolbox"?: info.decoder = .hardware
        case let module?: info.decoder = .software(module)
        }
        return info
    }

    // MARK: - Video Surface

    @MainActor func makeVideoSurface() -> AnyView {
        AnyView(VLCVideoSurface(player: player))
    }

    // MARK: - Picture-in-Picture

    /// VLCKit's VideoToolbox decoder has no AV1, so AV1 would be decoded in software.
    var allowsAV1Transcode: Bool { false }

    var isPipSupported: Bool { false }
    var isPipActive: Bool { false }
    func startPip() {}
    func stopPip() {}
    func addPipSubtitleLayer() {}
    func removePipSubtitleLayer() {}
    func updatePipSubtitleText(_ text: String) {}

    // MARK: - Capabilities

    var needsDoviTranscode: Bool { true }
    var needsManualResumeSeek: Bool { true }
    var resumeSeekTimeoutMs: Int { 15000 }
    var resumeSeekSettleDelay: TimeInterval { 1.0 }
    var reportsTranscodeTimeRelative: Bool { false }
    var handlesBrightnessBoost: Bool { true }
    var needsContainerRemux: Bool { false }

    /// VLC renders DV with a wrong (pink/green) picture: pure DV is re-encoded by the server.
    var codecProfiles: [[String: Any]] { JellyfinMediaRequestBuilder.noDolbyVisionCodecProfiles }

    /// VLC opens every container; its VideoToolbox decoder covers H.264 and HEVC only
    /// (AV1 goes to dav1d on the CPU, VP9 to avcodec).
    var directPlayProfiles: [[String: String]] {
        [[
            "Container": "mp4,m4v,mov,mkv,webm,ts,m2ts,mpegts,avi",
            "Type": "Video",
            "VideoCodec": JellyfinMediaRequestBuilder.hardwareVideoCodecs(av1: false, vp9: false),
            "AudioCodec": JellyfinMediaRequestBuilder.ffmpegAudioCodecs,
        ]]
    }
}

// MARK: - Decoder Log Sniffer

/// Reads VLC's log to learn which video decoder module it loaded. VLC announces it as
/// `using video decoder module "videotoolbox"` (or "dav1d", "avcodec" ...). The last
/// announcement wins: when VideoToolbox rejects a stream VLC loads another module.
final class VLCDecoderLogSniffer: NSObject, VLCLogging {
    var level: VLCLogLevel = .debug
    // VLC logs from its own threads; the engine reads on the main thread.
    private let lock = NSLock()
    private var module: String?
    var decoderModule: String? { lock.withLock { module } }

    func handleMessage(_ message: String, logLevel: VLCLogLevel, context: VLCLogContext?) {
        let prefix = "using video decoder module \""
        guard let start = message.range(of: prefix) else { return }
        let rest = message[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return }
        let name = rest[..<end].lowercased()
        if !name.isEmpty { lock.withLock { module = name } }
    }

    func reset() {
        lock.withLock { module = nil }
    }
}

// MARK: - Video Surface

struct VLCVideoSurface: UIViewRepresentable {
    let player: VLCMediaPlayer

    func makeUIView(context: Context) -> PassthroughView {
        let view = PassthroughView()
        view.backgroundColor = .black
        player.drawable = view
        return view
    }

    func updateUIView(_ uiView: PassthroughView, context: Context) {}
}

/// Passes all touches through to SwiftUI so gesture modifiers on the ZStack work correctly.
final class PassthroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}
