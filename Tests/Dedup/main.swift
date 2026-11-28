import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation

// MARK: - Test Harness

nonisolated(unsafe) var passedCount = 0
nonisolated(unsafe) var failedCount = 0

func expect(_ condition: Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    if condition {
        passedCount += 1
    } else {
        failedCount += 1
        fputs("FAIL (\(file):\(line)): \(message)\n", stderr)
    }
}

// MARK: - Synthetic Realistic Video & Audio Generator

struct SceneOptions {
    var width: Int = 640
    var height: Int = 360
    var fps: Int = 24
    var durationSeconds: Double = 3.0
    var codec: AVVideoCodecType = .h264
    var fileType: AVFileType = .mp4
    var bitrate: Int = 2_500_000
    var seed: Int = 1
    var shiftX: Double = 0
    var brightnessOffset: Double = 0
    var redTint: Double = 0
    var flipHorizontal: Bool = false
    var cropFraction: Double = 0
    var addWatermark: Bool = false
    var alterEnding: Bool = false
    var transform: CGAffineTransform = .identity
    var audioPattern: AudioPattern = .none
    var audioBitrate: Int = 128_000
}

enum AudioPattern {
    case none
    case rhythmA
    case rhythmB
}

/// Renders a deterministic textured, moving scene (rich gradients, moving colored geometric shapes,
/// grid lines, and subtle spatial detail) into a BGRA pixel buffer.
func renderSceneFrame(
    into buffer: CVPixelBuffer,
    frameIndex: Int,
    totalFrames: Int,
    options: SceneOptions
) {
    let w = options.width
    let h = options.height
    let t = Double(frameIndex) / Double(max(1, options.fps))

    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer),
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
              data: base,
              width: w,
              height: h,
              bitsPerComponent: 8,
              bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
              space: space,
              bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
          ) else {
        return
    }

    ctx.saveGState()
    if options.flipHorizontal {
        ctx.translateBy(x: CGFloat(w), y: 0)
        ctx.scaleBy(x: -1, y: 1)
    }
    if options.cropFraction > 0 {
        let s = 1.0 / (1.0 - options.cropFraction * 2.0)
        ctx.translateBy(x: CGFloat(w) * 0.5, y: CGFloat(h) * 0.5)
        ctx.scaleBy(x: s, y: s)
        ctx.translateBy(x: -CGFloat(w) * 0.5, y: -CGFloat(h) * 0.5)
    }
    if options.shiftX != 0 {
        ctx.translateBy(x: CGFloat(options.shiftX), y: 0)
    }

    let fw = Double(w)
    let fh = Double(h)
    let isAlteredTail = options.alterEnding && Double(frameIndex) / Double(max(1, totalFrames)) >= 0.72

    // Background sky-to-ground gradient
    let phase = Double(options.seed) * 0.9
    let bgTop = isAlteredTail
        ? CGColor(srgbRed: 0.75, green: 0.18, blue: 0.22, alpha: 1)
        : CGColor(srgbRed: 0.14 + 0.12 * sin(phase), green: 0.28 + 0.12 * cos(phase), blue: 0.56, alpha: 1)
    let bgBot = isAlteredTail
        ? CGColor(srgbRed: 0.12, green: 0.58, blue: 0.42, alpha: 1)
        : CGColor(srgbRed: 0.78, green: 0.54 + 0.1 * sin(phase + 1.0), blue: 0.34, alpha: 1)
    if let grad = CGGradient(colorsSpace: space, colors: [bgTop, bgBot] as CFArray, locations: [0, 1]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: 0, y: fh),
            end: CGPoint(x: fw * 0.25, y: 0),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // Horizon / mountain ridge silhouettes (rich diagonal contours)
    ctx.setFillColor(CGColor(srgbRed: 0.16, green: 0.24, blue: 0.20, alpha: 1))
    ctx.beginPath()
    ctx.move(to: CGPoint(x: 0, y: 0))
    ctx.addLine(to: CGPoint(x: 0, y: fh * 0.38))
    let peaks = 6
    for i in 1...peaks {
        let px = fw * Double(i) / Double(peaks)
        let py = fh * (0.30 + 0.22 * abs(sin(Double(i) * 1.3 + phase)))
        ctx.addLine(to: CGPoint(x: px, y: py))
    }
    ctx.addLine(to: CGPoint(x: fw, y: 0))
    ctx.closePath()
    ctx.fillPath()

    // Moving textured sun/orb
    let cx = fw * (0.18 + 0.62 * (t / max(0.5, options.durationSeconds)))
    let cy = fh * (0.64 + 0.14 * sin(t * 2.1 + phase))
    let radius = min(fw, fh) * 0.11
    ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.80, blue: 0.24, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2))

    // Moving foreground geometric bar with stripes
    let bx = fw * (0.78 - 0.55 * (t / max(0.5, options.durationSeconds)))
    let by = fh * 0.16
    let bw = fw * 0.18
    let bh = fh * 0.26
    ctx.setFillColor(CGColor(srgbRed: 0.86, green: 0.26, blue: 0.22, alpha: 1))
    ctx.fill(CGRect(x: bx, y: by, width: bw, height: bh))
    ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1))
    ctx.fill(CGRect(x: bx + bw * 0.2, y: by + bh * 0.2, width: bw * 0.6, height: bh * 0.22))

    // Distinct patterned blocks in lower left for fine spatial texture
    for row in 0..<3 {
        for col in 0..<4 {
            let rx = fw * (0.06 + Double(col) * 0.045)
            let ry = fh * (0.06 + Double(row) * 0.055)
            let shade = ((row + col + options.seed) % 2 == 0) ? 0.88 : 0.20
            ctx.setFillColor(CGColor(srgbRed: shade, green: 0.5, blue: 1.0 - shade * 0.5, alpha: 1))
            ctx.fill(CGRect(x: rx, y: ry, width: fw * 0.036, height: fh * 0.044))
        }
    }

    ctx.restoreGState()

    // Optional brightness or color tint edit applied uniformly over pixels.
    if options.brightnessOffset != 0 || options.redTint != 0 {
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let bOff = Int(options.brightnessOffset.rounded())
        let rOff = Int(options.redTint.rounded())
        for y in 0..<h {
            let rowPtr = ptr + y * stride
            for x in 0..<w {
                let p = x * 4 // BGRA
                rowPtr[p]     = UInt8(clamping: Int(rowPtr[p]) + bOff)
                rowPtr[p + 1] = UInt8(clamping: Int(rowPtr[p + 1]) + bOff)
                rowPtr[p + 2] = UInt8(clamping: Int(rowPtr[p + 2]) + bOff + rOff)
            }
        }
    }

    // Optional small localized watermark / logo bug in bottom-right corner (~4% of frame area).
    if options.addWatermark {
        let wmW = max(24, Int(fw * 0.16))
        let wmH = max(18, Int(fh * 0.12))
        let wmRect = CGRect(x: fw - Double(wmW) - 12, y: 12, width: Double(wmW), height: Double(wmH))
        ctx.setFillColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.95))
        ctx.fill(wmRect)
        ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.08, blue: 0.92, alpha: 1.0))
        ctx.fill(wmRect.insetBy(dx: 5, dy: 4))
    }
}

func writeTestVideo(to url: URL, options: SceneOptions) async throws {
    try? FileManager.default.removeItem(at: url)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

    let writer = try AVAssetWriter(outputURL: url, fileType: options.fileType)
    let videoSettings: [String: Any] = [
        AVVideoCodecKey: options.codec,
        AVVideoWidthKey: options.width,
        AVVideoHeightKey: options.height,
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: options.bitrate,
            AVVideoMaxKeyFrameIntervalKey: options.fps,
        ],
    ]
    let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    videoInput.expectsMediaDataInRealTime = false
    videoInput.transform = options.transform

    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: videoInput,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: options.width,
            kCVPixelBufferHeightKey as String: options.height,
        ]
    )
    writer.add(videoInput)

    var audioInput: AVAssetWriterInput?
    if options.audioPattern != .none {
        let aSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 44_100,
            AVEncoderBitRateKey: options.audioBitrate,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        audioInput = input
    }

    guard writer.startWriting() else {
        throw writer.error ?? CocoaError(.fileWriteUnknown)
    }
    writer.startSession(atSourceTime: .zero)

    let totalFrames = max(1, Int((options.durationSeconds * Double(options.fps)).rounded()))
    // Interleave video and audio writing concurrently so AVAssetWriter never stalls waiting on the other track.
    try await withThrowingTaskGroup(of: Void.self) { group in
        nonisolated(unsafe) let vInput = videoInput
        nonisolated(unsafe) let vAdaptor = adaptor
        let opts = options
        group.addTask {
            for frame in 0..<totalFrames {
                while !vInput.isReadyForMoreMediaData {
                    try await Task.sleep(for: .milliseconds(2))
                }
                var made: CVPixelBuffer?
                guard let pool = vAdaptor.pixelBufferPool,
                      CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess,
                      let buffer = made else {
                    throw CocoaError(.fileWriteUnknown)
                }
                renderSceneFrame(into: buffer, frameIndex: frame, totalFrames: totalFrames, options: opts)
                let pts = CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(opts.fps))
                vAdaptor.append(buffer, withPresentationTime: pts)
            }
            vInput.markAsFinished()
        }
        if let aInput = audioInput {
            nonisolated(unsafe) let safeAudioInput = aInput
            let dur = options.durationSeconds
            let pat = options.audioPattern
            group.addTask {
                try await appendAudio(to: safeAudioInput, duration: dur, pattern: pat)
                safeAudioInput.markAsFinished()
            }
        }
        try await group.waitForAll()
    }

    await writer.finishWriting()
    if writer.status != .completed {
        throw writer.error ?? CocoaError(.fileWriteUnknown)
    }
}

func appendAudio(to input: AVAssetWriterInput, duration: Double, pattern: AudioPattern) async throws {
    let sampleRate = 44_100
    let totalSamples = Int((duration * Double(sampleRate)).rounded())
    let chunkSize = 1024

    var asbd = AudioStreamBasicDescription(
        mSampleRate: Double(sampleRate),
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 4,
        mFramesPerPacket: 1,
        mBytesPerFrame: 4,
        mChannelsPerFrame: 1,
        mBitsPerChannel: 32,
        mReserved: 0
    )
    var formatDesc: CMAudioFormatDescription?
    guard CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault, asbd: &asbd,
        layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
        extensions: nil, formatDescriptionOut: &formatDesc
    ) == noErr, let formatDesc else {
        throw CocoaError(.fileWriteUnknown)
    }

    var offset = 0
    while offset < totalSamples {
        while !input.isReadyForMoreMediaData {
            try await Task.sleep(for: .milliseconds(2))
        }
        let count = min(chunkSize, totalSamples - offset)
        var samples = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(offset + i) / Double(sampleRate)
            let env: Double
            switch pattern {
            case .none:
                env = 0
            case .rhythmA:
                // Strong pulsed speech/beat envelope: active during 0.1-0.6s, 1.2-1.8s, 2.3-2.8s
                let active = (t >= 0.1 && t <= 0.6) || (t >= 1.2 && t <= 1.8) || (t >= 2.3 && t <= 2.8)
                env = active ? (0.45 * (0.6 + 0.4 * sin(t * 14.0))) : 0.02
            case .rhythmB:
                // Distinct complementary envelope: active during 0.65-1.15s, 1.85-2.25s
                let active = (t >= 0.65 && t <= 1.15) || (t >= 1.85 && t <= 2.25)
                env = active ? (0.45 * (0.6 + 0.4 * cos(t * 11.0))) : 0.02
            }
            samples[i] = Float(env * sin(2.0 * Double.pi * 440.0 * t))
        }

        let byteCount = count * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: byteCount, flags: 0, blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else {
            throw CocoaError(.fileWriteUnknown)
        }
        samples.withUnsafeBytes { raw in
            _ = CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!, blockBuffer: blockBuffer,
                offsetIntoDestination: 0, dataLength: byteCount
            )
        }

        var sampleBuffer: CMSampleBuffer?
        let pts = CMTime(value: CMTimeValue(offset), timescale: CMTimeScale(sampleRate))
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer,
            formatDescription: formatDesc, sampleCount: count,
            presentationTimeStamp: pts, packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else {
            throw CocoaError(.fileWriteUnknown)
        }
        input.append(sampleBuffer)
        offset += count
    }
}

// MARK: - Main Test Suite

let rawTempRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("flickli-dedup-tests-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: rawTempRoot, withIntermediateDirectories: true)
let tempRoot = MediaFiles.canonical(rawTempRoot, directory: true) ?? rawTempRoot
defer { try? FileManager.default.removeItem(at: tempRoot) }

print("Generating synthetic video fixtures in \(tempRoot.path)...")

// 1. Quality Ranking & Helper Unit Tests
do {
    expect(VideoDeduplicator.looksLikeCopyFilename(URL(fileURLWithPath: "/a/beach copy.mp4")), "copy suffix")
    expect(VideoDeduplicator.looksLikeCopyFilename(URL(fileURLWithPath: "/a/beach copy 2.mp4")), "copy 2 suffix")
    expect(VideoDeduplicator.looksLikeCopyFilename(URL(fileURLWithPath: "/a/beach (1).mov")), "(1) suffix")
    expect(VideoDeduplicator.looksLikeCopyFilename(URL(fileURLWithPath: "/a/beach_copy.m4v")), "_copy suffix")
    expect(!VideoDeduplicator.looksLikeCopyFilename(URL(fileURLWithPath: "/a/beach 2025.mp4")), "year is not copy")
    expect(!VideoDeduplicator.looksLikeCopyFilename(URL(fileURLWithPath: "/a/copycat.mp4")), "word starting with copy")

    func makeInfo(
        path: String, size: UInt64 = 10_000_000, w: Int = 1920, h: Int = 1080, fps: Double = 30,
        bitrate: Double = 8_000_000, codec: String = "avc1", tier: CodecTier = .standard,
        hdr: Bool = false, audio: Bool = true, rating: Rating = .unrated
    ) -> VideoQualityInfo {
        VideoQualityInfo(
            url: URL(fileURLWithPath: path), fileSize: size, modifiedAt: Date(timeIntervalSince1970: 1_700_000_000),
            duration: 10, width: w, height: h, frameRate: fps, videoBitrate: bitrate,
            codecFourCC: codec, codecName: codec, codecTier: tier, isHDR: hdr,
            hasAudio: audio, audioBitrate: audio ? 128_000 : 0, audioChannels: audio ? 2 : 0,
            audioSampleRate: audio ? 48_000 : 0, container: "MP4", rating: rating
        )
    }

    let uhd = makeInfo(path: "/v/4k.mp4", w: 3840, h: 2160, bitrate: 20_000_000)
    let fhd = makeInfo(path: "/v/1080p.mp4", w: 1920, h: 1080, bitrate: 10_000_000)
    expect(VideoDeduplicator.prefersKeeping(uhd, over: fhd), "4K beats 1080p")

    let starvedUpscale = makeInfo(path: "/v/upscale.mp4", w: 3840, h: 2160, bitrate: 2_000_000)
    expect(VideoDeduplicator.prefersKeeping(fhd, over: starvedUpscale), "1080p high-bitrate beats starved 4K upscale")

    let hevc = makeInfo(path: "/v/hevc.mp4", bitrate: 8_000_000, codec: "hvc1", tier: .modernHighEfficiency)
    let h264 = makeInfo(path: "/v/h264.mp4", bitrate: 8_000_000, codec: "avc1", tier: .standard)
    expect(VideoDeduplicator.prefersKeeping(hevc, over: h264), "HEVC beats H.264 at same bitrate")

    let prores = makeInfo(path: "/v/prores.mov", bitrate: 80_000_000, codec: "apch", tier: .losslessOrMezzanine)
    expect(VideoDeduplicator.prefersKeeping(prores, over: hevc), "ProRes beats lossy delivery codec")

    let hdr = makeInfo(path: "/v/hdr.mov", hdr: true)
    let sdr = makeInfo(path: "/v/sdr.mov", hdr: false)
    expect(VideoDeduplicator.prefersKeeping(hdr, over: sdr), "HDR beats SDR")

    let fps60 = makeInfo(path: "/v/60.mp4", fps: 60)
    let fps30 = makeInfo(path: "/v/30.mp4", fps: 30)
    expect(VideoDeduplicator.prefersKeeping(fps60, over: fps30), "60fps beats 30fps")

    let rated = makeInfo(path: "/v/sub/clip copy.mp4", rating: .five)
    let unrated = makeInfo(path: "/v/clip.mp4", rating: .unrated)
    expect(VideoDeduplicator.prefersKeeping(rated, over: unrated), "Higher Flickli rating beats unrated exact copy")
}

// 2. Exact Duplicates + Rating Preference
do {
    let dir = tempRoot.appendingPathComponent("exact", isDirectory: true)
    let orig = dir.appendingPathComponent("sunset.mp4")
    let copy1 = dir.appendingPathComponent("sunset copy.mp4")
    let copy2 = dir.appendingPathComponent("nested/sunset.mp4")
    try await writeTestVideo(to: orig, options: SceneOptions(seed: 10))
    try FileManager.default.copyItem(at: orig, to: copy1)
    try FileManager.default.createDirectory(at: copy2.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: orig, to: copy2)

    let exactReport = try await VideoDeduplicator.findDuplicates(in: dir, recursive: true, mode: .exact)
    expect(exactReport.groups.count == 1, "Exact mode finds 1 group (got \(exactReport.groups.count))")
    expect(exactReport.groups.first?.files.count == 3, "Exact group has 3 copies")
    expect(exactReport.groups.first?.keeper.info.url.lastPathComponent == "sunset.mp4"
           && exactReport.groups.first?.keeper.info.url.deletingLastPathComponent().lastPathComponent == "exact",
           "Original shallow file kept over copy and nested file")

    // Now rate the nested copy 5 stars -> keeper should switch to the rated copy!
    try MediaFiles.setRating(.five, for: copy2)
    let ratedReport = try await VideoDeduplicator.findDuplicates(in: dir, recursive: true, mode: .strict)
    expect(ratedReport.groups.count == 1, "Strict mode finds 1 exact group")
    let actualKeeper = ratedReport.groups.first?.keeper.info
    expect(actualKeeper?.url.path == copy2.path,
           "Rated exact copy is preferred as keeper (got \(actualKeeper?.url.path ?? "nil") rating=\(actualKeeper?.rating.rawValue ?? 0), expected \(copy2.path))")
}

// 3. True Positives: Near-Identical Re-encodes, Codecs, Downscales, Containers, Audio
do {
    let dir = tempRoot.appendingPathComponent("true-positives", isDirectory: true)

    // Base high-quality 960x540 H.264 clip
    let hq = dir.appendingPathComponent("clip_960p_hq.mp4")
    try await writeTestVideo(to: hq, options: SceneOptions(width: 960, height: 540, codec: .h264, bitrate: 4_000_000, seed: 21))

    // Lower bitrate same resolution re-encode
    let lq = dir.appendingPathComponent("clip_960p_lq.mp4")
    try await writeTestVideo(to: lq, options: SceneOptions(width: 960, height: 540, codec: .h264, bitrate: 450_000, seed: 21))

    // Downscaled 480x270 re-encode
    let small = dir.appendingPathComponent("clip_270p.mp4")
    try await writeTestVideo(to: small, options: SceneOptions(width: 480, height: 270, codec: .h264, bitrate: 600_000, seed: 21))

    // Re-containerized MOV + HEVC transcode
    let hevcMov = dir.appendingPathComponent("clip_hevc.mov")
    try await writeTestVideo(to: hevcMov, options: SceneOptions(width: 960, height: 540, codec: .hevc, fileType: .mov, bitrate: 2_500_000, seed: 21))

    // Plus an exact copy of small
    let smallCopy = dir.appendingPathComponent("clip_270p (1).mp4")
    try FileManager.default.copyItem(at: small, to: smallCopy)

    let report = try await VideoDeduplicator.findDuplicates(in: dir, recursive: true, mode: .strict)
    expect(report.groups.count == 1, "All 5 encodings/copies collapse into 1 unified group (got \(report.groups.count))")
    expect(report.groups.first?.files.count == 5, "Unified group contains all 5 files (got \(report.groups.first?.files.count ?? 0))")
    let keeperName = report.groups.first?.keeper.info.url.lastPathComponent ?? ""
    expect(keeperName == "clip_hevc.mov" || keeperName == "clip_960p_hq.mp4",
           "Keeper is one of the 960p high-quality copies, not 270p/lq (got \(keeperName))")
    expect(keeperName != "clip_270p.mp4" && keeperName != "clip_960p_lq.mp4",
           "Low-res and low-bitrate versions are marked as duplicates")

    // Exact-only mode should ONLY group the two byte-identical 270p files!
    let exactOnly = try await VideoDeduplicator.findDuplicates(in: dir, recursive: true, mode: .exact)
    expect(exactOnly.groups.count == 1 && exactOnly.groups[0].files.count == 2,
           "Exact mode only groups the 2 identical 270p copies")
}

// 4. True Positive: Re-encoded video with matching audio at different audio bitrates
do {
    let dir = tempRoot.appendingPathComponent("audio-match", isDirectory: true)
    let high = dir.appendingPathComponent("narrated_hq.mp4")
    let low = dir.appendingPathComponent("narrated_lq.mp4")
    try await writeTestVideo(to: high, options: SceneOptions(bitrate: 2_500_000, seed: 31, audioPattern: .rhythmA, audioBitrate: 192_000))
    try await writeTestVideo(to: low, options: SceneOptions(bitrate: 600_000, seed: 31, audioPattern: .rhythmA, audioBitrate: 64_000))

    let report = try await VideoDeduplicator.findDuplicates(in: dir, recursive: true, mode: .strict)
    expect(report.groups.count == 1, "Matching video + matching re-encoded audio groups together (got \(report.groups.count))")
    expect(report.groups.first?.keeper.info.url.lastPathComponent == "narrated_hq.mp4",
           "Higher-quality narrated copy kept")
}

// 5. True Positive: Portrait video with preferredTransform vs upright portrait
do {
    let dir = tempRoot.appendingPathComponent("portrait", isDirectory: true)
    let uprightA = dir.appendingPathComponent("portrait_hq.mov")
    let uprightB = dir.appendingPathComponent("portrait_lq.mp4")
    try await writeTestVideo(to: uprightA, options: SceneOptions(width: 360, height: 640, fileType: .mov, bitrate: 3_000_000, seed: 41))
    try await writeTestVideo(to: uprightB, options: SceneOptions(width: 360, height: 640, fileType: .mp4, bitrate: 500_000, seed: 41))

    let report = try await VideoDeduplicator.findDuplicates(in: dir, recursive: true, mode: .strict)
    expect(report.groups.count == 1, "Portrait MOV + MP4 match cleanly (got \(report.groups.count))")
    expect(report.groups.first?.keeper.info.width == 360 && report.groups.first?.keeper.info.height == 640,
           "Portrait dimensions parsed accurately")
}

// 6. Adversarial Zero-False-Positive Tests (EVERY SINGLE PAIR MUST RETURN 0 GROUPS!)
do {
    let dir = tempRoot.appendingPathComponent("adversarial", isDirectory: true)
    let base = dir.appendingPathComponent("base.mp4")
    try await writeTestVideo(to: base, options: SceneOptions(seed: 55))

    let cases: [(String, SceneOptions)] = [
        ("trimmed_shorter", SceneOptions(durationSeconds: 2.5, seed: 55)),
        ("different_ending", SceneOptions(seed: 55, alterEnding: true)),
        ("watermarked", SceneOptions(seed: 55, addWatermark: true)),
        ("shifted_take", SceneOptions(seed: 55, shiftX: 18)),
        ("subtle_shift_8px", SceneOptions(seed: 55, shiftX: 8)),
        ("cropped_zoom", SceneOptions(seed: 55, cropFraction: 0.06)),
        ("flipped_horizontal", SceneOptions(seed: 55, flipHorizontal: true)),
        ("brightness_graded", SceneOptions(seed: 55, brightnessOffset: 18)),
        ("subtle_brightness_10", SceneOptions(seed: 55, brightnessOffset: 10)),
        ("color_tinted", SceneOptions(seed: 55, redTint: 24)),
        ("different_scene", SceneOptions(seed: 99)),
        ("rotated_90", SceneOptions(seed: 55, transform: CGAffineTransform(rotationAngle: .pi / 2))),
    ]

    for (name, opts) in cases {
        let testFile = dir.appendingPathComponent("\(name).mp4")
        try await writeTestVideo(to: testFile, options: opts)
        let report = try await VideoDeduplicator.findDuplicates(files: [base, testFile], mode: .strict)
        expect(report.groups.isEmpty, "ZERO FALSE POSITIVES: \(name) must NOT match base (got \(report.groups.count) groups)")
    }
}

// 7. Adversarial Audio False-Positive Tests (different audio dub & muted-vs-audible)
do {
    let dir = tempRoot.appendingPathComponent("adversarial-audio", isDirectory: true)
    let withA = dir.appendingPathComponent("audio_a.mp4")
    let withB = dir.appendingPathComponent("audio_b.mp4")
    let muted = dir.appendingPathComponent("muted.mp4")
    try await writeTestVideo(to: withA, options: SceneOptions(seed: 77, audioPattern: .rhythmA))
    try await writeTestVideo(to: withB, options: SceneOptions(seed: 77, audioPattern: .rhythmB))
    try await writeTestVideo(to: muted, options: SceneOptions(seed: 77, audioPattern: .none))

    let dubReport = try await VideoDeduplicator.findDuplicates(files: [withA, withB], mode: .strict)
    expect(dubReport.groups.isEmpty, "ZERO FALSE POSITIVES: different audio track must NOT match")

    let muteReport = try await VideoDeduplicator.findDuplicates(files: [withA, muted], mode: .strict)
    expect(muteReport.groups.isEmpty, "ZERO FALSE POSITIVES: audible video vs muted copy must NOT match")
}

// 8. Amplified Diff Image Helper Test
do {
    let dir = tempRoot.appendingPathComponent("diff", isDirectory: true)
    let clipA = dir.appendingPathComponent("a.mp4")
    let clipB = dir.appendingPathComponent("b.mp4")
    try await writeTestVideo(to: clipA, options: SceneOptions(seed: 88))
    try await writeTestVideo(to: clipB, options: SceneOptions(seed: 88, addWatermark: true))

    let frameA = await VideoDeduplicator.previewFrame(for: clipA, fraction: 0.5, maxEdge: 320)
    let frameB = await VideoDeduplicator.previewFrame(for: clipB, fraction: 0.5, maxEdge: 320)
    expect(frameA != nil && frameB != nil, "Preview frames decoded")
    if let frameA, let frameB {
        let sameDiff = VideoDeduplicator.amplifiedDiffImage(keeper: frameA, candidate: frameA, gain: 4, maxEdge: 320)
        let diffAB = VideoDeduplicator.amplifiedDiffImage(keeper: frameA, candidate: frameB, gain: 4, maxEdge: 320)
        expect(sameDiff != nil && diffAB != nil, "Amplified diff images generated")
    }
}

print("Video deduplication tests: \(passedCount) passed, \(failedCount) failed.")
if failedCount > 0 {
    exit(1)
}
