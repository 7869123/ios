import Foundation
import AIUtilityMedia

#if canImport(AVFoundation) && canImport(ImageIO) && canImport(CoreGraphics)
import AVFoundation
import CoreGraphics
import ImageIO

/// Converts a clip of a local video (already copied into the app sandbox by the UI) into a new GIF in
/// `outputDirectory`. Frames are taken at exactly `start + n / fps` with the track's orientation
/// applied, scaled down to `maxWidth` (never up), without audio. The input file is only read.
/// On error or cancellation nothing is written and no result is returned. The commit point is the single
/// write of the finished file: cancellation is checked right before it, and once it is written the result stands.
public func makeGIF(fromVideo url: URL, outputDirectory: URL, options: GIFOptions) async throws(MediaError) -> GIFResult {
    try await makeGIF(fromVideo: url, outputDirectory: outputDirectory, options: options, beforeCommit: {})
}

/// `beforeCommit` runs after every check, just before the last cancellation check and the write (tests).
func makeGIF(fromVideo url: URL, outputDirectory: URL, options: GIFOptions,
             beforeCommit: () -> Void) async throws(MediaError) -> GIFResult {
    // The frame plan is built once, with its size bounded, and reused below.
    let plan = try ProcessingValidation.check(options)
    guard url.isFileURL, outputDirectory.isFileURL else { throw .invalidURL }
    let inputValues = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard inputValues?.isRegularFile == true, let inputSize = inputValues?.fileSize else { throw .notFound }
    guard Int64(inputSize) <= options.limits.maxVideoBytes else { throw .resourceLimitExceeded }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: outputDirectory.path, isDirectory: &isDirectory), isDirectory.boolValue
    else { throw .storageUnavailable }

    let asset = AVURLAsset(url: url)
    let clipEnd = options.start + options.duration
    let sourceSize: (width: Int, height: Int)
    do {
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, clipEnd <= duration + 0.001 else { throw MediaError.invalidInput }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw MediaError.unsupportedFormat }
        let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
        let oriented = CGRect(origin: .zero, size: natural).applying(transform)
        let width = Double(abs(oriented.width)), height = Double(abs(oriented.height))
        guard width >= 1, height >= 1 else { throw MediaError.unsupportedFormat }
        let scale = min(1, Double(options.maxWidth) / width)
        sourceSize = (max(1, Int((width * scale).rounded())), max(1, Int((height * scale).rounded())))
    } catch let error as MediaError {
        throw error
    } catch {
        throw Task.isCancelled ? .cancelled : .unsupportedFormat
    }
    try ImageIOSupport.checkPixels(width: sourceSize.width, height: sourceSize.height, limits: options.limits)

    // Long, wide clips are scaled down evenly to fit the memory bound instead of failing (GIFResult reports the size).
    let pixelSize = GIFBudget.frameSize(sourceSize, frames: plan.count, maxTotalPixels: options.limits.maxGIFTotalPixels)
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    generator.maximumSize = CGSize(width: pixelSize.width, height: pixelSize.height)

    // Encoded in memory and written once, atomically, after every check: a cancelled or failed
    // conversion leaves no file at all in the output directory.
    let data = try await encodeFrames(generator: generator, plan: plan, options: options, size: pixelSize)
    guard !Task.isCancelled else { throw .cancelled }
    // Report what the output really holds, not what was requested.
    guard let summary = GIFInspector.inspect(data),
          summary.frameCount == plan.count,
          summary.delaysCentiseconds == plan.map(\.delayCentiseconds),
          summary.width == pixelSize.width, summary.height == pixelSize.height
    else { throw .unsupportedFormat }
    guard Int64(data.count) <= options.limits.maxOutputBytes else { throw .resourceLimitExceeded }
    beforeCommit()
    guard !Task.isCancelled else { throw .cancelled } // Last point at which cancelling leaves no file.
    // A fresh UUID name never collides with an existing file; .atomic cannot be combined with .withoutOverwriting.
    let finalURL = outputDirectory.appendingPathComponent(UUID().uuidString.lowercased() + ".gif")
    do { try data.write(to: finalURL, options: .atomic) }
    catch { throw (error as NSError).code == NSFileWriteOutOfSpaceError ? .storageFull : .storageUnavailable }
    return GIFResult(url: finalURL, bytes: Int64(data.count), width: summary.width, height: summary.height,
                     frameCount: summary.frameCount, totalDuration: Double(summary.totalCentiseconds) / 100)
}

/// Encodes every planned frame in order and returns the finished GIF bytes.
private func encodeFrames(generator: AVAssetImageGenerator, plan: [GIFTimeline.Frame], options: GIFOptions,
                          size: (width: Int, height: Int)) async throws(MediaError) -> Data {
    // Fail before decoding anything when all frames together would not fit the memory bound.
    guard plan.count.multipliedReportingOverflow(by: size.width * size.height).partialValue
            <= options.limits.maxGIFTotalPixels else { throw .resourceLimitExceeded }
    let encoder = try GIFEncoder(frameCount: plan.count, loopCount: options.loopCount,
                                 maxTotalPixels: options.limits.maxGIFTotalPixels)
    for frame in plan {
        guard !Task.isCancelled else { throw .cancelled }
        let time = CMTime(seconds: options.start + frame.offset, preferredTimescale: 600)
        let image: CGImage
        do { image = try await generator.image(at: time).image }
        catch { throw Task.isCancelled ? .cancelled : .unsupportedFormat }
        try encoder.append(try fitted(image, to: size), delayCentiseconds: frame.delayCentiseconds)
    }
    return try encoder.finish()
}

#else

public func makeGIF(fromVideo url: URL, outputDirectory: URL, options: GIFOptions) async throws(MediaError) -> GIFResult {
    try ProcessingValidation.check(options)
    throw .unsupportedPlatform
}

#endif
