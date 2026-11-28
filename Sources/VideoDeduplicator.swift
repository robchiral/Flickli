import AVFoundation
import CoreGraphics
import CoreMedia
import CryptoKit
import Foundation
import Synchronization

// MARK: - Public Types

enum DedupMode: String, Sendable, CaseIterable {
    case strict
    case exact

    var title: String {
        switch self {
        case .strict: "Identical & near-identical (strict)"
        case .exact: "Identical files only"
        }
    }

    var detail: String {
        switch self {
        case .strict:
            "Finds byte-identical copies and re-encoded or resized duplicates, keeping the highest-quality video."
        case .exact:
            "Fast byte-for-byte comparison with no video frame decoding."
        }
    }
}

enum CodecTier: Int, Sendable, Comparable {
    case legacy = 0
    case standard = 1
    case modernHighEfficiency = 2
    case losslessOrMezzanine = 3

    static func < (lhs: CodecTier, rhs: CodecTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct VideoPairMetrics: Equatable, Sendable {
    let frameCount: Int
    let durationDiffSeconds: Double
    let timeOffsetSeconds: Double
    let meanLumaMAE: Double
    let maxLumaMAE: Double
    let maxResidual995: Double
    let minSSIM: Double
    let minPatchSSIM: Double
    let maxChromaMAE: Double
    let audioCorrelation: Double?

    var summaryText: String {
        let ssimText = String(format: "%.3f", minSSIM)
        let diffText = String(format: "%.1f", meanLumaMAE)
        var parts = ["\(frameCount) frames verified", "SSIM \(ssimText)", "mean diff \(diffText)/255"]
        if durationDiffSeconds >= 0.05 {
            parts.append(String(format: "Δt %.2fs", durationDiffSeconds))
        }
        return parts.joined(separator: " · ")
    }
}

enum DedupMatchKind: Equatable, Sendable {
    case exact
    case nearIdentical(VideoPairMetrics)

    var isExact: Bool {
        if case .exact = self { return true }
        return false
    }
}

struct VideoQualityInfo: Equatable, Sendable {
    let url: URL
    let fileSize: UInt64
    let modifiedAt: Date?
    let duration: Double
    let width: Int
    let height: Int
    let frameRate: Double
    let videoBitrate: Double
    let codecFourCC: String
    let codecName: String
    let codecTier: CodecTier
    let isHDR: Bool
    let hasAudio: Bool
    let audioBitrate: Double
    let audioChannels: Int
    let audioSampleRate: Double
    let container: String
    let rating: Rating

    var pixelCount: UInt64 {
        UInt64(max(0, width)) * UInt64(max(0, height))
    }

    /// Estimated video bitrate weighted by codec compression efficiency for delivery codecs.
    var effectiveVideoBitrate: Double {
        let base = videoBitrate > 0
            ? videoBitrate
            : max(0, duration > 0.05 ? (Double(fileSize) * 8.0 / duration) - audioBitrate : 0)
        return base * codecEfficiencyFactor
    }

    var codecEfficiencyFactor: Double {
        switch codecFourCC {
        case "av01": 1.90
        case "hvc1", "hev1": 1.65
        case "vp09": 1.50
        case "avc1", "avc3": 1.00
        case "mp4v", "mjpg", "dmb1": 0.75
        default: codecTier == .losslessOrMezzanine ? 3.0 : 1.0
        }
    }

    var resolutionText: String {
        guard width > 0, height > 0 else { return "—" }
        return "\(width)×\(height)"
    }

    var durationText: String {
        guard duration > 0 else { return "—" }
        let total = Int(duration.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    var bitrateText: String {
        let bps = videoBitrate > 0
            ? videoBitrate
            : (duration > 0.05 ? Double(fileSize) * 8.0 / duration : 0)
        guard bps > 0 else { return "" }
        if bps >= 1_000_000 {
            return String(format: "%.1f Mbps", bps / 1_000_000)
        }
        return String(format: "%.0f kbps", bps / 1_000)
    }

    var formatSummary: String {
        var parts: [String] = []
        if !codecName.isEmpty {
            parts.append(isHDR ? "\(codecName) HDR" : codecName)
        } else if !container.isEmpty {
            parts.append(container)
        }
        let br = bitrateText
        if !br.isEmpty { parts.append(br) }
        if frameRate >= 1 {
            let rounded = frameRate.rounded()
            if abs(frameRate - rounded) < 0.08 {
                parts.append("\(Int(rounded)) fps")
            } else {
                parts.append(String(format: "%.2f fps", frameRate))
            }
        }
        if !hasAudio, duration > 0 {
            parts.append("No audio")
        }
        return parts.isEmpty ? container : parts.joined(separator: " · ")
    }

    var ratingText: String {
        rating == .unrated ? "" : String(repeating: "★", count: Int(rating.rawValue))
    }
}

struct DedupFileEntry: Equatable, Sendable {
    let info: VideoQualityInfo
    let isKeeper: Bool
    let matchKind: DedupMatchKind
    let reason: String
}

struct DedupGroup: Equatable, Sendable {
    let id: Int
    let files: [DedupFileEntry]

    var keeper: DedupFileEntry { files[0] }
    var duplicates: ArraySlice<DedupFileEntry> { files.dropFirst() }
    var hasNearIdentical: Bool { files.dropFirst().contains { !$0.matchKind.isExact } }
    var isExactOnly: Bool { !hasNearIdentical }
    var recoverableBytes: UInt64 {
        files.dropFirst().reduce(0) { $0 &+ $1.info.fileSize }
    }
}

struct DedupReport: Sendable {
    let groups: [DedupGroup]
    let scannedFiles: Int
    let unreadableFiles: Int
    let elapsedSeconds: Double

    var totalDuplicateFiles: Int {
        groups.reduce(0) { $0 + max(0, $1.files.count - 1) }
    }

    var totalRecoverableBytes: UInt64 {
        groups.reduce(0) { $0 &+ $1.recoverableBytes }
    }
}

struct DedupProgress: Sendable {
    enum Phase: String, Sendable {
        case collecting
        case hashing
        case inspecting
        case fingerprinting
        case verifying
        case grouping
    }

    let phase: Phase
    let completed: Int
    let total: Int
    let detail: String
}

// MARK: - Core Engine

/// Zero-false-positive video deduplication engine.
///
/// Pipeline:
/// 1. Exact byte grouping (size -> sampled head/mid/tail hash -> full streaming SHA-256).
/// 2. Track metadata inspection (precise duration, oriented resolution, codec, bitrate, fps, audio, rating)
///    with hard duration and aspect-ratio compatibility guards.
/// 3. Coarse multi-frame perceptual fingerprinting (64-bit 2D-DCT pHash + 16x16 sRGB) computed only for
///    videos that have at least one duration- and aspect-compatible peer.
/// 4. Strict multi-frame multi-scale pixel verification (global & low-pass MAE/RMSE/chroma/bias/luma-std,
///    8x8 spatial grid patch checks & SSIM, symmetric 3x3 morphological interval residual, optional constant
///    muxing-offset alignment, and audio RMS envelope verification) + keeper-anchored grouping.
enum VideoDeduplicator {
    // MARK: Public Entry Points

    static func findDuplicates(
        in folder: URL,
        recursive: Bool,
        mode: DedupMode = .strict,
        onProgress: (@Sendable (DedupProgress) -> Void)? = nil
    ) async throws -> DedupReport {
        onProgress?(DedupProgress(phase: .collecting, completed: 0, total: 0, detail: "Collecting videos…"))
        let canonicalFolder = MediaFiles.canonical(folder, directory: true) ?? folder
        var collected: [URL] = []
        let stream = MediaFiles.scan(canonicalFolder, recursive: recursive)
        for await batch in stream {
            try Task.checkCancellation()
            collected.append(contentsOf: batch.files)
            onProgress?(DedupProgress(
                phase: .collecting, completed: collected.count, total: 0,
                detail: "Found \(collected.count) video\(collected.count == 1 ? "" : "s")…"
            ))
        }
        return try await findDuplicates(files: collected, mode: mode, onProgress: onProgress)
    }

    static func findDuplicates(
        files rawFiles: [URL],
        mode: DedupMode = .strict,
        onProgress: (@Sendable (DedupProgress) -> Void)? = nil
    ) async throws -> DedupReport {
        let startTime = CFAbsoluteTimeGetCurrent()

        // Deduplicate canonical paths and read basic file attributes.
        var seenPaths = Set<String>()
        var items: [FileRecord] = []
        var unreadable = 0
        for url in rawFiles {
            try Task.checkCancellation()
            let canonical = MediaFiles.canonical(url) ?? url.standardizedFileURL
            guard seenPaths.insert(canonical.path).inserted else { continue }
            guard let values = try? canonical.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize, size > 0 else {
                unreadable += 1
                continue
            }
            items.append(FileRecord(
                id: items.count,
                url: canonical,
                fileSize: UInt64(size),
                modifiedAt: values.contentModificationDate
            ))
        }

        if items.count < 2 {
            return DedupReport(
                groups: [],
                scannedFiles: items.count,
                unreadableFiles: unreadable,
                elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
            )
        }

        // Stage 1: Exact byte clusters.
        let exactClusters = try await buildExactClusters(items: items, onProgress: onProgress)

        if mode == .exact {
            let duplicateClusters = exactClusters.filter { $0.count >= 2 }
            let uniqueURLs = duplicateClusters.flatMap { $0.map { items[$0] } }
            let infos = try await inspectMetadata(records: uniqueURLs, onProgress: onProgress)
            let groups = buildExactOnlyGroups(clusters: duplicateClusters, infos: infos)
            return DedupReport(
                groups: groups,
                scannedFiles: items.count,
                unreadableFiles: unreadable,
                elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
            )
        }

        // Strict near-identical + exact pipeline:
        // Pick one representative per exact cluster to inspect and compare.
        let representatives: [FileRecord] = exactClusters.map { items[$0[0]] }
        let clusterByRep: [Int: [Int]] = Dictionary(uniqueKeysWithValues: exactClusters.map { ($0[0], $0) })

        // Stage 2: Inspect track metadata for all representatives.
        let repInfos = try await inspectMetadata(records: representatives, onProgress: onProgress)

        var validReps: [VideoQualityInfo] = []
        var repIDByPath: [String: Int] = [:]
        for record in representatives {
            repIDByPath[record.url.path] = record.id
            if let info = repInfos[record.id], info.duration > 0.05, info.width > 0, info.height > 0 {
                validReps.append(info)
            } else {
                unreadable += 1
            }
        }

        // Identify representatives that have at least one duration- & aspect-compatible peer.
        let compatiblePairs = findMetadataCompatiblePairs(validReps)
        var needsFingerprint = Set<Int>()
        for (i, j) in compatiblePairs {
            needsFingerprint.insert(i)
            needsFingerprint.insert(j)
        }

        // Stage 3: Coarse multi-frame perceptual fingerprinting for peers only.
        let sortedPeerIndices = needsFingerprint.sorted()
        let fingerprints = try await computeCoarseFingerprints(
            videos: validReps,
            indices: sortedPeerIndices,
            onProgress: onProgress
        )

        // Filter compatible pairs via coarse perceptual distance.
        var candidatePairs: [(Int, Int)] = []
        for (i, j) in compatiblePairs {
            guard let fpA = fingerprints[i], let fpB = fingerprints[j] else { continue }
            if coarseMatch(fpA, fpB) {
                candidatePairs.append((i, j))
            }
        }

        // Stage 4: Strict multi-frame multi-scale pixel + audio verification.
        let verifiedEdges = try await verifyCandidatePairs(
            videos: validReps,
            pairs: candidatePairs,
            onProgress: onProgress
        )

        // Stage 5: Read ratings for non-representative exact copies and build keeper-anchored groups.
        onProgress?(DedupProgress(phase: .grouping, completed: 0, total: 1, detail: "Ranking video quality…"))

        var allInfos = repInfos
        for cluster in exactClusters where cluster.count >= 2 {
            try Task.checkCancellation()
            let repID = cluster[0]
            guard let base = allInfos[repID] else { continue }
            for memberID in cluster.dropFirst() {
                let rec = items[memberID]
                let rating = (try? MediaFiles.rating(for: rec.url)) ?? .unrated
                allInfos[memberID] = VideoQualityInfo(
                    url: rec.url,
                    fileSize: rec.fileSize,
                    modifiedAt: rec.modifiedAt,
                    duration: base.duration,
                    width: base.width,
                    height: base.height,
                    frameRate: base.frameRate,
                    videoBitrate: base.videoBitrate,
                    codecFourCC: base.codecFourCC,
                    codecName: base.codecName,
                    codecTier: base.codecTier,
                    isHDR: base.isHDR,
                    hasAudio: base.hasAudio,
                    audioBitrate: base.audioBitrate,
                    audioChannels: base.audioChannels,
                    audioSampleRate: base.audioSampleRate,
                    container: base.container,
                    rating: rating
                )
            }
        }

        let groups = buildAnchoredGroups(
            validReps: validReps,
            repIDByPath: repIDByPath,
            verifiedEdges: verifiedEdges,
            exactClusters: exactClusters,
            clusterByRep: clusterByRep,
            allInfos: allInfos
        )

        onProgress?(DedupProgress(phase: .grouping, completed: 1, total: 1, detail: "Done"))
        return DedupReport(
            groups: groups,
            scannedFiles: items.count,
            unreadableFiles: unreadable,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - startTime
        )
    }

    // MARK: Preview & Diff Utilities for Review UI

    /// Decodes a single upright preview frame at normalized fraction `fraction` (0...1) of the video's duration.
    static func previewFrame(for url: URL, fraction: Double, maxEdge: Int = 720) async -> CGImage? {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0 else {
            return nil
        }
        let clamped = min(max(fraction, 0.01), 0.99)
        let target = CMTime(seconds: duration.seconds * clamped, preferredTimescale: 600)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxEdge, height: maxEdge)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)
        return try? await generator.image(at: target).image
    }

    /// Generates an amplified |A - B| * gain difference CGImage between two preview frames.
    static func amplifiedDiffImage(keeper: CGImage, candidate: CGImage, gain: Int = 4, maxEdge: Int = 720) -> CGImage? {
        let baseW = min(keeper.width, candidate.width)
        let baseH = min(keeper.height, candidate.height)
        guard baseW > 0, baseH > 0 else { return nil }
        let scale = min(1.0, Double(maxEdge) / Double(max(baseW, baseH)))
        let width = max(1, Int((Double(baseW) * scale).rounded()))
        let height = max(1, Int((Double(baseH) * scale).rounded()))
        guard let bufA = rasterizeSRGB(keeper, width: width, height: height),
              let bufB = rasterizeSRGB(candidate, width: width, height: height) else {
            return nil
        }
        var out = [UInt8](repeating: 255, count: width * height * 4)
        for i in stride(from: 0, to: out.count, by: 4) {
            out[i]     = UInt8(min(255, abs(Int(bufA[i])     - Int(bufB[i]))     * gain))
            out[i + 1] = UInt8(min(255, abs(Int(bufA[i + 1]) - Int(bufB[i + 1])) * gain))
            out[i + 2] = UInt8(min(255, abs(Int(bufA[i + 2]) - Int(bufB[i + 2])) * gain))
            out[i + 3] = 255
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(out) as CFData) else {
            return nil
        }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    // MARK: Quality Comparison & Ranking

    /// Returns true if `lhs` is strictly preferred to be kept over `rhs`.
    static func prefersKeeping(_ lhs: VideoQualityInfo, over rhs: VideoQualityInfo) -> Bool {
        // 1. Resolution (require > 2% pixel area advantage, guarding against severely bitrate-starved upscales).
        let pxL = lhs.pixelCount
        let pxR = rhs.pixelCount
        if pxL > 0, pxR > 0 {
            let maxPx = Double(max(pxL, pxR))
            let minPx = Double(min(pxL, pxR))
            if maxPx / minPx > 1.02 {
                let higher = pxL > pxR ? lhs : rhs
                let lower = pxL > pxR ? rhs : lhs
                let higherEff = higher.effectiveVideoBitrate
                let lowerEff = lower.effectiveVideoBitrate
                // Guard against an obvious low-bitrate upscale: if higher resolution has less than 65%
                // of the lower-resolution video's total effective bitrate, do not let resolution win blindly.
                let starvedUpscale = higherEff > 0 && lowerEff > 0 && higherEff < lowerEff * 0.65
                if !starvedUpscale {
                    return pxL > pxR
                }
            }
        }

        // 2. Lossless / mezzanine codec tier (e.g. ProRes vs delivery H.264/HEVC).
        if lhs.codecTier != rhs.codecTier,
           (lhs.codecTier == .losslessOrMezzanine || rhs.codecTier == .losslessOrMezzanine) {
            return lhs.codecTier > rhs.codecTier
        }

        // 3. Effective video bitrate (> 8% advantage after codec efficiency weighting).
        let effL = lhs.effectiveVideoBitrate
        let effR = rhs.effectiveVideoBitrate
        if effL > 0, effR > 0 {
            let ratio = max(effL, effR) / min(effL, effR)
            if ratio > 1.08 {
                return effL > effR
            }
        }

        // 4. HDR / higher bit depth.
        if lhs.isHDR != rhs.isHDR {
            return lhs.isHDR
        }

        // 5. Higher frame rate (> 10% advantage, e.g. 60 fps vs 30 fps).
        if lhs.frameRate > 1, rhs.frameRate > 1 {
            let ratio = max(lhs.frameRate, rhs.frameRate) / min(lhs.frameRate, rhs.frameRate)
            if ratio > 1.10 {
                return lhs.frameRate > rhs.frameRate
            }
        }

        // 6. Audio presence and quality.
        if lhs.hasAudio != rhs.hasAudio {
            return lhs.hasAudio
        }
        if lhs.hasAudio, rhs.hasAudio {
            if lhs.audioChannels != rhs.audioChannels {
                return lhs.audioChannels > rhs.audioChannels
            }
            if lhs.audioBitrate > 0, rhs.audioBitrate > 0 {
                let ratio = max(lhs.audioBitrate, rhs.audioBitrate) / min(lhs.audioBitrate, rhs.audioBitrate)
                if ratio > 1.15 {
                    return lhs.audioBitrate > rhs.audioBitrate
                }
            }
        }

        // 7. File size (> 2% larger when technical quality is otherwise tied).
        if lhs.fileSize != rhs.fileSize {
            let ratio = Double(max(lhs.fileSize, rhs.fileSize)) / Double(max(1, min(lhs.fileSize, rhs.fileSize)))
            if ratio > 1.02 {
                return lhs.fileSize > rhs.fileSize
            }
        }

        // 8. Flickli star rating (keeps rated copy over unrated duplicate).
        if lhs.rating != rhs.rating {
            return lhs.rating.rawValue > rhs.rating.rawValue
        }

        // 9. Non-copy filename heuristic (`clip.mp4` beats `clip copy.mp4` / `clip (1).mp4`).
        let copyL = looksLikeCopyFilename(lhs.url)
        let copyR = looksLikeCopyFilename(rhs.url)
        if copyL != copyR {
            return !copyL
        }

        // 10. Shallower directory depth.
        let depthL = lhs.url.pathComponents.count
        let depthR = rhs.url.pathComponents.count
        if depthL != depthR {
            return depthL < depthR
        }

        // 11. Earlier modification date.
        if let dateL = lhs.modifiedAt, let dateR = rhs.modifiedAt, abs(dateL.timeIntervalSince(dateR)) > 1 {
            return dateL < dateR
        }

        // 12. Deterministic natural path comparison.
        let order = lhs.url.path.localizedStandardCompare(rhs.url.path)
        return order == .orderedAscending
    }

    static func looksLikeCopyFilename(_ url: URL) -> Bool {
        let stem = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespaces).lowercased()
        if stem.hasSuffix(" copy") || stem.hasSuffix("_copy") || stem.hasSuffix("-copy") || stem.hasSuffix(" - copy") {
            return true
        }
        // Matches " copy 2", " copy 12"
        if stem.range(of: #"(?:^|[\s_-])copy\s*\d+$"#, options: .regularExpression) != nil {
            return true
        }
        // Matches " (1)", " (2)"
        if stem.range(of: #"\s*\(\d+\)$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    static func duplicateReason(duplicate: VideoQualityInfo, keeper: VideoQualityInfo, matchKind: DedupMatchKind) -> String {
        if matchKind.isExact {
            if keeper.rating != duplicate.rating {
                return "Identical copy (keeper has higher rating)"
            }
            if !looksLikeCopyFilename(keeper.url) && looksLikeCopyFilename(duplicate.url) {
                return "Identical copy (duplicate filename)"
            }
            return "Identical copy"
        }
        if keeper.pixelCount > duplicate.pixelCount,
           Double(keeper.pixelCount) / Double(max(1, duplicate.pixelCount)) > 1.02 {
            return "Lower resolution (\(duplicate.resolutionText) vs \(keeper.resolutionText))"
        }
        if keeper.codecTier == .losslessOrMezzanine, duplicate.codecTier != .losslessOrMezzanine {
            return "Lossy copy (\(duplicate.codecName) vs \(keeper.codecName))"
        }
        if keeper.effectiveVideoBitrate > duplicate.effectiveVideoBitrate * 1.08 {
            let dupBR = duplicate.bitrateText.isEmpty ? duplicate.codecName : "\(duplicate.codecName) \(duplicate.bitrateText)"
            let keepBR = keeper.bitrateText.isEmpty ? keeper.codecName : "\(keeper.codecName) \(keeper.bitrateText)"
            return "Lower quality (\(dupBR) vs \(keepBR))"
        }
        if keeper.isHDR && !duplicate.isHDR {
            return "SDR copy (keeper is HDR)"
        }
        if keeper.frameRate > duplicate.frameRate * 1.10 {
            return String(format: "Lower frame rate (%.0f vs %.0f fps)", duplicate.frameRate, keeper.frameRate)
        }
        if keeper.hasAudio && !duplicate.hasAudio {
            return "Missing audio track"
        }
        if keeper.rating != duplicate.rating {
            return "Lower rating than keeper"
        }
        return "Near-identical re-encode"
    }

    static func keeperReason(keeper: VideoQualityInfo, others: [VideoQualityInfo], isExactOnly: Bool) -> String {
        if isExactOnly {
            if let topOther = others.first, keeper.rating.rawValue > topOther.rating.rawValue {
                return "Best copy (highest rating)"
            }
            return "Best copy (original)"
        }
        if let maxOtherPx = others.map(\.pixelCount).max(),
           Double(keeper.pixelCount) > Double(max(1, maxOtherPx)) * 1.02 {
            return "Best quality (highest resolution: \(keeper.resolutionText))"
        }
        if keeper.codecTier == .losslessOrMezzanine, others.contains(where: { $0.codecTier != .losslessOrMezzanine }) {
            return "Best quality (\(keeper.codecName))"
        }
        if let maxOtherEff = others.map(\.effectiveVideoBitrate).max(),
           keeper.effectiveVideoBitrate > maxOtherEff * 1.08 {
            return "Best quality (higher bitrate / codec)"
        }
        if keeper.isHDR, others.contains(where: { !$0.isHDR }) {
            return "Best quality (HDR)"
        }
        if let maxOtherFPS = others.map(\.frameRate).max(), keeper.frameRate > maxOtherFPS * 1.10 {
            return String(format: "Best quality (%.0f fps)", keeper.frameRate)
        }
        return "Best quality"
    }

    // MARK: - Internal Pipeline

    private struct FileRecord: Sendable {
        let id: Int
        let url: URL
        let fileSize: UInt64
        let modifiedAt: Date?
    }

    private struct CoarseFingerprint: Sendable {
        let hashes: [UInt64]
        let thumbnails: [[UInt8]] // 16x16 RGB (768 bytes each)
        let lumaStds: [Double]
    }

    private struct DecodedFrame: Sendable {
        let width: Int
        let height: Int
        let rgba: [UInt8]
    }

    private struct AudioEnvelope: Sendable {
        let hasAudibleSignal: Bool
        let peakRMS: Double
        let meanRMS: Double
        let stdRMS: Double
        let bins: [Double]
    }

    private static var workerLimit: Int {
        max(2, min(ProcessInfo.processInfo.activeProcessorCount, 6))
    }

    // MARK: Stage 1: Exact Hashing

    private static func buildExactClusters(
        items: [FileRecord],
        onProgress: (@Sendable (DedupProgress) -> Void)?
    ) async throws -> [[Int]] {
        var bySize: [UInt64: [Int]] = [:]
        bySize.reserveCapacity(items.count)
        for item in items {
            bySize[item.fileSize, default: []].append(item.id)
        }

        var clusters: [[Int]] = []
        var sizeCandidates: [[Int]] = []
        for ids in bySize.values {
            if ids.count == 1 {
                clusters.append(ids)
            } else {
                sizeCandidates.append(ids)
            }
        }

        let flatCandidates = sizeCandidates.flatMap { $0 }
        // Partial hash (full SHA-256 for files <= 96 KB, otherwise head + middle + tail 32 KB + size).
        let partialResults = try await mapWithProgress(
            flatCandidates,
            phase: .hashing,
            reportEvery: 8,
            onProgress: onProgress,
            detail: { done, total in "Checking matching file sizes (\(done) of \(total))…" }
        ) { id -> (Int, (digest: Data, isFull: Bool)?) in
            let record = items[id]
            return (id, try? partialHash(url: record.url, fileSize: record.fileSize))
        }

        struct PartialKey: Hashable {
            let digest: Data
            let isFull: Bool
        }
        var byPartial: [PartialKey: [Int]] = [:]
        for (id, result) in partialResults {
            if let result {
                byPartial[PartialKey(digest: result.digest, isFull: result.isFull), default: []].append(id)
            } else {
                clusters.append([id])
            }
        }

        var fullHashTargets: [Int] = []
        for (key, ids) in byPartial {
            if ids.count == 1 || key.isFull {
                clusters.append(ids)
            } else {
                fullHashTargets.append(contentsOf: ids)
            }
        }

        if fullHashTargets.isEmpty { return clusters }

        let fullResults = try await mapWithProgress(
            fullHashTargets,
            phase: .hashing,
            reportEvery: 1,
            onProgress: onProgress,
            detail: { done, total in "Verifying exact duplicates (\(done) of \(total))…" }
        ) { id -> (Int, Data?) in
            (id, try? fullSHA256(url: items[id].url))
        }

        var byFull: [Data: [Int]] = [:]
        for (id, hash) in fullResults {
            if let hash {
                byFull[hash, default: []].append(id)
            } else {
                clusters.append([id])
            }
        }
        clusters.append(contentsOf: byFull.values)
        return clusters
    }

    private static func partialHash(url: URL, fileSize: UInt64) throws -> (digest: Data, isFull: Bool) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var leSize = fileSize.littleEndian
        withUnsafeBytes(of: &leSize) { hasher.update(bufferPointer: $0) }

        let chunk = 32 * 1024
        let isFull = fileSize <= UInt64(chunk * 3)
        if isFull {
            if let data = try handle.readToEnd() {
                hasher.update(data: data)
            }
        } else {
            if let head = try handle.read(upToCount: chunk) {
                hasher.update(data: head)
            }
            let midOffset = (fileSize / 2) - UInt64(chunk / 2)
            try handle.seek(toOffset: midOffset)
            if let mid = try handle.read(upToCount: chunk) {
                hasher.update(data: mid)
            }
            try handle.seek(toOffset: fileSize - UInt64(chunk))
            if let tail = try handle.read(upToCount: chunk) {
                hasher.update(data: tail)
            }
        }
        return (Data(hasher.finalize()), isFull)
    }

    private static func fullSHA256(url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunk = 1024 * 1024
        while true {
            try Task.checkCancellation()
            guard let data = try handle.read(upToCount: chunk), !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return Data(hasher.finalize())
    }

    // MARK: Stage 2: Metadata Inspection

    private static func inspectMetadata(
        records: [FileRecord],
        onProgress: (@Sendable (DedupProgress) -> Void)?
    ) async throws -> [Int: VideoQualityInfo] {
        guard !records.isEmpty else { return [:] }
        let results = try await mapWithProgress(
            records,
            phase: .inspecting,
            reportEvery: 4,
            onProgress: onProgress,
            detail: { done, total in "Reading video metadata (\(done) of \(total))…" }
        ) { record -> (Int, VideoQualityInfo) in
            (record.id, await loadVideoQualityInfo(record: record))
        }
        return Dictionary(uniqueKeysWithValues: results)
    }

    private static func loadVideoQualityInfo(record: FileRecord) async -> VideoQualityInfo {
        let rating = (try? MediaFiles.rating(for: record.url)) ?? .unrated
        let container = record.url.pathExtension.uppercased()
        let asset = AVURLAsset(url: record.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])

        var durationSeconds: Double = 0
        var width = 0
        var height = 0
        var fps: Double = 0
        var videoBitrate: Double = 0
        var codecFourCC = ""
        var codecName = ""
        var codecTier: CodecTier = .standard
        var isHDR = false
        var hasAudio = false
        var audioBitrate: Double = 0
        var audioChannels = 0
        var audioSampleRate: Double = 0

        if let dur = try? await asset.load(.duration), dur.seconds.isFinite, dur.seconds > 0 {
            durationSeconds = dur.seconds
        }
        if let tracks = try? await asset.load(.tracks) {
            if let videoTrack = tracks.first(where: { $0.mediaType == .video }) {
                if let natural = try? await videoTrack.load(.naturalSize),
                   let transform = try? await videoTrack.load(.preferredTransform) {
                    let oriented = natural.applying(transform)
                    width = max(0, Int(abs(oriented.width).rounded()))
                    height = max(0, Int(abs(oriented.height).rounded()))
                }
                if let nominal = try? await videoTrack.load(.nominalFrameRate), nominal.isFinite, nominal > 0 {
                    fps = Double(nominal)
                }
                if let rate = try? await videoTrack.load(.estimatedDataRate), rate.isFinite, rate > 0 {
                    videoBitrate = Double(rate)
                }
                if let descriptions = try? await videoTrack.load(.formatDescriptions),
                   let desc = descriptions.first {
                    let subType = CMFormatDescriptionGetMediaSubType(desc)
                    codecFourCC = fourCCString(subType)
                    (codecName, codecTier) = classifyCodec(codecFourCC)
                    isHDR = detectHDR(desc)
                }
            }
            if let audioTrack = tracks.first(where: { $0.mediaType == .audio }) {
                hasAudio = true
                if let rate = try? await audioTrack.load(.estimatedDataRate), rate.isFinite, rate > 0 {
                    audioBitrate = Double(rate)
                }
                if let descriptions = try? await audioTrack.load(.formatDescriptions),
                   let desc = descriptions.first,
                   let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                    audioChannels = Int(asbd.mChannelsPerFrame)
                    audioSampleRate = asbd.mSampleRate
                }
            }
        }

        return VideoQualityInfo(
            url: record.url,
            fileSize: record.fileSize,
            modifiedAt: record.modifiedAt,
            duration: durationSeconds,
            width: width,
            height: height,
            frameRate: fps,
            videoBitrate: videoBitrate,
            codecFourCC: codecFourCC,
            codecName: codecName,
            codecTier: codecTier,
            isHDR: isHDR,
            hasAudio: hasAudio,
            audioBitrate: audioBitrate,
            audioChannels: audioChannels,
            audioSampleRate: audioSampleRate,
            container: container,
            rating: rating
        )
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
    }

    private static func classifyCodec(_ fourCC: String) -> (String, CodecTier) {
        switch fourCC {
        case "hvc1", "hev1": ("HEVC", .modernHighEfficiency)
        case "av01": ("AV1", .modernHighEfficiency)
        case "vp09": ("VP9", .modernHighEfficiency)
        case "avc1", "avc3": ("H.264", .standard)
        case "ap4x": ("ProRes 4444 XQ", .losslessOrMezzanine)
        case "ap4h": ("ProRes 4444", .losslessOrMezzanine)
        case "apch": ("ProRes 422 HQ", .losslessOrMezzanine)
        case "apcn": ("ProRes 422", .losslessOrMezzanine)
        case "apcs": ("ProRes 422 LT", .losslessOrMezzanine)
        case "apco": ("ProRes 422 Proxy", .losslessOrMezzanine)
        case "rle ", "raw ", "v210": ("Uncompressed", .losslessOrMezzanine)
        case "mp4v": ("MPEG-4", .legacy)
        case "jpeg", "mjpg", "dmb1": ("Motion JPEG", .legacy)
        default: (fourCC.isEmpty ? "Video" : fourCC.uppercased(), .standard)
        }
    }

    private static func detectHDR(_ desc: CMFormatDescription) -> Bool {
        guard let extensions = CMFormatDescriptionGetExtensions(desc) as? [String: Any] else { return false }
        if let transfer = extensions[kCVImageBufferTransferFunctionKey as String] as? String {
            let pq = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
            let hlg = kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
            if transfer == pq || transfer == hlg { return true }
        }
        if let bits = extensions["BitsPerComponent"] as? Int, bits > 8 {
            return true
        }
        return false
    }

    // MARK: Duration & Aspect Guards

    static func areDurationCompatible(_ dA: Double, _ dB: Double) -> Bool {
        guard dA > 0.05, dB > 0.05 else { return false }
        let minDur = min(dA, dB)
        let diff = abs(dA - dB)
        if minDur < 1.0 {
            return diff <= 0.08
        }
        let maxAllowed = min(0.35, max(0.12, minDur * 0.015))
        return diff <= maxAllowed
    }

    static func areAspectCompatible(_ a: VideoQualityInfo, _ b: VideoQualityInfo) -> Bool {
        guard a.width > 0, a.height > 0, b.width > 0, b.height > 0 else { return false }
        let rA = Double(a.width) / Double(a.height)
        let rB = Double(b.width) / Double(b.height)
        let rel = abs(rA - rB) / max(rA, rB)
        let minW = Double(min(a.width, b.width))
        let minH = Double(min(a.height, b.height))
        let maxRel = min(0.03, 0.015 + 0.75 / minW + 0.75 / minH)
        return rel <= maxRel
    }

    private static func findMetadataCompatiblePairs(_ videos: [VideoQualityInfo]) -> [(Int, Int)] {
        guard videos.count >= 2 else { return [] }
        // Sort indices by duration so we can slide a narrow window in O(N log N) instead of O(N^2).
        let sorted = videos.indices.sorted { videos[$0].duration < videos[$1].duration }
        var pairs: [(Int, Int)] = []
        for posA in 0..<sorted.count {
            let i = sorted[posA]
            let vA = videos[i]
            for posB in (posA + 1)..<sorted.count {
                let j = sorted[posB]
                let vB = videos[j]
                if vB.duration - vA.duration > 0.36 { break }
                guard areDurationCompatible(vA.duration, vB.duration),
                      areAspectCompatible(vA, vB) else { continue }
                pairs.append((min(i, j), max(i, j)))
            }
        }
        return pairs
    }

    // MARK: Stage 3: Coarse Multi-Frame Fingerprints

    private static let coarseFractions: [Double] = [0.12, 0.30, 0.50, 0.70, 0.88]

    private static func computeCoarseFingerprints(
        videos: [VideoQualityInfo],
        indices: [Int],
        onProgress: (@Sendable (DedupProgress) -> Void)?
    ) async throws -> [Int: CoarseFingerprint] {
        guard !indices.isEmpty else { return [:] }
        let results = try await mapWithProgress(
            indices,
            phase: .fingerprinting,
            reportEvery: 1,
            onProgress: onProgress,
            detail: { done, total in "Sampling video frames (\(done) of \(total))…" }
        ) { idx -> (Int, CoarseFingerprint?) in
            (idx, await extractCoarseFingerprint(for: videos[idx]))
        }
        return results.reduce(into: [:]) { dict, pair in
            if let fp = pair.1 { dict[pair.0] = fp }
        }
    }

    private static func extractCoarseFingerprint(for video: VideoQualityInfo) async -> CoarseFingerprint? {
        let asset = AVURLAsset(url: video.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 96, height: 96)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)

        var hashes: [UInt64] = []
        var thumbs: [[UInt8]] = []
        var stds: [Double] = []
        hashes.reserveCapacity(coarseFractions.count)
        thumbs.reserveCapacity(coarseFractions.count)
        stds.reserveCapacity(coarseFractions.count)

        for frac in coarseFractions {
            if Task.isCancelled { return nil }
            let time = CMTime(seconds: video.duration * frac, preferredTimescale: 600)
            guard let cgImage = try? await generator.image(at: time).image else { return nil }
            guard let gray32 = rasterizeSRGB(cgImage, width: 32, height: 32),
                  let thumb16 = rasterizeSRGB(cgImage, width: 16, height: 16) else {
                return nil
            }
            let (hash, lumaStd) = computePHash64(rgba32: gray32)
            hashes.append(hash)
            stds.append(lumaStd)
            var rgb = [UInt8](repeating: 0, count: 16 * 16 * 3)
            for p in 0..<(16 * 16) {
                rgb[p * 3]     = thumb16[p * 4]
                rgb[p * 3 + 1] = thumb16[p * 4 + 1]
                rgb[p * 3 + 2] = thumb16[p * 4 + 2]
            }
            thumbs.append(rgb)
        }
        return CoarseFingerprint(hashes: hashes, thumbnails: thumbs, lumaStds: stds)
    }

    private static func coarseMatch(_ a: CoarseFingerprint, _ b: CoarseFingerprint) -> Bool {
        let n = min(a.hashes.count, b.hashes.count)
        guard n > 0 else { return false }
        var totalHamming = 0
        var totalMAE = 0.0
        var lowContrastFrames = 0
        for i in 0..<n {
            let hamming = (a.hashes[i] ^ b.hashes[i]).nonzeroBitCount
            let mae = rgbBytesMAE(a.thumbnails[i], b.thumbnails[i])
            if mae > 42.0 { return false }
            let flat = a.lumaStds[i] < 5.0 || b.lumaStds[i] < 5.0
            if flat {
                lowContrastFrames += 1
                if mae > 16.0 { return false }
            } else {
                if hamming > 20 { return false }
                totalHamming += hamming
            }
            totalMAE += mae
        }
        let nonFlat = n - lowContrastFrames
        if nonFlat > 0, Double(totalHamming) / Double(nonFlat) > 13.0 {
            return false
        }
        return (totalMAE / Double(n)) <= 26.0
    }

    // MARK: Stage 4: Strict Multi-Frame Pixel & Audio Verification

    private static func verifyCandidatePairs(
        videos: [VideoQualityInfo],
        pairs: [(Int, Int)],
        onProgress: (@Sendable (DedupProgress) -> Void)?
    ) async throws -> [PairKey: VideoPairMetrics] {
        guard !pairs.isEmpty else { return [:] }
        let results = try await mapWithProgress(
            pairs,
            phase: .verifying,
            reportEvery: 1,
            onProgress: onProgress,
            detail: { done, total in "Verifying candidate matches (\(done) of \(total))…" }
        ) { pair -> (PairKey, VideoPairMetrics?) in
            let (i, j) = pair
            return (PairKey(i, j), await verifyVideoPair(videos[i], videos[j]))
        }
        return results.reduce(into: [:]) { verified, pair in
            if let metrics = pair.1 { verified[pair.0] = metrics }
        }
    }

    private struct PairKey: Hashable, Sendable {
        let a: Int
        let b: Int
        init(_ i: Int, _ j: Int) {
            self.a = min(i, j)
            self.b = max(i, j)
        }
    }

    /// Strict multi-frame visual + audio verification of two videos.
    /// Exposed as internal so unit tests can inspect exact pair metrics directly.
    static func verifyVideoPair(_ a: VideoQualityInfo, _ b: VideoQualityInfo) async -> VideoPairMetrics? {
        guard areDurationCompatible(a.duration, b.duration),
              areAspectCompatible(a, b) else {
            return nil
        }

        let sharedDuration = min(a.duration, b.duration)
        let fractions = verificationFractions(for: sharedDuration)
        let timestamps = fractions.map { $0 * sharedDuration }

        // Common comparison resolution capped at 512 px long edge, never upscaling either video.
        let maxEdgeA = max(a.width, a.height)
        let maxEdgeB = max(b.width, b.height)
        let targetMaxEdge = min(512, min(maxEdgeA, maxEdgeB))
        let aspectA = Double(a.width) / Double(a.height)
        let (compW, compH): (Int, Int)
        if aspectA >= 1.0 {
            compW = max(16, targetMaxEdge)
            compH = max(16, Int((Double(compW) / aspectA).rounded()))
        } else {
            compH = max(16, targetMaxEdge)
            compW = max(16, Int((Double(compH) * aspectA).rounded()))
        }

        let assetA = AVURLAsset(url: a.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let assetB = AVURLAsset(url: b.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let genA = makeExactGenerator(asset: assetA, maxEdge: targetMaxEdge)
        let genB = makeExactGenerator(asset: assetB, maxEdge: targetMaxEdge)

        // Probe middle frame first at offset 0.0; if that misses slightly (e.g. 1-2 frame muxing edit-list offset),
        // search a tiny set of constant offsets on the middle frame and require the SAME offset across ALL frames.
        let midIdx = timestamps.count / 2
        let midTime = timestamps[midIdx]
        guard let midFrameA = await decodeExactFrame(generator: genA, seconds: midTime, width: compW, height: compH) else {
            return nil
        }

        var chosenOffset: Double = 0.0
        var midMetrics: FrameComparison? = nil

        if let midFrameB0 = await decodeExactFrame(generator: genB, seconds: midTime, width: compW, height: compH) {
            let cmp = compareFrames(midFrameA, midFrameB0)
            if cmp.passesPerFrame {
                midMetrics = cmp
            }
        }

        if midMetrics == nil {
            let probeOffsets: [Double] = [-0.033, 0.033, -0.067, 0.067, -0.10, 0.10, -0.15, 0.15]
            var bestCmp: FrameComparison? = nil
            var bestOff: Double = 0.0
            for offset in probeOffsets {
                if Task.isCancelled { return nil }
                let tB = midTime + offset
                guard tB > 0.01, tB < b.duration - 0.01 else { continue }
                guard let frameB = await decodeExactFrame(generator: genB, seconds: tB, width: compW, height: compH) else {
                    continue
                }
                let cmp = compareFrames(midFrameA, frameB)
                if cmp.passesPerFrame {
                    if bestCmp == nil || cmp.lumaMAE < bestCmp!.lumaMAE {
                        bestCmp = cmp
                        bestOff = offset
                    }
                }
            }
            guard let found = bestCmp else { return nil }
            midMetrics = found
            chosenOffset = bestOff
        }

        // Verify EVERY timestamp across the entire timeline using the single constant offset `chosenOffset`.
        var allComparisons: [FrameComparison] = []
        allComparisons.reserveCapacity(timestamps.count)

        for (idx, t) in timestamps.enumerated() {
            if Task.isCancelled { return nil }
            if idx == midIdx, let cached = midMetrics {
                allComparisons.append(cached)
                continue
            }
            let tB = min(max(t + chosenOffset, 0.01), max(0.01, b.duration - 0.01))
            guard let frameA = await decodeExactFrame(generator: genA, seconds: t, width: compW, height: compH),
                  let frameB = await decodeExactFrame(generator: genB, seconds: tB, width: compW, height: compH) else {
                return nil
            }
            let cmp = compareFrames(frameA, frameB)
            guard cmp.passesPerFrame else { return nil }
            allComparisons.append(cmp)
        }

        guard allComparisons.count == timestamps.count, !allComparisons.isEmpty else { return nil }

        // Aggregate verification thresholds across all frames.
        let count = Double(allComparisons.count)
        let meanLumaMAE = allComparisons.reduce(0.0) { $0 + $1.lumaMAE } / count
        let meanLpLumaMAE = allComparisons.reduce(0.0) { $0 + $1.lpLumaMAE } / count
        let meanLpChromaMAE = allComparisons.reduce(0.0) { $0 + $1.lpChromaMAE } / count
        let meanSSIM = allComparisons.reduce(0.0) { $0 + $1.ssim } / count
        let meanResidual = allComparisons.reduce(0.0) { $0 + $1.residualMean } / count

        guard meanLumaMAE <= 4.8,
              meanLpLumaMAE <= 3.5,
              meanLpChromaMAE <= 3.5,
              meanSSIM >= 0.945,
              meanResidual <= 3.2 else {
            return nil
        }

        // Audio track verification (rejects dubbed/re-scored tracks and audible-vs-muted mismatches).
        let audioCorr: Double?
        if a.hasAudio || b.hasAudio {
            guard let corr = await verifyAudioConsistency(
                assetA: assetA, hasAudioA: a.hasAudio,
                assetB: assetB, hasAudioB: b.hasAudio,
                sharedDuration: sharedDuration
            ) else {
                return nil
            }
            audioCorr = corr
        } else {
            audioCorr = nil
        }

        return VideoPairMetrics(
            frameCount: allComparisons.count,
            durationDiffSeconds: abs(a.duration - b.duration),
            timeOffsetSeconds: chosenOffset,
            meanLumaMAE: meanLumaMAE,
            maxLumaMAE: allComparisons.map(\.lumaMAE).max() ?? 0,
            maxResidual995: allComparisons.map(\.residualP995).max() ?? 0,
            minSSIM: allComparisons.map(\.ssim).min() ?? 1,
            minPatchSSIM: allComparisons.map(\.minGridSSIM).min() ?? 1,
            maxChromaMAE: allComparisons.map(\.lpChromaMAE).max() ?? 0,
            audioCorrelation: audioCorr
        )
    }

    private static func verificationFractions(for duration: Double) -> [Double] {
        let count: Int
        let start: Double
        let end: Double
        if duration <= 3.5 {
            count = 6; start = 0.08; end = 0.92
        } else if duration <= 30.0 {
            count = 10; start = 0.06; end = 0.94
        } else {
            count = 14; start = 0.04; end = 0.96
        }
        guard count > 1 else { return [0.5] }
        let step = (end - start) / Double(count - 1)
        return (0..<count).map { start + Double($0) * step }
    }

    private static func makeExactGenerator(asset: AVURLAsset, maxEdge: Int) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxEdge, height: maxEdge)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return generator
    }

    private static func decodeExactFrame(
        generator: AVAssetImageGenerator,
        seconds: Double,
        width: Int,
        height: Int
    ) async -> DecodedFrame? {
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        guard let cgImage = try? await generator.image(at: time).image,
              let rgba = rasterizeSRGB(cgImage, width: width, height: height) else {
            return nil
        }
        return DecodedFrame(width: width, height: height, rgba: rgba)
    }

    // MARK: Per-Frame Multi-Scale Pixel Comparison

    private struct FrameComparison {
        let lumaMAE: Double
        let lumaRMSE: Double
        let rgbMAE: Double
        let lpLumaMAE: Double
        let lpLumaRMSE: Double
        let lpChromaMAE: Double
        let lpChannelBias: Double
        let lpLumaStdDiff: Double
        let lpMaxPatchMeanDiff: Double
        let lpMaxPatchChromaDiff: Double
        let residualMean: Double
        let residualP995: Double
        let residualMaxBlock: Double
        let ssim: Double
        let minGridSSIM: Double

        var passesPerFrame: Bool {
            lumaMAE <= 6.5 &&
            lumaRMSE <= 12.5 &&
            rgbMAE <= 7.0 &&
            lpLumaMAE <= 4.8 &&
            lpLumaRMSE <= 7.5 &&
            lpChromaMAE <= 4.8 &&
            lpChannelBias <= 4.8 &&
            lpLumaStdDiff <= 5.5 &&
            lpMaxPatchMeanDiff <= 15.0 &&
            lpMaxPatchChromaDiff <= 12.0 &&
            residualMean <= 3.8 &&
            residualP995 <= 18.0 &&
            residualMaxBlock <= 12.0 &&
            ssim >= 0.92 &&
            minGridSSIM >= 0.84
        }
    }

    private static func compareFrames(_ a: DecodedFrame, _ b: DecodedFrame) -> FrameComparison {
        let w = a.width
        let h = a.height
        let n = w * h
        let bufA = a.rgba
        let bufB = b.rgba

        var yA = [Double](repeating: 0, count: n)
        var yB = [Double](repeating: 0, count: n)
        var lumaAbsSum = 0.0
        var lumaSqSum = 0.0
        var rgbAbsSum = 0.0

        for i in 0..<n {
            let p = i * 4
            let rA = Double(bufA[p]), gA = Double(bufA[p + 1]), bA = Double(bufA[p + 2])
            let rB = Double(bufB[p]), gB = Double(bufB[p + 1]), bB = Double(bufB[p + 2])
            let lA = 0.2126 * rA + 0.7152 * gA + 0.0722 * bA
            let lB = 0.2126 * rB + 0.7152 * gB + 0.0722 * bB
            yA[i] = lA
            yB[i] = lB
            let dy = abs(lA - lB)
            lumaAbsSum += dy
            lumaSqSum += dy * dy
            rgbAbsSum += (abs(rA - rB) + abs(gA - gB) + abs(bA - bB)) / 3.0
        }

        let invN = 1.0 / Double(max(1, n))
        let lumaMAE = lumaAbsSum * invN
        let lumaRMSE = sqrt(lumaSqSum * invN)
        let rgbMAE = rgbAbsSum * invN

        // Global + 8x8 spatial grid SSIM on full comparison resolution.
        let (ssim, minGridSSIM) = computeGridSSIM(yA: yA, yB: yB, width: w, height: h)

        // Symmetric 3x3 morphological interval residual on RGB (immune to 4:2:0 subsampling edge blending,
        // highly sensitive to localized edits, watermarks, subtitles, crops, and camera shifts).
        let (resMean, resP995, resMaxBlock) = computeMorphologicalResidual(bufA: bufA, bufB: bufB, width: w, height: h)

        // Low-pass ~128 px scale for compression-invariant structure, color, exposure, and patch checks.
        let lpScale = min(1.0, 128.0 / Double(max(w, h)))
        let lpW = max(16, Int((Double(w) * lpScale).rounded()))
        let lpH = max(16, Int((Double(h) * lpScale).rounded()))
        let lpA = boxDownsampleRGB(rgba: bufA, srcW: w, srcH: h, dstW: lpW, dstH: lpH)
        let lpB = boxDownsampleRGB(rgba: bufB, srcW: w, srcH: h, dstW: lpW, dstH: lpH)
        let lpStats = computeLowPassStats(rgbA: lpA, rgbB: lpB, width: lpW, height: lpH)

        return FrameComparison(
            lumaMAE: lumaMAE,
            lumaRMSE: lumaRMSE,
            rgbMAE: rgbMAE,
            lpLumaMAE: lpStats.lumaMAE,
            lpLumaRMSE: lpStats.lumaRMSE,
            lpChromaMAE: lpStats.chromaMAE,
            lpChannelBias: lpStats.channelBias,
            lpLumaStdDiff: lpStats.lumaStdDiff,
            lpMaxPatchMeanDiff: lpStats.maxPatchMeanDiff,
            lpMaxPatchChromaDiff: lpStats.maxPatchChromaDiff,
            residualMean: resMean,
            residualP995: resP995,
            residualMaxBlock: resMaxBlock,
            ssim: ssim,
            minGridSSIM: minGridSSIM
        )
    }

    private static func computeGridSSIM(yA: [Double], yB: [Double], width: Int, height: Int) -> (Double, Double) {
        let c1 = (0.01 * 255.0) * (0.01 * 255.0)
        let c2 = (0.03 * 255.0) * (0.03 * 255.0)

        func regionSSIM(x0: Int, y0: Int, x1: Int, y1: Int) -> Double {
            var count = 0
            var sumA = 0.0, sumB = 0.0
            var sumA2 = 0.0, sumB2 = 0.0, sumAB = 0.0
            for row in y0..<y1 {
                let base = row * width
                for col in x0..<x1 {
                    let a = yA[base + col]
                    let b = yB[base + col]
                    sumA += a
                    sumB += b
                    sumA2 += a * a
                    sumB2 += b * b
                    sumAB += a * b
                    count += 1
                }
            }
            guard count > 0 else { return 1.0 }
            let inv = 1.0 / Double(count)
            let muA = sumA * inv
            let muB = sumB * inv
            let varA = max(0.0, sumA2 * inv - muA * muA)
            let varB = max(0.0, sumB2 * inv - muB * muB)
            let cov = sumAB * inv - muA * muB
            let num = (2.0 * muA * muB + c1) * (2.0 * cov + c2)
            let den = (muA * muA + muB * muB + c1) * (varA + varB + c2)
            return den > 0 ? num / den : 1.0
        }

        // Standard 8x8 pixel tiled global mean SSIM.
        let step = 8
        var globalSum = 0.0
        var globalCount = 0
        var y = 0
        while y < height {
            let y1 = min(height, y + step)
            var x = 0
            while x < width {
                let x1 = min(width, x + step)
                globalSum += regionSSIM(x0: x, y0: y, x1: x1, y1: y1)
                globalCount += 1
                x += step
            }
            y += step
        }
        let globalSSIM = globalCount > 0 ? globalSum / Double(globalCount) : 1.0

        // Coarse 8x8 spatial grid (overlapping 1/4-span regions) to catch localized edits/watermarks.
        let grid = min(8, max(2, min(width, height) / 16))
        var minPatch = 1.0
        for gy in 0..<grid {
            let py0 = (gy * height) / grid
            let py1 = ((gy + 1) * height) / grid
            guard py1 > py0 else { continue }
            for gx in 0..<grid {
                let px0 = (gx * width) / grid
                let px1 = ((gx + 1) * width) / grid
                guard px1 > px0 else { continue }
                let s = regionSSIM(x0: px0, y0: py0, x1: px1, y1: py1)
                if s < minPatch { minPatch = s }
            }
        }
        return (globalSSIM, minPatch)
    }

    /// Computes symmetric 3x3 morphological interval residual:
    /// For each pixel and channel, distance(A(p), [min_3x3(B), max_3x3(B)]) symmetrized with B vs A.
    private static func computeMorphologicalResidual(
        bufA: [UInt8],
        bufB: [UInt8],
        width: Int,
        height: Int
    ) -> (mean: Double, p995: Double, maxBlock: Double) {
        let n = width * height
        guard n > 0 else { return (0, 0, 0) }
        var hist = [Int](repeating: 0, count: 256)
        var residualMap = [Double](repeating: 0, count: n)
        var totalSum = 0.0

        // Precompute separable 3x3 min/max per channel for fast O(N) performance.
        let (minA, maxA) = morph3x3MinMaxRGB(rgba: bufA, width: width, height: height)
        let (minB, maxB) = morph3x3MinMaxRGB(rgba: bufB, width: width, height: height)

        for i in 0..<n {
            let p4 = i * 4
            let p3 = i * 3
            var sumChan = 0.0
            for c in 0..<3 {
                let vA = Int(bufA[p4 + c])
                let vB = Int(bufB[p4 + c])
                let loB = Int(minB[p3 + c]), hiB = Int(maxB[p3 + c])
                let loA = Int(minA[p3 + c]), hiA = Int(maxA[p3 + c])
                let dA = vA < loB ? (loB - vA) : (vA > hiB ? (vA - hiB) : 0)
                let dB = vB < loA ? (loA - vB) : (vB > hiA ? (vB - hiA) : 0)
                sumChan += Double(max(dA, dB))
            }
            let r = sumChan / 3.0
            residualMap[i] = r
            totalSum += r
            let bin = min(255, max(0, Int(r.rounded())))
            hist[bin] += 1
        }

        let mean = totalSum / Double(n)
        let targetRank = Int(ceil(Double(n) * 0.995))
        var cumulative = 0
        var p995 = 0.0
        for bin in 0..<256 {
            cumulative += hist[bin]
            if cumulative >= targetRank {
                p995 = Double(bin)
                break
            }
        }

        // Overlapping 8x8 spatial block max mean residual (catches localized corner logos / subtitles).
        let grid = min(8, max(2, min(width, height) / 16))
        var maxBlock = 0.0
        for gy in 0..<grid {
            let y0 = (gy * height) / grid
            let y1 = ((gy + 1) * height) / grid
            guard y1 > y0 else { continue }
            for gx in 0..<grid {
                let x0 = (gx * width) / grid
                let x1 = ((gx + 1) * width) / grid
                guard x1 > x0 else { continue }
                var blockSum = 0.0
                for row in y0..<y1 {
                    let base = row * width
                    for col in x0..<x1 {
                        blockSum += residualMap[base + col]
                    }
                }
                let blockMean = blockSum / Double((y1 - y0) * (x1 - x0))
                if blockMean > maxBlock { maxBlock = blockMean }
            }
        }
        return (mean, p995, maxBlock)
    }

    private static func morph3x3MinMaxRGB(
        rgba: [UInt8],
        width: Int,
        height: Int
    ) -> (minOut: [UInt8], maxOut: [UInt8]) {
        let n = width * height
        var hMin = [UInt8](repeating: 0, count: n * 3)
        var hMax = [UInt8](repeating: 0, count: n * 3)

        // Horizontal 1x3 pass
        for y in 0..<height {
            let rowStart = y * width
            for x in 0..<width {
                let xl = max(0, x - 1)
                let xr = min(width - 1, x + 1)
                let pL = (rowStart + xl) * 4
                let pC = (rowStart + x) * 4
                let pR = (rowStart + xr) * 4
                let dst = (rowStart + x) * 3
                for c in 0..<3 {
                    let a = rgba[pL + c], b = rgba[pC + c], d = rgba[pR + c]
                    hMin[dst + c] = min(a, min(b, d))
                    hMax[dst + c] = max(a, max(b, d))
                }
            }
        }

        var vMin = [UInt8](repeating: 0, count: n * 3)
        var vMax = [UInt8](repeating: 0, count: n * 3)

        // Vertical 3x1 pass
        for y in 0..<height {
            let yu = max(0, y - 1)
            let yd = min(height - 1, y + 1)
            for x in 0..<width {
                let pU = (yu * width + x) * 3
                let pC = (y * width + x) * 3
                let pD = (yd * width + x) * 3
                for c in 0..<3 {
                    vMin[pC + c] = min(hMin[pU + c], min(hMin[pC + c], hMin[pD + c]))
                    vMax[pC + c] = max(hMax[pU + c], max(hMax[pC + c], hMax[pD + c]))
                }
            }
        }
        return (vMin, vMax)
    }

    private struct LowPassStats {
        let lumaMAE: Double
        let lumaRMSE: Double
        let chromaMAE: Double
        let channelBias: Double
        let lumaStdDiff: Double
        let maxPatchMeanDiff: Double
        let maxPatchChromaDiff: Double
    }

    private static func boxDownsampleRGB(
        rgba: [UInt8],
        srcW: Int,
        srcH: Int,
        dstW: Int,
        dstH: Int
    ) -> [Double] {
        var out = [Double](repeating: 0, count: dstW * dstH * 3)
        for dy in 0..<dstH {
            let sy0 = (dy * srcH) / dstH
            let sy1 = max(sy0 + 1, ((dy + 1) * srcH) / dstH)
            for dx in 0..<dstW {
                let sx0 = (dx * srcW) / dstW
                let sx1 = max(sx0 + 1, ((dx + 1) * srcW) / dstW)
                var r = 0.0, g = 0.0, b = 0.0
                var cnt = 0
                for sy in sy0..<min(srcH, sy1) {
                    let rowBase = sy * srcW
                    for sx in sx0..<min(srcW, sx1) {
                        let p = (rowBase + sx) * 4
                        r += Double(rgba[p])
                        g += Double(rgba[p + 1])
                        b += Double(rgba[p + 2])
                        cnt += 1
                    }
                }
                let inv = 1.0 / Double(max(1, cnt))
                let dst = (dy * dstW + dx) * 3
                out[dst]     = r * inv
                out[dst + 1] = g * inv
                out[dst + 2] = b * inv
            }
        }
        return out
    }

    private static func computeLowPassStats(
        rgbA: [Double],
        rgbB: [Double],
        width: Int,
        height: Int
    ) -> LowPassStats {
        let n = width * height
        var yA = [Double](repeating: 0, count: n)
        var yB = [Double](repeating: 0, count: n)
        var cbDiff = [Double](repeating: 0, count: n)
        var crDiff = [Double](repeating: 0, count: n)

        var lumaAbs = 0.0
        var lumaSq = 0.0
        var chromaAbs = 0.0
        var biasR = 0.0, biasG = 0.0, biasB = 0.0
        var sumYA = 0.0, sumYB = 0.0
        var sumYA2 = 0.0, sumYB2 = 0.0

        for i in 0..<n {
            let p = i * 3
            let rA = rgbA[p], gA = rgbA[p + 1], bA = rgbA[p + 2]
            let rB = rgbB[p], gB = rgbB[p + 1], bB = rgbB[p + 2]

            let lA = 0.2126 * rA + 0.7152 * gA + 0.0722 * bA
            let lB = 0.2126 * rB + 0.7152 * gB + 0.0722 * bB
            yA[i] = lA
            yB[i] = lB
            sumYA += lA; sumYB += lB
            sumYA2 += lA * lA; sumYB2 += lB * lB

            let dy = abs(lA - lB)
            lumaAbs += dy
            lumaSq += dy * dy

            // BT.709 Cb/Cr chroma components (range roughly -128...128)
            let cBA = -0.1146 * rA - 0.3854 * gA + 0.5 * bA
            let cBB = -0.1146 * rB - 0.3854 * gB + 0.5 * bB
            let cRA =  0.5 * rA - 0.4542 * gA - 0.0458 * bA
            let cRB =  0.5 * rB - 0.4542 * gB - 0.0458 * bB
            let dCb = abs(cBA - cBB)
            let dCr = abs(cRA - cRB)
            cbDiff[i] = dCb
            crDiff[i] = dCr
            chromaAbs += 0.5 * (dCb + dCr)

            biasR += rA - rB
            biasG += gA - gB
            biasB += bA - bB
        }

        let invN = 1.0 / Double(max(1, n))
        let muA = sumYA * invN
        let muB = sumYB * invN
        let stdA = sqrt(max(0.0, sumYA2 * invN - muA * muA))
        let stdB = sqrt(max(0.0, sumYB2 * invN - muB * muB))
        let channelBias = max(abs(biasR * invN), max(abs(biasG * invN), abs(biasB * invN)))

        // Overlapping 8x8 grid patch mean luma and chroma checks.
        let grid = 8
        var maxPatchMean = 0.0
        var maxPatchChroma = 0.0
        for gy in 0..<grid {
            let y0 = (gy * height) / grid
            let y1 = min(height, ((gy + 2) * height) / grid)
            guard y1 > y0 else { continue }
            for gx in 0..<grid {
                let x0 = (gx * width) / grid
                let x1 = min(width, ((gx + 2) * width) / grid)
                guard x1 > x0 else { continue }
                var sumLumaDiff = 0.0
                var sumChroma = 0.0
                var cnt = 0
                for row in y0..<y1 {
                    let base = row * width
                    for col in x0..<x1 {
                        let idx = base + col
                        sumLumaDiff += yA[idx] - yB[idx]
                        sumChroma += 0.5 * (cbDiff[idx] + crDiff[idx])
                        cnt += 1
                    }
                }
                let inv = 1.0 / Double(max(1, cnt))
                maxPatchMean = max(maxPatchMean, abs(sumLumaDiff * inv))
                maxPatchChroma = max(maxPatchChroma, sumChroma * inv)
            }
        }

        return LowPassStats(
            lumaMAE: lumaAbs * invN,
            lumaRMSE: sqrt(lumaSq * invN),
            chromaMAE: chromaAbs * invN,
            channelBias: channelBias,
            lumaStdDiff: abs(stdA - stdB),
            maxPatchMeanDiff: maxPatchMean,
            maxPatchChromaDiff: maxPatchChroma
        )
    }

    // MARK: Audio Consistency Verification

    /// Verifies that two videos have consistent audio tracks so a dubbed, re-scored, or
    /// audible-vs-muted pair is never falsely grouped as near-identical.
    private static func verifyAudioConsistency(
        assetA: AVURLAsset,
        hasAudioA: Bool,
        assetB: AVURLAsset,
        hasAudioB: Bool,
        sharedDuration: Double
    ) async -> Double? {
        let envA = hasAudioA ? await extractAudioEnvelope(asset: assetA, sharedDuration: sharedDuration) : nil
        let envB = hasAudioB ? await extractAudioEnvelope(asset: assetB, sharedDuration: sharedDuration) : nil

        let audibleA = envA?.hasAudibleSignal ?? false
        let audibleB = envB?.hasAudibleSignal ?? false

        // Both silent (or effectively silent) -> consistent.
        if !audibleA && !audibleB {
            return 1.0
        }
        // One has clearly audible sound while the other is silent / muted -> reject!
        if audibleA != audibleB {
            return nil
        }
        guard let a = envA, let b = envB else { return nil }
        let n = min(a.bins.count, b.bins.count)
        guard n >= 4 else { return 1.0 }

        // If both tracks have nearly constant loudness (e.g. continuous tone / steady ambience),
        // Pearson correlation is ill-conditioned; verify matching relative energy instead.
        if a.stdRMS < 0.002 && b.stdRMS < 0.002 {
            let ratio = min(a.meanRMS, b.meanRMS) / max(1e-6, max(a.meanRMS, b.meanRMS))
            return ratio >= 0.45 ? 1.0 : nil
        }

        // Compare normalized RMS envelopes allowing +/- 2 bins (+/- 200ms) alignment lag.
        var bestCorr = -1.0
        for shift in -2...2 {
            var sumA = 0.0, sumB = 0.0
            var count = 0
            for i in 0..<n {
                let j = i + shift
                guard j >= 0 && j < n else { continue }
                sumA += a.bins[i]
                sumB += b.bins[j]
                count += 1
            }
            guard count >= 4 else { continue }
            let muA = sumA / Double(count)
            let muB = sumB / Double(count)
            var cov = 0.0, varA = 0.0, varB = 0.0
            for i in 0..<n {
                let j = i + shift
                guard j >= 0 && j < n else { continue }
                let da = a.bins[i] - muA
                let db = b.bins[j] - muB
                cov += da * db
                varA += da * da
                varB += db * db
            }
            let denom = sqrt(varA * varB)
            let corr = denom > 1e-9 ? (cov / denom) : 0.0
            if corr > bestCorr { bestCorr = corr }
        }
        return bestCorr >= 0.85 ? bestCorr : nil
    }

    private static func extractAudioEnvelope(asset: AVURLAsset, sharedDuration: Double) async -> AudioEnvelope? {
        guard let tracks = try? await asset.load(.tracks),
              let audioTrack = tracks.first(where: { $0.mediaType == .audio }) else {
            return nil
        }

        // Sample up to 24 seconds (full clip if <= 24s, else 6 windows of 3s spread across timeline).
        let sampleRate = 8000.0
        let samplesPerBin = 800 // 100 ms bins
        let ranges: [CMTimeRange]
        if sharedDuration <= 24.0 {
            ranges = [CMTimeRange(
                start: .zero,
                duration: CMTime(seconds: sharedDuration, preferredTimescale: 600)
            )]
        } else {
            let windowLen = 3.0
            let starts = [0.05, 0.22, 0.40, 0.58, 0.76, 0.90].map {
                min(max(0, $0 * sharedDuration - windowLen / 2), max(0, sharedDuration - windowLen))
            }
            ranges = starts.map {
                CMTimeRange(
                    start: CMTime(seconds: $0, preferredTimescale: 600),
                    duration: CMTime(seconds: windowLen, preferredTimescale: 600)
                )
            }
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        var bins: [Double] = []
        var peakRMS = 0.0

        for range in ranges {
            if Task.isCancelled { return nil }
            guard let reader = try? AVAssetReader(asset: asset) else { return nil }
            reader.timeRange = range
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: outputSettings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return nil }
            reader.add(output)
            guard reader.startReading() else { continue }

            var sqAcc = 0.0
            var accCount = 0
            while let sampleBuffer = output.copyNextSampleBuffer() {
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
                var length = 0
                var dataPointer: UnsafeMutablePointer<Int8>?
                let status = CMBlockBufferGetDataPointer(
                    blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                    totalLengthOut: &length, dataPointerOut: &dataPointer
                )
                guard status == kCMBlockBufferNoErr, let base = dataPointer, length >= 4 else { continue }
                let floatCount = length / MemoryLayout<Float>.size
                base.withMemoryRebound(to: Float.self, capacity: floatCount) { ptr in
                    for i in 0..<floatCount {
                        let v = Double(ptr[i])
                        sqAcc += v * v
                        accCount += 1
                        if accCount == samplesPerBin {
                            let rms = sqrt(sqAcc / Double(samplesPerBin))
                            bins.append(rms)
                            if rms > peakRMS { peakRMS = rms }
                            sqAcc = 0.0
                            accCount = 0
                        }
                    }
                }
            }
            if accCount > samplesPerBin / 3 {
                let rms = sqrt(sqAcc / Double(accCount))
                bins.append(rms)
                if rms > peakRMS { peakRMS = rms }
            }
        }

        guard !bins.isEmpty else {
            return AudioEnvelope(hasAudibleSignal: false, peakRMS: 0, meanRMS: 0, stdRMS: 0, bins: [])
        }
        let mean = bins.reduce(0.0, +) / Double(bins.count)
        let variance = bins.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(bins.count)
        let std = sqrt(max(0.0, variance))
        // Audible threshold: peak RMS >= 0.005 (~ -46 dBFS)
        return AudioEnvelope(
            hasAudibleSignal: peakRMS >= 0.005,
            peakRMS: peakRMS,
            meanRMS: mean,
            stdRMS: std,
            bins: bins
        )
    }

    // MARK: 64-Bit 2D-DCT Perceptual Hash

    private static let dctCosTable: [[Double]] = {
        (0..<8).map { k in
            (0..<32).map { n in
                cos((Double(2 * n + 1) * Double(k) * Double.pi) / 64.0)
            }
        }
    }()

    private static func computePHash64(rgba32: [UInt8]) -> (hash: UInt64, lumaStd: Double) {
        var gray = [Double](repeating: 0, count: 32 * 32)
        var sum = 0.0
        var sum2 = 0.0
        for i in 0..<(32 * 32) {
            let p = i * 4
            let y = 0.2126 * Double(rgba32[p]) + 0.7152 * Double(rgba32[p + 1]) + 0.0722 * Double(rgba32[p + 2])
            gray[i] = y
            sum += y
            sum2 += y * y
        }
        let mean = sum / 1024.0
        let lumaStd = sqrt(max(0.0, sum2 / 1024.0 - mean * mean))

        // Separable 2D-DCT keeping top-left 8x8 low-frequency coefficients.
        var temp = [Double](repeating: 0, count: 32 * 8)
        for row in 0..<32 {
            let rowBase = row * 32
            for u in 0..<8 {
                let cosU = dctCosTable[u]
                var acc = 0.0
                for x in 0..<32 {
                    acc += gray[rowBase + x] * cosU[x]
                }
                temp[row * 8 + u] = acc
            }
        }
        var coeffs = [Double](repeating: 0, count: 64)
        for v in 0..<8 {
            let cosV = dctCosTable[v]
            for u in 0..<8 {
                var acc = 0.0
                for y in 0..<32 {
                    acc += temp[y * 8 + u] * cosV[y]
                }
                coeffs[v * 8 + u] = acc
            }
        }

        // Median of the 63 AC coefficients (excluding DC [0]).
        let ac = Array(coeffs.dropFirst()).sorted()
        let median = ac[ac.count / 2]
        var bits: UInt64 = 0
        for i in 1..<64 {
            if coeffs[i] > median {
                bits |= (1 << UInt64(i))
            }
        }
        return (bits, lumaStd)
    }

    private static func rgbBytesMAE(_ a: [UInt8], _ b: [UInt8]) -> Double {
        let n = min(a.count, b.count)
        guard n > 0 else { return 255.0 }
        var sum = 0
        for i in 0..<n {
            sum += abs(Int(a[i]) - Int(b[i]))
        }
        return Double(sum) / Double(n)
    }

    // MARK: Rasterization

    private static func rasterizeSRGB(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        guard width > 0, height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let ok = buffer.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? buffer : nil
    }

    // MARK: Stage 5: Grouping & Ranking

    private static func makeExactGroup(cluster: [Int], infos: [Int: VideoQualityInfo]) -> DedupGroup? {
        let memberInfos = cluster.compactMap { infos[$0] }
        guard memberInfos.count >= 2 else { return nil }
        let ranked = memberInfos.sorted { prefersKeeping($0, over: $1) }
        let keeper = ranked[0]
        let others = Array(ranked.dropFirst())
        var entries: [DedupFileEntry] = [
            DedupFileEntry(
                info: keeper,
                isKeeper: true,
                matchKind: .exact,
                reason: keeperReason(keeper: keeper, others: others, isExactOnly: true)
            )
        ]
        for dup in others {
            entries.append(DedupFileEntry(
                info: dup,
                isKeeper: false,
                matchKind: .exact,
                reason: duplicateReason(duplicate: dup, keeper: keeper, matchKind: .exact)
            ))
        }
        return DedupGroup(id: 0, files: entries)
    }

    private static func buildExactOnlyGroups(
        clusters: [[Int]],
        infos: [Int: VideoQualityInfo]
    ) -> [DedupGroup] {
        let groups = clusters.compactMap { cluster -> DedupGroup? in
            guard cluster.count >= 2 else { return nil }
            return makeExactGroup(cluster: cluster, infos: infos)
        }
        return finalizeGroups(groups)
    }

    private static func buildAnchoredGroups(
        validReps: [VideoQualityInfo],
        repIDByPath: [String: Int],
        verifiedEdges: [PairKey: VideoPairMetrics],
        exactClusters: [[Int]],
        clusterByRep: [Int: [Int]],
        allInfos: [Int: VideoQualityInfo]
    ) -> [DedupGroup] {
        // Build adjacency over validRep indices.
        var adjacency: [Int: [Int]] = [:]
        for key in verifiedEdges.keys {
            adjacency[key.a, default: []].append(key.b)
            adjacency[key.b, default: []].append(key.a)
        }

        // Connected components among verified near-identical pairs.
        var visited = Set<Int>()
        var consumedExactRepIDs = Set<Int>()
        var rawGroups: [DedupGroup] = []

        for start in adjacency.keys.sorted() where !visited.contains(start) {
            var component: [Int] = []
            var queue = [start]
            visited.insert(start)
            while !queue.isEmpty {
                let cur = queue.removeFirst()
                component.append(cur)
                for next in adjacency[cur, default: []] where !visited.contains(next) {
                    visited.insert(next)
                    queue.append(next)
                }
            }

            // Keeper-anchored partitioning: prevents transitive A~B, B~C chaining when A !~ C.
            var remaining = Set(component)
            while !remaining.isEmpty {
                let ordered = remaining.sorted { prefersKeeping(validReps[$0], over: validReps[$1]) }
                let anchorIdx = ordered[0]
                remaining.remove(anchorIdx)

                var anchoredPeers: [Int] = []
                for candidate in ordered.dropFirst() where remaining.contains(candidate) {
                    if verifiedEdges[PairKey(anchorIdx, candidate)] != nil {
                        anchoredPeers.append(candidate)
                    }
                }
                for peer in anchoredPeers { remaining.remove(peer) }

                let groupRepIndices = [anchorIdx] + anchoredPeers
                let anchorItemID = repIDByPath[validReps[anchorIdx].url.path]!
                let anchorClusterIDs = clusterByRep[anchorItemID] ?? [anchorItemID]

                // If anchor has no verified peers and only 1 exact copy, it is not a duplicate group.
                if anchoredPeers.isEmpty && anchorClusterIDs.count < 2 {
                    continue
                }

                // Expand all exact copies for every rep in this anchored group.
                struct ExpandedMember {
                    let info: VideoQualityInfo
                    let repIndex: Int
                }
                var members: [ExpandedMember] = []
                for repIdx in groupRepIndices {
                    guard let repItemID = repIDByPath[validReps[repIdx].url.path] else { continue }
                    consumedExactRepIDs.insert(repItemID)
                    let clusterIDs = clusterByRep[repItemID] ?? [repItemID]
                    for itemID in clusterIDs {
                        if let info = allInfos[itemID] {
                            members.append(ExpandedMember(info: info, repIndex: repIdx))
                        }
                    }
                }

                guard members.count >= 2 else { continue }
                let ranked = members.sorted { prefersKeeping($0.info, over: $1.info) }
                let keeperMember = ranked[0]
                // Every non-exact duplicate must be directly verified against the final keeper's representative
                // so no unverified transitive edge can ever slip into a group.
                let verifiedOthers = ranked.dropFirst().filter { dup in
                    dup.repIndex == keeperMember.repIndex
                        || verifiedEdges[PairKey(keeperMember.repIndex, dup.repIndex)] != nil
                }
                guard !verifiedOthers.isEmpty else { continue }
                let isExactOnly = verifiedOthers.allSatisfy { $0.repIndex == keeperMember.repIndex }

                var entries: [DedupFileEntry] = [
                    DedupFileEntry(
                        info: keeperMember.info,
                        isKeeper: true,
                        matchKind: .exact,
                        reason: keeperReason(
                            keeper: keeperMember.info,
                            others: verifiedOthers.map(\.info),
                            isExactOnly: isExactOnly
                        )
                    )
                ]
                for dup in verifiedOthers {
                    let matchKind: DedupMatchKind
                    if dup.repIndex == keeperMember.repIndex {
                        matchKind = .exact
                    } else if let metrics = verifiedEdges[PairKey(keeperMember.repIndex, dup.repIndex)] {
                        matchKind = .nearIdentical(metrics)
                    } else {
                        continue
                    }
                    entries.append(DedupFileEntry(
                        info: dup.info,
                        isKeeper: false,
                        matchKind: matchKind,
                        reason: duplicateReason(
                            duplicate: dup.info,
                            keeper: keeperMember.info,
                            matchKind: matchKind
                        )
                    ))
                }
                if entries.count >= 2 {
                    rawGroups.append(DedupGroup(id: 0, files: entries))
                }
            }
        }

        // Add any remaining pure exact-byte duplicate clusters not already included above.
        for cluster in exactClusters where cluster.count >= 2 {
            guard !consumedExactRepIDs.contains(cluster[0]),
                  let group = makeExactGroup(cluster: cluster, infos: allInfos) else { continue }
            rawGroups.append(group)
        }

        return finalizeGroups(rawGroups)
    }

    private static func finalizeGroups(_ raw: [DedupGroup]) -> [DedupGroup] {
        let sorted = raw.sorted { lhs, rhs in
            if lhs.recoverableBytes != rhs.recoverableBytes {
                return lhs.recoverableBytes > rhs.recoverableBytes
            }
            return lhs.keeper.info.url.path.localizedStandardCompare(rhs.keeper.info.url.path) == .orderedAscending
        }
        return sorted.enumerated().map { idx, group in
            DedupGroup(id: idx, files: group.files)
        }
    }

    // MARK: Bounded Parallel Helpers

    private static func mapWithProgress<Input: Sendable, Output: Sendable>(
        _ inputs: [Input],
        phase: DedupProgress.Phase,
        reportEvery: Int,
        onProgress: (@Sendable (DedupProgress) -> Void)?,
        detail: @escaping @Sendable (Int, Int) -> String,
        transform: @escaping @Sendable (Input) async throws -> Output
    ) async throws -> [Output] {
        guard !inputs.isEmpty else { return [] }
        let total = inputs.count
        let stride = max(1, reportEvery)
        let doneCounter = Mutex(0)
        onProgress?(DedupProgress(phase: phase, completed: 0, total: total, detail: detail(0, total)))

        return try await mapBounded(inputs, concurrency: workerLimit) { input in
            try Task.checkCancellation()
            let output = try await transform(input)
            let done = doneCounter.withLock { value -> Int in
                value += 1
                return value
            }
            if done == total || done % stride == 0 {
                onProgress?(DedupProgress(phase: phase, completed: done, total: total, detail: detail(done, total)))
            }
            return output
        }
    }

    private static func mapBounded<Input: Sendable, Output: Sendable>(
        _ inputs: [Input],
        concurrency: Int,
        transform: @escaping @Sendable (Input) async throws -> Output
    ) async throws -> [Output] {
        guard !inputs.isEmpty else { return [] }
        let limit = max(1, min(concurrency, inputs.count))
        return try await withThrowingTaskGroup(of: (Int, Output).self) { group in
            var nextIndex = 0
            for _ in 0..<limit {
                let idx = nextIndex
                nextIndex += 1
                let input = inputs[idx]
                group.addTask {
                    let output = try await transform(input)
                    return (idx, output)
                }
            }
            var results = [Output?](repeating: nil, count: inputs.count)
            while let (idx, output) = try await group.next() {
                results[idx] = output
                if nextIndex < inputs.count {
                    let next = nextIndex
                    nextIndex += 1
                    let input = inputs[next]
                    group.addTask {
                        let output = try await transform(input)
                        return (next, output)
                    }
                }
            }
            return results.compactMap { $0 }
        }
    }
}
