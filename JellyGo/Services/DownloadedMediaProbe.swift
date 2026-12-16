import AVFoundation

/// What a downloaded file really holds. A download in a reduced quality is a new encode of the
/// server's file: codec, frame size, bitrate and audio differ from what the server reports for
/// its source (kept in `<id>_details.json`), so the detail page reads them from the file itself.
enum DownloadedMediaProbe {
    struct Info {
        let itemId: String
        /// Video and audio tracks of the file, in the server's stream shape.
        let streams: [JellyfinMediaStream]
        let fileSize: Int64?
        /// The download quality the user chose ("2 Mbps").
        let qualityLabel: String
    }

    /// Keyed by item id + file size: a re-download with another quality has another size.
    private static var cache: [String: Info] = [:]

    /// Whether the server's stream info misdescribes this download: it was transcoded,
    /// or the server info was never saved.
    static func needsProbe(_ download: DownloadedItem) -> Bool {
        download.quality != VideoQuality.direct.rawValue
            || DownloadManager.loadItemDetails(itemId: download.id)?.mediaStreams?.contains(where: \.isVideo) != true
    }

    static func info(for download: DownloadedItem) async -> Info? {
        guard let url = download.localURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
        let size = download.fileSize
            ?? ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64)
        let key = "\(download.id)|\(size ?? 0)"
        if let hit = cache[key] { return hit }

        guard let tracks = try? await AVURLAsset(url: url).load(.tracks) else { return nil }
        var streams: [JellyfinMediaStream] = []
        for track in tracks where track.mediaType == .video || track.mediaType == .audio {
            guard let loaded = try? await track.load(
                .formatDescriptions, .naturalSize, .estimatedDataRate, .languageCode),
                  let format = loaded.0.first else { continue }
            let (frame, rate, language) = (loaded.1, loaded.2, loaded.3)
            let tag = fourCC(CMFormatDescriptionGetMediaSubType(format))
            let bitRate = rate > 0 ? Int(rate) : nil
            let lang = (language == nil || language == "und") ? nil : language
            if track.mediaType == .video {
                let transfer = CMFormatDescriptionGetExtension(
                    format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                let range = transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) ? "HDR10"
                    : transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) ? "HLG" : "SDR"
                streams.append(stream(type: "Video", index: streams.count, language: nil, displayTitle: nil,
                                      codec: videoCodec(tag), width: Int(abs(frame.width)),
                                      height: Int(abs(frame.height)), bitRate: bitRate,
                                      range: range, codecTag: tag))
            } else {
                let channels = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee.mChannelsPerFrame
                let layout: String? = switch channels {
                case 1: "1.0"
                case 2: "2.0"
                case 6: "5.1"
                case 8: "7.1"
                default: nil
                }
                let languageName = lang.flatMap { AppState.textLocale.localizedString(forLanguageCode: $0) }
                let title = [languageName, layout].compactMap { $0 }.joined(separator: " - ")
                streams.append(stream(type: "Audio", index: streams.count, language: lang,
                                      displayTitle: title.isEmpty ? nil : title,
                                      codec: audioCodec(tag), width: nil, height: nil, bitRate: bitRate,
                                      range: nil, codecTag: tag))
            }
        }
        guard !streams.isEmpty else { return nil }
        let info = Info(itemId: download.id, streams: streams, fileSize: size,
                        qualityLabel: download.qualityDisplayName)
        cache[key] = info
        return info
    }

    private static func stream(type: String, index: Int, language: String?, displayTitle: String?,
                               codec: String, width: Int?, height: Int?, bitRate: Int?,
                               range: String?, codecTag: String) -> JellyfinMediaStream {
        JellyfinMediaStream(
            type: type, index: index, language: language, displayTitle: displayTitle, codec: codec,
            isDefault: nil, isForced: nil, isExternal: nil, supportsExternalStream: nil,
            deliveryMethod: nil, height: height, width: width, bitRate: bitRate, bitDepth: nil,
            videoRange: range, videoRangeType: range, colorSpace: nil, colorTransfer: nil,
            profile: nil, codecTag: codecTag)
    }

    private static func fourCC(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    /// Codec names as the server writes them.
    private static func videoCodec(_ tag: String) -> String {
        switch tag {
        case "avc1", "avc3": "h264"
        case "hvc1", "hev1", "dvh1", "dvhe": "hevc"
        case "av01": "av1"
        case "vp09": "vp9"
        default: tag
        }
    }

    private static func audioCodec(_ tag: String) -> String {
        switch tag {
        case "aac": "aac"
        case "ac-3": "ac3"
        case "ec-3": "eac3"
        case ".mp3": "mp3"
        case "fLaC": "flac"
        default: tag.lowercased()
        }
    }
}
