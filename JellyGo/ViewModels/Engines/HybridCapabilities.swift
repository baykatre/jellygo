import Foundation

/// AVPlayer (`AppleEngine`) and FFmpeg (`KSEngine`) share the work: the server is told what the two
/// play between them, and `PlayerViewModel` gives each stream to the one that can.
protocol HybridEngine: PlayerEngineBackend {}

private enum FFmpegFormats {
    static let containers = "mkv,webm,ts,m2ts,mpegts,avi"
    static let av1Containers = "mkv,webm"
    /// Containers whose HEVC reaches KSPlayer's own decoder (transport streams do not).
    static let dolbyVisionContainers = "mkv,webm"
    static let transportContainers = "ts,m2ts,mpegts,avi"
    static let nonDolbyVisionRanges = "SDR|HDR10|HLG|HDR10Plus|Unknown"
    /// Dolby Vision 8.1 and 8.4. DOVI is profile 5 (or 10.0), DOVIWithSDR 8.2, DOVIWithEL* profile 7.
    static let dolbyVisionRanges = DeviceDecodeCapabilities.dolbyVision
        ? "DOVIWithHDR10|DOVIWithHDR10Plus|DOVIWithHLG" : ""
}

extension HybridEngine {
    /// AVPlayer renders every Dolby Vision profile (5 included) natively, and `codecProfiles`
    /// sends it what FFmpeg cannot render, so DV is copied to AVPlayer instead of re-encoded.
    var needsDoviTranscode: Bool { false }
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
    /// The setting decides what the server is told (`PlayerEngine`):
    ///
    /// Automatic and Apple's interface: whatever AVPlayer can decode must reach it. MP4/MOV plays as it is,
    /// MKV is repackaged on this device (`LocalRemux`), and the rest goes through a server remux (video
    /// copied into fMP4 HLS, DTS/TrueHD → AAC). FFmpeg only direct-plays video AVPlayer cannot decode
    /// (MPEG-2, 10-bit H.264...) and VP9 that cannot be repackaged here. Apple's interface has no FFmpeg: the server converts that as well.
    ///
    /// "Always KSPlayer": everything FFmpeg plays is direct-played, with all its audio and no server work.
    /// Except Dolby Vision that it cannot render: it shows only the base layer, and profile 5 has none
    /// (`needsAVPlayer`). What the server converts is AVPlayer's too.
    ///
    /// Either way AVPlayer refuses HEVC with the hev1/dvhe sample entry, so such MP4/MOV files
    /// are remuxed (the server writes an Apple tag) when they must reach AVPlayer.
    /// "Direct" quality and downloaded MKV files always use FFmpeg; they never ask the server. Channels
    /// use it when they are not repackaged on this device (`LiveRemux`).
    var usesLocalRemux: Bool { !alwaysUsesFFmpeg }
    var alwaysUsesFFmpeg: Bool { AppState.shared?.playerEngine == .ksPlayer }

    private var usesAppleScreen: Bool { AppState.shared?.playerEngine == .apple }

    /// Dolby Vision that FFmpeg shows in the wrong colours or without its metadata.
    func needsAVPlayer(videoRange: String) -> Bool {
        videoRange.hasPrefix("DOVI") && !FFmpegFormats.dolbyVisionRanges.split(separator: "|").contains { $0 == videoRange }
    }

    var codecProfiles: [[String: Any]] {
        let hev1Refused: [[String: Any]] = [
            ["Condition": "NotEquals", "Property": "VideoCodecTag", "Value": "hev1", "IsRequired": false],
            ["Condition": "NotEquals", "Property": "VideoCodecTag", "Value": "dvhe", "IsRequired": false],
        ]
        let hevcInMP4: [String: Any] = ["Type": "Video", "Codec": "hevc", "Container": "mp4,m4v,mov", "Conditions": hev1Refused]
        if usesAppleScreen { return JellyfinMediaRequestBuilder.eightBitH264CodecProfiles + [hevcInMP4] }
        if !alwaysUsesFFmpeg {
            return [
                // H.264 in FFmpeg's containers only when AVPlayer cannot decode it (10-bit, Hi10P).
                [
                    "Type": "Video",
                    "Codec": "h264",
                    "Container": FFmpegFormats.containers,
                    "Conditions": [
                        ["Condition": "GreaterThanEqual", "Property": "VideoBitDepth", "Value": "10", "IsRequired": false],
                    ],
                ],
                hevcInMP4,
            ]
        }
        let ffmpegRanges = [FFmpegFormats.nonDolbyVisionRanges, FFmpegFormats.dolbyVisionRanges].filter { !$0.isEmpty }.joined(separator: "|")
        let avPlayerDolbyVision = JellyfinMediaRequestBuilder.dolbyVisionRangeTypes.split(separator: "|")
            .filter { !FFmpegFormats.dolbyVisionRanges.split(separator: "|").contains($0) }.joined(separator: "|")
        return [
            // HEVC in FFmpeg's containers, with the Dolby Vision it can render; the rest goes to AVPlayer.
            [
                "Type": "Video",
                "Codec": "hevc",
                "Container": FFmpegFormats.dolbyVisionContainers,
                "Conditions": [
                    ["Condition": "EqualsAny", "Property": "VideoRangeType", "Value": ffmpegRanges, "IsRequired": false],
                ],
            ],
            [
                "Type": "Video",
                "Codec": "hevc",
                "Container": FFmpegFormats.transportContainers,
                "Conditions": [
                    ["Condition": "EqualsAny", "Property": "VideoRangeType",
                     "Value": FFmpegFormats.nonDolbyVisionRanges, "IsRequired": false],
                ],
            ],
            // AV1 only without Dolby Vision (profile 10).
            [
                "Type": "Video",
                "Codec": "av1",
                "Container": FFmpegFormats.av1Containers,
                "Conditions": [
                    ["Condition": "EqualsAny", "Property": "VideoRangeType",
                     "Value": FFmpegFormats.nonDolbyVisionRanges, "IsRequired": false],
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
        if alwaysUsesFFmpeg, DeviceDecodeCapabilities.hevc { ffmpegCodecs.insert("hevc", at: 1) }
        if DeviceDecodeCapabilities.vp9 { ffmpegCodecs.append("vp9") }
        var profiles = [
            // AVPlayer: decodes H.264/HEVC (and AV1 on A17 Pro/M3+, VP9 on most chips) in hardware.
            [
                "Container": "mp4,m4v,mov",
                "Type": "Video",
                "VideoCodec": JellyfinMediaRequestBuilder.hardwareVideoCodecs(av1: true, vp9: true),
                "AudioCodec": alwaysUsesFFmpeg ? JellyfinMediaRequestBuilder.ffmpegAudioCodecs : JellyfinMediaRequestBuilder.avPlayerAudioCodecs,
            ],
            // FFmpeg: codecs AVPlayer cannot play (and 10-bit H.264); H.264/HEVC when it plays everything.
            [
                "Container": FFmpegFormats.containers,
                "Type": "Video",
                "VideoCodec": ffmpegCodecs.joined(separator: ","),
                "AudioCodec": JellyfinMediaRequestBuilder.ffmpegAudioCodecs,
            ],
        ]
        if usesAppleScreen { return [profiles[0]] }
        // AV1 in FFmpeg only in hardware: libdav1d needs ~300% CPU for 4K60.
        if alwaysUsesFFmpeg, DeviceDecodeCapabilities.av1 {
            profiles.append([
                "Container": FFmpegFormats.av1Containers,
                "Type": "Video",
                "VideoCodec": "av1",
                "AudioCodec": JellyfinMediaRequestBuilder.ffmpegAudioCodecs,
            ])
        }
        return profiles
    }
}
