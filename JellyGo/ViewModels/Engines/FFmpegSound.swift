#if canImport(KSPlayer)
import AVFoundation
import KSPlayer

/// Plays the sound FFmpeg decodes. KSPlayer's own output is an `AVAudioEngine` that only counts with the
/// delay of the speaker, not with that of spatial audio, so 5.1 was heard too late for the picture.
/// Here the system keeps the time, as in AVPlayer: the synchronizer's time is what is being heard.
nonisolated final class FFmpegSound: AudioOutput, @unchecked Sendable {
    /// How much sound is handed to the system in advance.
    private static let lead = 0.4
    /// Timestamps are rounded (to 1 ms in an MKV); up to here two frames belong together.
    private static let tolerance = 0.04
    /// A hole up to this length is silence in the film, anything longer a jump to another place.
    private static let longestHole = 1.0

    weak var renderSource: OutputRenderSourceDelegate?

    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let queue = DispatchQueue(label: "jellygo.ffmpeg.sound", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var isPlaying = false
    private var rate: Float = 1
    /// Where the sound handed over so far ends; nil: the next frame sets the clock.
    private var end: CMTime?
    /// When the clock was last set, and to what.
    private var clockStart: (time: CMTime, at: CFTimeInterval) = (.zero, 0)
    private var format: AVAudioFormat?
    private var interleaved: AVAudioFormat?

    init() {
        synchronizer.addRenderer(renderer)
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
    }

    deinit { timer?.cancel() }

    var playbackRate: Float {
        get { queue.sync { rate } }
        set {
            queue.async { [self] in
                let time = now
                rate = newValue
                if isPlaying, end != nil { run(from: time) }
            }
        }
    }

    var volume: Float {
        get { renderer.volume }
        set { renderer.volume = newValue }
    }

    var isMuted: Bool {
        get { renderer.isMuted }
        set { renderer.isMuted = newValue }
    }

    /// The format comes with every frame.
    func prepare(audioFormat _: AVAudioFormat) {}

    func play() {
        queue.async { [self] in
            guard !isPlaying else { return }
            isPlaying = true
            if end != nil { run(from: synchronizer.currentTime()) }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.feed() }
            timer.resume()
            self.timer = timer
        }
    }

    func pause() {
        queue.async { [self] in
            isPlaying = false
            timer?.cancel()
            timer = nil
            synchronizer.rate = 0
        }
    }

    /// Comes after a jump, when nothing plays, and when the sound goes to another device. The system
    /// handles the latter itself.
    func flush() {
        queue.async { [self] in
            if !isPlaying { restart() }
        }
    }

    private func run(from time: CMTime) {
        synchronizer.setRate(rate, time: time)
        clockStart = (time, CACurrentMediaTime())
    }

    /// The synchronizer still tells the old time for a moment after it was set.
    private var now: CMTime {
        let time = synchronizer.currentTime()
        let elapsed = CACurrentMediaTime() - clockStart.at
        guard elapsed < 1 else { return time }
        let expected = clockStart.time + CMTime(seconds: elapsed * Double(rate), preferredTimescale: 48000)
        return abs((time - expected).seconds) < 0.2 ? time : expected
    }

    private func restart() {
        synchronizer.rate = 0
        renderer.flush()
        end = nil
    }

    private func feed() {
        if renderer.status == .failed { restart() }
        while end.map({ ($0 - now).seconds < Self.lead * Double(max(rate, 1)) }) ?? true,
              let frame = renderSource?.getAudioOutputRender() {
            hand(over: frame)
        }
        let time = now
        if let end, time <= end { renderSource?.setAudio(time: time, position: -1) }
    }

    private func hand(over frame: AudioFrame) {
        guard frame.numberOfSamples > 0 else { return }
        var start = CMTime(value: frame.timestamp * Int64(frame.timebase.num), timescale: frame.timebase.den)
        if let end {
            let hole = (start - end).seconds
            if abs(hole) <= Self.tolerance {
                start = end
            } else if hole < 0, hole > -Self.longestHole {
                return
            } else if abs(hole) >= Self.longestHole {
                restart()
            }
        }
        guard let buffer = sampleBuffer(frame, at: start) else { return }
        renderer.enqueue(buffer)
        // At the beginning, and when the sound ran out in between.
        if end == nil || now > start { run(from: start) }
        end = start + CMTime(value: Int64(frame.numberOfSamples), timescale: CMTimeScale(frame.audioFormat.sampleRate))
    }

    /// The frame has one block of `Float` for each channel; the system wants them alternating.
    private func sampleBuffer(_ frame: AudioFrame, at time: CMTime) -> CMSampleBuffer? {
        if format != frame.audioFormat {
            guard let layout = frame.audioFormat.channelLayout else { return nil }
            format = frame.audioFormat
            interleaved = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: frame.audioFormat.sampleRate,
                                        interleaved: true, channelLayout: layout)
            renderer.audioTimePitchAlgorithm = frame.audioFormat.channelCount > 2 ? .spectral : .timeDomain
        }
        guard let interleaved, frame.audioFormat.commonFormat == .pcmFormatFloat32 else { return nil }
        let channels = Int(interleaved.channelCount), samples = Int(frame.numberOfSamples)
        guard frame.data.count == channels else { return nil }
        let size = samples * channels * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: size,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return nil }
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil,
                                          dataPointerOut: &pointer) == noErr, let pointer else { return nil }
        pointer.withMemoryRebound(to: Float.self, capacity: samples * channels) { target in
            for channel in 0..<channels {
                frame.data[channel]?.withMemoryRebound(to: Float.self, capacity: samples) { source in
                    for i in 0..<samples { target[i * channels + channel] = source[i] }
                }
            }
        }
        var buffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: interleaved.formatDescription,
                                                             sampleCount: samples, presentationTimeStamp: time,
                                                             packetDescriptions: nil, sampleBufferOut: &buffer)
        return buffer
    }
}
#endif
