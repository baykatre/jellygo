import Foundation
import CoreMedia
import VideoToolbox

// MARK: - Playback route

/// How the server delivers the stream we are playing.
enum PlaybackMethod: Equatable {
    /// "Direct" quality: the raw file, fetched without asking the server anything.
    case originalFile
    /// The server judged the file playable as-is.
    case directPlay
    /// The server only changes the container; the video stream is copied untouched.
    case remux
    /// The same, but this device changes the container (`LocalRemux`).
    case deviceRemux
    /// The server re-encodes the video.
    case transcode
    /// A downloaded file on this device.
    case local

    /// Jellyfin's TranscodeReasons explain why *direct play* failed (often "VideoCodecNotSupported"
    /// just because one DirectPlayProfile did not match); they do not say whether the HLS stream
    /// copies the video. Only these reasons force a video encode.
    private static let bitrateReasons: Set<String> = [
        "ContainerBitrateExceedsLimit", "VideoBitrateNotSupported",
    ]

    /// First guess from a PlaybackInfo answer. A `.remux` guess is confirmed or corrected
    /// once the engine reports the codec it really decodes (see `confirmed(...)`).
    static func fromServer(transcodingURL: String?, reasons: [String], sourceExceedsBitrateCap: Bool) -> PlaybackMethod {
        guard let transcodingURL, !transcodingURL.isEmpty else { return .directPlay }
        let query = URLComponents(string: transcodingURL)?.queryItems ?? []
        func value(_ name: String) -> String? {
            query.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        if value("AllowVideoStreamCopy")?.lowercased() == "false" { return .transcode }
        if sourceExceedsBitrateCap || reasons.contains(where: bitrateReasons.contains) { return .transcode }
        // Burned-in subtitles need a video encode. (JellyGo draws subtitles itself and strips the
        // subtitle from the stream URL, so this is only a guess until the decoder confirms it.)
        if value("SubtitleMethod")?.caseInsensitiveCompare("Encode") == .orderedSame { return .transcode }
        return .remux
    }

    /// A guess that only the decoded stream can settle (vs. a forced encode).
    static func needsDecoderCheck(transcodingURL: String?, reasons: [String], sourceExceedsBitrateCap: Bool) -> Bool {
        guard let transcodingURL, !transcodingURL.isEmpty else { return false }
        let query = URLComponents(string: transcodingURL)?.queryItems ?? []
        let copyOff = query.contains {
            $0.name.caseInsensitiveCompare("AllowVideoStreamCopy") == .orderedSame && $0.value?.lowercased() == "false"
        }
        return !copyOff && !sourceExceedsBitrateCap && !reasons.contains(where: bitrateReasons.contains)
    }

    /// Server stream checked against what the decoder sees: the same codec at the same
    /// size means the video was copied (remux); anything else was re-encoded.
    static func confirmed(sourceCodec: String, sourceWidth: Int, decodedCodec: String, decodedWidth: Int) -> PlaybackMethod {
        let same = DeviceDecodeCapabilities.normalized(sourceCodec) == DeviceDecodeCapabilities.normalized(decodedCodec)
        let sameSize = sourceWidth == 0 || decodedWidth == 0 || abs(sourceWidth - decodedWidth) <= 8
        return same && sameSize ? .remux : .transcode
    }
}

/// The video decoder the engine is really using.
enum VideoDecoderKind: Equatable {
    case unknown
    /// VideoToolbox (the media engine of the chip).
    case hardware
    /// CPU decoding; the associated value names the decoder, e.g. "dav1d".
    case software(String)
    /// Nobody can say what decodes the video; the associated value names the framework.
    case notReported(String)
}

/// What the engine reports about how it plays the stream.
struct EngineRouteInfo: Equatable {
    /// "KSPlayer" or "VLC"; empty for AVPlayer.
    var engine: String = ""
    /// The player inside the engine: "AVPlayer", "FFmpeg", "libVLC".
    var player: String = ""
    var decoder: VideoDecoderKind = .unknown
    /// The player that was tried first and could not open the stream.
    var fellBackFrom: String? = nil

    var label: String {
        [engine, player].filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
    }
}

// MARK: - AVPlayer compatibility

/// Files AVPlayer is known to reject. Finding out by trying costs a few seconds; these start on FFmpeg.
nonisolated enum AVPlayerCompatibility {
    private static let audioCodecs: Set<String> = ["aac", "ac3", "eac3", "mp3", "flac", "alac", "opus", "pcm_s16le", "pcm_s24le"]

    static func cannotPlay(video: JellyfinMediaStream?, audio: JellyfinMediaStream?) -> Bool {
        if let video {
            // Apple decodes HEVC only with the hvc1/dvh1 sample entry; hev1/dvhe is refused.
            if let tag = video.codecTag?.lowercased(), tag == "hev1" || tag == "dvhe" { return true }
            let codec = DeviceDecodeCapabilities.normalized(video.codec ?? "")
            if !codec.isEmpty, !["h264", "hevc", "av1", "mpeg4"].contains(codec), codec != "vp9" || !DeviceDecodeCapabilities.vp9 { return true }
            if codec == "h264", (video.bitDepth ?? 8) > 8 { return true }
        }
        if let audio, !canPlay(audio: audio) { return true }
        return false
    }

    /// Whether AVPlayer decodes the video once it is in a container it knows; the sample entry is written anew.
    static func canPlayRepackaged(_ video: JellyfinMediaStream?) -> Bool {
        guard let video, let codec = video.codec.map(DeviceDecodeCapabilities.normalized) else { return true }
        return ["hevc", "av1"].contains(codec) || codec == "h264" && (video.bitDepth ?? 8) <= 8
            || codec == "vp9" && DeviceDecodeCapabilities.vp9
    }

    /// Few televisions decode these from AirPlay; the server converts them.
    static func mustConvertForTelevision(_ video: JellyfinMediaStream?) -> Bool {
        ["av1", "vp9"].contains(DeviceDecodeCapabilities.normalized(video?.codec ?? ""))
    }

    static func canPlay(audio: JellyfinMediaStream) -> Bool {
        audio.codec.map { audioCodecs.contains($0.lowercased()) } ?? true
    }

    /// False for files in a container AVPlayer does not know. `container` may be empty or a list.
    static func mayOpen(_ url: URL, container: String?) -> Bool {
        let unknown: Set<String> = ["mkv", "webm", "avi", "wmv", "asf", "flv", "ogg", "ogm", "ogv", "rm", "rmvb", "divx", "vob"]
        let names = (container.flatMap { $0.isEmpty ? nil : $0 } ?? url.pathExtension).lowercased()
        return !names.split(separator: ",").contains { unknown.contains(String($0)) } && !isMatroskaFile(url)
    }

    /// Downloads are all saved as `{id}.mp4`, even an original-quality MKV, so the extension
    /// cannot be trusted. Matroska/WebM files start with the EBML magic 1A 45 DF A3.
    private static func isMatroskaFile(_ url: URL) -> Bool {
        guard url.isFileURL, let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == Data([0x1A, 0x45, 0xDF, 0xA3])
    }

    static func opens(container: String?) -> Bool {
        (container ?? "").lowercased().split(separator: ",").contains { ["mp4", "m4v", "mov"].contains($0) }
    }

    /// For the statistics. Jellyfin calls an MP4 "mov" or "mov,mp4,m4a,3gp,3g2,mj2".
    static func name(of container: String?) -> String {
        opens(container: container) ? "MP4" : container?.uppercased() ?? "\u{2014}"
    }

    /// Files often carry TrueHD or DTS next to an AC3/EAC3 of the same language. Unless the user
    /// asked for that very track, the second one plays as it is; the server would turn the first
    /// into AAC. Nil if there is none.
    static func audioToPlay(instead audio: JellyfinMediaStream, of streams: [JellyfinMediaStream],
                            wasChosen: Bool, isPlayable: (JellyfinMediaStream) -> Bool = canPlay(audio:)) -> JellyfinMediaStream? {
        if isPlayable(audio) { return audio }
        guard !wasChosen else { return nil }
        return streams.first {
            isPlayable($0) && $0.language == audio.language
                && $0.displayTitle?.range(of: "comment|descri", options: [.regularExpression, .caseInsensitive]) == nil
        }
    }
}

// MARK: - Device decode capabilities

/// What the media engine of this device decodes in hardware.
nonisolated enum DeviceDecodeCapabilities {
    static let hevc = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
    /// A17 Pro / M3 and newer.
    static let av1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
    /// iOS keeps this decoder from apps that have not asked for it. Asking serves AVPlayer and FFmpeg alike.
    static let vp9: Bool = {
        guard #available(iOS 26.2, *) else { return false }
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        return VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9)
    }()
    /// HEVC with Dolby Vision metadata.
    static let dolbyVision = VTIsHardwareDecodeSupported(kCMVideoCodecType_DolbyVisionHEVC)

    /// Which decoder VideoToolbox picks for exactly this stream (codec, profile, size, depth).
    /// AVPlayer decodes through VideoToolbox but does not report on it, so the question is put
    /// to VideoToolbox with the format AVPlayer is playing. Nil if it gives no answer.
    static func usesHardware(for format: CMFormatDescription) -> Bool? {
        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                           imageBufferAttributes: nil, outputCallback: nil,
                                           decompressionSessionOut: &session) == noErr, let session else { return nil }
        defer { VTDecompressionSessionInvalidate(session) }
        var value: CFTypeRef?
        let status = withUnsafeMutablePointer(to: &value) {
            VTSessionCopyProperty(session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                  allocator: nil, valueOut: $0)
        }
        guard status == noErr else { return nil }
        return value as? Bool
    }

    /// By FFmpeg / Jellyfin codec name ("h264", "hevc", "av1", "vp9" ...).
    static func hardware(codecName: String) -> Bool {
        switch normalized(codecName) {
        case "h264", "mpeg4": return true
        case "hevc": return hevc
        case "av1": return av1
        case "vp9": return vp9
        default: return false
        }
    }

    /// Lowercased codec name with aliases folded ("h265" → "hevc", "avc" → "h264").
    static func normalized(_ codecName: String) -> String {
        let name = codecName.lowercased().components(separatedBy: " (").first ?? ""
        switch name {
        case "h265", "hev1", "hvc1": return "hevc"
        case "avc", "avc1": return "h264"
        case "av01", "libdav1d": return "av1"
        default: return name
        }
    }
}

#if DEBUG
/// Debug-only playback route log: printed and appended to Documents/route.log so it can be
/// pulled off a device (`devicectl device copy from`) when no console is attached.
func routeLog(_ message: String) {
    let line = "[ROUTE] \(Date().formatted(.iso8601)) \(message)\n"
    print(line, terminator: "")
    guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
          let data = line.data(using: .utf8) else { return }
    let url = dir.appendingPathComponent("route.log")
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    } else {
        try? data.write(to: url)
    }
}
#endif
