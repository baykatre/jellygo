import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Ambient light colours for Dolby Vision played by AVPlayer.
///
/// An `AVPlayerItemVideoOutput` on the item makes iOS show the picture without its Dolby Vision
/// processing (profile 5 turns pink and green on screen, 8.x loses its metadata). So with Dolby Vision
/// the player is left alone: `LocalRemux` hands over the keyframe that opens each segment, this decodes
/// it in hardware at the side and turns it into the small sRGB frame `AmbientSampler` expects.
/// The glow follows the keyframes (every 2–6 s) instead of every frame.
///
/// Profile 5 is IPT-PQ-c2: converted with Dolby's default matrices, without the per-scene reshaping
/// (close enough for a blurred glow). Profile 8.x has an ordinary BT.2020 PQ picture underneath.
nonisolated final class DolbyVisionAmbient: @unchecked Sendable {
    static let width = 160
    static let height = 90
    /// Small frames kept, newest segments first to go when there are more.
    private static let kept = 64

    private let queue = DispatchQueue(label: "jellygo.ambient", qos: .utility)
    private let lock = NSLock()
    private var frames: [Int: CVPixelBuffer] = [:]
    private var waiting: Set<Int> = []
    private let format: CMVideoFormatDescription
    private var session: VTDecompressionSession?
    private let isIPT: Bool

    /// `hvcC`: the HEVC header as stored in MP4/Matroska. `isIPT`: profile 5.
    init?(hvcC: Data, width: Int32, height: Int32, isIPT: Bool) {
        var format: CMVideoFormatDescription?
        let atoms: [CFString: Any] = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["hvcC": hvcC]]
        guard CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_HEVC, width: width, height: height,
                                             extensions: atoms as CFDictionary, formatDescriptionOut: &format) == noErr,
              let format else { return nil }
        self.format = format
        self.isIPT = isIPT
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    /// The keyframe of a segment, as read from the file (length-prefixed NAL units). Decoded later, once.
    func add(keyframe: Data, segment: Int) {
        lock.lock()
        let known = frames[segment] != nil || waiting.contains(segment)
        if !known { waiting.insert(segment) }
        lock.unlock()
        guard !known else { return }
        queue.async { [self] in
            let frame = autoreleasepool { decode(keyframe).flatMap(convert) }
            lock.lock()
            waiting.remove(segment)
            if let frame { frames[segment] = frame }
            if frames.count > Self.kept, let far = frames.keys.max(by: { abs($0 - segment) < abs($1 - segment) }) {
                frames[far] = nil
            }
            lock.unlock()
        }
    }

    /// The glow of a segment, or of the nearest earlier one that is ready.
    func frame(segment: Int) -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        return frames[segment] ?? frames.filter { $0.key < segment && segment - $0.key <= 2 }.max { $0.key < $1.key }?.value
    }

    // MARK: Decoding

    private func decode(_ data: Data) -> CVPixelBuffer? {
        if session == nil {
            // Ten bits as they are: the colours are converted here.
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            ]
            var created: VTDecompressionSession?
            guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                               imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
                                               decompressionSessionOut: &created) == noErr else { return nil }
            session = created
        }
        guard let session else { return nil }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: data.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                                   offsetIntoDestination: 0, dataLength: data.count) }) == noErr
        else { return nil }
        var sample: CMSampleBuffer?
        var size = data.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample
        else { return nil }

        final class Box: @unchecked Sendable { var image: CVPixelBuffer? }
        let box = Box()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr { box.image = image }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        if status != noErr {
            // A broken session (after the app was in the background) is made again next time.
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
        return box.image
    }

    // MARK: Colours

    private func convert(_ image: CVPixelBuffer) -> CVPixelBuffer? {
        guard CVPixelBufferGetPlaneCount(image) == 2 else { return nil }
        var output: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        guard CVPixelBufferCreate(nil, Self.width, Self.height, kCVPixelFormatType_32BGRA, attributes, &output) == kCVReturnSuccess,
              let output else { return nil }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        CVPixelBufferLockBaseAddress(output, [])
        defer {
            CVPixelBufferUnlockBaseAddress(output, [])
            CVPixelBufferUnlockBaseAddress(image, .readOnly)
        }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(image, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(image, 1),
              let target = CVPixelBufferGetBaseAddress(output) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(image, 0), height = CVPixelBufferGetHeightOfPlane(image, 0)
        let lumaRow = CVPixelBufferGetBytesPerRowOfPlane(image, 0), chromaRow = CVPixelBufferGetBytesPerRowOfPlane(image, 1)
        let targetRow = CVPixelBufferGetBytesPerRow(output)

        for oy in 0..<Self.height {
            let y = min(height - 1, (2 * oy + 1) * height / (2 * Self.height))
            let lumaLine = (luma + y * lumaRow).assumingMemoryBound(to: UInt16.self)
            let chromaLine = (chroma + (y / 2) * chromaRow).assumingMemoryBound(to: UInt16.self)
            let line = (target + oy * targetRow).assumingMemoryBound(to: UInt8.self)
            for ox in 0..<Self.width {
                let x = min(width - 1, (2 * ox + 1) * width / (2 * Self.width))
                // Ten bits in the top of each 16-bit value.
                let codes = SIMD3<Float>(Float(lumaLine[x] >> 6), Float(chromaLine[x / 2 * 2] >> 6), Float(chromaLine[x / 2 * 2 + 1] >> 6))
                let rgb = Self.displayColour(isIPT ? Self.ipt(codes) : Self.bt2020(codes))
                line[ox * 4] = UInt8(rgb.z * 255 + 0.5)
                line[ox * 4 + 1] = UInt8(rgb.y * 255 + 0.5)
                line[ox * 4 + 2] = UInt8(rgb.x * 255 + 0.5)
                line[ox * 4 + 3] = 255
            }
        }
        return output
    }

    /// Profile 5, full range: IPT → PQ-coded LMS → linear LMS → BT.2020 light (1 = 10 000 nits).
    private static func ipt(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let i = c.x / 1023, p = c.y / 1023 - 0.5, t = c.z / 1023 - 0.5
        let lms = SIMD3<Float>(i + 0.097_534 * p + 0.205_200 * t,
                               i - 0.113_892 * p + 0.133_179 * t,
                               i + 0.032_593 * p - 0.676_880 * t)
        let l = SIMD3(pq(lms.x), pq(lms.y), pq(lms.z))
        return SIMD3(3.064_419 * l.x - 2.165_977 * l.y + 0.101_558 * l.z,
                     -0.656_121 * l.x + 1.785_541 * l.y - 0.129_437 * l.z,
                     0.017_363 * l.x - 0.047_252 * l.y + 1.030_043 * l.z)
    }

    /// Profile 8.x: ordinary limited-range BT.2020 PQ.
    private static func bt2020(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let y = (c.x - 64) / 876, cb = (c.y - 512) / 896, cr = (c.z - 512) / 896
        return SIMD3(pq(y + 1.4746 * cr), pq(y - 0.164_553 * cb - 0.571_353 * cr), pq(y + 1.8814 * cb))
    }

    /// PQ code (0...1) → light, 1 = 10 000 nits.
    private static func pq(_ e: Float) -> Float {
        let p = powf(max(e, 0), 1 / 78.843_75)
        return powf(max(p - 0.835_937_5, 0) / (18.851_562_5 - 18.6875 * p), 1 / 0.159_301_76)
    }

    /// BT.2020 light → sRGB 0...1, tone-mapped with reference white at 203 nits and peak at 1000.
    private static func displayColour(_ light: SIMD3<Float>) -> SIMD3<Float> {
        let rgb = SIMD3<Float>(1.660_491 * light.x - 0.587_641 * light.y - 0.072_850 * light.z,
                               -0.124_550 * light.x + 1.132_900 * light.y - 0.008_349 * light.z,
                               -0.018_151 * light.x - 0.100_579 * light.y + 1.118_730 * light.z)
        let peak: Float = 1000 / 203
        var out = SIMD3<Float>()
        for k in 0..<3 {
            let v = max(rgb[k] * 10_000 / 203, 0)
            let mapped = min(v * (1 + v / (peak * peak)) / (1 + v), 1)
            out[k] = mapped <= 0.003_130_8 ? mapped * 12.92 : 1.055 * powf(mapped, 1 / 2.4) - 0.055
        }
        return out
    }
}
