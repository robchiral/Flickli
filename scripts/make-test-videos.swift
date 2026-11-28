// Writes the small test library in Tests/Fixtures/Library.
// Run with: xcrun swift scripts/make-test-videos.swift [output folder]
import AVFoundation
import CoreVideo
import Foundation

let names = [
    "Beach sunset take 2", "Kitchen timelapse", "Dog park — afternoon", "Concert encore (front row)",
    "Drone over the ridge", "Birthday candles", "Rainy window 4K", "Snowboard run 03",
]

/// A solid color clip with a white progress bar along the bottom edge.
func writeClip(to url: URL, hue: Double, seconds: Int) async throws {
    let width = 1280, height = 720, fps = 30
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
    ])
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    let (red, green, blue) = rgb(hue: hue)
    let solid = [UInt8](repeating: 0, count: width * 4).enumerated().map { index, _ in
        [blue, green, red, 255][index % 4]
    }
    let frames = seconds * fps
    for frame in 0..<frames {
        while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
        var made: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool,
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let buffer = made else {
            throw CocoaError(.fileWriteUnknown)
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var progress = solid
        progress.replaceSubrange(0..<(frame * width / frames * 4), with: repeatElement(255, count: frame * width / frames * 4))
        for y in 0..<height {
            (y >= height - 24 ? progress : solid).withUnsafeBytes { row in
                (base + y * stride).update(from: row.bindMemory(to: UInt8.self).baseAddress!, count: width * 4)
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))
    }
    input.markAsFinished()
    await writer.finishWriting()
    if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
}

func rgb(hue: Double) -> (UInt8, UInt8, UInt8) {
    let sector = Int(hue * 6) % 6, fraction = hue * 6 - Double(Int(hue * 6))
    let high = 0.75, low = 0.2
    let falling = high - (high - low) * fraction, rising = low + (high - low) * fraction
    let channels = [(high, rising, low), (falling, high, low), (low, high, rising),
                    (low, falling, high), (rising, low, high), (high, low, falling)][sector]
    return (UInt8(channels.0 * 255), UInt8(channels.1 * 255), UInt8(channels.2 * 255))
}

let root = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Tests/Fixtures/Library")
let manager = FileManager.default
for folder in ["Unsorted", "Keep", "Maybe", "Trash"] {
    let url = root.appendingPathComponent(folder)
    try manager.createDirectory(at: url, withIntermediateDirectories: true)
    if folder != "Unsorted" { manager.createFile(atPath: url.appendingPathComponent(".gitkeep").path, contents: nil) }
}
try Data(#"{"format":1,"playlists":[]}"#.utf8)
    .write(to: root.appendingPathComponent(".flickli.json"))
for (index, name) in names.enumerated() {
    let url = root.appendingPathComponent("Unsorted/\(name).mp4")
    try await writeClip(to: url, hue: Double(index) / Double(names.count), seconds: 3 + index % 3)
}
print(root.path)
