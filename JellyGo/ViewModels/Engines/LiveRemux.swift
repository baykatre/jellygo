#if canImport(KSPlayer)
import Foundation
import KSPlayer
import Libavcodec
import Libavformat
import Libavutil

/// Repackages a live channel (MPEG-TS...) into fMP4 HLS on this device, so AVPlayer can play it.
/// Video and audio packets are copied untouched.
///
/// A live playlist makes AVPlayer start several entries behind and wait for them. So it gets a
/// finished one, hours long, made of half-second pieces: it starts at the first piece, and the
/// pieces that do not exist yet are answered as the channel delivers them. Apple's own screen gets a
/// live one after all, with the same trick (`showsLive`).
nonisolated final class LiveRemux: @unchecked Sendable {
    struct Source: Sendable {
        var url: URL
        var userAgent: String?
        var referrer: String?
        /// For Apple's screen: a playlist that goes on, so it says "LIVE" instead of counting down hours.
        var showsLive = false
        var forAirPlay = false
    }

    private struct Failure: Error { let reason: String }
    private struct Stopped: Error {}

    init(source: Source) { self.source = source }

    /// False if AVPlayer cannot play this channel (or it does not open in time). Then, as after
    /// `stop()`, the connection is closed: providers often allow only one.
    func open(timeout: TimeInterval = 12) async -> Bool {
        let watchdog = Task {
            try await Task.sleep(for: .seconds(timeout))
            log("opening took longer than \(Int(timeout)) s")
            stop()
        }
        defer { watchdog.cancel() }
        return await withCheckedContinuation { continuation in
            let thread = Thread { [self] in
                Self.waitForOthersToClose()
                var opened = false
                do {
                    try openInput()
                    try describeStreams()
                    server = try LocalRemuxServer(forAirPlay: source.forAirPlay) { [weak self] path, send in
                        guard let self else { _ = send("", nil); return }
                        self.response(to: path, send: send)
                    }
                    if isStopped { throw Stopped() }
                    opened = true
                    continuation.resume(returning: true)
                    try work()
                } catch {
                    let wasStopped = isStopped
                    if !wasStopped { log("given up: \((error as? Failure)?.reason ?? "\(error)")") }
                    lock.lock(); let handler = failureHandler; lock.unlock()
                    stop()
                    closeOutput()
                    closeInput()
                    if opened, !wasStopped { handler?() }
                }
                Self.closed()
                if !opened { continuation.resume(returning: false) }
            }
            thread.name = "jellygo.live"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    var playlistURL: URL { server!.url(for: "live.m3u8") }

    /// Called (on any thread) when the channel cannot be repackaged any more.
    func onFailure(_ handler: @escaping @Sendable () -> Void) {
        lock.lock(); failureHandler = handler; lock.unlock()
    }

    func stop() {
        lock.lock()
        stopped = true
        failureHandler = nil
        lock.broadcast()
        lock.unlock()
        server?.stop()
    }

    /// iOS takes listening sockets away from a suspended app.
    func appCameBack() { server?.checkListening() }

    // MARK: One connection at a time

    private static let gate = NSCondition()
    nonisolated(unsafe) private static var open = 0

    private static func waitForOthersToClose() {
        gate.lock()
        let deadline = Date().addingTimeInterval(3)
        while open > 0, gate.wait(until: deadline) {}
        open += 1
        gate.unlock()
    }

    private static func closed() { gate.lock(); open -= 1; gate.broadcast(); gate.unlock() }

    // MARK: State

    private let source: Source
    private var server: LocalRemuxServer?
    /// False after a failed `open()`: nothing answered, which says nothing about the channel's format.
    private(set) var didConnect = false

    // Used by the remux thread only.
    private var input: UnsafeMutablePointer<AVFormatContext>?
    private var output: UnsafeMutablePointer<AVFormatContext>?
    private var written = Data()
    private var videoIndex = -1
    private var audioIndex = -1
    /// Reading began here; the interrupt callback ends a read that gets nothing.
    private var readStarted = Date()

    private static let piece = 0.5
    /// Six hours; AVPlayer reads the playlist once.
    private static let pieceCount = 43_200
    private static let readTimeout = 10.0
    private static let noTime = Int64.min                    // AV_NOPTS_VALUE
    /// Data kept ahead of the player, for example while paused.
    private static let maxAhead = 64_000_000

    // Guarded by `lock`.
    private let lock = NSCondition()
    private var pieces: [Int: Data] = [:]
    private var finished = 0
    private var lastRequested = 0
    /// The live playlist: how many pieces it has named, and since when.
    private var listed = 0
    private var listedAt = Date()
    private var header: Data?
    private var stopped = false
    private var failureHandler: (@Sendable () -> Void)?

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func log(_ message: String) {
#if DEBUG
        Task { @MainActor in routeLog("live remux: \(message)") }
#endif
    }

    private func check(_ result: Int32, _ what: String) throws {
        guard result < 0 else { return }
        if isStopped { throw Stopped() }
        var text = [CChar](repeating: 0, count: 128)
        av_strerror(result, &text, text.count)
        throw Failure(reason: "\(what): \(String(cString: text))")
    }

    // MARK: Channel

    private func openInput() throws {
        // A keyframe brings the picture's size, and some channels send one only every few seconds.
        // FFmpeg always reads for as long as it may, so it starts with little.
        for seconds: Int64 in [1, 3, 8] {
            closeInput()
            try openInput(analyzing: seconds)
            if videoIndex < 0 || parameters(videoIndex).width > 0 && parameters(videoIndex).extradata_size > 0 { return }
            log("no keyframe within \(seconds) s")
        }
    }

    private func openInput(analyzing seconds: Int64) throws {
        guard let context = avformat_alloc_context() else { throw Failure(reason: "memory") }
        var ic: UnsafeMutablePointer<AVFormatContext>? = context
        context.pointee.interrupt_callback = AVIOInterruptCB(callback: { opaque in
            let remux = Unmanaged<LiveRemux>.fromOpaque(opaque!).takeUnretainedValue()
            return remux.isStopped || Date().timeIntervalSince(remux.readStarted) > LiveRemux.readTimeout ? 1 : 0
        }, opaque: Unmanaged.passUnretained(self).toOpaque())
        context.pointee.max_analyze_duration = seconds * 1_000_000
        context.pointee.probesize = max(context.pointee.probesize, seconds * 4_000_000)

        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        // As KSPlayer asks for channels.
        av_dict_set(&options, "user_agent", source.userAgent ?? "KSPlayer", 0)
        if let referrer = source.referrer { av_dict_set(&options, "referer", referrer, 0) }
        av_dict_set(&options, "scan_all_pmts", "1", 0)

        readStarted = Date()
        // Frees the context itself when it fails.
        try check(avformat_open_input(&ic, source.url.absoluteString, nil, &options), "open")
        input = ic
        didConnect = true
        readStarted = Date()
        try check(avformat_find_stream_info(ic, nil), "streams")
        guard let ic else { throw Failure(reason: "open") }
        videoIndex = Int(av_find_best_stream(ic, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        audioIndex = Int(av_find_best_stream(ic, AVMEDIA_TYPE_AUDIO, -1, Int32(videoIndex), nil, 0))
        for i in 0..<Int(ic.pointee.nb_streams) where i != videoIndex && i != audioIndex {
            ic.pointee.streams[i]!.pointee.discard = AVDISCARD_ALL
        }
    }

    private func closeInput() {
        if input != nil { avformat_close_input(&input) }
    }

    private func parameters(_ index: Int) -> AVCodecParameters { input!.pointee.streams[index]!.pointee.codecpar.pointee }

    /// Throws for what AVPlayer does not play, or not well: FFmpeg gets the channel then.
    private func describeStreams() throws {
        guard videoIndex >= 0, audioIndex >= 0 else { throw Failure(reason: "no video or audio track") }
        let video = parameters(videoIndex), audio = parameters(audioIndex)
        let name = "\(String(cString: avcodec_get_name(video.codec_id))) \(video.width)x\(video.height), \(String(cString: avcodec_get_name(audio.codec_id)))"
        guard video.codec_id == AV_CODEC_ID_H264 || video.codec_id == AV_CODEC_ID_HEVC, video.extradata_size > 0, video.width > 0,
              [AV_CODEC_ID_AAC, AV_CODEC_ID_AC3, AV_CODEC_ID_EAC3, AV_CODEC_ID_MP3].contains(audio.codec_id), audio.sample_rate > 0
        else { throw Failure(reason: "not for AVPlayer: \(name)") }
        guard video.field_order == AV_FIELD_PROGRESSIVE || video.field_order == AV_FIELD_UNKNOWN else {
            throw Failure(reason: "interlaced: \(name)")
        }
        log(name)
    }

    // MARK: Playlist and pieces (server threads)

    private func response(to path: String, send: (_ type: String, _ data: Data?) -> Bool) {
        switch path {
        case "live.m3u8":
            guard !source.showsLive else {
                // Six more pieces than AVPlayer has asked for: it wants a few seconds before it starts, and
                // the last ones may not exist yet. It complains about a list that stays the same, so that
                // grows while a piece is late, too. Never drops what the player is still at.
                lock.lock()
                let now = Date()
                if lastRequested + 6 > listed {
                    (listed, listedAt) = (lastRequested + 6, now)
                } else if now.timeIntervalSince(listedAt) > 0.8 {
                    (listed, listedAt) = (listed + 1, now)
                }
                let first = max(0, lastRequested - 20), end = listed
                lock.unlock()
                var text = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:\(first)\n#EXT-X-START:TIME-OFFSET=0\n#EXT-X-MAP:URI=\"init.mp4\"\n"
                for i in first..<end { text += "#EXTINF:\(Self.piece),\n\(i).m4s\n" }
                _ = send("application/vnd.apple.mpegurl", Data(text.utf8))
                return
            }
            var text = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:1\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MAP:URI=\"init.mp4\"\n"
            for i in 0..<Self.pieceCount { text += "#EXTINF:\(Self.piece),\n\(i).m4s\n" }
            _ = send("application/vnd.apple.mpegurl", Data((text + "#EXT-X-ENDLIST\n").utf8))
        case "init.mp4":
            lock.lock()
            while header == nil, !stopped { lock.wait() }
            let data = header
            lock.unlock()
            _ = send("video/mp4", data)
        default:
            guard path.hasSuffix(".m4s"), let i = Int(path.dropLast(4)) else { _ = send("", nil); return }
            sendPiece(i, send)
        }
    }

    private func sendPiece(_ i: Int, _ send: (String, Data?) -> Bool) {
        guard send("begin", nil) else { return }
        lock.lock()
        lastRequested = i
        // What AVPlayer has passed; a little is kept in case it asks again.
        for old in pieces.keys where old < i - 20 { pieces[old] = nil }
        lock.broadcast()
        while pieces[i] == nil, i >= finished, !stopped {
            if lock.wait(until: Date().addingTimeInterval(0.2)) { continue }
            // AVPlayer gives up if nothing arrives for a while: an empty MP4 box.
            lock.unlock()
            guard send("segment", Data([0, 0, 0, 8]) + Data("free".utf8)) else { return }
            lock.lock()
        }
        let data = pieces[i]
        lock.unlock()
        guard let data else { _ = send("failed", nil); return }
        if send("segment", data) { _ = send("end", nil) }
    }

    // MARK: Remux thread

    private typealias Packet = UnsafeMutablePointer<AVPacket>

    /// What MP4 wants to know about AAC, from the ADTS header of a frame. Nil if there is none.
    private static func aacConfiguration(_ packet: Packet) -> [UInt8]? {
        guard packet.pointee.size > 7, let d = packet.pointee.data, d[0] == 0xFF, d[1] & 0xF6 == 0xF0 else { return nil }
        let type = (d[2] >> 6) + 1, rate = (d[2] >> 2) & 15, channels = (d[2] & 1) << 2 | d[3] >> 6
        guard rate < 13, channels > 0 else { return nil }
        return [type << 3 | rate >> 1, (rate & 1) << 7 | channels << 3]
    }

    private func work() throws {
        // Channels send the sound up to a second after the picture it belongs to. Both wait here
        // until they can be written in order of time.
        var queues: [[(packet: Packet, time: Double)]] = [[], []]
        func free(_ packet: Packet) { var p: Packet? = packet; av_packet_free(&p) }
        func dropQueues() { queues.forEach { $0.forEach { free($0.packet) } }; queues = [[], []] }
        var packet = av_packet_alloc()
        defer { dropQueues(); av_packet_free(&packet) }
        // The first sound says how it is packed; until then everything is kept.
        var isADTS = false
        var early: [Packet] = []
        defer { early.forEach(free) }
        while output == nil {
            readStarted = Date()
            try check(av_read_frame(input, packet), "first packets")
            defer { av_packet_unref(packet) }
            early.append(av_packet_clone(packet)!)
            guard Int(packet!.pointee.stream_index) == audioIndex else {
                if early.count > 2000 { throw Failure(reason: "no sound") }
                continue
            }
            let audio = parameters(audioIndex)
            isADTS = audio.codec_id == AV_CODEC_ID_AAC && audio.extradata_size == 0
            let configuration = isADTS ? Self.aacConfiguration(packet!) : nil
            if isADTS, configuration == nil { throw Failure(reason: "AAC without header") }
            try openOutput(aac: configuration)
        }

        /// Channel time minus our own, in seconds. Nil: waiting for a keyframe to start from.
        var shift: Double?
        /// Our own decode times up to now, video and audio.
        var last = [-1.0, -1.0]
        var frameLength = 0.04
        var cut = Self.piece
        var failures = 0

        func writeNext() throws {
            while let video = queues[0].first {
                let audio = queues[1].first
                // Without sound for this long there is a gap in it.
                if audio == nil, queues[0].last!.time - video.time < 3 { return }
                let isVideo = audio.map { video.time <= $0.time } ?? true
                let next = queues[isVideo ? 0 : 1].removeFirst()
                defer { free(next.packet) }
                if isVideo, next.time >= cut - 0.001 {
                    finishPiece(try flush())
                    cut += Self.piece
                }
                try check(av_write_frame(output, next.packet), "write")
            }
        }

        func take(_ source: Packet) throws {
            let isVideo = Int(source.pointee.stream_index) == videoIndex
            guard isVideo || Int(source.pointee.stream_index) == audioIndex else { return }
            let track = isVideo ? 0 : 1
            let base = input!.pointee.streams[Int(source.pointee.stream_index)]!.pointee.time_base
            guard source.pointee.pts != Self.noTime || source.pointee.dts != Self.noTime else { return }
            if source.pointee.dts == Self.noTime { source.pointee.dts = source.pointee.pts }
            if source.pointee.pts == Self.noTime { source.pointee.pts = source.pointee.dts }
            let dts = Double(source.pointee.dts) * av_q2d(base)
            let isKey = source.pointee.flags & AV_PKT_FLAG_KEY != 0

            if isVideo {
                // After a reconnect or a jump in the channel's clock its time goes on without a gap.
                let expected = last[0] < 0 ? 0 : last[0] + frameLength
                if let s = shift {
                    let step = dts - s - last[0]
                    if last[0] >= 0, step < -1 || step > 3 {
                        log(String(format: "the channel's clock jumped by %.1f s", step))
                        shift = nil
                    } else if last[0] >= 0, step > Self.piece * 0.9 {
                        shift = dts - expected // a piece without any frame would break the playlist
                    } else if last[0] >= 0, step > 0.001, step < 0.1 {
                        frameLength = step
                    }
                }
                if shift == nil {
                    guard isKey else { return }
                    shift = dts - expected
                }
            }
            guard let shift else { return }
            let time = dts - shift
            guard time > last[track], time >= 0, isVideo || time < last[0] + 5 else { return }
            last[track] = time

            guard let copy = av_packet_clone(source) else { throw Failure(reason: "memory") }
            if !isVideo, isADTS {
                // Channels put a header on every AAC frame; in MP4 it is stated once (`openOutput`).
                let skip = source.pointee.size > 9 && source.pointee.data[1] & 1 == 0 ? 9 : 7
                guard Self.aacConfiguration(source) != nil, Int(source.pointee.size) > skip else { free(copy); return }
                copy.pointee.data += skip
                copy.pointee.size -= Int32(skip)
            }
            let stream = output!.pointee.streams[track]!
            let outBase = av_q2d(stream.pointee.time_base)
            // A second of room: pictures are shown later than decoded, never earlier than zero.
            let newDts = Int64(((time + 1) / outBase).rounded())
            copy.pointee.pts = newDts + av_rescale_q(source.pointee.pts - source.pointee.dts, base, stream.pointee.time_base)
            copy.pointee.dts = newDts
            copy.pointee.duration = av_rescale_q(source.pointee.duration, base, stream.pointee.time_base)
            copy.pointee.stream_index = Int32(track)
            copy.pointee.pos = -1
            queues[track].append((copy, time))
            try writeNext()
        }

        for item in early { try take(item) }

        while true {
            lock.lock()
            while !stopped, pieces.reduce(0, { $0 + ($1.key > lastRequested ? $1.value.count : 0) }) > Self.maxAhead { lock.wait() }
            let isStopped = stopped
            lock.unlock()
            if isStopped { throw Stopped() }

            readStarted = Date()
            let result = av_read_frame(input, packet)
            if result >= 0 {
                failures = 0
                defer { av_packet_unref(packet) }
                try autoreleasepool { try take(packet!) }
                continue
            }
            if self.isStopped { throw Stopped() }
            // Providers end a channel's connection now and then. Connect again, go on in the same
            // output if it is still the same kind of stream.
            let before = (parameters(videoIndex), parameters(audioIndex))
            log("connection lost, connecting again")
            closeInput()
            shift = nil
            while input == nil {
                failures += 1
                guard failures <= 8 else { throw Failure(reason: "no connection") }
                lock.lock()
                if !stopped, failures > 1 { _ = lock.wait(until: Date().addingTimeInterval(Double(min(failures - 1, 3)))) }
                lock.unlock()
                if self.isStopped { throw Stopped() }
                do { try openInput() } catch {
                    if error is Stopped { throw error }
                    closeInput()
                }
            }
            try describeStreams()
            let (video, audio) = (parameters(videoIndex), parameters(audioIndex))
            guard video.codec_id == before.0.codec_id, video.width == before.0.width, video.height == before.0.height,
                  audio.codec_id == before.1.codec_id, audio.sample_rate == before.1.sample_rate
            else { throw Failure(reason: "the channel changed its format") }
        }
    }

    private func finishPiece(_ data: Data) {
        lock.lock()
        pieces[finished] = data
        finished += 1
        lock.broadcast()
        lock.unlock()
    }

    private func openOutput(aac: [UInt8]?) throws {
        try check(avformat_alloc_output_context2(&output, nil, "mp4", nil), "muxer")
        guard let output, let input else { throw Failure(reason: "muxer") }
        for index in [videoIndex, audioIndex] {
            guard let stream = avformat_new_stream(output, nil), let source = input.pointee.streams[index] else { throw Failure(reason: "muxer stream") }
            try check(avcodec_parameters_copy(stream.pointee.codecpar, source.pointee.codecpar), "parameters")
            if index == audioIndex, let aac {
                let copy = av_mallocz(aac.count + 64)!.assumingMemoryBound(to: UInt8.self) // FFmpeg wants 64 spare bytes
                copy.update(from: aac, count: aac.count)
                stream.pointee.codecpar.pointee.extradata = copy
                stream.pointee.codecpar.pointee.extradata_size = Int32(aac.count)
                stream.pointee.codecpar.pointee.frame_size = 1024
            }
            stream.pointee.codecpar.pointee.codec_tag = source.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_HEVC
                ? "hvc1".utf8.reversed().reduce(0) { $0 << 8 | UInt32($1) } : 0
            stream.pointee.time_base = index == videoIndex ? AVRational(num: 1, den: 90_000)
                : AVRational(num: 1, den: source.pointee.codecpar.pointee.sample_rate)
        }
        let size: Int32 = 64 * 1024
        output.pointee.pb = avio_alloc_context(av_malloc(Int(size))!.assumingMemoryBound(to: UInt8.self), size, 1,
                                               Unmanaged.passUnretained(self).toOpaque(), nil, { opaque, buffer, size in
            Unmanaged<LiveRemux>.fromOpaque(opaque!).takeUnretainedValue().written.append(buffer!, count: Int(size))
            return size
        }, nil)
        output.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
        output.pointee.avoid_negative_ts = 0
        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        av_dict_set(&options, "movflags", "empty_moov+default_base_moof+frag_custom+delay_moov+frag_discont+skip_sidx+skip_trailer", 0)
        av_dict_set(&options, "use_editlist", "0", 0)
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
}
#endif
