import Foundation
import AIUtilityMedia
#if canImport(Compression)
import Compression
#endif

/// Ugoira frame delays (milliseconds) to GIF frames and delays (centiseconds). GIF viewers stretch delays under
/// 2 cs, so no GIF frame may be shorter than that, and the total must stay the original's (to 5 ms).
///
/// First choice, every frame kept: each frame ends at its true cumulative time rounded to 10 ms; a frame that would
/// get under 2 cs gets 2 cs and the excess is taken back from the following frames. This is used only when the
/// timeline never drifts more than `maxKeptDriftMilliseconds` from the original and the total stays exact.
/// Otherwise (many short frames in a row, or short frames at the end) a defined merge is used instead: consecutive
/// frames are grouped from the start until a group spans at least 2 cs of the rounded original timeline, a too-short
/// rest joins the last group, and each group shows its longest frame (the first one on a tie). Every group starts at
/// its true time (rounded to 10 ms) and the total is exact; the frames left out are each shorter than a GIF can show.
enum UgoiraTiming {
    struct Plan: Equatable {
        /// Index of the source frame shown by each GIF frame, in order.
        let frames: [Int]
        let delays: [Int]
    }
    static let maxKeptDriftMilliseconds = 30

    /// nil when the whole animation is shorter than one GIF frame can last (2 cs): its length cannot be kept.
    static func plan(_ milliseconds: [Int]) -> Plan? {
        let durations = milliseconds.map { max(0, $0) }
        var ends: [Int] = [], total = 0
        for duration in durations { total += duration; ends.append(total) }
        func cs(_ ms: Int) -> Int { (ms + 5) / 10 }
        guard !durations.isEmpty, cs(total) >= 2 else { return nil }

        var delays: [Int] = [], emitted = 0, drift = 0
        for end in ends {
            let value = max(2, cs(end) - emitted)
            delays.append(value)
            emitted += value
            drift = max(drift, abs(emitted * 10 - end))
        }
        if drift <= maxKeptDriftMilliseconds, abs(emitted * 10 - total) <= 5 {
            return Plan(frames: Array(durations.indices), delays: delays)
        }

        func longest(_ range: Range<Int>) -> Int {
            var best = range.lowerBound
            for index in range where durations[index] > durations[best] { best = index }
            return best
        }
        func start(_ index: Int) -> Int { index == 0 ? 0 : cs(ends[index - 1]) }
        var frames: [Int] = [], groupStarts: [Int] = []
        delays = []
        var first = 0
        while first < durations.count {
            var last = first
            while last < durations.count, cs(ends[last]) - start(first) < 2 { last += 1 }
            if last == durations.count {
                // The rest is shorter than 2 cs: it joins the previous group (there is one, as the total is >= 2 cs).
                guard let previous = groupStarts.last else { return nil }
                frames[frames.count - 1] = longest(previous..<durations.count)
                delays[delays.count - 1] = cs(total) - start(previous)
                break
            }
            groupStarts.append(first)
            frames.append(longest(first..<(last + 1)))
            delays.append(cs(ends[last]) - start(first))
            first = last + 1
        }
        return Plan(frames: frames, delays: delays)
    }

    /// The GIF delays of `plan` (one per GIF frame, which may be fewer than the source frames).
    static func centiseconds(_ milliseconds: [Int]) -> [Int] { plan(milliseconds)?.delays ?? [] }
}

/// Minimal read-only ZIP reader for Ugoira frame archives: stored entries everywhere, deflate where
/// the Compression framework exists. Encrypted, ZIP64 or multi-disk archives are `.unsupportedFormat`.
/// The structure is checked in full before anything is extracted: the end record must close the file, the central
/// directory must fill exactly the space before it, every local header must agree with its directory entry (method,
/// name, CRC and sizes) and no two entries may share bytes; any inconsistency is `.integrityMismatch`. Sizes and
/// CRC-32 are checked again on extraction. The archive bytes are kept as given (a mapped file is not copied).
struct ZipArchive {
    struct Entry: Equatable {
        let name: String
        let method: UInt16
        let crc: UInt32
        let compressedSize: Int
        let size: Int
        let dataOffset: Int
    }
    private let bytes: Data
    let entries: [String: Entry]

    init(_ data: Data, maxEntries: Int = 10_000) throws(MediaError) {
        let bytes = data.startIndex == 0 ? data : Data(data) // Offsets below are zero-based.
        self.bytes = bytes
        let length = bytes.count
        func u16(_ at: Int) throws(MediaError) -> Int {
            guard at >= 0, at + 2 <= length else { throw .integrityMismatch }
            return Int(bytes[at]) | Int(bytes[at + 1]) << 8
        }
        func u32(_ at: Int) throws(MediaError) -> Int {
            guard at >= 0, at + 4 <= length else { throw .integrityMismatch }
            return Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
        }
        guard length >= 22 else { throw .unsupportedFormat }
        var end = -1
        var position = length - 22
        let lowest = max(0, length - 22 - 65_535)
        while position >= lowest {
            if bytes[position] == 0x50, bytes[position + 1] == 0x4b, bytes[position + 2] == 0x05, bytes[position + 3] == 0x06 {
                end = position; break
            }
            position -= 1
        }
        guard end >= 0 else { throw .unsupportedFormat }
        let disk = try u16(end + 4), cdDisk = try u16(end + 6)
        let diskCount = try u16(end + 8), count = try u16(end + 10)
        let cdSize = try u32(end + 12), cdOffset = try u32(end + 16), commentLength = try u16(end + 20)
        guard disk == 0, cdDisk == 0, count != 0xFFFF, cdSize != 0xFFFF_FFFF, cdOffset != 0xFFFF_FFFF else { throw .unsupportedFormat }
        if end >= 20, try u32(end - 20) == 0x0706_4b50 { throw .unsupportedFormat } // ZIP64 locator
        guard count <= maxEntries else { throw .resourceLimitExceeded }
        // The end record (with its comment) closes the file, and the directory fills exactly the space before it.
        guard end + 22 + commentLength == length, diskCount == count, cdOffset + cdSize == end else { throw .integrityMismatch }
        var entries: [String: Entry] = [:]
        var spans: [Range<Int>] = []
        var p = cdOffset
        for _ in 0..<count {
            guard p + 46 <= end, try u32(p) == 0x0201_4b50 else { throw .integrityMismatch }
            let flags = try u16(p + 8), method = try u16(p + 10)
            let crc = try u32(p + 16), compressed = try u32(p + 20), size = try u32(p + 24)
            let nameLength = try u16(p + 28), extraLength = try u16(p + 30), commentLength = try u16(p + 32)
            let local = try u32(p + 42)
            let next = p + 46 + nameLength + extraLength + commentLength
            guard next <= end else { throw .integrityMismatch }
            guard flags & 0x41 == 0 else { throw .unsupportedFormat } // encrypted
            guard compressed != 0xFFFF_FFFF, size != 0xFFFF_FFFF, local != 0xFFFF_FFFF else { throw .unsupportedFormat }
            let nameBytes = bytes[(p + 46)..<(p + 46 + nameLength)]
            guard let name = String(bytes: nameBytes, encoding: .utf8) else { throw .unsupportedFormat }
            // The local header must describe the same entry.
            guard local + 30 <= cdOffset, try u32(local) == 0x0403_4b50 else { throw .integrityMismatch }
            let localFlags = try u16(local + 6), localMethod = try u16(local + 8)
            let localCRC = try u32(local + 14), localCompressed = try u32(local + 18), localSize = try u32(local + 22)
            let localName = try u16(local + 26), localExtra = try u16(local + 28)
            guard localMethod == method, localFlags & 0x41 == 0, localName == nameLength,
                  local + 30 + localName <= cdOffset, bytes[(local + 30)..<(local + 30 + localName)] == nameBytes
            else { throw .integrityMismatch }
            if localFlags & 0x8 == 0 {
                guard localCRC == crc, localCompressed == compressed, localSize == size else { throw .integrityMismatch }
            } else { // Values in a trailing data descriptor; the local header may hold zeros instead.
                guard localCRC == 0 || localCRC == crc, localCompressed == 0 || localCompressed == compressed,
                      localSize == 0 || localSize == size else { throw .integrityMismatch }
            }
            let dataOffset = local + 30 + localName + localExtra
            guard dataOffset + compressed <= cdOffset else { throw .integrityMismatch }
            spans.append(local..<(dataOffset + compressed))
            if !name.hasSuffix("/") {
                guard entries[name] == nil else { throw .integrityMismatch }
                entries[name] = Entry(name: name, method: UInt16(method), crc: UInt32(crc), compressedSize: compressed,
                                      size: size, dataOffset: dataOffset)
            }
            p = next
        }
        guard p == end else { throw .integrityMismatch }
        spans.sort { $0.lowerBound < $1.lowerBound }
        for (a, b) in zip(spans, spans.dropFirst()) where a.upperBound > b.lowerBound { throw .integrityMismatch }
        self.entries = entries
    }

    func extract(_ name: String, maxBytes: Int) throws(MediaError) -> Data {
        guard let entry = entries[name] else { throw .parsingChanged }
        guard entry.size <= maxBytes else { throw .resourceLimitExceeded }
        let raw = bytes[entry.dataOffset..<(entry.dataOffset + entry.compressedSize)] // A view, not a copy.
        let output: Data
        switch entry.method {
        case 0:
            guard entry.compressedSize == entry.size else { throw .integrityMismatch }
            output = Data(raw)
        case 8:
            output = try Self.inflate(raw, size: entry.size)
        default:
            throw .unsupportedFormat
        }
        guard CRC32.checksum(output) == entry.crc else { throw .integrityMismatch }
        return output
    }

    private static func inflate(_ input: Data, size: Int) throws(MediaError) -> Data {
        #if canImport(Compression)
        guard size > 0 else { return Data() }
        guard !input.isEmpty else { throw .integrityMismatch }
        // One spare byte detects output longer than the declared size.
        var output = Data(count: size + 1)
        let capacity = output.count
        let written = input.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> Int in
            output.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) -> Int in
                compression_decode_buffer(destination.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity,
                                          source.baseAddress!.assumingMemoryBound(to: UInt8.self), source.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        guard written == size else { throw .integrityMismatch }
        output.removeLast()
        return output
        #else
        throw .unsupportedFormat
        #endif
    }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }
    static func checksum(_ bytes: [UInt8]) -> UInt32 { bytes.withUnsafeBytes { checksum($0) } }
    static func checksum(_ data: Data) -> UInt32 { data.withUnsafeBytes { checksum($0) } }
    static func checksum(_ buffer: UnsafeRawBufferPointer) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in buffer { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}

/// Turns a downloaded Ugoira archive into a GIF that keeps the original frame order and timeline
/// (see `UgoiraTiming`). Frames of a different size are scaled to the first frame's size; each frame is decoded
/// straight at the GIF size (never full size first), and the archive is mapped rather than copied. The result is
/// read back and checked (frame count, every delay, and the total against the original) before it is written,
/// once, atomically. Cancellation is checked right before that write; once the file is written the result stands.
public struct UgoiraAssembler: MediaAssembler {
    public let limits: MediaProcessingLimits
    public init(limits: MediaProcessingLimits = MediaProcessingLimits(maxGIFFrames: 2_000, maxGIFDuration: 600)) {
        self.limits = limits
    }

    public func assemble(_ job: AssemblyJob) async throws(MediaError) -> AssemblyResult {
        try await assemble(job, beforeCommit: {})
    }

    /// `beforeCommit` runs after every check, just before the last cancellation check and the write (tests).
    func assemble(_ job: AssemblyJob, beforeCommit: () -> Void) async throws(MediaError) -> AssemblyResult {
        guard case .ugoiraToGIF = job.assembly, job.inputs.count == 1, !job.ugoiraFrames.isEmpty else { throw .unsupportedFormat }
        let originalMilliseconds = job.ugoiraFrames.reduce(0) { $0 + $1.delayMilliseconds }
        guard job.ugoiraFrames.count <= limits.maxGIFFrames,
              Double(originalMilliseconds) / 1000 <= limits.maxGIFDuration
        else { throw .resourceLimitExceeded }
        #if canImport(ImageIO) && canImport(CoreGraphics)
        let values = try? job.inputs[0].resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values?.isRegularFile == true, let size = values?.fileSize else { throw .outputMissing }
        guard Int64(size) <= limits.maxInputBytes else { throw .resourceLimitExceeded }
        let archiveData: Data
        do { archiveData = try Data(contentsOf: job.inputs[0], options: .mappedIfSafe) } catch { throw .storageUnavailable }
        let archive = try ZipArchive(archiveData)
        // Every listed frame must exist, also those the timing plan merges away.
        for frame in job.ugoiraFrames where archive.entries[frame.file] == nil { throw .parsingChanged }
        // An animation shorter than one GIF frame can last cannot keep its length.
        guard let timing = UgoiraTiming.plan(job.ugoiraFrames.map { $0.delayMilliseconds }) else { throw .unsupportedFormat }
        let gif = try encode(job.ugoiraFrames, timing: timing, archive: archive)
        guard !Task.isCancelled else { throw .cancelled }
        // Checked against the original total too, not only against the planned delays.
        guard let summary = GIFInspector.inspect(gif), summary.frameCount == timing.delays.count,
              summary.delaysCentiseconds == timing.delays,
              abs(summary.totalCentiseconds * 10 - originalMilliseconds) <= 5 else { throw .unsupportedFormat }
        guard Int64(gif.count) <= min(job.maxOutputBytes, limits.maxOutputBytes) else { throw .resourceLimitExceeded }
        beforeCommit()
        guard !Task.isCancelled else { throw .cancelled } // Last point at which cancelling leaves no file.
        let file = job.outputDirectory.appendingPathComponent(UUID().uuidString.lowercased() + ".gif")
        do { try gif.write(to: file, options: .atomic) }
        catch { throw (error as NSError).code == NSFileWriteOutOfSpaceError ? .storageFull : .storageUnavailable }
        return AssemblyResult(file: file, fileExtension: "gif")
        #else
        throw .unsupportedPlatform
        #endif
    }

    #if canImport(ImageIO) && canImport(CoreGraphics)
    private func encode(_ frames: [UgoiraFrame], timing: UgoiraTiming.Plan, archive: ZipArchive) throws(MediaError) -> Data {
        let encoder = try GIFEncoder(frameCount: timing.delays.count, loopCount: 0, maxTotalPixels: limits.maxGIFTotalPixels)
        var size: (width: Int, height: Int)?
        for (index, delay) in zip(timing.frames, timing.delays) {
            guard !Task.isCancelled else { throw .cancelled }
            let bytes = try archive.extract(frames[index].file, maxBytes: Int(min(limits.maxInputBytes, Int64(Int.max))))
            let source = try ImageIOSupport.open(bytes, limits: limits)
            // The whole animation must fit the GIF memory bound: large or long Ugoira are scaled down evenly. The size
            // comes from the first frame's header, so no frame is decoded larger than the GIF.
            let target = size ?? GIFBudget.frameSize((source.width, source.height), frames: timing.delays.count,
                                                     maxTotalPixels: limits.maxGIFTotalPixels)
            size = target
            let image = try ImageIOSupport.orientedImage(source, fitting: max(target.width, target.height))
            try encoder.append(try fitted(image, to: target), delayCentiseconds: delay)
        }
        return try encoder.finish()
    }
    #endif
}
