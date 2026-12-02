#if canImport(KSPlayer)
import SwiftUI
import KSPlayer
import AVFoundation
import AVKit

// MARK: - KS Engine

final class KSEngine: NSObject, PlayerEngineBackend, @unchecked Sendable {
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
    /// The player KSPlayer was told to try first for the current stream (AVPlayer for files
    /// it can open). If playback ends up on KSMEPlayer instead, KSPlayer fell back.
    private var firstPlayerIsAVPlayer = false
    /// The HLS master playlist's PQ variant carries Dolby Vision (SUPPLEMENTAL-CODECS dvh1/dav1).
    /// AVPlayer reports such a stream as plain HDR10; this tells the stats it is DV.
    private var hlsPQVariantIsDolbyVision = false
    private var hlsPlaylistTask: Task<Void, Never>?
    /// Watches that AVPlayer plays again after a seek.
    private var seekWatch: Task<Void, Never>?
    /// The AVPlayer item that was given the resume position before it was ready.
    private weak var avPlayerOpenedAtResume: AVPlayerItem?
    /// The stream comes from `LocalRemux` on this device.
    private var isLocalRemux = false
    private weak var localRemux: LocalRemux?
    /// The same for a channel (`LiveRemux`).
    private var isLiveRemux = false
    /// VideoToolbox was already asked about the decoder for AVPlayer's current stream.
    private var askedForAVPlayerDecoder = false
    private var externalPlaybackObservation: NSKeyValueObservation?
    private var playStateObservation: NSKeyValueObservation?
    /// Last route reported to the delegate.
    private var route = EngineRouteInfo(engine: "KSPlayer")
    private var liveURL: URL?
    private var liveStatsTimer: Timer?
#if DEBUG
    private var debugOpenStartedAt: CFTimeInterval = 0
    private var debugDidLogVideoDecode = false
    private var debugLastPosition: TimeInterval = -1
    private var debugLastMove: TimeInterval = 0
    private var debugFreezeLogged = false
#endif
    /// Persistent container view — player.view is added/removed dynamically
    private let containerView = KSPassthroughView()
    /// Shared KS options instance — kept alive for PiP display-layer toggling.
    private var currentOptions: JellyGoKSOptions?
    /// KVO observation on AVPictureInPictureController.isPictureInPictureActive.
    private var pipObservation: NSKeyValueObservation?
    /// CATextLayer for rendering subtitles visible in PiP window.
    private var pipSubtitleLayer: CATextLayer?

    override init() {
        super.init()
        KSOptions.isAutoPlay = true
        KSOptions.isSecondOpen = true
        // Keep keyframe-aligned seeks: accurate seek decodes and discards every frame between
        // the nearest prior keyframe and the target timestamp, which stalls 4K HEVC MKVs with
        // wide keyframe gaps (up to ~10 s) while readThread buffers hundreds of MBs unthrottled.
        KSOptions.isAccurateSeek = false
        // Hybrid: AVPlayer first (native HW, low CPU), KSMEPlayer fallback (broad codec)
        KSOptions.firstPlayerType = KSAVPlayer.self
        KSOptions.secondPlayerType = KSMEPlayer.self
#if DEBUG
        Self.logAVPlayerErrors()
#endif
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
        liveURL = isLiveTV ? url : nil
        localRemux = options["localRemux"] as? LocalRemux
        isLiveRemux = options["isLiveRemux"] as? Bool == true
        isLocalRemux = localRemux != nil || isLiveRemux
        askedForAVPlayerDecoder = false

        let ksOptions = JellyGoKSOptions()
        // External Live TV lists may require their own User-Agent / Referer.
        if let ua = options["httpUserAgent"] as? String, !ua.isEmpty { ksOptions.userAgent = ua }
        if let ref = options["httpReferrer"] as? String, !ref.isEmpty { ksOptions.referer = ref }
        if startTimeMs > 0, options["useStartTime"] as? Bool == true {
            ksOptions.startPlayTime = TimeInterval(startTimeMs) / 1000.0
        }

        if isLiveTV {
            // Live TV: force FFmpeg backend (KSMEPlayer) — AVPlayer can't handle infinite HTTP streams
            // FFmpeg reads continuously from the stream without Content-Length issues
            ksOptions.isLoopPlay = false
            // Channels stay on FFmpeg's own VideoToolbox path.
            ksOptions.preservesDynamicHDR = false
            // Bound stream-info analysis for live zapping (FFmpeg uses microseconds).
            // Keep the playback buffer independent from the startup analysis budget.
            ksOptions.maxAnalyzeDuration = 1_000_000
            ksOptions.preferredForwardBufferDuration = 8
            ksOptions.maxBufferDuration = 30
            // Repackaged on this device it is a stream for AVPlayer; if that fails, the view model
            // starts the channel again with FFmpeg.
            KSOptions.firstPlayerType = isLiveRemux ? KSAVPlayer.self : KSMEPlayer.self
            KSOptions.secondPlayerType = KSOptions.firstPlayerType
            firstPlayerIsAVPlayer = isLiveRemux
        } else {
            // Normal content: AVPlayer first, KSMEPlayer fallback — except for containers
            // AVPlayer cannot open. Trying AVPlayer on an MKV only fails after a while, which
            // made every MKV start slowly before KSMEPlayer took over.
            let container = ((options["container"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                             ?? url.pathExtension).lowercased()
            let avPlayerCannotOpen: Set<String> = ["mkv", "webm", "avi", "wmv", "asf", "flv", "ogg", "ogm", "ogv", "rm", "rmvb", "divx", "vob"]
            let skipAVPlayer = container.split(separator: ",").contains { avPlayerCannotOpen.contains(String($0)) }
                || options["avPlayerCannotPlay"] as? Bool == true
                || Self.isMatroskaFile(url)
            KSOptions.firstPlayerType = skipAVPlayer ? KSMEPlayer.self : KSAVPlayer.self
            // A local remux exists only for AVPlayer: if that fails, the view model asks the server.
            KSOptions.secondPlayerType = isLocalRemux ? KSAVPlayer.self : KSMEPlayer.self
            firstPlayerIsAVPlayer = !skipAVPlayer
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
        hlsPlaylistTask?.cancel()
        hlsPQVariantIsDolbyVision = false
        if url.path.lowercased().hasSuffix(".m3u8"), !isLiveTV {
            hlsPlaylistTask = Task { [weak self] in
                let isDV = await Self.masterPlaylistHasDolbyVisionPQ(url)
                guard !Task.isCancelled else { return }
                self?.hlsPQVariantIsDolbyVision = isDV
            }
        }

        let layer = KSPlayerLayer(url: url, options: ksOptions, delegate: self)
        self.playerLayer = layer
        prepareForLocalRemux(layer: layer)
        openAVPlayerAtResumePosition(layer: layer, startTimeMs: startTimeMs)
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
        containerView.subviews.forEach { $0.removeFromSuperview() }
        if let pv = layer.player.view {
            pv.translatesAutoresizingMaskIntoConstraints = false
            containerView.addSubview(pv)
            NSLayoutConstraint.activate([
                pv.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
                pv.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
                pv.topAnchor.constraint(equalTo: containerView.topAnchor),
                pv.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
            ])
        }

        layer.play()
        if isLocalRemux { startLocalRemuxEarly() }
    }

    // MARK: - Ambient light frames

    /// Video output attached to KSAVPlayer's current item (re-attached when the item changes).
    private var ambientOutput: AVPlayerItemVideoOutput?
    private weak var ambientOutputItem: AVPlayerItem?
    private var lastAmbientBuffer: ObjectIdentifier?
    private let ambientScaler = AmbientFrameScaler()

    var supportsAmbientFrames: Bool { true }

    /// The frame on screen now. KSAVPlayer: read from an `AVPlayerItemVideoOutput`
    /// (works for HLS, unlike KSPlayer's image-generator thumbnail). KSMEPlayer: the last
    /// frame its Metal view drew (set on the main thread by its display link).
    func ambientFrame() -> CVPixelBuffer? {
        guard let player = playerLayer?.player else { return nil }
        if let me = player as? KSMEPlayer {
            guard let buffer = me.videoOutput?.pixelBuffer else { return nil }
            // Same frame as last time (paused / between frames): nothing new to sample.
            let ref = ObjectIdentifier(buffer as AnyObject)
            if ref == lastAmbientBuffer { return nil }
            lastAmbientBuffer = ref
            // Hardware-decoded frame: scale it down in hardware. Software-decoded frames
            // (rare codecs) have no CVPixelBuffer and get no ambient light.
            guard let cv = buffer.cvPixelBuffer else { return nil }
            return ambientScaler.scale(cv)
        }
        if let av = player as? KSAVPlayer {
            guard let item = av.player.currentItem else { return nil }
            if ambientOutputItem !== item {
                if let old = ambientOutput, let oldItem = ambientOutputItem { oldItem.remove(old) }
                // Ask for a tiny frame: AVFoundation scales it in hardware, so we never
                // touch a full-size picture.
                let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: 160,
                    kCVPixelBufferHeightKey as String: 90,
                ])
                item.add(output)
                ambientOutput = output
                ambientOutputItem = item
            }
            guard let output = ambientOutput else { return nil }
            let time = output.itemTime(forHostTime: CACurrentMediaTime())
            guard output.hasNewPixelBuffer(forItemTime: time),
                  let cv = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
            else { return nil }
            return cv
        }
        return nil
    }

    func stop() {
        seekWatch?.cancel()
        externalPlaybackObservation = nil
        playStateObservation = nil
        if let output = ambientOutput, let item = ambientOutputItem { item.remove(output) }
        ambientOutput = nil
        ambientOutputItem = nil
        liveStatsTimer?.invalidate()
        liveStatsTimer = nil
        removePipSubtitleLayer()
        currentOptions?.pipActive = false
        pipObservation = nil
        playerLayer?.stop()
        playerLayer = nil
        currentOptions = nil
        containerView.subviews.forEach { $0.removeFromSuperview() }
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

    private func prepareForLocalRemux(layer: KSPlayerLayer) {
        guard isLocalRemux, let av = layer.player as? KSAVPlayer, let original = av.player.currentItem else { return }
        if let localRemux {
            let item = LocalRemuxItem(asset: original.asset)
            item.localRemux = localRemux
            item.onSeek = { [weak self] in self?.startLocalRemuxEarly() }
            item.preferredForwardBufferDuration = original.preferredForwardBufferDuration
            av.player.replaceCurrentItem(with: item)
        }
        // Nothing to skip to in a channel.
        if isLiveRemux { av.pipController?.requiresLinearPlayback = true }
        // Keeps "waiting for data" apart from "paused", also when the system seeks or pauses.
        av.player.automaticallyWaitsToMinimizeStalling = true
        var wasPaused = true
        playStateObservation = av.player.observe(\.timeControlStatus) { [weak self, weak layer] player, _ in
            Task { @MainActor in
                guard let self, let layer, self.playerLayer === layer else { return }
                let isPaused = player.timeControlStatus == .paused
                defer { wasPaused = isPaused }
                guard isPaused != wasPaused else { return }
                // The picture in picture window pauses and starts AVPlayer itself. KSPlayer has to
                // know, or it starts a paused film as soon as the buffer changes.
                if isPaused, av.playbackState == .playing, av.loadState == .playable {
                    layer.pause()
                } else if !isPaused, av.playbackState == .paused {
                    layer.play()
                }
                // Not after a stall: that one needs AVPlayer's own patience.
                if player.timeControlStatus == .waitingToPlayAtSpecifiedRate { self.startLocalRemuxEarly() }
            }
        }
    }

    /// AVPlayer ignores `startPlayTime`. Seeking only once it was ready loaded the beginning of
    /// the film first and made Jellyfin start its remux twice; a seek on the item before it is
    /// ready makes AVPlayer request the segments at the resume position straight away.
    private func openAVPlayerAtResumePosition(layer: KSPlayerLayer, startTimeMs: Int32) {
        avPlayerOpenedAtResume = nil
        guard !isLiveTV, startTimeMs > 0, let av = layer.player as? KSAVPlayer,
              let item = av.player.currentItem, item.status == .unknown else { return }
        // Without a completion handler: AVFoundation raises for one while the item is not ready.
        item.seek(to: CMTime(value: CMTimeValue(startTimeMs), timescale: 1000),
                  toleranceBefore: .positiveInfinity, toleranceAfter: .positiveInfinity,
                  completionHandler: nil)
        avPlayerOpenedAtResume = item
    }

    /// Only while that same item plays: KSPlayer may have fallen back to FFmpeg meanwhile.
    var isOpeningAtResumePosition: Bool {
        guard let item = avPlayerOpenedAtResume, let av = playerLayer?.player as? KSAVPlayer else { return false }
        return av.player.currentItem === item
    }

    private func doSeek(to time: TimeInterval) {
        guard let layer = playerLayer else { return }
        // KSMEPlayer resumes after a seek once half of preferredForwardBufferDuration is
        // buffered (a fixed threshold, independent of network speed). Use a short one while
        // seeking; restored to the normal value at bufferFinished.
        if !isLiveTV, layer.player is KSMEPlayer {
            layer.options.preferredForwardBufferDuration = Self.quickStartBuffer
        }
        if layer.player.seekable {
            layer.seek(time: time, autoPlay: true) { _ in }
        } else {
            layer.player.seek(time: time) { [weak self] finished in
                if finished { self?.playerLayer?.play() }
            }
        }
        guard _isPlaying else { return }
        if !isLocalRemux { ensureAVPlayerResumes(after: time) }
    }

    /// AVPlayer judges the connection by how fast a segment arrives. From `LocalRemux` that is the
    /// pace of the source, so it waited for seconds with the picture already there. Start as soon
    /// as a second is buffered; a connection that is really too slow pauses it again.
    private func startLocalRemuxEarly() {
        seekWatch?.cancel()
        guard let av = playerLayer?.player as? KSAVPlayer else { return }
        // An AirPlay receiver cannot reach an address on this device. Reported like any other
        // failure of the local remux, so playback continues through the server.
        if externalPlaybackObservation == nil {
            externalPlaybackObservation = av.player.observe(\.isExternalPlaybackActive, options: [.initial, .new]) { [weak self] player, _ in
                guard player.isExternalPlaybackActive else { return }
                Task { @MainActor in self?.delegate?.engineStateChanged(isPlaying: false, isBuffering: false, error: "AirPlay") }
            }
        }
        seekWatch = Task { [weak self] in
            var last = Double.infinity, moved = 0, tries = 0, hasPlayed = false
            while let isLive = self?.isLiveRemux, isLive || tries < 300 {
                tries += 1
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, self.playerLayer?.player === av else { return }
                guard let item = av.player.currentItem, item.status == .readyToPlay else { continue }
                let now = item.currentTime()
                // Right after a seek the player still says it is playing: believe only the clock.
                let step = now.seconds - last
                last = now.seconds
                moved = step > 0 && step < 0.5 ? moved + 1 : 0
                // A channel never arrives faster than it plays, so AVPlayer would wait for ever
                // after a stall as well: keep watching.
                if moved >= 3 { if isLive { hasPlayed = true } else { return } }
                guard av.player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { continue }
                let buffered = item.loadedTimeRanges.map(\.timeRangeValue)
                    .first { $0.containsTime(now) }.map { ($0.end - now).seconds } ?? 0
                if buffered >= (isLive ? (hasPlayed ? 2 : 0.5) : 1) { av.player.playImmediately(atRate: av.playbackRate) }
            }
        }
    }

    /// KSPlayer pauses AVPlayer while it seeks and starts it again only when a seek reports
    /// "finished" and AVPlayer then changes its buffer flags. If one of those is missed the film
    /// stays paused with a full buffer. Start it when the data is there but playback is not.
    private func ensureAVPlayerResumes(after target: TimeInterval) {
        seekWatch?.cancel()
        guard !isLiveTV, let av = playerLayer?.player as? KSAVPlayer, let item = av.player.currentItem else { return }
        seekWatch = Task { [weak self] in
            var waited = 0.0
            while waited < 30 {
                try? await Task.sleep(for: .milliseconds(500))
                waited += 0.5
                guard !Task.isCancelled, let self, self._isPlaying, av.player.currentItem === item else { return }
                if av.player.rate > 0 { return }
                let now = item.currentTime()
                let buffered = item.loadedTimeRanges.map(\.timeRangeValue)
                    .first { $0.containsTime(now) }.map { ($0.end - now).seconds } ?? 0
                guard waited >= 1.5, item.isPlaybackLikelyToKeepUp || item.isPlaybackBufferFull || buffered >= 8 else { continue }
#if DEBUG
                routeLog("seek \(Int(target)): paused with \(Int(buffered))s buffered after \(waited)s, starting (play=\(av.playbackState) load=\(av.loadState))")
#endif
                self.playerLayer?.play()
                if av.player.rate == 0 { av.player.playImmediately(atRate: av.playbackRate) }
            }
#if DEBUG
            routeLog("seek \(Int(target)): no playback after 30s, status=\(item.status.rawValue) empty=\(item.isPlaybackBufferEmpty) error=\(String(describing: (item.error as NSError?)?.code))")
#endif
        }
    }

#if DEBUG
    private static var logsAVPlayerErrors = false
    /// AVPlayer's own errors: KSPlayer drops them when it falls back to FFmpeg.
    private static func logAVPlayerErrors() {
        guard !logsAVPlayerErrors else { return }
        logsAVPlayerErrors = true
        let center = NotificationCenter.default
        center.addObserver(forName: AVPlayerItem.newErrorLogEntryNotification, object: nil, queue: .main) { note in
            guard let event = (note.object as? AVPlayerItem)?.errorLog()?.events.last else { return }
            let line = "avplayer error log \(event.errorStatusCode) \(event.errorDomain) \(event.errorComment ?? "-")"
            MainActor.assumeIsolated { routeLog(line) }
        }
        center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            let line = "avplayer failed: \(error?.domain ?? "-") \(error?.code ?? 0) \(error?.localizedDescription ?? "-")"
            MainActor.assumeIsolated { routeLog(line) }
        }
        center.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { routeLog("avplayer stalled") }
        }
    }
#endif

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
        guard let player = playerLayer?.player as? KSMEPlayer else { return nil }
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

    @MainActor func makeVideoSurface() -> AnyView {
        AnyView(KSVideoSurface(containerView: containerView))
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

    private func findVideoLayer() -> CALayer? {
        guard let playerView = playerLayer?.player.view else { return nil }
        return findDisplayLayer(in: playerView.layer)
    }

    private func findDisplayLayer(in layer: CALayer) -> CALayer? {
        if layer is AVSampleBufferDisplayLayer || layer is AVPlayerLayer {
            return layer
        }
        for sub in layer.sublayers ?? [] {
            if let found = findDisplayLayer(in: sub) { return found }
        }
        return nil
    }

    func addPipSubtitleLayer() {
        guard pipSubtitleLayer == nil else { return }
        guard let targetLayer = playerLayer?.player.view?.layer else { return }

        let textLayer = CATextLayer()
        textLayer.isWrapped = true
        textLayer.alignmentMode = .center
        textLayer.contentsScale = UIScreen.main.scale
        textLayer.fontSize = 16
        textLayer.foregroundColor = UIColor.white.cgColor
        textLayer.shadowColor = UIColor.black.cgColor
        textLayer.shadowRadius = 3
        textLayer.shadowOpacity = 1.0
        textLayer.shadowOffset = CGSize(width: 0, height: 1)
        textLayer.truncationMode = .end
        textLayer.backgroundColor = UIColor.black.withAlphaComponent(0.55).cgColor
        textLayer.cornerRadius = 4
        textLayer.string = ""
        textLayer.isHidden = true

        let bounds = targetLayer.bounds
        let height: CGFloat = 60
        let hPad: CGFloat = 20
        textLayer.frame = CGRect(x: hPad, y: bounds.height - height - 12,
                                 width: bounds.width - hPad * 2, height: height)
        textLayer.zPosition = 9999

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        targetLayer.addSublayer(textLayer)
        CATransaction.commit()

        pipSubtitleLayer = textLayer
    }

    func removePipSubtitleLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pipSubtitleLayer?.removeFromSuperlayer()
        CATransaction.commit()
        pipSubtitleLayer = nil
    }

    func updatePipSubtitleText(_ text: String) {
        guard let layer = pipSubtitleLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if text.isEmpty {
            layer.isHidden = true
            layer.string = ""
        } else {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byWordWrapping
            let font = UIFont.systemFont(ofSize: 16, weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.white,
                .paragraphStyle: style,
            ]
            layer.string = NSAttributedString(string: text, attributes: attrs)
            layer.isHidden = false

            if let parent = layer.superlayer {
                let parentBounds = parent.bounds
                let hPad: CGFloat = 20
                let maxWidth = parentBounds.width - hPad * 2
                let textSize = (text as NSString).boundingRect(
                    with: CGSize(width: maxWidth - 16, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: attrs, context: nil).size
                let layerHeight = min(textSize.height + 12, 80)
                let layerWidth = min(textSize.width + 16, maxWidth)
                let x = (parentBounds.width - layerWidth) / 2
                layer.frame = CGRect(x: x, y: parentBounds.height - layerHeight - 12,
                                     width: layerWidth, height: layerHeight)
            }
        }

        CATransaction.commit()
    }

    // MARK: - Capabilities

    /// AVPlayer renders every Dolby Vision profile (5 included) natively, and `codecProfiles`
    /// sends it what FFmpeg cannot render, so DV is copied to AVPlayer instead of re-encoded.
    var needsDoviTranscode: Bool { false }
    /// KSMEPlayer opens directly at `startPlayTime`, KSAVPlayer through
    /// `openAVPlayerAtResumePosition`; anything else needs a seek.
    var needsManualResumeSeek: Bool {
        !isOpeningAtResumePosition && !(playerLayer?.player is KSMEPlayer && (currentOptions?.startPlayTime ?? 0) > 0)
    }
    var resumeSeekTimeoutMs: Int { 15000 }
    var resumeSeekSettleDelay: TimeInterval { 0 }
    var reportsTranscodeTimeRelative: Bool { true }
    var handlesBrightnessBoost: Bool { false }
    var needsContainerRemux: Bool { true }

    /// AVPlayer opens MP4/MOV and decodes H.264/HEVC/AV1 in hardware. KSPlayer's FFmpeg opens
    /// everything else and hands H.264/HEVC/VP9 to VideoToolbox; AV1 goes to VideoToolbox through
    /// our own decoder in the KSPlayer fork (libdav1d, CPU, where the chip has no AV1 decoder).
    /// So does HEVC in MKV/MP4 with Dolby Vision 8.1/8.4 or HDR10+, whose per-frame metadata
    /// FFmpeg's own VideoToolbox path loses; this decoder passes it on to the display.
    /// Which player gets what, chosen by Settings → "Prefer Apple Player" (`preferAVPlayer`).
    ///
    /// On: whatever AVPlayer can play goes to it — directly for
    /// MP4/MOV, MKV repackaged on this device (`LocalRemux`), and other containers (TS...) and
    /// whatever that cannot handle through a server remux (video copied into fMP4 HLS). FFmpeg only direct-plays what AVPlayer cannot decode: VP9, MPEG-2, VC-1,
    /// MPEG-4 Part 2 (Xvid/DivX) and 10-bit H.264. Lower CPU in the app (part of it is only
    /// moved into iOS media daemons, which the in-app CPU figure does not count), native
    /// HDR10+/Dolby Vision; costs a server remux per play, slower seeking, DTS/TrueHD → AAC and
    /// one audio track per stream.
    ///
    /// Off (default since 1.3.3): MKV/TS H.264/HEVC direct-play in FFmpeg (VideoToolbox hardware decode, all audio
    /// kept, no server work, instant seeking), and so does AV1 in MKV/WebM when the chip decodes
    /// it, and Dolby Vision 8.1/8.4 in HEVC MKV/WebM. Other Dolby Vision goes to AVPlayer: FFmpeg
    /// shows only its base layer, and profile 5 has none.
    ///
    /// Either way AVPlayer refuses HEVC with the hev1/dvhe sample entry, so such MP4/MOV files
    /// are remuxed (the server writes an Apple tag) when they must reach AVPlayer.
    /// Live TV, "Direct" quality and downloaded MKV files always use FFmpeg; they never ask the server.
    private var preferAVPlayer: Bool { AppState.shared?.preferAVPlayer ?? false }
    var usesLocalRemux: Bool { preferAVPlayer }

    private static let ffmpegContainers = "mkv,webm,ts,m2ts,mpegts,avi"
    private static let ffmpegAV1Containers = "mkv,webm"
    /// Containers whose HEVC reaches KSPlayer's own decoder (transport streams do not).
    private static let ffmpegDolbyVisionContainers = "mkv,webm"
    private static let ffmpegTransportContainers = "ts,m2ts,mpegts,avi"
    private static let nonDolbyVisionRanges = "SDR|HDR10|HLG|HDR10Plus|Unknown"
    /// Dolby Vision 8.1 and 8.4. DOVI is profile 5 (or 10.0), DOVIWithSDR 8.2, DOVIWithEL* profile 7.
    private static let ffmpegDolbyVisionRanges = DeviceDecodeCapabilities.dolbyVision
        ? "DOVIWithHDR10|DOVIWithHDR10Plus|DOVIWithHLG" : ""

    var codecProfiles: [[String: Any]] {
        let hev1Refused: [[String: Any]] = [
            ["Condition": "NotEquals", "Property": "VideoCodecTag", "Value": "hev1", "IsRequired": false],
            ["Condition": "NotEquals", "Property": "VideoCodecTag", "Value": "dvhe", "IsRequired": false],
        ]
        if preferAVPlayer {
            return [
                // H.264 in FFmpeg's containers only when AVPlayer cannot decode it (10-bit, Hi10P).
                [
                    "Type": "Video",
                    "Codec": "h264",
                    "Container": Self.ffmpegContainers,
                    "Conditions": [
                        ["Condition": "GreaterThanEqual", "Property": "VideoBitDepth", "Value": "10", "IsRequired": false],
                    ],
                ],
                ["Type": "Video", "Codec": "hevc", "Container": "mp4,m4v,mov", "Conditions": hev1Refused],
            ]
        }
        let ffmpegRanges = [Self.nonDolbyVisionRanges, Self.ffmpegDolbyVisionRanges].filter { !$0.isEmpty }.joined(separator: "|")
        let avPlayerDolbyVision = JellyfinMediaRequestBuilder.dolbyVisionRangeTypes.split(separator: "|")
            .filter { !Self.ffmpegDolbyVisionRanges.split(separator: "|").contains($0) }.joined(separator: "|")
        return [
            // HEVC in FFmpeg's containers, with the Dolby Vision it can render; the rest goes to AVPlayer.
            [
                "Type": "Video",
                "Codec": "hevc",
                "Container": Self.ffmpegDolbyVisionContainers,
                "Conditions": [
                    ["Condition": "EqualsAny", "Property": "VideoRangeType", "Value": ffmpegRanges, "IsRequired": false],
                ],
            ],
            [
                "Type": "Video",
                "Codec": "hevc",
                "Container": Self.ffmpegTransportContainers,
                "Conditions": [
                    ["Condition": "EqualsAny", "Property": "VideoRangeType",
                     "Value": Self.nonDolbyVisionRanges, "IsRequired": false],
                ],
            ],
            // AV1 only without Dolby Vision (profile 10).
            [
                "Type": "Video",
                "Codec": "av1",
                "Container": Self.ffmpegAV1Containers,
                "Conditions": [
                    ["Condition": "EqualsAny", "Property": "VideoRangeType",
                     "Value": Self.nonDolbyVisionRanges, "IsRequired": false],
                ],
            ],
            // DV that only AVPlayer renders is remuxed when it is tagged hev1/dvhe; other hev1
            // files direct-play in FFmpeg (the engine skips AVPlayer for them).
            [
                "Type": "Video",
                "Codec": "hevc",
                "Container": "mp4,m4v,mov",
                "ApplyConditions": [
                    ["Condition": "EqualsAny", "Property": "VideoRangeType",
                     "Value": avPlayerDolbyVision, "IsRequired": false],
                ],
                "Conditions": hev1Refused,
            ],
        ]
    }

    var directPlayProfiles: [[String: String]] {
        var ffmpegCodecs = ["h264", "mpeg2video", "vc1", "mpeg4", "msmpeg4v3"]
        if !preferAVPlayer, DeviceDecodeCapabilities.hevc { ffmpegCodecs.insert("hevc", at: 1) }
        if DeviceDecodeCapabilities.vp9 { ffmpegCodecs.append("vp9") }
        var profiles = [
            // AVPlayer: decodes H.264/HEVC (and AV1 on A17 Pro/M3+) in hardware.
            [
                "Container": "mp4,m4v,mov",
                "Type": "Video",
                "VideoCodec": JellyfinMediaRequestBuilder.hardwareVideoCodecs(av1: true, vp9: false),
                "AudioCodec": JellyfinMediaRequestBuilder.avPlayerAudioCodecs,
            ],
            // FFmpeg: H.264/HEVC only when Apple Player is not preferred (10-bit H.264 always),
            // plus codecs AVPlayer cannot play.
            [
                "Container": Self.ffmpegContainers,
                "Type": "Video",
                "VideoCodec": ffmpegCodecs.joined(separator: ","),
                "AudioCodec": JellyfinMediaRequestBuilder.ffmpegAudioCodecs,
            ],
        ]
        // AV1 in FFmpeg only in hardware: libdav1d needs ~300% CPU for 4K60.
        if !preferAVPlayer, DeviceDecodeCapabilities.av1 {
            profiles.append([
                "Container": Self.ffmpegAV1Containers,
                "Type": "Video",
                "VideoCodec": "av1",
                "AudioCodec": JellyfinMediaRequestBuilder.ffmpegAudioCodecs,
            ])
        }
        return profiles
    }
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
        switch state {
        case .readyToPlay, .bufferFinished:
            // Back to the normal rebuffer threshold once the quick start/seek has played.
            if state == .bufferFinished, !isLiveTV, layer.player is KSMEPlayer,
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
                // KSAVPlayer: large buffer (keeps on seek). KSMEPlayer: default (flushes on seek).
                if layer.player is KSAVPlayer {
                    layer.options.preferredForwardBufferDuration = 60
                    layer.options.maxBufferDuration = 600
                }
            }
        case .buffering:
            delegate?.engineStateChanged(isPlaying: _isPlaying, isBuffering: true, error: nil)
        case .paused:
            _isPlaying = false
            delegate?.engineStateChanged(isPlaying: false, isBuffering: false, error: nil)
        case .playedToTheEnd:
            if isLiveRemux {
                delegate?.engineStateChanged(isPlaying: false, isBuffering: false, error: "ended")
            } else if isLiveTV {
                // Live stream buffer exhausted — reconnect
                print("[LIVETV] playedToTheEnd — reconnecting...")
                delegate?.engineStateChanged(isPlaying: true, isBuffering: true, error: nil)
                layer.play()
            } else {
                _isPlaying = false
                delegate?.engineStateChanged(isPlaying: false, isBuffering: false, error: nil)
            }
        case .error:
            if isLiveTV, !isLiveRemux {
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
            // KSMEPlayer path — full stats from FFmpeg. videoBitrate/audioBitrate are measured
            // from the demuxed packets, i.e. the stream's own bitrate (no network figure here).
            stats.demuxBitrateMbps = Double(info.videoBitrate + info.audioBitrate) / 1_000_000
            stats.readBytes = Int(info.bytesRead)
            stats.droppedFrames = Int32(info.droppedVideoFrameCount + info.droppedVideoPacketCount)
            stats.fps = info.displayFPS
        } else if let avPlayer = (layer.player as? KSAVPlayer)?.player,
                  let event = avPlayer.currentItem?.accessLog()?.events.last {
            // KSAVPlayer path — stats from AVPlayer accessLog. observedBitrate is the download
            // speed (hundreds of Mbps while filling the buffer), not the stream's bitrate.
            stats.inputBitrateMbps = max(0, event.observedBitrate) / 1_000_000
            let media = max(0, event.averageVideoBitrate) + max(0, event.averageAudioBitrate)
            stats.demuxBitrateMbps = (media > 0 ? media : max(0, event.indicatedBitrate)) / 1_000_000
            stats.readBytes = Int(event.numberOfBytesTransferred)
        }
        delegate?.engineStatsUpdated(stats)
    }

    /// Codec + channel layout of the audio track being played ("AAC 2.0", "EAC3 5.1").
    private func decodedAudioInfo(layer: KSPlayerLayer) -> String {
        let tracks = layer.player.tracks(mediaType: .audio)
        guard let track = tracks.first(where: { $0.isEnabled }) ?? tracks.first else { return "" }
        var codec = ""
        var channels = 0
        if let ffmpegTrack = track as? FFmpegAssetTrack {
            codec = ffmpegTrack.codecName.components(separatedBy: " (").first?.uppercased() ?? ""
        }
        if let desc = track.formatDescription,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
            channels = Int(asbd.mChannelsPerFrame)
            if codec.isEmpty {
                switch asbd.mFormatID {
                case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: codec = "AAC"
                case kAudioFormatAC3: codec = "AC3"
                case kAudioFormatEnhancedAC3: codec = "EAC3"
                case kAudioFormatMPEGLayer3: codec = "MP3"
                case kAudioFormatOpus: codec = "OPUS"
                case kAudioFormatFLAC: codec = "FLAC"
                case kAudioFormatAppleLossless: codec = "ALAC"
                case kAudioFormatLinearPCM: codec = "PCM"
                default: codec = ""
                }
            }
        }
        guard !codec.isEmpty else { return "" }
        let layout: String
        switch channels {
        case 1: layout = "1.0"
        case 2: layout = "2.0"
        case 6: layout = "5.1"
        case 8: layout = "7.1"
        case 0: layout = ""
        default: layout = "\(channels)ch"
        }
        return layout.isEmpty ? codec : "\(codec) \(layout)"
    }

    private func decodedVideoInfo(layer: KSPlayerLayer) -> EngineVideoInfo? {
        let tracks = layer.player.tracks(mediaType: .video)
        guard let track = tracks.first(where: { $0.isEnabled }) ?? tracks.first else { return nil }
        let codec: String
        if let ffmpegTrack = track as? FFmpegAssetTrack {
            // KSPlayer appends a descriptor profile (e.g. "h264 (Baseline)").
            // Keep only the codec identifier in the compact video statistics row.
            codec = ffmpegTrack.codecName.components(separatedBy: " (").first?.uppercased() ?? ""
        } else {
            switch track.codecType {
            case kCMVideoCodecType_H264: codec = "H264"
            case kCMVideoCodecType_HEVC: codec = "HEVC"
            case kCMVideoCodecType_AV1: codec = "AV1"
            default:
                let code = track.codecType
                codec = String(bytes: [UInt8((code >> 24) & 255), UInt8((code >> 16) & 255),
                                       UInt8((code >> 8) & 255), UInt8(code & 255)], encoding: .ascii)?
                    .trimmingCharacters(in: .whitespaces).uppercased() ?? ""
            }
        }
        let size = layer.player.naturalSize
        let resolution = size.width > 0 && size.height > 0
            ? "\(Int(size.width))×\(Int(size.height))" : ""
        var range: String
        // FFmpeg: `dynamicRange` says Dolby Vision as soon as the file has it, so start from the
        // base layer; what its frames really carry to the display is added below.
        let ffmpegTrack = track as? FFmpegAssetTrack
        switch ffmpegTrack == nil ? track.dynamicRange : track.formatDescription?.dynamicRange {
        case .sdr?: range = "SDR"
        case .hdr10?: range = "HDR10"
        case .hlg?: range = "HLG"
        case .dolbyVision?: range = "DOVI"
        default: range = ""
        }
        if let dynamicHDR = ffmpegTrack?.dynamicHDR {
            if dynamicHDR.contains(.dolby) {
                range = "DOVI"
            } else if dynamicHDR.contains(.hdr10Plus) {
                range = "HDR10+"
            }
        }
        // AVPlayer reports DV profile 8 as its HDR10 base. Over HLS it picked the PQ variant,
        // which the master playlist marks as Dolby Vision: AVPlayer renders the DV layer.
        if layer.player is KSAVPlayer, range == "HDR10", hlsPQVariantIsDolbyVision {
            range = "DOVI"
        }
        // Files: the DV configuration box in the sample description.
        if layer.player is KSAVPlayer, range != "DOVI", let desc = track.formatDescription,
           let atoms = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
           atoms.keys.contains(where: { ["dvcC", "dvvC", "dvwC"].contains($0) }) {
            range = "DOVI"
        }
        // The frame on screen if KSPlayer has it, else what the stream says.
        let bitDepth = (layer.player as? KSMEPlayer)?.videoOutput?.pixelBuffer?.bitDepth ?? track.bitDepth
        return EngineVideoInfo(codec: codec, resolution: resolution,
                               bitDepth: bitDepth > 0 ? "\(bitDepth)-bit" : "", range: range)
    }

    // MARK: - Route / decoder detection

    private func reportRoute(_ newRoute: EngineRouteInfo) {
        guard newRoute != route else { return }
        route = newRoute
        delegate?.engineRouteUpdated(newRoute)
    }

    /// Downloads are all saved as `{id}.mp4`, even an original-quality MKV, so the extension
    /// cannot be trusted. Matroska/WebM files start with the EBML magic 1A 45 DF A3.
    private static func isMatroskaFile(_ url: URL) -> Bool {
        guard url.isFileURL, let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4)) ?? Data()
        return head == Data([0x1A, 0x45, 0xDF, 0xA3])
    }

    /// Reads an HLS master playlist and says whether its PQ variant is Dolby Vision. Jellyfin
    /// writes DV profile 8 as `VIDEO-RANGE=PQ … SUPPLEMENTAL-CODECS="dvh1.08.06/db1p"`.
    private static func masterPlaylistHasDolbyVisionPQ(_ url: URL) async -> Bool {
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let text = String(data: data, encoding: .utf8) else { return false }
        return text.split(separator: "\n").contains { line in
            line.hasPrefix("#EXT-X-STREAM-INF") && line.contains("VIDEO-RANGE=PQ")
                && (line.contains("dvh1") || line.contains("dvhe") || line.contains("dav1"))
        }
    }

    /// Which player runs the stream and which decoder it uses, from what KSPlayer opened.
    private func currentRoute(layer: KSPlayerLayer) -> EngineRouteInfo {
        var info = EngineRouteInfo(engine: "KSPlayer")
        let track = layer.player.tracks(mediaType: .video).first { $0.isEnabled }
            ?? layer.player.tracks(mediaType: .video).first
        if layer.player is KSAVPlayer {
            info.player = "AVPlayer"
            // Found out by `findAVPlayerDecoder` once the stream's format is known.
            info.decoder = route.player == "AVPlayer" ? route.decoder : .unknown
        } else {
            info.player = "FFmpeg"
            if firstPlayerIsAVPlayer { info.fellBackFrom = "AVPlayer" }
            if let ffmpegTrack = track as? FFmpegAssetTrack {
                info.decoder = Self.decoder(of: ffmpegTrack)
            }
        }
        return info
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
        if layer.player is KSAVPlayer { findAVPlayerDecoder(layer: layer) }
        guard route.player == "FFmpeg",
              let track = layer.player.tracks(mediaType: .video).first(where: { $0.isEnabled }) as? FFmpegAssetTrack
        else { return }
        var refined = route
        refined.decoder = Self.decoder(of: track)
        reportRoute(refined)
    }

    private func findAVPlayerDecoder(layer: KSPlayerLayer) {
        guard !askedForAVPlayerDecoder, route.player == "AVPlayer" else { return }
        let tracks = layer.player.tracks(mediaType: .video)
        guard let format = (tracks.first { $0.isEnabled } ?? tracks.first)?.formatDescription else { return }
        askedForAVPlayerDecoder = true
        Task { [weak self] in
            let hardware = await Task.detached { DeviceDecodeCapabilities.usesHardware(for: format) }.value
            guard let self, self.playerLayer === layer, self.route.player == "AVPlayer" else { return }
            var refined = self.route
            refined.decoder = hardware.map { $0 ? .hardware : .software("VideoToolbox") } ?? .notReported("AVFoundation")
            self.reportRoute(refined)
        }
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
            if isLiveTV, !isLiveRemux {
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

// MARK: - KS Video Surface

struct KSVideoSurface: UIViewRepresentable {
    let containerView: KSPassthroughView

    func makeUIView(context: Context) -> KSPassthroughView {
        // Transparent: the SwiftUI layer behind already paints black, and the ambient light
        // has to show through the letterbox area around the picture.
        containerView.makeTransparent()
        return containerView
    }

    func updateUIView(_ uiView: KSPassthroughView, context: Context) {}
}

/// Passes all touches through to SwiftUI so gesture modifiers on the ZStack work correctly.
final class KSPassthroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

    /// Clears the background of this view and the player views inside it. KSMEPlayer draws
    /// into a CAMetalLayer, which is opaque by default and turns its clear colour into black.
    func makeTransparent() {
        func clear(_ view: UIView) {
            view.backgroundColor = .clear
            view.isOpaque = false
            clearLayers(view.layer)
            view.subviews.forEach(clear)
        }
        func clearLayers(_ layer: CALayer) {
            layer.isOpaque = false
            layer.backgroundColor = nil
            layer.sublayers?.forEach(clearLayers)
        }
        clear(self)
    }

    override func didAddSubview(_ subview: UIView) {
        super.didAddSubview(subview)
        makeTransparent()
    }
}

// MARK: - Custom KSOptions (force HW decode, skip rotation SW fallback)

/// The stream of a local remux. Every seek ends up here, also those of the system: the buttons of
/// the picture in picture window send AVPlayer without asking the app.
private nonisolated final class LocalRemuxItem: AVPlayerItem, @unchecked Sendable {
    nonisolated(unsafe) weak var localRemux: LocalRemux?
    nonisolated(unsafe) var onSeek: (@MainActor () -> Void)?

    /// AVPlayer has to be sent to a keyframe, unless it already holds everything from there up to
    /// the wanted picture: then it can go to exactly that one.
    override func seek(to wanted: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime, completionHandler: ((Bool) -> Void)?) {
        guard let localRemux else {
            super.seek(to: wanted, toleranceBefore: toleranceBefore, toleranceAfter: toleranceAfter, completionHandler: completionHandler)
            return
        }
        let now = currentTime().seconds
        let isLoaded = localRemux.canShow(wanted.seconds, loaded: loadedTimeRanges.map(\.timeRangeValue))
        let time = isLoaded ? wanted.seconds : localRemux.start(for: wanted.seconds, from: now)
#if DEBUG
        let line = String(format: "seek from %.1f to %.1f: going to %.1f", now, wanted.seconds, time)
        Task { @MainActor in routeLog(line) }
#endif
        let tolerance: CMTime = isLoaded ? .zero : .positiveInfinity
        super.seek(to: CMTime(seconds: time, preferredTimescale: 1000), toleranceBefore: tolerance, toleranceAfter: tolerance,
                   completionHandler: completionHandler)
        if let onSeek { Task { @MainActor in onSeek() } }
    }
}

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

    /// Always route frames through AVSampleBufferDisplayLayer so PiP is ready instantly.
    /// This ensures PiP works on first tap and when app goes to background (auto-PiP).
    /// Metal renderer is not used; display layer handles all rendering.
    nonisolated override func isUseDisplayLayer() -> Bool {
        true
    }

    /// Force HW decode — Metal renderer handles rotation, no need for SW FFmpeg filters.
    nonisolated override func process(assetTrack: some MediaPlayerTrack) {
        super.process(assetTrack: assetTrack)
        // Re-enable HW if super disabled it (rotation/interlace) — Metal can handle it
        hardwareDecode = true
        videoFilters.removeAll()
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
