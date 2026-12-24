#if canImport(KSPlayer)
import AVFoundation
import AVKit
import Combine
import SwiftUI

/// Plays with AVPlayer: in Apple's own screen, or in the app's with the picture on `surface`.
/// What AVPlayer cannot play, `PlayerViewModel` gives to `KSEngine`.
final class AppleEngine: NSObject, HybridEngine {
    weak var delegate: PlayerEngineDelegate?
    var onPipStopped: (() -> Void)?
    var onPipStarted: (() -> Void)?
    var isApplePipActive = false
    /// A television shows the picture instead of this device, or no longer does.
    var onExternalPlayback: ((Bool) -> Void)?

    private var player: AVPlayer?
    private var item: AppleEngineItem?
    private var pip: AVPictureInPictureController?
    private let surface = PlayerSurfaceView()
    private let picture = PlayerLayerView()
    private var pipSubtitle: Task<Void, Never>?

    /// Apple's screen: the subtitle that was showing when a film closed. It goes on after a change of
    /// quality or sound track, and in the next episode if it was picked by hand.
    private struct ShownSubtitle {
        var itemId: String?
        var wasPicked: Bool
        /// Nil = none was showing.
        var option: Any?
        var language: String?
    }
    private var shownSubtitle: ShownSubtitle?
    private var subtitleGroup: AVMediaSelectionGroup?
    private var subtitleWatch: Task<Void, Never>?
    private var itemId: String?

    private var usesAppleScreen = false
    private var isChannel = false
    private var disablesSubtitles = false
    /// The stream is open and has a picture.
    private var isReady = false
    private var hasEnded = false
    private var hasFailed = false
    private var opensAtResumePosition = false
    private(set) var isPlaying = false
    private(set) var videoSize: CGSize = .zero
    /// Last time reported, and where a seek that is still under way goes to.
    private var seconds = 0.0
    private var seekTarget: Double?

    private var observers: Set<AnyCancellable> = []
    private var timeObserver: Any?
    private var startWatch: Task<Void, Never>?
    private var tracksWatch: Task<Void, Never>?
    private var playlistWatch: Task<Void, Never>?

    private var route = EngineRouteInfo(player: "AVPlayer")
    private var askedForDecoder = false
    /// The HLS master playlist's PQ variant carries Dolby Vision, which AVPlayer reports as plain HDR10.
    private var playlistIsDolbyVision = false

    private var ambientOutput: AVPlayerItemVideoOutput?
    /// Jellyfin says the video is Dolby Vision.
    private var sourceIsDolbyVision = false

    /// AVPlayer takes this much before it starts; more once the film plays.
    private static let firstBuffer = 1.5
    private static let buffer = 60.0
    private static let channelBuffer = 8.0

    // MARK: - Playback

    func play(url: URL, startTimeMs: Int32, options: [String: Any]) {
        stop()
        Self.activateAudioSession(setsCategory: true)
        isChannel = options["isLiveTV"] as? Bool == true
        usesAppleScreen = options["usesAppleScreen"] as? Bool == true
        disablesSubtitles = options["disableSubs"] as? Bool == true
        sourceIsDolbyVision = (options["videoRange"] as? String ?? "").hasPrefix("DOVI")
        report(route: EngineRouteInfo())

        let localRemux = options["localRemux"] as? LocalRemux
        let item = AppleEngineItem(asset: AVURLAsset(url: url))
        item.localRemux = localRemux
        item.onSeek = { [weak self] in self?.startOnceBuffered() }
        if let onPick = options["onApplePick"] as? @MainActor (AppleMenu.Pick) -> Void { item.offerMenu(onPick) }
        item.preferredForwardBufferDuration = isChannel ? Self.channelBuffer : Self.firstBuffer
        let player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        itemId = options["itemId"] as? String
        let shown = usesAppleScreen && !isChannel ? shownSubtitle.flatMap { $0.wasPicked || $0.itemId == itemId ? $0 : nil } : nil
        // The app's screen draws the subtitles; iOS must not turn one on as well. In Apple's this stays on, for it
        // also picks the sound in the phone's language: there `startSubtitle` overrules it.
        if !usesAppleScreen { player.appliesMediaSelectionCriteriaAutomatically = false }
        self.item = item
        self.player = player
        if usesAppleScreen {
            startSubtitle(of: item, goingOnWith: shown, isOff: options["startsWithSubtitles"] as? Bool == false,
                          languages: isChannel ? [] : options["subtitleLanguages"] as? [String] ?? [])
        }

        picture.playerLayer.player = player
        surface.show(picture)
        setUpPictureInPicture()
        observe(player, item)

        if !isChannel, url.path.lowercased().hasSuffix(".m3u8") {
            playlistWatch = Task { [weak self] in
                let isDolbyVision = await Self.masterPlaylistHasDolbyVisionPQ(url)
                if !Task.isCancelled { self?.playlistIsDolbyVision = isDolbyVision }
            }
        }
        if !isChannel, startTimeMs > 0 {
            // Before it is ready, so AVPlayer asks for the segments there straight away. Without a
            // completion handler: AVFoundation raises for one while the item is not ready.
            opensAtResumePosition = true
            seconds = Double(startTimeMs) / 1000
            item.seek(to: CMTime(value: CMTimeValue(startTimeMs), timescale: 1000),
                      toleranceBefore: .positiveInfinity, toleranceAfter: .positiveInfinity, completionHandler: nil)
        }
        player.play()
        startOnceBuffered()
    }

    /// Apple's screen: iOS would go by the phone's languages alone, also when subtitles are off in the app or
    /// another language is preferred there. Without any of `languages` in the film the choice is left to iOS.
    private func startSubtitle(of item: AppleEngineItem, goingOnWith shown: ShownSubtitle?, isOff: Bool, languages: [String]) {
        subtitleWatch = Task { [weak self] in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible), !Task.isCancelled else { return }
            if self?.isChannel == false { self?.subtitleGroup = group }
            guard !item.pickedSubtitle else { return }
            if let shown {
                let option = shown.option.flatMap { shownOption in
                    group.mediaSelectionOption(withPropertyList: shownOption)
                        ?? shown.language.flatMap { Self.subtitle(in: [$0], of: group) }
                        ?? Self.subtitle(in: languages, of: group)
                }
                item.start(with: option, in: group)
            } else if isOff {
                item.start(with: nil, in: group)
            } else if let option = Self.subtitle(in: languages, of: group) {
                item.start(with: option, in: group)
            }
        }
    }

    /// The best one for the first language the film has. A file lists each subtitle twice, the second time with
    /// nothing but its forced lines.
    private static func subtitle(in languages: [String], of group: AVMediaSelectionGroup) -> AVMediaSelectionOption? {
        for language in languages {
            let options = AVMediaSelectionGroup.mediaSelectionOptions(from: group.options, filteredAndSortedAccordingToPreferredLanguages: [language])
                .filter { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
            if let option = options.first(where: { !$0.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility) }) ?? options.first {
                return option
            }
        }
        return nil
    }

    func stop() {
        if isReady, let item, let subtitleGroup {
            // "Off" leaves one with nothing but forced lines.
            let option = item.currentMediaSelection.selectedMediaOption(in: subtitleGroup)
                .flatMap { $0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) ? nil : $0 }
            let wasPicked = item.pickedSubtitle || shownSubtitle?.wasPicked == true
            shownSubtitle = ShownSubtitle(itemId: itemId, wasPicked: wasPicked, option: option?.propertyList(), language: option?.extendedLanguageTag)
        }
        item?.restoreCaptions()
        subtitleGroup = nil
        [startWatch, tracksWatch, playlistWatch, pipSubtitle, subtitleWatch].forEach { $0?.cancel() }
        observers = []
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        pip = nil
        ambientOutput = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        picture.playerLayer.player = nil
        surface.show(nil)
        player = nil
        item = nil
        isReady = false
        hasEnded = false
        hasFailed = false
        isPlaying = false
        isApplePipActive = false
        opensAtResumePosition = false
        askedForDecoder = false
        playlistIsDolbyVision = false
        sourceIsDolbyVision = false
        seconds = 0
        seekTarget = nil
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func resume() {
        Self.activateAudioSession(setsCategory: false)
        if hasEnded { seek(toSeconds: 0) }
        player?.play()
        isPlaying = true
    }

    func seek(to position: Float) {
        let length = length
        if length > 0 { seek(toSeconds: Double(position) * length) }
    }

    func seekTime(ms: Int32) { seek(toSeconds: Double(ms) / 1000) }

    private func seek(toSeconds wanted: Double) {
        guard let player, let item else { return }
        let target = max(0, wanted), time = CMTime(seconds: target, preferredTimescale: 1000)
        hasEnded = false
        guard isReady else {
            item.seek(to: time, toleranceBefore: .positiveInfinity, toleranceAfter: .positiveInfinity, completionHandler: nil)
            return
        }
        seekTarget = target
        // To the nearest keyframe: exact seeks decode everything from there on.
        player.seek(to: time, toleranceBefore: .positiveInfinity, toleranceAfter: .positiveInfinity) { [weak self] _ in
            Task { @MainActor [weak self] in if let self, self.seekTarget == target { self.seekTarget = nil } }
        }
        player.play()
    }

    func setRate(_ rate: Float) {
        player?.defaultRate = rate
        if let player, player.rate > 0 { player.rate = rate }
    }

    func setVolume(_ value: Int32) { player?.volume = min(1, Float(value) / 100) }
    /// The view does it.
    func setBrightnessBoost(_ value: Float) {}

    var currentTimeMs: Int32 { Int32((seekTarget ?? seconds) * 1000) }
    var duration: Int32 { Int32(length * 1000) }
    var position: Float { length > 0 ? Float((seekTarget ?? seconds) / length) : 0 }

    /// Seconds; 0 for a channel.
    private var length: Double {
        guard !isChannel, isReady, let length = item?.duration.seconds, length.isFinite else { return 0 }
        return length
    }

    /// AVPlayer judges the connection by how fast a segment arrives. From this device that is the pace
    /// of the source, so it waited for seconds with the picture already there. Start as soon as a
    /// moment is buffered; a connection that is really too slow stalls it again.
    private func startOnceBuffered() {
        startWatch?.cancel()
        guard let player, let item else { return }
        let isChannel = isChannel, enough = item.localRemux == nil ? Self.firstBuffer : 1
        startWatch = Task { [weak self] in
            var last = Double.infinity, moved = 0, tries = 0, hasPlayed = false
            while isChannel || tries < 300 {
                tries += 1
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, self?.item === item else { return }
                guard item.status == .readyToPlay else { continue }
                let now = item.currentTime()
                // Right after a seek the player still says it is playing: believe only the clock.
                let step = now.seconds - last
                last = now.seconds
                moved = step > 0 && step < 0.5 ? moved + 1 : 0
                // A channel never arrives faster than it plays, so AVPlayer would wait for ever
                // after a stall as well: keep watching.
                if moved >= 3 { if isChannel { hasPlayed = true } else { return } }
                guard player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { continue }
                let buffered = item.loadedTimeRanges.map(\.timeRangeValue)
                    .first { $0.containsTime(now) }.map { ($0.end - now).seconds } ?? 0
                if buffered >= (isChannel ? (hasPlayed ? 2 : 0.5) : enough) { player.playImmediately(atRate: player.defaultRate) }
            }
        }
    }

    /// As for films: iOS then offers its sound processing and long-form AirPlay. iOS ends the session
    /// when it interrupts the app, so it is started again whenever playback is.
    private static func activateAudioSession(setsCategory: Bool) {
        let session = AVAudioSession.sharedInstance()
        if setsCategory { try? session.setCategory(.playback, mode: .moviePlayback, policy: .longFormVideo) }
        try? session.setActive(true)
    }

    // MARK: - Watching AVPlayer

    private func observe(_ player: AVPlayer, _ item: AppleEngineItem) {
        func watch<P: Publisher>(_ publisher: P, _ action: @escaping (AppleEngine, P.Output) -> Void) where P.Failure == Never {
            publisher.receive(on: DispatchQueue.main).sink { [weak self] value in
                guard let self, self.item === item else { return }
                action(self, value)
            }.store(in: &observers)
        }
        func posted(_ name: Notification.Name, _ object: AnyObject? = nil) -> NotificationCenter.Publisher {
            NotificationCenter.default.publisher(for: name, object: object)
        }
        watch(item.publisher(for: \.status)) { $0.statusChanged($1) }
        watch(player.publisher(for: \.timeControlStatus)) { $0.timeControlChanged($1) }
        watch(posted(AVPlayerItem.didPlayToEndTimeNotification, item)) { engine, _ in engine.ended() }
        watch(posted(AVPlayerItem.failedToPlayToEndTimeNotification, item)) { engine, note in
            engine.fail(with: note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)
        }
        watch(posted(AVPlayerItem.timeJumpedNotification, item)) { engine, _ in
            guard engine.isReady else { return }
            engine.reportTime(item.currentTime().seconds)
            engine.delegate?.engineStateChanged(isPlaying: engine.isPlaying, isBuffering: false, error: nil)
        }
        watch(player.publisher(for: \.isExternalPlaybackActive).removeDuplicates()) { engine, isActive in
            engine.onExternalPlayback?(isActive)
        }
        watch(posted(AVAudioSession.interruptionNotification)) { engine, note in engine.interrupted(note) }
        watch(posted(UIApplication.didEnterBackgroundNotification)) { engine, _ in
            engine.enteredBackground()
            item.restoreCaptions()
        }
        watch(posted(UIApplication.willEnterForegroundNotification)) { engine, _ in
            engine.picture.playerLayer.player = engine.player
            item.matchCaptions()
        }
        // Not by way of the queue, which no longer runs then.
        posted(UIApplication.willTerminateNotification).sink { [weak item] _ in item?.restoreCaptions() }.store(in: &observers)
#if DEBUG
        watch(posted(AVPlayerItem.newErrorLogEntryNotification, item)) { _, _ in
            guard let event = item.errorLog()?.events.last else { return }
            routeLog("avplayer error log \(event.errorStatusCode) \(event.errorDomain) \(event.errorComment ?? "-")")
        }
        watch(posted(AVPlayerItem.playbackStalledNotification, item)) { _, _ in routeLog("avplayer stalled") }
#endif
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] time in
                MainActor.assumeIsolated {
                    guard let self, self.isReady, self.item === item else { return }
                    self.reportTime(time.seconds)
                    self.reportStats()
                }
        }
    }

    private func statusChanged(_ status: AVPlayerItem.Status) {
        switch status {
        case .failed: fail(with: item?.error)
        case .readyToPlay: waitForPicture()
        default: break
        }
    }

    /// AVPlayer can be ready a moment before it lists the tracks.
    private func waitForPicture() {
        guard !isReady, tracksWatch == nil || tracksWatch?.isCancelled == true else { return }
        tracksWatch = Task { [weak self] in
            for _ in 0..<160 {
                guard !Task.isCancelled, let self else { return }
                if let track = self.tracks(.video).first?.assetTrack {
                    if track.isPlayable { self.becameReady() } else { self.fail(with: nil) }
                    return
                }
                // With the picture on a television AVPlayer may list none, and at times it already plays without.
                if self.player?.isExternalPlaybackActive == true || self.picture.playerLayer.isReadyForDisplay { self.becameReady(); return }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if !Task.isCancelled { self?.fail(with: nil) }
        }
    }

    private func becameReady() {
        guard let item, let player else { return }
        isReady = true
        // The television may have started from the beginning.
        if player.isExternalPlaybackActive, seconds - item.currentTime().seconds > 15 { seek(toSeconds: seconds) }
        item.preferredForwardBufferDuration = isChannel ? Self.channelBuffer : Self.buffer
        // One sound at a time: the one iOS picked, or the first if a file has several switched on.
        let sounds = tracks(.audio), playing = sounds.first(where: \.isEnabled)
        for sound in sounds where sound !== playing && sound.isEnabled { sound.isEnabled = false }
        isPlaying = player.timeControlStatus != .paused
        log("ready")
        delegate?.engineStateChanged(isPlaying: isPlaying, isBuffering: false, error: nil)
        delegate?.engineTracksUpdated(subtitles: subtitleTracks, audio: audioTracks)
        if disablesSubtitles, !isPipActive { disableEngineSubtitles() }
        videoSize = .zero
        reportVideoSize()
        report(route: EngineRouteInfo(player: "AVPlayer"))
    }

    private func reportVideoSize() {
        guard let size = format(of: .video).map({ CMVideoFormatDescriptionGetPresentationDimensions(
            $0, usePixelAspectRatio: true, useCleanAperture: false) }), size.width > 0 else { return }
        videoSize = size
        delegate?.engineVideoSizeChanged(size)
    }

    private func timeControlChanged(_ status: AVPlayer.TimeControlStatus) {
        guard isReady, !hasEnded else { return }
        isPlaying = status != .paused
        log("\(status == .paused ? "paused" : status == .playing ? "playing" : "waiting")")
        delegate?.engineStateChanged(isPlaying: isPlaying, isBuffering: status == .waitingToPlayAtSpecifiedRate, error: nil)
    }

    private func ended() {
        hasEnded = true
        isPlaying = false
        log("ended")
        if isChannel {
            // The connection broke for good.
            fail("ended")
        } else {
            reportTime(length)
            delegate?.engineStateChanged(isPlaying: false, isBuffering: false, error: nil)
        }
    }

    private func fail(with error: Error?) {
#if DEBUG
        routeLog("avplayer failed: \(error.map { "\($0 as NSError)" } ?? "no picture, size \(item?.presentationSize ?? .zero) t=\(item?.currentTime().seconds ?? 0) tracks=\(item?.tracks.map { $0.assetTrack?.mediaType.rawValue ?? "-" } ?? [])")")
#endif
        fail(error?.localizedDescription ?? String(localized: "Playback error", bundle: AppState.currentBundle))
    }

    /// Once for a stream: what follows may come from closing it.
    private func fail(_ reason: String) {
        guard !hasFailed else { return }
        hasFailed = true
        isPlaying = false
        delegate?.engineStateChanged(isPlaying: false, isBuffering: false, error: reason)
    }

    private func interrupted(_ note: Notification) {
        guard let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init) else { return }
        if type == .began {
            pause()
        } else if let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt,
                  AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
            resume()
        }
    }

    private func enteredBackground() {
        guard let player, isPlaying, !player.isExternalPlaybackActive, !isPipActive else { return }
        if usesAppleScreen {
            // Apple's screen decides; a layer of ours would have iOS pause the film.
            picture.playerLayer.player = nil
        } else {
            pause()
        }
    }

    private func reportTime(_ time: Double) {
        guard time.isFinite else { return }
        seconds = max(0, time)
        guard !isChannel, length > 0 else { return }
        delegate?.enginePositionChanged(position: position, currentMs: currentTimeMs, durationMs: duration)
    }

    private func log(_ event: String) {
#if DEBUG
        guard let item else { return }
        let now = item.currentTime()
        let end = item.loadedTimeRanges.map(\.timeRangeValue).first { $0.containsTime(now) }?.end ?? now
        routeLog(String(format: "avplayer %@ t=%.1f buffered=%.1fs", event, now.seconds, (end - now).seconds))
#endif
    }

    // MARK: - Tracks

    private func tracks(_ type: AVMediaType) -> [AVPlayerItemTrack] {
        item?.tracks.filter { $0.assetTrack?.mediaType == type } ?? []
    }

    private func list(_ type: AVMediaType) -> [(index: Int32, name: String)] {
        tracks(type).enumerated().map { (Int32($0.offset), $0.element.assetTrack?.languageCode ?? "") }
    }

    private func current(_ type: AVMediaType) -> Int32 {
        tracks(type).firstIndex(where: \.isEnabled).map { Int32($0) } ?? -1
    }

    var subtitleTracks: [(index: Int32, name: String)] { list(.subtitle) }
    var audioTracks: [(index: Int32, name: String)] { list(.audio) }
    var currentSubtitleTrackIndex: Int32 { current(.subtitle) }
    var currentAudioTrackIndex: Int32 { current(.audio) }

    func setSubtitleTrack(_ index: Int32) {
        // In Apple's screen they are its business, once `startSubtitle` has set the first one.
        guard !usesAppleScreen else { return }
        for (i, track) in tracks(.subtitle).enumerated() { track.isEnabled = Int32(i) == index }
    }

    func setAudioTrack(_ index: Int32) {
        for (i, track) in tracks(.audio).enumerated() { track.isEnabled = Int32(i) == index }
        // Drops the sound already buffered.
        if isReady, let item { seek(toSeconds: seekTarget ?? item.currentTime().seconds) }
    }

    func disableEngineSubtitles() {
        disablesSubtitles = true
        setSubtitleTrack(-1)
    }

    /// The app draws its own subtitles in its own screen.
    func setSubtitleDelay(ms: Int) {}
    func addExternalSubtitle(url: URL) {}
    func applySubtitleAppearance(appState: AppState, disableSubs: Bool) { disablesSubtitles = disableSubs }

    // MARK: - Screen

    /// Once there is something to show.
    var applePlayer: AVPlayer? { usesAppleScreen && isReady ? player : nil }

    func makeVideoSurface() -> AnyView { AnyView(PlayerSurface(view: surface)) }

    func stillPicture() -> UIView? {
        surface.subviews.isEmpty ? nil : surface.snapshotView(afterScreenUpdates: false)
    }

    var supportsAmbientFrames: Bool { true }

    /// The frame on screen now, scaled down by AVFoundation in hardware.
    ///
    /// Not with Dolby Vision: once an `AVPlayerItemVideoOutput` is on the item, iOS shows the picture without
    /// its Dolby Vision processing (profile 5 turns pink and green). Then the repackaging makes the colours
    /// itself from the keyframes (`DolbyVisionAmbient`); without it there is no glow.
    func ambientFrame() -> CVPixelBuffer? {
        guard let item else { return nil }
        if let remux = item.localRemux, remux.makesAmbientFrames {
            return remux.ambientFrame(at: item.currentTime().seconds)
        }
        // A repackaged file without Dolby Vision for AVPlayer (7, 8.2) plays as plain HDR: its frames are fine.
        guard !(playlistIsDolbyVision || sourceIsDolbyVision && item.localRemux == nil) else { return nil }
        let output = ambientOutput ?? {
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 160,
                kCVPixelBufferHeightKey as String: 90,
            ])
            item.add(output)
            ambientOutput = output
            return output
        }()
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        guard output.hasNewPixelBuffer(forItemTime: time) else { return nil }
        return output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
    }

    // MARK: - Picture in picture

    private func setUpPictureInPicture() {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let pip = AVPictureInPictureController(playerLayer: picture.playerLayer) else { return }
        // Apple's screen brings its own.
        pip.canStartPictureInPictureAutomaticallyFromInline = !usesAppleScreen
        // Nothing to skip to in a channel.
        pip.requiresLinearPlayback = isChannel
        pip.delegate = self
        self.pip = pip
        pip.publisher(for: \.isPictureInPictureActive).dropFirst().receive(on: DispatchQueue.main).sink { [weak self] isActive in
            if isActive { self?.onPipStarted?() } else { self?.onPipStopped?() }
        }.store(in: &observers)
    }

    var isPipSupported: Bool { pip != nil }
    var isPipActive: Bool { isApplePipActive || pip?.isPictureInPictureActive == true }
    func startPip() { pip?.startPictureInPicture() }
    func stopPip() { pip?.stopPictureInPicture() }

    func showPipSubtitle(_ index: Int32?) {
        pipSubtitle?.cancel()
        pipSubtitle = Task { [weak self] in
            guard let item = self?.item, let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
                  !Task.isCancelled else { return }
            // Also when it stays the same one: AVPlayer asks for the lines again, see `SubtitleFiles.delay`.
            item.select(nil, in: group)
            let option = index.flatMap { index in group.options.first { $0.displayName == "\(index)" } }
            if let option { item.select(option, in: group) }
#if DEBUG
            routeLog("pip subtitle \(index.map { "\($0)" } ?? "off"): \(option == nil ? "none" : "found") of \(group.options.map(\.displayName))")
#endif
        }
    }

    func addPipSubtitleLayer() {}
    func removePipSubtitleLayer() {}
    func updatePipSubtitleText(_ text: String) {}

    // MARK: - Capabilities

    var needsManualResumeSeek: Bool { !opensAtResumePosition }
    var isOpeningAtResumePosition: Bool { opensAtResumePosition }

    // MARK: - Statistics

    private func format(of type: AVMediaType) -> CMFormatDescription? {
        let tracks = tracks(type)
        guard let format = (tracks.first(where: \.isEnabled) ?? tracks.first)?.assetTrack?.formatDescriptions.first else { return nil }
        return (format as! CMFormatDescription)
    }

    private func report(route newRoute: EngineRouteInfo) {
        guard newRoute != route else { return }
        route = newRoute
        delegate?.engineRouteUpdated(newRoute)
    }

    private var statsReportedAt: CFTimeInterval = 0

    /// Once a second: reading the formats and the access log ten times a second showed in the profile.
    private func reportStats() {
        guard let item else { return }
        let time = CACurrentMediaTime()
        guard time - statsReportedAt >= 1 else { return }
        statsReportedAt = time
        findDecoder()
        // Not known while a television shows the film.
        if videoSize == .zero { reportVideoSize() }
        var stats = EngineStats()
        stats.videoInfo = videoInfo
        stats.audioInfo = format(of: .audio).map(Self.describe(audio:)) ?? ""
        let now = item.currentTime()
        stats.bufferedSeconds = item.loadedTimeRanges.map(\.timeRangeValue).first { $0.containsTime(now) }?.end.seconds ?? 0
        // The rate AVPlayer really shows; only the video track has one.
        stats.fps = Double(item.tracks.map(\.currentVideoFrameRate).max() ?? 0)
        if let event = item.accessLog()?.events.last {
            // observedBitrate is the download speed (hundreds of Mbps while filling the
            // buffer), not the stream's bitrate.
            stats.inputBitrateMbps = max(0, event.observedBitrate) / 1_000_000
            let media = max(0, event.averageVideoBitrate) + max(0, event.averageAudioBitrate)
            stats.demuxBitrateMbps = (media > 0 ? media : max(0, event.indicatedBitrate)) / 1_000_000
            stats.readBytes = Int(event.numberOfBytesTransferred)
        }
        delegate?.engineStatsUpdated(stats)
    }

    private var videoInfo: EngineVideoInfo? {
        guard let format = format(of: .video) else { return nil }
        let codec: String
        let type = CMFormatDescriptionGetMediaSubType(format)
        switch type {
        case kCMVideoCodecType_H264: codec = "H264"
        case kCMVideoCodecType_HEVC, kCMVideoCodecType_DolbyVisionHEVC: codec = "HEVC"
        case kCMVideoCodecType_AV1: codec = "AV1"
        case kCMVideoCodecType_VP9: codec = "VP9"
        default: codec = format.mediaSubType.description.trimmingCharacters(in: CharacterSet(charactersIn: "' ")).uppercased()
        }
        let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        let isPQ = transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
        let isHLG = transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
        let isDolbyVision = type == kCMVideoCodecType_DolbyVisionHEVC || isPQ && playlistIsDolbyVision
            || atoms?.keys.contains { ["dvcC", "dvvC", "dvwC"].contains($0) } == true
        return EngineVideoInfo(codec: codec, resolution: videoSize.width > 0 ? "\(Int(videoSize.width))×\(Int(videoSize.height))" : "",
                               bitDepth: isPQ || isHLG || isDolbyVision ? "10-bit" : "8-bit",
                               range: isDolbyVision ? "DOVI" : isPQ ? "HDR10" : isHLG ? "HLG" : "SDR")
    }

    /// Codec and channels, like "EAC3 5.1".
    private static func describe(audio format: CMFormatDescription) -> String {
        guard let sound = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return "" }
        let codec: String
        switch sound.mFormatID {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: codec = "AAC"
        case kAudioFormatAC3: codec = "AC3"
        case kAudioFormatEnhancedAC3: codec = "EAC3"
        case kAudioFormatMPEGLayer3: codec = "MP3"
        case kAudioFormatOpus: codec = "OPUS"
        case kAudioFormatFLAC: codec = "FLAC"
        case kAudioFormatAppleLossless: codec = "ALAC"
        case kAudioFormatLinearPCM: codec = "PCM"
        default: return ""
        }
        return codec + EngineStats.channelLayout(Int(sound.mChannelsPerFrame))
    }

    /// AVPlayer does not say what decodes the picture: VideoToolbox is asked, once the format is known.
    private func findDecoder() {
        guard !askedForDecoder, let item, let format = format(of: .video) else { return }
        askedForDecoder = true
        Task { [weak self] in
            let hardware = await Task.detached { DeviceDecodeCapabilities.usesHardware(for: format) }.value
            guard let self, self.item === item else { return }
            var refined = self.route
            refined.decoder = hardware.map { $0 ? .hardware : .software("VideoToolbox") } ?? .notReported("AVFoundation")
            self.report(route: refined)
        }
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
}

extension AppleEngine: AVPictureInPictureControllerDelegate {
    func pictureInPictureController(_: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        done(true)
    }

    func pictureInPictureController(_: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        log("pip failed: \(error.localizedDescription)")
        onPipStopped?()
    }
}

/// The picture in the app's own screen.
private final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
#endif
