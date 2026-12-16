#if canImport(KSPlayer)
import SwiftUI
import KSPlayer
import AVFoundation
import AVKit

/// Plays with KSPlayer's FFmpeg player: everything AVPlayer (`AppleEngine`) is not given or cannot play.
final class KSEngine: NSObject, HybridEngine, @unchecked Sendable {
    weak var delegate: PlayerEngineDelegate?
    var onPipStopped: (() -> Void)?
    var onPipStarted: (() -> Void)?

    private var playerLayer: KSPlayerLayer?
    /// Buffer target used for the first start and for seeks (KSMEPlayer waits for half of it).
    private static let quickStartBuffer: TimeInterval = 1.5
    private var shouldDisableSubs = false
    private var _isPlaying = false
    private var _position: Float = 0
    private var _currentTimeMs: Int32 = 0
    private var _durationMs: Int32 = 0
    private var _videoSize: CGSize = .zero
    private var isLiveTV = false
    /// AVPlayer was tried before.
    private var fellBackFromAVPlayer = false
    /// Last route reported to the delegate.
    private var route = EngineRouteInfo(engine: "KSPlayer")
    private var liveStatsTimer: Timer?
    /// What the channel was opened with, to open it anew when its connection hangs.
    private var liveStream: (url: URL, options: [String: Any])?
    private var liveStallWork: DispatchWorkItem?
    /// Only a channel that has played is watched: opening one may take longer by itself.
    private var liveHasPlayed = false
    /// A channel waiting this long for data has a connection that hangs; reopening it
    /// (as the user's refresh did) brings it back within a second or two.
    private static let liveStallLimit: TimeInterval = 6
#if DEBUG
    private var debugOpenStartedAt: CFTimeInterval = 0
    private var debugDidLogVideoDecode = false
    private var debugLastPosition: TimeInterval = -1
    private var debugLastMove: TimeInterval = 0
    private var debugFreezeLogged = false
#endif
    /// Persistent container view — player.view is added/removed dynamically
    private let containerView = PlayerSurfaceView()
    /// Shared KS options instance — kept alive for PiP display-layer toggling.
    private var currentOptions: JellyGoKSOptions?
    /// KVO observation on AVPictureInPictureController.isPictureInPictureActive.
    private var pipObservation: NSKeyValueObservation?
    private let pipSubtitles = PipSubtitles()

    override init() {
        super.init()
        KSOptions.isAutoPlay = true
        KSOptions.isSecondOpen = true
        // Keep keyframe-aligned seeks: accurate seek decodes and discards every frame between
        // the nearest prior keyframe and the target timestamp, which stalls 4K HEVC MKVs with
        // wide keyframe gaps (up to ~10 s) while readThread buffers hundreds of MBs unthrottled.
        KSOptions.isAccurateSeek = false
        KSOptions.canBackgroundPlay = false
        KSOptions.firstPlayerType = KSMEPlayer.self
        KSOptions.audioPlayerType = FFmpegSound.self
        KSOptions.secondPlayerType = KSMEPlayer.self
    }

    // MARK: - Playback

    func play(url: URL, startTimeMs: Int32, options: [String: Any]) {
#if DEBUG
        let requestTime = CACurrentMediaTime()
#endif
        stop()
#if DEBUG
        debugOpenStartedAt = requestTime
        debugDidLogVideoDecode = false
        debugLastPosition = -1
        debugLastMove = requestTime
        debugFreezeLogged = false
        if options["isLiveTV"] as? Bool == true {
            print(String(format: "[ZAP-KS] teardown=%.3fs", CACurrentMediaTime() - requestTime))
        }
#endif

        isLiveTV = options["isLiveTV"] as? Bool ?? false
        liveStream = isLiveTV ? (url, options) : nil
        liveHasPlayed = false
        fellBackFromAVPlayer = options["fellBackFromAVPlayer"] as? Bool == true

        let ksOptions = JellyGoKSOptions()
        // NowPlayingManager does.
        ksOptions.registerRemoteControll = false
        // External Live TV lists may require their own User-Agent / Referer.
        if let ua = options["httpUserAgent"] as? String, !ua.isEmpty { ksOptions.userAgent = ua }
        if let ref = options["httpReferrer"] as? String, !ref.isEmpty { ksOptions.referer = ref }
        if startTimeMs > 0, options["useStartTime"] as? Bool == true {
            ksOptions.startPlayTime = TimeInterval(startTimeMs) / 1000.0
        }

        if isLiveTV {
            ksOptions.isLoopPlay = false
            // Channels stay on FFmpeg's own VideoToolbox path.
            ksOptions.preservesDynamicHDR = false
            // Bound stream-info analysis for live zapping (FFmpeg uses microseconds).
            // Keep the playback buffer independent from the startup analysis budget.
            ksOptions.maxAnalyzeDuration = 1_000_000
            // After a gap: play again once 3 s are in (8 s made every gap 8 s longer).
            ksOptions.preferredForwardBufferDuration = 3
            ksOptions.maxBufferDuration = 30
        } else {
            // KSMEPlayer reads progressive HTTPS through URLSession (system TLS, hardware AES)
            // in reusable byte ranges; see URLSessionAVIOContext.
            ksOptions.useSystemNetworking = true
            var headers: [String: String] = [:]
            if let ua = options["httpUserAgent"] as? String, !ua.isEmpty { headers["User-Agent"] = ua }
            if let ref = options["httpReferrer"] as? String, !ref.isEmpty { headers["Referer"] = ref }
            ksOptions.systemNetworkingHeaders = headers
            // Stream info for files: FFmpeg's default 5 s analysis means reading several MB
            // before the first frame, which takes many seconds on a slow link. Containers
            // like MKV/MP4 describe their streams in the header, so 2 s is plenty.
            ksOptions.maxAnalyzeDuration = 2_000_000
            ksOptions.steadyFirstStart = true
            ksOptions.preferredForwardBufferDuration = Self.quickStartBuffer
        }

        shouldDisableSubs = options["disableSubs"] as? Bool ?? false
        currentOptions = ksOptions
        reportRoute(EngineRouteInfo(engine: "KSPlayer"))
        let layer = KSPlayerLayer(url: url, options: ksOptions, delegate: self)
        self.playerLayer = layer
#if DEBUG
        if isLiveTV {
            print("[ZAP-KS] create elapsed=\(CACurrentMediaTime() - requestTime)s buffer=\(ksOptions.preferredForwardBufferDuration)s max=\(ksOptions.maxBufferDuration)s fastStart=\(ksOptions.isSecondOpen)")
        }
#endif

        // Live TV: poll stats every second since KSPlayer's time callback is unreliable with totalTime=0
        if isLiveTV {
            liveStatsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                guard let self, let layer = self.playerLayer else { return }
                self.pollLiveStats(layer: layer)
            }
        }

        // Observe AVPictureInPictureController.isPictureInPictureActive via KVO
        // to detect PiP start (e.g. auto-PiP from background) and PiP end.
        if let pip = layer.player.pipController {
            pipObservation = pip.observe(\.isPictureInPictureActive, options: [.new]) { [weak self] _, change in
                guard let self, let active = change.newValue else { return }
                DispatchQueue.main.async {
                    if active {
                        // PiP started externally (auto-PiP when app goes to background).
                        // Notify via onPipStarted so ViewModel sets isPipActive = true.
                        self.onPipStarted?()
                    } else {
                        // PiP ended externally (user dismissed PiP window)
                        self.onPipStopped?()
                    }
                }
            }
        }

        // Attach player's rendering view to the persistent container synchronously
        containerView.show(layer.player.view)

        layer.play()
    }

    // MARK: - Ambient light frames

    private var lastAmbientBuffer: ObjectIdentifier?
    private let ambientScaler = AmbientFrameScaler()

    var supportsAmbientFrames: Bool { true }

    /// The last frame KSPlayer's view drew (set on the main thread by its display link).
    func ambientFrame() -> CVPixelBuffer? {
        guard let buffer = ffmpegPlayer?.videoOutput?.pixelBuffer else { return nil }
        // Same frame as last time (paused / between frames): nothing new to sample.
        let ref = ObjectIdentifier(buffer as AnyObject)
        if ref == lastAmbientBuffer { return nil }
        lastAmbientBuffer = ref
        // Hardware-decoded frame: scale it down in hardware. Software-decoded frames
        // (rare codecs) have no CVPixelBuffer and get no ambient light.
        return buffer.cvPixelBuffer.flatMap(ambientScaler.scale)
    }

    private var ffmpegPlayer: KSMEPlayer? { playerLayer?.player as? KSMEPlayer }

    func stop() {
        liveStallWork?.cancel()
        liveStallWork = nil
        liveStatsTimer?.invalidate()
        liveStatsTimer = nil
        removePipSubtitleLayer()
        currentOptions?.pipActive = false
        pipObservation = nil
        playerLayer?.stop()
        playerLayer = nil
        currentOptions = nil
        containerView.show(nil)
        _isPlaying = false
        _position = 0
        _currentTimeMs = 0
        _durationMs = 0
    }

    func pause() {
        playerLayer?.pause()
        _isPlaying = false
    }

    func resume() {
        playerLayer?.play()
        _isPlaying = true
    }

    func seek(to position: Float) {
        let dur = playerLayer?.player.duration ?? 0
        guard dur > 0 else { return }
        let time = TimeInterval(position) * dur
        doSeek(to: time)
    }

    func seekTime(ms: Int32) {
        doSeek(to: TimeInterval(ms) / 1000.0)
    }

    private func doSeek(to time: TimeInterval) {
        guard let layer = playerLayer else { return }
        // KSMEPlayer resumes after a seek once half of preferredForwardBufferDuration is
        // buffered (a fixed threshold, independent of network speed). Use a short one while
        // seeking; restored to the normal value at bufferFinished.
        if !isLiveTV {
            layer.options.preferredForwardBufferDuration = Self.quickStartBuffer
        }
        if layer.player.seekable {
            layer.seek(time: time, autoPlay: true) { _ in }
        } else {
            layer.player.seek(time: time) { [weak self] finished in
                if finished { self?.playerLayer?.play() }
            }
        }
    }

    func setRate(_ rate: Float) {
        playerLayer?.player.playbackRate = rate
    }

    func setVolume(_ value: Int32) {
        // Map from 100-200 (VLC range) to 0.0-2.0 (KSPlayer range)
        playerLayer?.player.playbackVolume = Float(value) / 100.0
    }

    func setBrightnessBoost(_ value: Float) {
        // Apply brightness via screen brightness adjustment.
        // KSPlayer uses AVSampleBufferDisplayLayer which doesn't support gamma filters.
        // The actual screen brightness approach is handled at the view level, same as VLC.
        // This is a no-op; JellyGoPlayerView already manages system brightness for both engines.
    }

    // MARK: - Properties

    var currentTimeMs: Int32 { _currentTimeMs }
    var duration: Int32 { _durationMs }
    var position: Float { _position }
    var isPlaying: Bool { _isPlaying }
    var videoSize: CGSize { _videoSize }

    // MARK: - Tracks

    var subtitleTracks: [(index: Int32, name: String)] {
        guard let tracks = playerLayer?.player.tracks(mediaType: .subtitle) else { return [] }
        return tracks.enumerated().map { (Int32($0.offset), $0.element.name) }
    }

    var audioTracks: [(index: Int32, name: String)] {
        guard let tracks = playerLayer?.player.tracks(mediaType: .audio) else { return [] }
        return tracks.enumerated().map { (Int32($0.offset), $0.element.name) }
    }

    var currentSubtitleTrackIndex: Int32 {
        guard let tracks = playerLayer?.player.tracks(mediaType: .subtitle) else { return -1 }
        if let idx = tracks.firstIndex(where: { $0.isEnabled }) { return Int32(idx) }
        return -1
    }

    var currentAudioTrackIndex: Int32 {
        guard let tracks = playerLayer?.player.tracks(mediaType: .audio) else { return -1 }
        if let idx = tracks.firstIndex(where: { $0.isEnabled }) { return Int32(idx) }
        return -1
    }

    func setSubtitleTrack(_ index: Int32) {
        guard let tracks = playerLayer?.player.tracks(mediaType: .subtitle) else { return }
        for (i, track) in tracks.enumerated() {
            track.isEnabled = (Int32(i) == index)
        }
    }

    func setAudioTrack(_ index: Int32) {
        guard let tracks = playerLayer?.player.tracks(mediaType: .audio) else { return }
        for (i, track) in tracks.enumerated() {
            track.isEnabled = (Int32(i) == index)
        }
        // Seek to current position to flush audio buffer and apply new track immediately
        if let layer = playerLayer {
            let cur = layer.player.currentPlaybackTime
            layer.player.seek(time: cur) { [weak self] finished in
                if finished { self?.playerLayer?.play() }
            }
        }
    }

    // MARK: - Subtitles inside the file

    /// KSMEPlayer demuxes and decodes every text subtitle track of the file while it plays.
    private var ffmpegSubtitleTracks: [FFmpegAssetTrack]? {
        guard let player = ffmpegPlayer else { return nil }
        return player.tracks(mediaType: .subtitle).compactMap { $0 as? FFmpegAssetTrack }
            // Closed captions found inside the video stream are not a track of the file.
            .filter { !$0.codecName.lowercased().hasPrefix("eia_608") }
            .sorted { $0.trackID < $1.trackID }
    }

    var embeddedSubtitleTracks: [Bool]? { ffmpegSubtitleTracks?.map(\.isImageSubtitle) }

    func embeddedSubtitleLines(track: Int, at seconds: Double) -> [SubtitleEntry] {
        guard let tracks = ffmpegSubtitleTracks, tracks.indices.contains(track) else { return [] }
        return tracks[track].search(for: seconds).compactMap { part in
            guard let text = part.text.flatMap({ SubtitleEntry.plainText($0.string) }) else { return nil }
            // A line without a duration stays until the next one; a few seconds is close enough.
            let end = part.end.isFinite ? part.end : part.start + 6
            return SubtitleEntry(index: 0, start: part.start, end: end, text: text)
        }
    }

    func disableEngineSubtitles() {
        shouldDisableSubs = true
        if let tracks = playerLayer?.player.tracks(mediaType: .subtitle) {
            for track in tracks { track.isEnabled = false }
        }
    }

    func setSubtitleDelay(ms: Int) {
        // KSPlayer subtitle delay via SubtitleDataSouce infos
        if let infos = playerLayer?.player.subtitleDataSouce?.infos {
            for info in infos {
                info.delay = TimeInterval(ms) / 1000.0
            }
        }
    }

    func addExternalSubtitle(url: URL) {
        // KSPlayer external subtitle support via subtitle data source
        // External subtitles can be loaded at the KSOptions level before playback
    }

    func applySubtitleAppearance(appState: AppState, disableSubs: Bool) {
        shouldDisableSubs = disableSubs
    }

    // MARK: - Video Surface

    @MainActor func stillPicture() -> UIView? {
        containerView.subviews.isEmpty ? nil : containerView.snapshotView(afterScreenUpdates: false)
    }

    @MainActor func makeVideoSurface() -> AnyView {
        AnyView(PlayerSurface(view: containerView))
    }

    // MARK: - Picture-in-Picture

    var isPipSupported: Bool {
        guard let playerLayer else { return false }
        return playerLayer.player.pipController != nil
    }

    var isPipActive: Bool {
        playerLayer?.player.pipController?.isPictureInPictureActive ?? false
    }

    func startPip() {
        guard let playerLayer, let pip = playerLayer.player.pipController else { return }
        // For KSMEPlayer with Metal rendering: switch to display-layer mode so frames
        // flow through AVSampleBufferDisplayLayer which PiP reads from.
        currentOptions?.pipActive = true
        // Directly call AVPictureInPictureController.startPictureInPicture()
        // instead of going through KSPlayerLayer.isPipActive which sends app to background.
        pip.delegate = playerLayer
        pip.startPictureInPicture()
    }

    func stopPip() {
        currentOptions?.pipActive = false
        if let pip = playerLayer?.player.pipController {
            pip.stopPictureInPicture()
        }
    }

    // MARK: - PiP Subtitles (CATextLayer overlay)

    func addPipSubtitleLayer() {
        if let layer = playerLayer?.player.view?.layer { pipSubtitles.add(to: layer) }
    }
    func removePipSubtitleLayer() { pipSubtitles.remove() }
    func updatePipSubtitleText(_ text: String) { pipSubtitles.update(text) }

    // MARK: - Capabilities

    /// Opened at `startPlayTime` there is nothing to seek.
    var needsManualResumeSeek: Bool { (currentOptions?.startPlayTime ?? 0) <= 0 }
}

// MARK: - KSPlayerLayerDelegate

extension KSEngine: KSPlayerLayerDelegate {
    // KSPlayerLayerDelegate is @MainActor — callbacks arrive on main thread directly
    func player(layer: KSPlayerLayer, state: KSPlayerState) {
#if DEBUG
        if isLiveTV {
            debugLogStartup(layer: layer, event: "state=\(state) current=\(layer === playerLayer)")
        } else {
            debugLogPlayback(layer: layer, event: "state=\(state)")
        }
#endif
        if isLiveTV, layer === playerLayer {
            if state == .bufferFinished { liveHasPlayed = true }
            watchForStall(buffering: state == .buffering && liveHasPlayed)
        }
        switch state {
        case .readyToPlay, .bufferFinished:
            // Back to the normal rebuffer threshold once the quick start/seek has played.
            if state == .bufferFinished, !isLiveTV,
               layer.options.preferredForwardBufferDuration == Self.quickStartBuffer {
                layer.options.preferredForwardBufferDuration = KSOptions.preferredForwardBufferDuration
            }
            _isPlaying = true
            delegate?.engineStateChanged(isPlaying: true, isBuffering: false, error: nil)
            if state == .readyToPlay {
                let subs = subtitleTracks
                let auds = audioTracks
#if DEBUG
                if isLiveTV {
                    print("[ZAP-KS] tracks video=\(layer.player.tracks(mediaType: .video).count) audio=\(auds.count) subtitles=\(subs.count) analyzeLimit=\(layer.options.maxAnalyzeDuration ?? 0)us")
                }
#endif
                delegate?.engineTracksUpdated(subtitles: subs, audio: auds)
                if shouldDisableSubs && !isPipActive {
                    disableEngineSubtitles()
                }
                containerView.makeTransparent()
                let size = layer.player.naturalSize
                if size.width > 0 {
                    _videoSize = size
                    delegate?.engineVideoSizeChanged(size)
                }
                reportRoute(currentRoute(layer: layer))
            }
        case .buffering:
            delegate?.engineStateChanged(isPlaying: _isPlaying, isBuffering: true, error: nil)
        case .paused:
            _isPlaying = false
            delegate?.engineStateChanged(isPlaying: false, isBuffering: false, error: nil)
        case .playedToTheEnd:
            if isLiveTV {
                // Live stream buffer exhausted — reconnect
                print("[LIVETV] playedToTheEnd — reconnecting...")
                delegate?.engineStateChanged(isPlaying: true, isBuffering: true, error: nil)
                layer.play()
            } else {
                _isPlaying = false
                delegate?.engineStateChanged(isPlaying: false, isBuffering: false, error: nil)
            }
        case .error:
            if isLiveTV {
                // Live stream error — attempt reconnect
                print("[LIVETV] error state — reconnecting...")
                delegate?.engineStateChanged(isPlaying: true, isBuffering: true, error: nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    self?.playerLayer?.play()
                }
            } else {
                _isPlaying = false
                delegate?.engineStateChanged(isPlaying: false, isBuffering: false,
                    error: String(localized: "Playback error", bundle: AppState.currentBundle))
            }
        default:
            break
        }
    }

    /// Opens the channel anew when it has waited for data too long.
    private func watchForStall(buffering: Bool) {
        liveStallWork?.cancel()
        liveStallWork = nil
        guard buffering, let stream = liveStream else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.liveStream?.url == stream.url else { return }
#if DEBUG
            routeLog("channel waited \(Int(Self.liveStallLimit)) s for data: opening it again")
#endif
            self.play(url: stream.url, startTimeMs: 0, options: stream.options)
        }
        liveStallWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.liveStallLimit, execute: work)
    }

    func player(layer: KSPlayerLayer, currentTime: TimeInterval, totalTime: TimeInterval) {
        if isLiveTV {
            // Live TV: totalTime is 0 or infinite — report position as 0, duration as 0
            _currentTimeMs = Int32(currentTime * 1000)
            _durationMs = 0
            _position = 0
        } else {
            guard totalTime > 0 else { return }
#if DEBUG
            debugWatchForFreeze(layer: layer, currentTime: currentTime)
#endif
            let currentMs = Int32(currentTime * 1000)
            let durationMs = Int32(totalTime * 1000)
            let pos = Float(currentTime / totalTime)
            _currentTimeMs = currentMs
            _durationMs = durationMs
            _position = pos
            delegate?.enginePositionChanged(position: pos, currentMs: currentMs, durationMs: durationMs)
        }
        // Channels have their own timer for this.
        if !isLiveTV { reportStats(layer: layer) }
    }

    private func reportStats(layer: KSPlayerLayer) {
        refineDecoderFromFrames(layer: layer)
        var stats = EngineStats()
        stats.videoInfo = decodedVideoInfo(layer: layer)
        stats.audioInfo = decodedAudioInfo(layer: layer)
        stats.bufferedSeconds = layer.player.playableTime
        if let info = layer.player.dynamicInfo {
            // Measured from the demuxed packets, i.e. the stream's own bitrate (no network figure here).
            stats.demuxBitrateMbps = Double(info.videoBitrate + info.audioBitrate) / 1_000_000
            stats.readBytes = Int(info.bytesRead)
            stats.droppedFrames = Int32(info.droppedVideoFrameCount + info.droppedVideoPacketCount)
            stats.fps = info.displayFPS
        }
        delegate?.engineStatsUpdated(stats)
    }

    private static func codec(of track: FFmpegAssetTrack) -> String {
        // KSPlayer appends a descriptor profile (e.g. "h264 (Baseline)").
        track.codecName.components(separatedBy: " (").first?.uppercased() ?? ""
    }

    private func currentTrack(_ type: AVFoundation.AVMediaType, layer: KSPlayerLayer) -> FFmpegAssetTrack? {
        let tracks = layer.player.tracks(mediaType: type)
        return (tracks.first(where: { $0.isEnabled }) ?? tracks.first) as? FFmpegAssetTrack
    }

    /// Codec + channel layout of the audio track being played ("AAC 2.0", "EAC3 5.1").
    private func decodedAudioInfo(layer: KSPlayerLayer) -> String {
        guard let track = currentTrack(.audio, layer: layer) else { return "" }
        let codec = Self.codec(of: track)
        let channels = track.formatDescription.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame }
        return codec.isEmpty ? "" : codec + EngineStats.channelLayout(Int(channels ?? 0))
    }

    private func decodedVideoInfo(layer: KSPlayerLayer) -> EngineVideoInfo? {
        guard let track = currentTrack(.video, layer: layer) else { return nil }
        let size = layer.player.naturalSize
        // `track.dynamicRange` says Dolby Vision as soon as the file has it, so start from the
        // base layer; what its frames really carry to the display is added below.
        var range: String
        switch track.formatDescription?.dynamicRange {
        case .sdr?: range = "SDR"
        case .hdr10?: range = "HDR10"
        case .hlg?: range = "HLG"
        case .dolbyVision?: range = "DOVI"
        default: range = ""
        }
        if track.dynamicHDR.contains(.dolby) {
            range = "DOVI"
        } else if track.dynamicHDR.contains(.hdr10Plus) {
            range = "HDR10+"
        }
        // The frame on screen if KSPlayer has it, else what the stream says.
        let bitDepth = ffmpegPlayer?.videoOutput?.pixelBuffer?.bitDepth ?? track.bitDepth
        return EngineVideoInfo(codec: Self.codec(of: track),
                               resolution: size.width > 0 && size.height > 0 ? "\(Int(size.width))×\(Int(size.height))" : "",
                               bitDepth: bitDepth > 0 ? "\(bitDepth)-bit" : "", range: range)
    }

    // MARK: - Route / decoder detection

    private func reportRoute(_ newRoute: EngineRouteInfo) {
        guard newRoute != route else { return }
        route = newRoute
        delegate?.engineRouteUpdated(newRoute)
    }

    /// The decoder in use, from what KSPlayer opened.
    private func currentRoute(layer: KSPlayerLayer) -> EngineRouteInfo {
        EngineRouteInfo(engine: "KSPlayer", player: "FFmpeg",
                        decoder: currentTrack(.video, layer: layer).map { Self.decoder(of: $0) } ?? .unknown,
                        fellBackFrom: fellBackFromAVPlayer ? "AVPlayer" : nil)
    }

    /// The decoder that made the latest frame, as KSPlayer reports it; unknown until there is one.
    private static func decoder(of track: FFmpegAssetTrack) -> VideoDecoderKind {
        guard let decoder = track.videoDecoder else { return .unknown }
        if decoder.isHardware { return .hardware }
        return .software(decoder.name == "libdav1d" ? "dav1d" : decoder.name)
    }

    /// Follows what KSPlayer reports with the frames: it changes when VideoToolbox rejects a
    /// stream (e.g. 10-bit H.264) or has to be given up in the middle of one.
    private func refineDecoderFromFrames(layer: KSPlayerLayer) {
        guard route.player == "FFmpeg",
              let track = layer.player.tracks(mediaType: .video).first(where: { $0.isEnabled }) as? FFmpegAssetTrack
        else { return }
        var refined = route
        refined.decoder = Self.decoder(of: track)
        reportRoute(refined)
    }

    private func pollLiveStats(layer: KSPlayerLayer) {
#if DEBUG
        if !debugDidLogVideoDecode, layer.options.decodeVideoTime > 0 {
            debugDidLogVideoDecode = true
            debugLogStartup(layer: layer, event: "first-video-decoded")
        }
#endif
        reportStats(layer: layer)
    }

#if DEBUG
    private func debugLogPlayback(layer: KSPlayerLayer, event: String) {
        let info = layer.player.dynamicInfo
        routeLog(String(format: "play %@ t=%.1f +%.1fs buffered=%.1fs read=%.1fMB dropped=%d", event,
                        layer.player.currentPlaybackTime, CACurrentMediaTime() - debugOpenStartedAt,
                        layer.player.playableTime - layer.player.currentPlaybackTime,
                        Double(info?.bytesRead ?? 0) / 1_000_000,
                        Int((info?.droppedVideoFrameCount ?? 0) + (info?.droppedVideoPacketCount ?? 0))))
    }

    /// Writes down when the position stands still although the player says it is playing.
    private func debugWatchForFreeze(layer: KSPlayerLayer, currentTime: TimeInterval) {
        let now = CACurrentMediaTime()
        if currentTime != debugLastPosition || layer.state == .paused {
            if debugFreezeLogged {
                debugLogPlayback(layer: layer, event: String(format: "moves again after %.1fs", now - debugLastMove))
            }
            debugLastPosition = currentTime
            debugLastMove = now
            debugFreezeLogged = false
        } else if !debugFreezeLogged, now - debugLastMove > 1 {
            debugFreezeLogged = true
            debugLogPlayback(layer: layer, event: "STANDS STILL state=\(layer.state)")
        }
    }

    private func debugLogStartup(layer: KSPlayerLayer, event: String) {
        let o = layer.options
        func elapsed(_ end: Double, since start: Double) -> String {
            guard start > 0, end >= start else { return "pending" }
            return String(format: "%.3fs", end - start)
        }
        let opened = elapsed(o.openTime, since: o.prepareTime)
        let analyzed = elapsed(o.findTime, since: o.openTime)
        let decoded = elapsed(o.decodeVideoTime, since: o.findTime)
        let total = elapsed(CACurrentMediaTime(), since: debugOpenStartedAt)
        print("[ZAP-KS] \(event) total=\(total) open=\(opened) analyze=\(analyzed) videoDecode=\(decoded) playable=\(layer.player.playableTime)s")
    }
#endif

    func player(layer: KSPlayerLayer, finish error: Error?) {
        if let error {
            #if DEBUG
            #endif
            if isLiveTV {
                // Live stream finish with error — attempt reconnect
                print("[LIVETV] finish error: \(error.localizedDescription) — reconnecting...")
                delegate?.engineStateChanged(isPlaying: true, isBuffering: true, error: nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    self?.playerLayer?.play()
                }
            } else {
                delegate?.engineStateChanged(isPlaying: false, isBuffering: false, error: error.localizedDescription)
            }
        }
    }

    func player(layer: KSPlayerLayer, bufferedCount: Int, consumeTime: TimeInterval) {}
}

// MARK: - Custom KSOptions (force HW decode, skip rotation SW fallback)

final class JellyGoKSOptions: KSOptions {
    /// When true, routes frames through AVSampleBufferDisplayLayer for PiP support.
    nonisolated(unsafe) var pipActive = false
    /// Read progressive HTTPS files through URLSession (system TLS) instead of FFmpeg's
    /// software TLS. See `URLSessionAVIOContext`.
    nonisolated(unsafe) var useSystemNetworking = false
    /// Files (not live): start the first playback like a seek — once ~1.5 s is buffered —
    /// instead of after just two frames. The two-frame start played ~0.5 s and then
    /// stalled for 2-3 s while the buffer filled up.
    nonisolated(unsafe) var steadyFirstStart = false

    nonisolated override func playable(capacitys: [CapacityProtocol], isFirst: Bool, isSeek: Bool) -> LoadingState {
        if steadyFirstStart && isFirst {
            return super.playable(capacitys: capacitys, isFirst: false, isSeek: true)
        }
        return super.playable(capacitys: capacitys, isFirst: isFirst, isSeek: isSeek)
    }
    nonisolated(unsafe) var systemNetworkingHeaders: [String: String] = [:]

    nonisolated override func process(url: URL) -> AbstractAVIOContext? {
        guard useSystemNetworking, url.scheme?.lowercased() == "https" else { return nil }
        // HLS: FFmpeg opens every segment itself, so only the playlist would go through us.
        let path = url.path.lowercased()
        guard !path.hasSuffix(".m3u8"), !path.hasSuffix(".m3u") else { return nil }
        return URLSessionAVIOContext(url: url, headers: systemNetworkingHeaders)
    }

    nonisolated override init() {
        super.init()
        autoRotate = false
        autoSelectEmbedSubtitle = false
    }

    /// How many frames in a row came late for the sound.
    private nonisolated(unsafe) var lateFrames = 0
#if DEBUG
    private nonisolated(unsafe) var debugLag: (sum: Double, count: Int, dropped: Int, since: CFTimeInterval) = (0, 0, 0, 0)
#endif

    /// KSPlayer leaves the picture up to four frames behind the sound (166 ms in a film), and as the
    /// display runs at the film's own rate it never catches up by itself. Skip single frames until it has.
    nonisolated override func videoClockSync(main: KSClock, nextVideoTime: TimeInterval, fps: Double,
                                             frameCount: Int) -> (Double, ClockProcessType) {
        var (ahead, action) = super.videoClockSync(main: main, nextVideoTime: nextVideoTime, fps: fps, frameCount: frameCount)
        guard case .next = action else {
            if case .remain = action {} else { lateFrames = 0 }
            return (ahead, action)
        }
        lateFrames = ahead < -0.75 / fps ? lateFrames + 1 : 0
        // The clock jumps a little with every block of sound: only a lasting delay counts.
        if lateFrames >= 5, frameCount > 1 {
            lateFrames = 0
            action = .dropNextFrame
        }
#if DEBUG
        debugLag.sum += ahead
        debugLag.count += 1
        if case .dropNextFrame = action { debugLag.dropped += 1 }
        let now = CACurrentMediaTime()
        if now - debugLag.since > 3 {
            routeLog(String(format: "sync picture %+.0f ms to the sound at %.2f fps, %d skipped", debugLag.sum / Double(debugLag.count) * 1000, fps, debugLag.dropped))
            debugLag = (0, 0, 0, now)
        }
#endif
        return (ahead, action)
    }

    /// Always route frames through AVSampleBufferDisplayLayer so PiP is ready instantly.
    /// This ensures PiP works on first tap and when app goes to background (auto-PiP).
    /// Metal renderer is not used; display layer handles all rendering.
    nonisolated override func isUseDisplayLayer() -> Bool {
        true
    }

    /// Apple's decoder takes no interlaced H.264 (most broadcast channels), so FFmpeg decodes those on
    /// the processor whatever we ask, and KSPlayer adds a deinterlacer. Keep it, as bwdif: about three
    /// times quicker than yadif here, and sharper.
    nonisolated override func process(assetTrack: some MediaPlayerTrack) {
        super.process(assetTrack: assetTrack)
        videoFilters = videoFilters.map { $0.hasPrefix("yadif=") ? "bwdif=" + $0.dropFirst("yadif=".count) : $0 }
    }
}

#else

import SwiftUI

/// Stub KSEngine when KSPlayer SPM package is not available.
final class KSEngine: NSObject, PlayerEngineBackend {
    weak var delegate: PlayerEngineDelegate?
    var onPipStopped: (() -> Void)?
    var onPipStarted: (() -> Void)?

    func play(url: URL, startTimeMs: Int32, options: [String: Any]) {
        DispatchQueue.main.async {
            self.delegate?.engineStateChanged(isPlaying: false, isBuffering: false,
                error: "KSPlayer is not installed. Add it via Xcode Package Dependencies.")
        }
    }

    func stop() {}
    func pause() {}
    func resume() {}
    func seek(to position: Float) {}
    func seekTime(ms: Int32) {}
    func setRate(_ rate: Float) {}
    func setVolume(_ value: Int32) {}
    func setBrightnessBoost(_ value: Float) {}

    var currentTimeMs: Int32 { 0 }
    var duration: Int32 { 0 }
    var position: Float { 0 }
    var isPlaying: Bool { false }
    var videoSize: CGSize { .zero }

    var subtitleTracks: [(index: Int32, name: String)] { [] }
    var audioTracks: [(index: Int32, name: String)] { [] }
    var currentSubtitleTrackIndex: Int32 { -1 }
    var currentAudioTrackIndex: Int32 { -1 }
    func setSubtitleTrack(_ index: Int32) {}
    func setAudioTrack(_ index: Int32) {}
    func disableEngineSubtitles() {}
    func setSubtitleDelay(ms: Int) {}
    func addExternalSubtitle(url: URL) {}
    func applySubtitleAppearance(appState: AppState, disableSubs: Bool) {}

    @MainActor func makeVideoSurface() -> AnyView {
        AnyView(Color.black)
    }

    var isPipSupported: Bool { false }
    var isPipActive: Bool { false }
    func startPip() {}
    func stopPip() {}
    func addPipSubtitleLayer() {}
    func removePipSubtitleLayer() {}
    func updatePipSubtitleText(_ text: String) {}

    var needsDoviTranscode: Bool { true }  // DOVI RPU tone mapping not implemented
    var needsManualResumeSeek: Bool { true }
    var codecProfiles: [[String: Any]] { JellyfinMediaRequestBuilder.noDolbyVisionCodecProfiles }
    var resumeSeekTimeoutMs: Int { 5000 }
    var resumeSeekSettleDelay: TimeInterval { 0 }
    var reportsTranscodeTimeRelative: Bool { true }
    var handlesBrightnessBoost: Bool { false }
    var needsContainerRemux: Bool { true }
    var directPlayProfiles: [[String: String]] { [] }
}

#endif
