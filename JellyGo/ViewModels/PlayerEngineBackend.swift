import SwiftUI
import AVFoundation
import CoreVideo

// MARK: - Player Engine Backend Protocol

protocol PlayerEngineBackend: AnyObject {
    var delegate: PlayerEngineDelegate? { get set }

    func play(url: URL, startTimeMs: Int32, options: [String: Any])
    func stop()
    func pause()
    func resume()
    func seek(to position: Float)
    func seekTime(ms: Int32)
    func setRate(_ rate: Float)
    func setVolume(_ value: Int32)
    func setBrightnessBoost(_ value: Float)

    var currentTimeMs: Int32 { get }
    var duration: Int32 { get }
    var position: Float { get }
    var isPlaying: Bool { get }
    var videoSize: CGSize { get }

    var subtitleTracks: [(index: Int32, name: String)] { get }
    var audioTracks: [(index: Int32, name: String)] { get }
    var currentSubtitleTrackIndex: Int32 { get }
    var currentAudioTrackIndex: Int32 { get }
    func setSubtitleTrack(_ index: Int32)
    func setAudioTrack(_ index: Int32)
    func disableEngineSubtitles()
    func setSubtitleDelay(ms: Int)
    func addExternalSubtitle(url: URL)

    func applySubtitleAppearance(appState: AppState, disableSubs: Bool)

    @MainActor func makeVideoSurface() -> AnyView

    // MARK: - Engine Capabilities

    /// True if this engine renders Dolby Vision incorrectly and needs server-side transcode.
    var needsDoviTranscode: Bool { get }

    /// True if this engine needs a manual seekTime() call after playback starts to reach resume position.
    /// False if the engine handles startPlayTime internally (e.g. via KSOptions.startPlayTime).
    var needsManualResumeSeek: Bool { get }

    /// True if the engine was told to open at the resume position but is only getting there
    /// (AVPlayer reports ready before the first picture): no seek needed, but keep the loading
    /// overlay until playback really moves.
    var isOpeningAtResumePosition: Bool { get }

    /// Maximum ms to wait for resume seek to settle before dismissing loading overlay.
    var resumeSeekTimeoutMs: Int { get }

    /// Extra delay (seconds) after resume seek settles before dismissing loading (smooths transition).
    var resumeSeekSettleDelay: TimeInterval { get }

    /// True if this engine reports HLS transcode time relative to stream start (0-based)
    /// rather than absolute video time. ViewModel will track offset and adjust position/seek.
    var reportsTranscodeTimeRelative: Bool { get }

    /// True if the engine handles brightness/gamma boost internally (e.g. VLC adjustFilter).
    /// False means the view layer should apply a visual brightness modifier.
    var handlesBrightnessBoost: Bool { get }

    /// True if the engine's primary player can't handle MKV/WebM containers natively
    /// and needs server-side remux to MP4.
    var needsContainerRemux: Bool { get }

    // MARK: - Picture-in-Picture

    /// True if this engine supports PiP on the current platform.
    var isPipSupported: Bool { get }

    /// True if PiP is currently active.
    var isPipActive: Bool { get }

    /// Start Picture-in-Picture playback.
    func startPip()

    /// Stop Picture-in-Picture playback.
    func stopPip()

    /// Called when PiP ends externally (user dismissed PiP window).
    /// Engine should notify delegate so ViewModel can clean up.
    var onPipStopped: (() -> Void)? { get set }

    /// Called when PiP starts externally (auto-PiP when app goes to background).
    var onPipStarted: (() -> Void)? { get set }

    // MARK: - PiP Subtitle Overlay

    /// Has the engine draw a subtitle of the stream (by its Jellyfin index); nil: none.
    func showPipSubtitle(_ index: Int32?)

    /// Add a CATextLayer to the video display layer for PiP subtitle rendering.
    func addPipSubtitleLayer()

    /// Remove the PiP subtitle CATextLayer.
    func removePipSubtitleLayer()

    /// Update the PiP subtitle text. Empty string hides the layer.
    func updatePipSubtitleText(_ text: String)

    /// Current video frame for the ambient light (see extension for the default).
    func ambientFrame() -> CVPixelBuffer?
    /// The player for Apple's own screen; nil while something else plays.
    var applePlayer: AVPlayer? { get }
    /// Apple's screen has its own picture in picture.
    var isApplePipActive: Bool { get set }
    /// The picture on screen as a still view. Nil if the engine cannot give one.
    @MainActor func stillPicture() -> UIView?
    var supportsAmbientFrames: Bool { get }

    /// The text subtitles this engine reads from the file it plays, one entry per subtitle track
    /// inside the file (true = picture based, no text). Nil when it hands out none.
    var embeddedSubtitleTracks: [Bool]? { get }
    /// Lines of one of those tracks that are due at this time. Each line is handed out once.
    func embeddedSubtitleLines(track: Int, at seconds: Double) -> [SubtitleEntry]

    /// True if the engine wants MKVs repackaged on this device (`LocalRemux`) instead of by the server.
    var usesLocalRemux: Bool { get }

    /// Whether transcodes may be AV1 for this engine (needs hardware AV1 decoding).
    var allowsAV1Transcode: Bool { get }

    /// Jellyfin DirectPlayProfiles: what this engine plays as-is *and decodes in hardware*
    /// on this device. Anything else goes through the server (remux or transcode) instead
    /// of being decoded on the CPU.
    var directPlayProfiles: [[String: String]] { get }

    /// Jellyfin CodecProfiles: extra conditions per codec/container (Dolby Vision routing).
    var codecProfiles: [[String: Any]] { get }
}

// MARK: - Player Engine Delegate

protocol PlayerEngineDelegate: AnyObject {
    func engineStateChanged(isPlaying: Bool, isBuffering: Bool, error: String?)
    func enginePositionChanged(position: Float, currentMs: Int32, durationMs: Int32)
    func engineTracksUpdated(subtitles: [(Int32, String)], audio: [(Int32, String)])
    func engineVideoSizeChanged(_ size: CGSize)
    func engineStatsUpdated(_ stats: EngineStats)
    func engineRouteUpdated(_ route: EngineRouteInfo)
}

/// Metadata read from the stream the engine is actually decoding.
struct EngineVideoInfo: Equatable {
    var codec: String = ""
    var profile: String = ""
    var resolution: String = ""
    var bitDepth: String = ""
    var range: String = ""
}

struct EngineStats {
    var videoInfo: EngineVideoInfo? = nil
    /// Audio actually being decoded, e.g. "AAC 2.0" (empty when unknown). For transcodes this
    /// differs from the source file's track that PlaybackInfo describes.
    var audioInfo: String = ""
    /// Network throughput: how fast bytes arrive (can far exceed the stream while buffering).
    var inputBitrateMbps: Double = 0
    /// The stream's own bitrate: what the video + audio being played actually use.
    var demuxBitrateMbps: Double = 0
    var readBytes: Int = 0
    var decodedFrames: Int32 = 0
    var droppedFrames: Int32 = 0
    var displayedPictures: Int32 = 0
    var lostAudioBuffers: Int32 = 0
    var fps: Double = 0
    var bufferedSeconds: Double = 0  // how far ahead the buffer extends

    /// " 5.1"; empty if unknown.
    static func channelLayout(_ channels: Int) -> String {
        switch channels {
        case 0: ""
        case 1: " 1.0"
        case 2: " 2.0"
        case 6: " 5.1"
        case 8: " 7.1"
        default: " \(channels)ch"
        }
    }
}

// MARK: - Ambient light frames

extension PlayerEngineBackend {
    /// The frame on screen right now, for the ambient light behind the video.
    /// Engines that cannot hand out frames cheaply return nil (no ambient light).
    func ambientFrame() -> CVPixelBuffer? { nil }
    @MainActor func stillPicture() -> UIView? { nil }
    func showPipSubtitle(_ index: Int32?) {}
    var applePlayer: AVPlayer? { nil }
    var isApplePipActive: Bool { get { false } set {} }
    var supportsAmbientFrames: Bool { false }
    var allowsAV1Transcode: Bool { true }
    var isOpeningAtResumePosition: Bool { false }
    var embeddedSubtitleTracks: [Bool]? { nil }
    var usesLocalRemux: Bool { false }
    func embeddedSubtitleLines(track: Int, at seconds: Double) -> [SubtitleEntry] { [] }
}
