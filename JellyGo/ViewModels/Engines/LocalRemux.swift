#if canImport(KSPlayer)
import CoreMedia
import Foundation
import KSPlayer
import Libavcodec
import Libavformat
import Libavutil

/// Repackages an MKV or MP4 into fMP4 HLS on this device, so AVPlayer can play it without the server
/// remuxing anything: the original file is read once (byte ranges), video and audio packets are
/// copied untouched, and the text subtitles come out of the same data.
///
/// The playlist is complete from the start: segments begin at the keyframes listed in the file's
/// own index. A segment is produced when AVPlayer asks for it, so a seek costs one jump in the
/// source file instead of a new ffmpeg on the server.
///
/// AVPlayer shows nothing before it has received a whole entry of the playlist, and keyframes can
/// be ten seconds (60 MB) apart. So each segment is listed as pieces of half a second. Only the
/// first piece starts with a keyframe: playback has to begin there, see `start(for:from:)`.
nonisolated final class LocalRemux: @unchecked Sendable {
    struct Source: Sendable {
        var url: URL
        /// Position of the wanted track among the audio tracks inside the file.
        var audioTrack: Int
        /// Where playback will start; that part is produced first.
        var startSeconds: Double
        /// Jellyfin's VideoRangeType; files often state colours only inside the video stream.
        var videoRange: String
        /// Offered to AVPlayer inside the stream; empty if the app draws them itself.
        var subtitles: [HLSSubtitle] = []
        var menu: AppleMenu?
        var forAirPlay = false
    }

    struct Failure: Error { let reason: String }
    /// Another segment is wanted (or nothing any more).
    private struct Cancelled: Error {}

    /// One segment while it is being produced.
    private final class Segment: @unchecked Sendable {
        let condition = NSCondition()
        /// In pieces: one growing block would be copied over and over.
        var parts: [Data] = []
        /// How many of `parts` the finished pieces take up.
        var cuts: [Int] = []
        var done = false
        var failed = false

        func append(_ more: Data) {
            guard !more.isEmpty else { return }
            condition.lock(); parts.append(more); condition.broadcast(); condition.unlock()
        }
        func cut() {
            condition.lock(); cuts.append(parts.count); condition.broadcast(); condition.unlock()
        }
        func finish(failed: Bool = false) {
            condition.lock(); done = true; self.failed = failed; condition.broadcast(); condition.unlock()
        }
        var size: Int { condition.lock(); defer { condition.unlock() }; return parts.reduce(0) { $0 + $1.count } }
    }

    private struct SubtitleTrack {
        var isImage: Bool
        var isASS: Bool
        /// From an MP4: the text comes with its length and styles.
        var isTimedText: Bool
        var timeBase: Double
        var lines: [(start: Double, end: Double, text: String)] = []
        var known: Set<String> = []
    }

    // MARK: Opening

    /// Nil if this file cannot be repackaged here (or does not open in time): play it through the server.
    static func open(_ source: Source, timeout: TimeInterval = 10) async -> LocalRemux? {
        let remux = LocalRemux(source: source)
        let watchdog = Task {
            try await Task.sleep(for: .seconds(timeout))
            remux.log("opening took longer than \(Int(timeout)) s")
            remux.stop()
        }
        let opened: Bool = await withCheckedContinuation { continuation in
            let thread = Thread {
                do {
                    try remux.openSource()
                    try remux.startServer()
                    continuation.resume(returning: true)
                    remux.work()
                } catch {
                    remux.log("not possible: \((error as? Failure)?.reason ?? "\(error)")")
                    remux.stop()
                    continuation.resume(returning: false)
                }
                remux.closeOutput()
                remux.closeSource()
            }
            thread.name = "jellygo.remux"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        watchdog.cancel()
        guard opened, !remux.isStopped else { remux.stop(); return nil }
        return remux
    }

    private init(source: Source) {
        self.source = source
        files = SubtitleFiles(source.subtitles, delay: source.menu?.delay ?? 0)
    }

    var masterURL: URL { server!.url(for: "master.m3u8") }

    /// Called (on any thread) when the source cannot be read any more.
    func onFailure(_ handler: @escaping @Sendable () -> Void) {
        lock.lock(); failureHandler = handler; lock.unlock()
    }

    private func giveUp() {
        lock.lock(); let handler = failureHandler; lock.unlock()
        handler?()
        stop()
    }

    func stop() {
        lock.lock()
        stopped = true
        failureHandler = nil
        let open = segments.values
        lock.broadcast()
        lock.unlock()
        open.forEach { $0.finish(failed: true) }
        network?.close()
        files.stop()
        server?.stop()
    }

    /// The ambient light's colours at this time, for Dolby Vision; false = use AVPlayer's own frames.
    var makesAmbientFrames: Bool { ambient != nil }

    func ambientFrame(at seconds: Double) -> CVPixelBuffer? {
        guard let ambient, let i = starts.lastIndex(where: { $0 <= seconds + 0.05 }) else { return nil }
        return ambient.frame(segment: i)
    }

    /// iOS takes listening sockets away from a suspended app.
    func appCameBack() { server?.checkListening() }

    // MARK: Subtitles

    /// For the ones in Apple's menu, see `SubtitleFiles.delay`.
    func delaySubtitles(_ seconds: Double) {
        lock.lock()
        files.delay = seconds
        lock.broadcast()
        lock.unlock()
    }

    /// One entry per subtitle track inside the file; true = pictures, no text.
    var subtitleTracks: [Bool] {
        lock.lock(); defer { lock.unlock() }
        return subtitles.map(\.isImage)
    }

    /// The text lines of a track due at this time, as written in the file.
    func subtitleLines(track: Int, at seconds: Double) -> [(start: Double, end: Double, text: String)] {
        lock.lock(); defer { lock.unlock() }
        guard subtitles.indices.contains(track) else { return [] }
        return subtitles[track].lines.filter { $0.start <= seconds + 0.5 && $0.end >= seconds }
    }

    // MARK: State

    fileprivate let source: Source
    private let files: SubtitleFiles
    private var network: URLSessionAVIOContext?
    private var server: LocalRemuxServer?

    // Used by the remux thread only, once `openSource` is done.
    private var input: UnsafeMutablePointer<AVFormatContext>?
    private var inputIO: UnsafeMutablePointer<AVIOContext>?
    private var output: UnsafeMutablePointer<AVFormatContext>?
    private var written = Data()
    /// An audio packet to write where the film has no sound; see `produce`.
    private var filler: UnsafeMutablePointer<AVPacket>?
    private var fillerIsSilent = false
    private var outputHasAudio = false
    /// Where the sound written so far ends; it reaches a little into the next segment.
    private var audioEnd = 0.0
    private var videoIndex = -1
    private var audioIndex = -1
    private var subtitleOfStream: [Int: Int] = [:]
    /// Segment start times: seconds, and as the file's index has them, in the video track's time base.
    private var starts: [Double] = []
    private var startStamps: [Int64] = []
    /// An MP4's index has the decode times, a Matroska file's the display times.
    private var indexHasDecodeTimes = false
    /// FFmpeg goes one keyframe too far back in an MP4 if asked for the time before the keyframe is shown.
    private var seekDelay: Int64 = 0
    private var duration = 0.0
    private var frameRate = 0.0
    private var bandwidth = 0
    private var codecs = ""
    private var supplementalCodecs: String?
    private var videoRange = "SDR"
    private var videoTag: UInt32 = 0
    /// Set while opening, for Dolby Vision that AVPlayer renders; see `DolbyVisionAmbient`.
    private var ambient: DolbyVisionAmbient?

    /// Shifts all times so that no decode time is negative; HLS starts at the first segment anyway.
    private static let timeShift = 10.0
    private static let minSegment = 2.9
    /// How often the segment being produced is handed on.
    private static let fragment = 0.5
    private static let piece = 0.5
    private static let noTime = Int64.min                    // AV_NOPTS_VALUE
    private static let errorEOF: Int32 = -541_478_725        // AVERROR_EOF
    /// Finished data kept ahead of the player.
    private static let maxAhead = 64_000_000

    // Guarded by `lock`.
    private let lock = NSCondition()
    private var segments: [Int: Segment] = [:]
    private var subtitles: [SubtitleTrack] = []
    /// Segments whose part of the file was read, so their subtitle lines are known.
    private var read: Set<Int> = []
    private var header: Data?
    private var next = 0
    private var jump: Int?
    private var lastRequested = 0
    private var stopped = false
    private var failureHandler: (@Sendable () -> Void)?

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func log(_ message: String) {
#if DEBUG
        Task { @MainActor in routeLog("local remux: \(message)") }
#endif
    }

    private func check(_ result: Int32, _ what: String) throws {
        guard result < 0 else { return }
        var text = [CChar](repeating: 0, count: 128)
        av_strerror(result, &text, text.count)
        throw Failure(reason: "\(what): \(String(cString: text))")
    }

    // MARK: Source file

    private func openSource() throws {
        guard let context = avformat_alloc_context() else { throw Failure(reason: "memory") }
        var ic: UnsafeMutablePointer<AVFormatContext>? = context
        context.pointee.interrupt_callback = AVIOInterruptCB(callback: { opaque in
            Unmanaged<LocalRemux>.fromOpaque(opaque!).takeUnretainedValue().isStopped ? 1 : 0
        }, opaque: Unmanaged.passUnretained(self).toOpaque())

        // System TLS for HTTPS, as for KSMEPlayer (see URLSessionAVIOContext).
        if source.url.scheme?.lowercased() == "https" {
            let network = URLSessionAVIOContext(url: source.url)
            self.network = network
            let size: Int32 = 256 * 1024
            inputIO = avio_alloc_context(av_malloc(Int(size))!.assumingMemoryBound(to: UInt8.self), size, 0,
                                         Unmanaged.passUnretained(network).toOpaque(), { opaque, buffer, size in
                Unmanaged<URLSessionAVIOContext>.fromOpaque(opaque!).takeUnretainedValue().read(buffer: buffer, size: size)
            }, nil, { opaque, offset, whence in
                let network = Unmanaged<URLSessionAVIOContext>.fromOpaque(opaque!).takeUnretainedValue()
                return whence == AVSEEK_SIZE ? network.fileSize() : network.seek(offset: offset, whence: whence)
            })
            context.pointee.pb = inputIO
            context.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
        }
        if isStopped { network?.close() }

        var options: OpaquePointer?
        av_dict_set(&options, "multiple_requests", "1", 0)
        av_dict_set(&options, "reconnect", "1", 0)
        defer { av_dict_free(&options) }
        // Frees the context itself when it fails.
        try check(avformat_open_input(&ic, source.url.isFileURL ? source.url.path : source.url.absoluteString, nil, &options), "open")
        input = ic
        guard let ic else { throw Failure(reason: "open") }
        let format = String(cString: ic.pointee.iformat.pointee.name)
        indexHasDecodeTimes = format.contains("mp4")
        guard indexHasDecodeTimes || format.contains("matroska") else { throw Failure(reason: "format \(format)") }

        var audio = 0
        for i in 0..<Int(ic.pointee.nb_streams) {
            let stream = ic.pointee.streams[i]!
            let parameters = stream.pointee.codecpar!.pointee
            var wanted = false
            switch parameters.codec_type {
            case AVMEDIA_TYPE_VIDEO where videoIndex < 0 && stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0:
                videoIndex = i
                wanted = true
            case AVMEDIA_TYPE_AUDIO:
                if audio == source.audioTrack { audioIndex = i; wanted = true }
                audio += 1
            case AVMEDIA_TYPE_SUBTITLE:
                // Closed captions are no text either.
                let bitmap = parameters.codec_id == AV_CODEC_ID_EIA_608
                    || avcodec_descriptor_get(parameters.codec_id).map { $0.pointee.props & (1 << 16) != 0 } ?? true
                subtitleOfStream[i] = subtitles.count
                subtitles.append(SubtitleTrack(
                    isImage: bitmap, isASS: parameters.codec_id == AV_CODEC_ID_ASS || parameters.codec_id == AV_CODEC_ID_SSA,
                    isTimedText: parameters.codec_id == AV_CODEC_ID_MOV_TEXT,
                    timeBase: av_q2d(stream.pointee.time_base)))
                wanted = !bitmap
            default:
                break
            }
            if !wanted { stream.pointee.discard = AVDISCARD_ALL }
        }
        guard videoIndex >= 0, audioIndex >= 0 else { throw Failure(reason: "no video or audio track") }

        let video = ic.pointee.streams[videoIndex]!
        // An MP4 states it for each track.
        duration = ic.pointee.duration > 0 ? Double(ic.pointee.duration) / 1_000_000
            : Double(video.pointee.duration) * av_q2d(video.pointee.time_base)
        guard duration > 1 else { throw Failure(reason: "no duration") }
        bandwidth = max(1_000_000, Int(Double(avio_size(ic.pointee.pb)) * 8 / duration))
        frameRate = video.pointee.avg_frame_rate.den > 0 ? av_q2d(video.pointee.avg_frame_rate) : 0

        // The first seek makes the demuxer read the file's index.
        try check(av_seek_frame(ic, Int32(videoIndex), 0, AVSEEK_FLAG_BACKWARD), "index")
        // How much later than its decode time a keyframe is shown. Where this differs along the film, the
        // playlist is off by a frame; the segments are cut by the decode times.
        let delay = indexHasDecodeTimes ? try displayDelay() : 0
        seekDelay = delay
        var last = -Double.infinity
        for i in 0..<avformat_index_get_entries_count(video) {
            guard let entry = avformat_index_get_entry(video, i)?.pointee, entry.flags & AVINDEX_KEYFRAME != 0 else { continue }
            let time = Double(entry.timestamp + delay) * av_q2d(video.pointee.time_base)
            guard time - last >= Self.minSegment else { continue }
            starts.append(time)
            startStamps.append(entry.timestamp)
            last = time
        }
        let longest = starts.indices.map(length).max() ?? 0
        guard starts.count > 1, starts[0] < 1, longest < 30 else {
            throw Failure(reason: "no usable index (\(starts.count) segments, longest \(Int(longest)) s)")
        }
        try readFirstPackets(video)
        try describeStreams(video: video.pointee.codecpar, audio: ic.pointee.streams[audioIndex]!.pointee.codecpar)

        let first = starts.lastIndex { $0 <= source.startSeconds } ?? 0
        jump = first
        next = first
        lastRequested = first
        log("\(starts.count) segments, longest \(String(format: "%.1f", longest))s, \(codecs) \(supplementalCodecs ?? "") \(videoRange), \(subtitles.count) subtitle tracks")
    }

    private func closeSource() {
        av_packet_free(&filler)
        if input != nil { avformat_close_input(&input) }
        if let io = inputIO {
            av_free(io.pointee.buffer)
            avio_context_free(&inputIO)
        }
    }

    private func length(_ i: Int) -> Double { (i + 1 < starts.count ? starts[i + 1] : duration) - starts[i] }

    /// The last segment stays whole: the picture may end before the film's stated duration, and a
    /// piece without any data would break the playlist.
    private func pieces(_ i: Int) -> Int { i + 1 < starts.count ? max(1, Int(length(i) / Self.piece)) : 1 }

    /// Where to start playback to show `seconds`: the keyframe before it, or the one after it if
    /// a jump ahead would otherwise not get past the `current` position.
    func start(for seconds: Double, from current: Double? = nil) -> Double {
        guard let i = starts.lastIndex(where: { $0 <= seconds }) else { return 0 }
        let ahead = current.map { seconds > $0 && starts[i] <= $0 } ?? false
        // Just inside the first piece, never at the end of the one before.
        return starts[ahead && i + 1 < starts.count ? i + 1 : i] + 0.02
    }

    /// True if everything from the keyframe up to this picture is there, so AVPlayer can show it.
    func canShow(_ seconds: Double, loaded: [CMTimeRange]) -> Bool {
        let keyframe = start(for: seconds)
        return loaded.contains { $0.start.seconds <= keyframe && $0.end.seconds > seconds + 1 }
    }

    private func displayDelay() throws -> Int64 {
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        while true {
            try check(av_read_frame(input, packet), "first frame")
            defer { av_packet_unref(packet) }
            guard let frame = packet?.pointee, Int(frame.stream_index) == videoIndex else { continue }
            try check(av_seek_frame(input, Int32(videoIndex), 0, AVSEEK_FLAG_BACKWARD), "index")
            return frame.pts == Self.noTime || frame.dts == Self.noTime ? 0 : frame.pts - frame.dts
        }
    }

    private func readFirstPackets(_ video: UnsafeMutablePointer<AVStream>) throws {
        let parameters = video.pointee.codecpar!
        var needsSets = parameters.pointee.codec_id == AV_CODEC_ID_HEVC && parameters.pointee.extradata_size >= 23
            && parameters.pointee.extradata[22] == 0
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        var needsProfile = parameters.pointee.codec_id == AV_CODEC_ID_VP9
        // Films nearly always begin in silence: two silent packets in a row are enough.
        let silence = SilenceDetector(input!.pointee.streams[audioIndex]!.pointee.codecpar)
        var audioPackets = 0, silentInARow = 0
        for _ in 0..<2000 where needsSets || needsProfile || (!fillerIsSilent && audioPackets < 12) {
            let result = av_read_frame(input, packet)
            if result == Self.errorEOF { break }
            try check(result, "first packets")
            defer { av_packet_unref(packet) }
            if needsSets, Int(packet!.pointee.stream_index) == videoIndex {
                try completeHEVCHeader(parameters, from: packet!)
                needsSets = false
            } else if needsProfile, Int(packet!.pointee.stream_index) == videoIndex {
                try describeVP9(parameters, from: packet!)
                needsProfile = false
            } else if !fillerIsSilent, Int(packet!.pointee.stream_index) == audioIndex {
                audioPackets += 1
                silentInARow = silence.isSilent(packet!) ? silentInARow + 1 : 0
                fillerIsSilent = silentInARow == 2
                if filler == nil || fillerIsSilent {
                    av_packet_free(&filler)
                    filler = av_packet_clone(packet)
                }
            }
        }
    }

    /// Decodes a packet to see whether anything can be heard in it.
    private final class SilenceDetector {
        private var context: UnsafeMutablePointer<AVCodecContext>?
        private var frame = av_frame_alloc()

        init(_ parameters: UnsafeMutablePointer<AVCodecParameters>) {
            guard let decoder = avcodec_find_decoder(parameters.pointee.codec_id) else { return }
            context = avcodec_alloc_context3(decoder)
            guard avcodec_parameters_to_context(context, parameters) >= 0, avcodec_open2(context, decoder, nil) >= 0 else {
                avcodec_free_context(&context)
                return
            }
        }
        deinit { avcodec_free_context(&context); av_frame_free(&frame) }

        func isSilent(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
            guard let context, let frame, avcodec_send_packet(context, packet) >= 0,
                  avcodec_receive_frame(context, frame) >= 0 else { return false }
            let format = AVSampleFormat(rawValue: frame.pointee.format)
            let channels = Int(frame.pointee.ch_layout.nb_channels)
            let planar = av_sample_fmt_is_planar(format) != 0
            let count = Int(frame.pointee.nb_samples) * (planar ? 1 : channels)
            let limit = 0.001 // -60 dB
            for plane in 0..<(planar ? channels : 1) {
                guard let data = frame.pointee.extended_data[plane] else { return false }
                let loud: Bool
                switch format {
                case AV_SAMPLE_FMT_FLT, AV_SAMPLE_FMT_FLTP:
                    loud = data.withMemoryRebound(to: Float.self, capacity: count) { p in (0..<count).contains { abs(Double(p[$0])) > limit } }
                case AV_SAMPLE_FMT_S16, AV_SAMPLE_FMT_S16P:
                    loud = data.withMemoryRebound(to: Int16.self, capacity: count) { p in (0..<count).contains { abs(Double(p[$0])) > limit * 32768 } }
                case AV_SAMPLE_FMT_S32, AV_SAMPLE_FMT_S32P:
                    loud = data.withMemoryRebound(to: Int32.self, capacity: count) { p in (0..<count).contains { abs(Double(p[$0])) > limit * 2_147_483_648 } }
                default: return false
                }
                if loud { return false }
            }
            return count > 0
        }
    }

    /// Some MKVs carry the HEVC parameter sets only inside the frames. The "hvc1" sample entry
    /// AVPlayer insists on needs them in the header, so take them from the first keyframe.
    private func completeHEVCHeader(_ parameters: UnsafeMutablePointer<AVCodecParameters>,
                                    from packet: UnsafeMutablePointer<AVPacket>) throws {
        let frame = [UInt8](UnsafeBufferPointer(start: packet.pointee.data, count: Int(packet.pointee.size)))
        let lengthBytes = Int(parameters.pointee.extradata[21] & 3) + 1
        var sets: [UInt8: [[UInt8]]] = [:]
        var at = 0
        while at + lengthBytes < frame.count {
            let size = frame[at..<at + lengthBytes].reduce(0) { $0 << 8 | Int($1) }
            at += lengthBytes
            guard size > 2, at + size <= frame.count else { break }
            let type = (frame[at] >> 1) & 0x3F
            if (32...34).contains(type) { sets[type, default: []].append(Array(frame[at..<at + size])) } // VPS, SPS, PPS
            at += size
        }
        guard sets[33] != nil, sets[34] != nil else { throw Failure(reason: "no HEVC parameter sets") }
        var header = Array(UnsafeBufferPointer(start: parameters.pointee.extradata, count: 22)) + [UInt8(sets.count)]
        for (type, units) in sets.sorted(by: { $0.key < $1.key }) {
            header += [0x80 | type, 0, UInt8(units.count)]
            for unit in units { header += [UInt8(unit.count >> 8), UInt8(unit.count & 0xFF)] + unit }
        }
        av_free(parameters.pointee.extradata)
        let copy = av_mallocz(header.count + 64)!.assumingMemoryBound(to: UInt8.self) // FFmpeg wants 64 spare bytes
        copy.update(from: header, count: header.count)
        parameters.pointee.extradata = copy
        parameters.pointee.extradata_size = Int32(header.count)
    }

    /// Codec strings and colours for the master playlist and the MP4 header.
    /// Matroska says nothing about VP9 and the MP4 header needs it; the first keyframe has it in its first bits.
    private func describeVP9(_ parameters: UnsafeMutablePointer<AVCodecParameters>, from packet: UnsafeMutablePointer<AVPacket>) throws {
        guard packet.pointee.size > 4, let data = packet.pointee.data, data[0] >> 6 == 2,
              data[1] == 0x49, data[2] == 0x83, data[3] == 0x42 else { throw Failure(reason: "VP9 header") }
        let profile = data[0] >> 5 & 1 | (data[0] >> 4 & 1) << 1
        // 4:2:0 with 8 or 10 bits is what the chips decode.
        guard profile == 0 || profile == 2 && data[4] & 0x80 == 0 else { throw Failure(reason: "VP9 profile \(profile)") }
        parameters.pointee.profile = Int32(profile)
        parameters.pointee.format = (profile == 0 ? AV_PIX_FMT_YUV420P : AV_PIX_FMT_YUV420P10LE).rawValue
        let picture = Double(parameters.pointee.width) * Double(parameters.pointee.height)
        let rate = picture * (frameRate > 1 ? frameRate : 30)
        let levels: [(level: Int32, picture: Double, rate: Double)] = [
            (31, 983_040, 36_864_000), (40, 2_228_224, 83_558_400), (41, 2_228_224, 160_432_128), (50, 8_912_896, 311_951_360),
            (51, 8_912_896, 588_251_136), (52, 8_912_896, 1_176_502_272)]
        parameters.pointee.level = levels.first { picture <= $0.picture && rate <= $0.rate }?.level ?? 61
    }

    private func describeStreams(video: UnsafeMutablePointer<AVCodecParameters>,
                                 audio: UnsafeMutablePointer<AVCodecParameters>) throws {
        let range = source.videoRange.uppercased()
        videoRange = range.contains("HLG") ? "HLG" : (range.contains("HDR10") || range == "DOVI" ? "PQ" : "SDR")
        if videoRange != "SDR" {
            video.pointee.color_primaries = AVCOL_PRI_BT2020
            video.pointee.color_space = AVCOL_SPC_BT2020_NCL
            video.pointee.color_trc = videoRange == "HLG" ? AVCOL_TRC_ARIB_STD_B67 : AVCOL_TRC_SMPTE2084
        }

        let x = video.pointee.extradata_size > 0
            ? [UInt8](UnsafeBufferPointer(start: video.pointee.extradata, count: Int(video.pointee.extradata_size))) : []
        let videoCodec: String
        switch video.pointee.codec_id {
        case AV_CODEC_ID_H264:
            guard x.count > 6, x[0] == 1 else { throw Failure(reason: "H.264 header") }
            videoCodec = String(format: "avc1.%02X%02X%02X", x[1], x[2], x[3])
        case AV_CODEC_ID_HEVC:
            guard x.count > 22, x[0] == 1 else { throw Failure(reason: "HEVC header") }
            let space = ["", "A", "B", "C"][Int(x[1] >> 6)]
            let compatibility = x[2..<6].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            var reversed: UInt32 = 0
            for bit in 0..<32 where compatibility & (1 << bit) != 0 { reversed |= 1 << (31 - bit) }
            var constraints = Array(x[6..<12])
            while constraints.last == 0 { constraints.removeLast() }
            videoCodec = "hvc1.\(space)\(x[1] & 0x1F).\(String(reversed, radix: 16, uppercase: true))."
                + "\(x[1] & 0x20 != 0 ? "H" : "L")\(x[12])"
                + constraints.map { "." + String($0, radix: 16, uppercase: true) }.joined()
            videoTag = Self.tag("hvc1")
        case AV_CODEC_ID_AV1:
            // Few televisions decode it; the server converts it.
            guard !source.forAirPlay else { throw Failure(reason: "AV1 for a television") }
            guard x.count > 3, x[0] == 0x81 else { throw Failure(reason: "AV1 header") }
            let depth = x[2] & 0x40 == 0 ? 8 : (x[2] & 0x20 != 0 ? 12 : 10)
            videoCodec = String(format: "av01.%d.%02d%@.%02d", x[1] >> 5, x[1] & 0x1F, x[2] & 0x80 != 0 ? "H" : "M", depth)
        case AV_CODEC_ID_VP9:
            guard !source.forAirPlay else { throw Failure(reason: "VP9 for a television") }
            videoCodec = String(format: "vp09.%02d.%02d.%02d", video.pointee.profile, video.pointee.level, video.pointee.profile == 2 ? 10 : 8)
        default:
            throw Failure(reason: "video codec \(String(cString: avcodec_get_name(video.pointee.codec_id)))")
        }
        codecs = videoCodec

        if let side = av_packet_side_data_get(video.pointee.coded_side_data, video.pointee.nb_coded_side_data, AV_PKT_DATA_DOVI_CONF) {
            let dolby = side.pointee.data.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { $0.pointee }
            let level = String(format: "%02d", dolby.dv_level)
            let header = Data(x)
            let (width, height) = (video.pointee.width, video.pointee.height)
            func makeAmbient(isIPT: Bool) {
                guard !source.forAirPlay else { return }
                ambient = DolbyVisionAmbient(hvcC: header, width: width, height: height, isIPT: isIPT)
            }
            switch (dolby.dv_profile, dolby.dv_bl_signal_compatibility_id) {
            case (5, _):
                videoTag = Self.tag("dvh1")
                codecs = "dvh1.05.\(level)"
                makeAmbient(isIPT: true)
            case (8, 1):
                supplementalCodecs = "dvh1.08.\(level)/db1p"
                makeAmbient(isIPT: false)
            case (8, 4):
                supplementalCodecs = "dvh1.08.\(level)/db4h"
                makeAmbient(isIPT: false)
            case (10, 0): throw Failure(reason: "Dolby Vision 10.0")
            default:
                // Apple devices play only the base layer of the others (7, 8.2...).
                av_packet_side_data_remove(video.pointee.coded_side_data, &video.pointee.nb_coded_side_data, AV_PKT_DATA_DOVI_CONF)
            }
        }

        switch audio.pointee.codec_id {
        case AV_CODEC_ID_AAC:
            guard audio.pointee.extradata_size > 1 else { throw Failure(reason: "AAC header") }
            codecs += ",mp4a.40.\(audio.pointee.extradata[0] >> 3)"
            if audio.pointee.frame_size == 0 { audio.pointee.frame_size = 1024 }
        case AV_CODEC_ID_AC3: codecs += ",ac-3"; audio.pointee.frame_size = 1536
        case AV_CODEC_ID_EAC3: codecs += ",ec-3"; audio.pointee.frame_size = 1536
        case AV_CODEC_ID_MP3: codecs += ",mp4a.40.34"; audio.pointee.frame_size = 1152
        case AV_CODEC_ID_FLAC: codecs += ",fLaC"
        case AV_CODEC_ID_ALAC: codecs += ",alac"
        case AV_CODEC_ID_OPUS: codecs += ",Opus"
        default: throw Failure(reason: "audio codec \(String(cString: avcodec_get_name(audio.pointee.codec_id)))")
        }
    }

    private static func tag(_ name: String) -> UInt32 {
        name.utf8.reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    // MARK: Playlists and segments (server threads)

    func response(to path: String, send: (_ type: String, _ data: Data?) -> Bool) {
        switch path {
        case "master.m3u8":
            var info = "BANDWIDTH=\(bandwidth * 2),AVERAGE-BANDWIDTH=\(bandwidth),CODECS=\"\(codecs)\""
            if let supplementalCodecs { info += ",SUPPLEMENTAL-CODECS=\"\(supplementalCodecs)\"" }
            if let size = videoSize { info += ",RESOLUTION=\(size.width)x\(size.height)" }
            if frameRate > 0 { info += String(format: ",FRAME-RATE=%.3f", frameRate) }
            info += ",VIDEO-RANGE=\(videoRange)"
            if !source.subtitles.isEmpty { info += ",SUBTITLES=\"subs\"" }
            if source.menu != nil { info += ",AUDIO=\"audio\"" }
            let media = (source.menu?.media ?? "") + HLSSubtitles.media(source.subtitles)
            _ = send("application/vnd.apple.mpegurl",
                     Data("#EXTM3U\n#EXT-X-VERSION:7\n\(media)#EXT-X-STREAM-INF:\(info)\nvideo.m3u8\n".utf8))
        case "video.m3u8":
            let target = Int((starts.indices.map { length($0) / Double(pieces($0)) }.max() ?? 0).rounded(.up))
            var text = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-PLAYLIST-TYPE:VOD\n"
                + "#EXT-X-MAP:URI=\"init.mp4\"\n"
            for i in starts.indices {
                let count = pieces(i)
                let line = String(format: "#EXTINF:%.6f,\n", length(i) / Double(count))
                for j in 0..<count { text += "\(line)\(i)_\(j).m4s\n" }
            }
            _ = send("application/vnd.apple.mpegurl", Data((text + "#EXT-X-ENDLIST\n").utf8))
        case "init.mp4":
            lock.lock()
            while header == nil, !stopped { lock.wait() }
            let data = header
            lock.unlock()
            _ = send("video/mp4", data)
        case "menu.json":
            _ = send("application/json", source.menu?.json)
        case _ where path.hasPrefix("sub"):
            subtitleResponse(to: path, send)
        default:
            let numbers = path.dropLast(4).split(separator: "_").compactMap { Int($0) }
            guard path.hasSuffix(".m4s"), numbers.count == 2, starts.indices.contains(numbers[0]),
                  (0..<pieces(numbers[0])).contains(numbers[1]) else {
                _ = send("", nil)
                return
            }
            stream(segment(numbers[0]), piece: numbers[1], isLast: numbers[1] == pieces(numbers[0]) - 1, send)
        }
    }

    /// See `HLSSubtitles.numbers`. Subtitles in the file come segment by segment, the server's as a whole.
    private func subtitleResponse(to path: String, _ send: (_ type: String, _ data: Data?) -> Bool) {
        guard let (i, segment) = HLSSubtitles.numbers(in: path), source.subtitles.indices.contains(i)
        else { _ = send("", nil); return }
        let track = source.subtitles[i].fileTrack
        if path.hasSuffix(".m3u8") {
            _ = send("application/vnd.apple.mpegurl", HLSSubtitles.playlist(
                track == nil ? [("sub\(i).vtt", duration)] : starts.indices.map { ("sub\(i)_\($0).vtt", length($0)) }))
            return
        }
        guard let track else { files.send(i, mediaStart: Self.timeShift, send); return }
        guard let n = segment, starts.indices.contains(n) else { _ = send("", nil); return }
        guard send("begin text", nil), send("segment", HLSSubtitles.header(mediaStart: Self.timeShift)) else { return }
        let delay = files.delay
        // What is shown in this segment stands that much earlier or later in the file.
        let start = starts[n] - delay, end = starts[n] + length(n) - delay
        // Lines shown earlier may stand in a later segment. Those before this one are not waited for:
        // after a jump nobody reads them.
        let last = max(n, starts.lastIndex { $0 < end } ?? n)
        lock.lock()
        while !(n...last).allSatisfy(read.contains), !stopped {
            if lock.wait(until: Date().addingTimeInterval(1)) { continue }
            lock.unlock()
            let wanted = send("segment", Data("\n".utf8))
            lock.lock()
            if !wanted { lock.unlock(); return }
        }
        let lines = subtitles.indices.contains(track) ? subtitles[track].lines.filter { $0.start < end && $0.end > start } : []
        lock.unlock()
        let entries = lines.sorted { $0.start < $1.start }.compactMap { line in
            SubtitleEntry.plainText(line.text).map { SubtitleEntry(index: 0, start: line.start, end: line.end, text: $0) }
        }
        if entries.isEmpty || send("segment", HLSSubtitles.cues(entries, delay: delay)) { _ = send("end", nil) }
    }

    private var videoSize: (width: Int32, height: Int32)? {
        lock.lock(); defer { lock.unlock() }
        return size
    }
    private var size: (width: Int32, height: Int32)?

    /// Sends a piece as it grows; a nil at the end closes it, or breaks off if it failed.
    private func stream(_ segment: Segment, piece: Int, isLast: Bool, _ send: (String, Data?) -> Bool) {
        guard send("begin", nil) else { return }
        // AVPlayer gives up if nothing arrives for as long as the piece plays. While the source is
        // slower than that, it gets empty MP4 boxes. Called with the condition locked.
        func wait() -> Bool {
            if segment.condition.wait(until: Date().addingTimeInterval(0.2)) { return true }
            segment.condition.unlock()
            defer { segment.condition.lock() }
            return send("segment", Data([0, 0, 0, 8]) + Data("free".utf8))
        }
        segment.condition.lock()
        while segment.cuts.count < piece, !segment.done {
            guard wait() else { segment.condition.unlock(); return }
        }
        var at = piece == 0 ? 0 : segment.cuts.count >= piece ? segment.cuts[piece - 1] : segment.parts.count
        let first = at
        segment.condition.unlock()
        while true {
            segment.condition.lock()
            /// The last piece takes whatever is left.
            func isComplete() -> Bool { !isLast && segment.cuts.count > piece && segment.cuts[piece] <= at }
            while segment.parts.count == at, !segment.done, !isComplete() {
                guard wait() else { segment.condition.unlock(); return }
            }
            let part = !isComplete() && segment.parts.count > at ? segment.parts[at] : nil
            let failed = segment.failed
            segment.condition.unlock()
            if failed { _ = send("failed", nil); return }
            guard let part else {
                _ = send("end", nil)
                // AVPlayer would ask for an empty piece forever.
                if at == first { log("piece without frames"); giveUp() }
                return
            }
            at += 1
            guard autoreleasepool(invoking: { send("segment", part) }) else { return }
        }
    }

    private func segment(_ i: Int) -> Segment {
        lock.lock()
        defer { lock.broadcast(); lock.unlock() }
        lastRequested = i
        if let existing = segments[i] { return existing }
        let segment = Segment()
        if stopped { segment.finish(failed: true); return segment }
        segments[i] = segment
        // Within reach of what is being produced (or about to be): just wait for it.
        let position = jump ?? next
        if i < position || i > position + 1 { jump = i }
        return segment
    }

    // MARK: Remux thread

    private func work() {
        var packet = av_packet_alloc()
        var held: [UnsafeMutablePointer<AVPacket>] = []
        func dropHeld() {
            for item in held { var p: UnsafeMutablePointer<AVPacket>? = item; av_packet_free(&p) }
            held = []
        }
        defer { dropHeld(); av_packet_free(&packet) }
        var failures = 0
        var mustSeek = false // also behind a segment that was kept and is not written again

        while true {
            lock.lock()
            while !stopped, jump == nil, next >= starts.count || next > readAhead || isFarAhead { lock.wait() }
            if stopped { lock.unlock(); return }
            let target = jump
            jump = nil
            if let target {
                next = target
                // Nobody will produce these any more.
                for (i, segment) in segments where i != target && i != target + 1 && !segment.done {
                    segment.finish(failed: true)
                    segments[i] = nil
                }
            }
            let n = next
            for (i, segment) in segments where (i < lastRequested - 1 || i > readAhead + 1) && i != n && segment.done { segments[i] = nil }
            let segment = segments[n] ?? Segment()
            segments[n] = segment
            lock.unlock()

            do {
                if target != nil || segment.done { mustSeek = true }
                if mustSeek, !segment.done {
                    dropHeld()
                    // Forget an earlier network error.
                    network?.recover()
                    input!.pointee.pb.pointee.error = 0
                    input!.pointee.pb.pointee.eof_reached = 0
                    try check(av_seek_frame(input, Int32(videoIndex), startStamps[n] + seekDelay, AVSEEK_FLAG_BACKWARD), "seek")
                    try openOutput()
                    mustSeek = false
                }
                if !segment.done { try autoreleasepool { try produce(n, into: segment, &packet!, &held) } }
                failures = 0
                lock.lock()
                if jump == nil { next = n + 1 }
                if !source.subtitles.isEmpty { read.insert(n); lock.broadcast() }
                lock.unlock()
            } catch {
                lock.lock()
                let interrupted = stopped || error is Cancelled
                if !interrupted, jump == nil { jump = n }
                // As long as nothing of it was handed out, the player just waits for the next try.
                let keep = !interrupted && segment.size == 0
                if !keep { segments[n] = nil }
                lock.unlock()
                if !keep { segment.finish(failed: true) }
                guard !interrupted else { continue }
                failures += 1
                log("segment \(n) failed (\(failures)): \((error as? Failure)?.reason ?? "\(error)")")
                if failures >= 8 {
                    giveUp()
                    return
                }
                lock.lock()
                if !stopped { _ = lock.wait(until: Date().addingTimeInterval(Double(min(failures, 5)))) }
                lock.unlock()
            }
        }
    }

    /// The last segment to read for now: one more than AVPlayer wants, and further if subtitles are shown
    /// earlier than they stand in the file. AVPlayer does not like to wait for them. Call with `lock` held.
    private var readAhead: Int {
        let i = lastRequested + 1, delay = files.delay
        guard delay < 0, starts.indices.contains(i) else { return i }
        return max(i, starts.lastIndex { $0 < starts[i] + length(i) - delay } ?? i)
    }

    /// Call with `lock` held.
    private var isFarAhead: Bool {
        guard next > lastRequested else { return false }
        return segments.filter { $0.key >= lastRequested }.reduce(0) { $0 + $1.value.size } > Self.maxAhead
    }

    private func openOutput() throws {
        closeOutput()
        try check(avformat_alloc_output_context2(&output, nil, "mp4", nil), "muxer")
        guard let output, let input else { throw Failure(reason: "muxer") }
        for index in [videoIndex, audioIndex] {
            guard let stream = avformat_new_stream(output, nil), let source = input.pointee.streams[index] else { throw Failure(reason: "muxer stream") }
            try check(avcodec_parameters_copy(stream.pointee.codecpar, source.pointee.codecpar), "parameters")
            stream.pointee.codecpar.pointee.codec_tag = index == videoIndex ? videoTag : 0
            // The file's own, so that no time is rounded. The muxer refines a coarse one (Matroska's milliseconds).
            stream.pointee.time_base = source.pointee.time_base
        }
        let size: Int32 = 64 * 1024
        output.pointee.pb = avio_alloc_context(av_malloc(Int(size))!.assumingMemoryBound(to: UInt8.self), size, 1,
                                               Unmanaged.passUnretained(self).toOpaque(), nil, { opaque, buffer, size in
            Unmanaged<LocalRemux>.fromOpaque(opaque!).takeUnretainedValue().written.append(buffer!, count: Int(size))
            return size
        }, nil)
        output.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
        output.pointee.avoid_negative_ts = 0
        written = Data()
        outputHasAudio = false
        audioEnd = 0
        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        av_dict_set(&options, "movflags", "empty_moov+default_base_moof+frag_custom+delay_moov+frag_discont+skip_sidx+skip_trailer", 0)
        av_dict_set(&options, "use_editlist", "0", 0)
        av_dict_set(&options, "strict", "-2", 0) // writes the Dolby Vision box
        try check(avformat_write_header(output, &options), "MP4 header")
    }

    private func closeOutput() {
        guard let context = output else { return }
        if context.pointee.pb != nil {
            av_free(context.pointee.pb.pointee.buffer)
            avio_context_free(&context.pointee.pb)
        }
        avformat_free_context(context)
        output = nil
    }

    /// Ends the fragment being written and returns it. The very first one brings the MP4 header.
    private func flush() throws -> Data {
        guard let output else { return Data() }
        try check(av_write_frame(output, nil), "fragment")
        avio_flush(output.pointee.pb)
        let data = written
        written = Data()
        var end = 0
        while end + 8 <= data.count {
            let size = data[end..<end + 4].reduce(0) { $0 << 8 | Int($1) }
            let type = String(decoding: data[end + 4..<end + 8], as: UTF8.self)
            guard type == "ftyp" || type == "moov", size >= 8 else { break }
            end += size
        }
        guard end > 0 else { return data }
        lock.lock()
        if header == nil { header = data.subdata(in: 0..<min(end, data.count)) }
        lock.broadcast()
        lock.unlock()
        // The first flush writes nothing but the header.
        return end >= data.count ? try flush() : data.subdata(in: end..<data.count)
    }

    private func produce(_ n: Int, into segment: Segment, _ packet: inout UnsafeMutablePointer<AVPacket>,
                         _ held: inout [UnsafeMutablePointer<AVPacket>]) throws {
        guard let input, let output else { throw Failure(reason: "closed") }
        let videoBase = input.pointee.streams[videoIndex]!.pointee.time_base
        let audioBase = input.pointee.streams[audioIndex]!.pointee.time_base
        let start = starts[n]
        let end = n + 1 < starts.count ? starts[n + 1] : Double.infinity
        let endStamp = n + 1 < starts.count ? startStamps[n + 1] : Int64.max
        var videoDone = false, audioDone = false
        var nextKeyframe: Int64?
        var sentKeyframe = false
        var fragmentStart: Double?
        let pieceCount = pieces(n), pieceLength = length(n) / Double(pieceCount)
        var nextPiece = 1
        audioEnd = max(audioEnd, start)

        func write(_ source: UnsafeMutablePointer<AVPacket>, to index: Int, from base: AVRational) throws {
            let stream = output.pointee.streams[index]!
            var copy = av_packet_clone(source)
            defer { av_packet_free(&copy) }
            guard let copy else { throw Failure(reason: "memory") }
            av_packet_rescale_ts(copy, base, stream.pointee.time_base)
            let shift = Int64(Self.timeShift / av_q2d(stream.pointee.time_base))
            copy.pointee.pts += shift
            copy.pointee.dts = copy.pointee.dts == Self.noTime ? copy.pointee.pts : copy.pointee.dts + shift
            copy.pointee.stream_index = Int32(index)
            copy.pointee.pos = -1
            try check(av_write_frame(output, copy), "write")
        }

        // Matroska stores no decode times. The k-th frame in decode order gets the k-th smallest
        // display time, moved back by a constant so that it never lies after its own display time.
        var queue: [UnsafeMutablePointer<AVPacket>] = []
        var times: [Int64] = []
        defer { for item in queue { var p: UnsafeMutablePointer<AVPacket>? = item; av_packet_free(&p) } }
        let back = Int64(6 / (frameRate > 1 ? frameRate : 24) / av_q2d(videoBase))
        func release(keeping count: Int) throws {
            while queue.count > count {
                var frame: UnsafeMutablePointer<AVPacket>? = queue.removeFirst()
                defer { av_packet_free(&frame) }
                let time = times.remove(at: times.indices.min { times[$0] < times[$1] }!)
                let seconds = Double(time) * av_q2d(videoBase)
                let isCut = nextPiece < pieceCount && seconds >= start + Double(nextPiece) * pieceLength - 0.001
                // One cut per frame at most, so that no piece is empty.
                if isCut || seconds - (fragmentStart ?? seconds) >= Self.fragment, outputHasAudio, fragmentStart != nil {
                    segment.append(try flush())
                    fragmentStart = seconds
                    if isCut { segment.cut(); nextPiece += 1 }
                }
                fragmentStart = fragmentStart ?? seconds
                frame!.pointee.dts = min(time - back, frame!.pointee.pts)
                // A frame that lasts into the next one makes the muxer drop the next one's display time.
                if let next = times.min() ?? nextKeyframe, next > time {
                    frame!.pointee.duration = min(next - time, frame!.pointee.duration > 0 ? frame!.pointee.duration : next - time)
                }
                try write(frame!, to: 0, from: videoBase)
            }
        }

        /// False if the packet belongs to the next segment.
        func take(_ p: UnsafeMutablePointer<AVPacket>) throws -> Bool {
            if p.pointee.pts == Self.noTime { return true }
            if Int(p.pointee.stream_index) == videoIndex {
                if videoDone { return false }
                // The seek may still have ended at an earlier keyframe.
                if indexHasDecodeTimes, p.pointee.dts < startStamps[n] { return true }
                if p.pointee.flags & AV_PKT_FLAG_KEY != 0, (indexHasDecodeTimes ? p.pointee.dts : p.pointee.pts) >= endStamp {
                    videoDone = true
                    nextKeyframe = p.pointee.pts
                    return false
                }
                if !sentKeyframe, let ambient, p.pointee.flags & AV_PKT_FLAG_KEY != 0, let data = p.pointee.data {
                    sentKeyframe = true
                    ambient.add(keyframe: Data(bytes: data, count: Int(p.pointee.size)), segment: n)
                }
                guard let copy = av_packet_clone(p) else { throw Failure(reason: "memory") }
                queue.append(copy)
                times.append(p.pointee.pts)
                try release(keeping: 16)
                return true
            }
            let time = Double(p.pointee.pts) * av_q2d(audioBase)
            if time >= end { audioDone = true; return false }
            if time >= start - 0.001 {
                try write(p, to: 1, from: audioBase)
                outputHasAudio = true
                audioEnd = time + Double(p.pointee.duration) * av_q2d(audioBase)
            }
            return true
        }

        var later: [UnsafeMutablePointer<AVPacket>] = []
        let waiting = held
        held = []
        for item in waiting {
            if try take(item) { var p: UnsafeMutablePointer<AVPacket>? = item; av_packet_free(&p) } else { later.append(item) }
        }
        held = later

        while !(videoDone && audioDone) {
            lock.lock()
            let cancelled = stopped || jump != nil
            lock.unlock()
            if cancelled { throw Cancelled() }
            let result = av_read_frame(input, packet)
            if result == Self.errorEOF { break }
            try check(result, "read")
            defer { av_packet_unref(packet) }
            let index = Int(packet.pointee.stream_index)
            if let track = subtitleOfStream[index] {
                keepSubtitle(packet, track)
            } else if index == videoIndex || index == audioIndex, try !take(packet) {
                guard let copy = av_packet_clone(packet) else { throw Failure(reason: "memory") }
                held.append(copy)
                // A track that ended early (or a gap in it) must not make us read on forever.
                let ahead = Double(packet.pointee.pts) * av_q2d(index == videoIndex ? videoBase : audioBase)
                if ahead > end + 5 { break }
            }
        }
        try release(keeping: 0)
        // The sound can end minutes before the picture (silent credits). AVPlayer stands still
        // where a track has no data, so the rest is filled with silence.
        if let filler {
            let step = filler.pointee.duration > 0 ? filler.pointee.duration : Int64(0.032 / av_q2d(audioBase))
            let stop = Int64(min(end, duration) / av_q2d(audioBase))
            var time = Int64(audioEnd / av_q2d(audioBase))
            let missing = Double(stop - time) * av_q2d(audioBase)
            // Without a silent packet only the one the MP4 header needs to describe the track.
            var packets = fillerIsSilent && missing > 0.3 ? Int((stop - time) / max(step, 1)) : 0
            if !outputHasAudio { packets = max(packets, 1) }
            for _ in 0..<packets {
                filler.pointee.pts = time
                filler.pointee.dts = time
                try write(filler, to: 1, from: audioBase)
                time += step
                outputHasAudio = true
            }
            audioEnd = max(audioEnd, Double(time) * av_q2d(audioBase))
        }
        segment.append(try flush())
        segment.finish()
    }

    private func keepSubtitle(_ packet: UnsafeMutablePointer<AVPacket>, _ track: Int) {
        guard let data = packet.pointee.data, packet.pointee.size > 0, packet.pointee.pts != Self.noTime else { return }
        var bytes = UnsafeBufferPointer(start: data, count: Int(packet.pointee.size))[...]
        lock.lock()
        defer { lock.unlock() }
        if subtitles[track].isTimedText {
            // Empty ones fill the time between two lines.
            guard bytes.count > 2, case let length = Int(bytes[0]) << 8 | Int(bytes[1]), length > 0 else { return }
            bytes = bytes.dropFirst(2).prefix(length)
        }
        var text = String(decoding: bytes, as: UTF8.self)
        let start = Double(packet.pointee.pts) * subtitles[track].timeBase
        let length = Double(packet.pointee.duration) * subtitles[track].timeBase
        if subtitles[track].isASS {
            // ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            let fields = text.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
            guard fields.count == 9 else { return }
            text = fields[8].replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
        }
        // The same part of the file is read again after seeking back.
        guard subtitles[track].known.insert("\(packet.pointee.pts)|\(text)").inserted else { return }
        subtitles[track].lines.append((start, start + (length > 0 ? length : 6), text))
    }
}

extension LocalRemux {
    nonisolated fileprivate func startServer() throws {
        if let parameters = input?.pointee.streams[videoIndex]?.pointee.codecpar?.pointee { size = (parameters.width, parameters.height) }
        let server = try LocalRemuxServer(forAirPlay: source.forAirPlay) { [weak self] path, send in
            guard let self else { _ = send("", nil); return }
            self.response(to: path, send: send)
        }
        self.server = server
        if isStopped { server.stop(); throw Failure(reason: "stopped") }
    }
}
#endif
