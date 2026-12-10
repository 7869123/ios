import Foundation

/// Free-text metadata that ImageIO neither reports nor drops on a lossless copy: PNG text/time chunks (image
/// generators store prompts and settings there) and JPEG comment segments, anywhere in the file. Pure byte handling,
/// every length is checked; a file that cannot be walked completely is reported as not checked, never as clean.
enum ContainerText {
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    /// Free-text and time chunks; none affects how the pixels are decoded. Not eXIf, and not the iTXt that holds XMP:
    /// ImageIO writes both itself (orientation, pixel size) and already reports and filters their identifying fields;
    /// removing them would drop the orientation.
    static let pngTextChunks: Set<String> = ["tEXt", "zTXt", "iTXt", "tIME"]
    private static let xmpKeyword = Array("XML:com.adobe.xmp".utf8) + [0]

    private static func isFreeText(_ chunk: Chunk, in bytes: [UInt8]) -> Bool {
        guard pngTextChunks.contains(chunk.type) else { return false }
        guard chunk.type == "iTXt" else { return true }
        let body = chunk.range.lowerBound + 8
        return !(body + xmpKeyword.count <= chunk.range.upperBound && Array(bytes[body..<body + xmpKeyword.count]) == xmpKeyword)
    }

    /// `.found` when a free-text chunk or comment is present anywhere in the file. `.notFound` only when the whole
    /// PNG/JPEG was walked to its end marker (every JPEG scan included) with nothing left after it; `.unknown` when the
    /// file starts like a PNG/JPEG but could not be walked completely, or has bytes after the end marker that this
    /// check does not read. nil for other formats: there is nothing of this kind to check, ImageIO's inspection covers them.
    static func inspect(_ data: Data) -> MetadataFinding? {
        let bytes = [UInt8](data)
        if bytes.starts(with: pngSignature) {
            guard let png = pngChunks(bytes) else { return .unknown }
            if png.chunks.contains(where: { isFreeText($0, in: bytes) }) { return .found }
            return png.trailing.isEmpty ? .notFound : .unknown
        }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xD8 {
            guard let jpeg = jpegSegments(bytes) else { return .unknown }
            if jpeg.segments.contains(where: { $0.marker == 0xFE }) { return .found }
            return jpeg.trailing.isEmpty ? .notFound : .unknown
        }
        return nil
    }

    static func hasText(_ data: Data) -> Bool { inspect(data) == .found }

    /// The same file without those chunks/segments, or nil when it is not a well-formed PNG/JPEG. Bytes after a PNG's
    /// IEND are dropped (decoders ignore them); bytes after a JPEG's EOI are kept as they are (they can hold further
    /// images that other segments point to), so `inspect` still reports them as not checked.
    static func removingText(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        if let png = pngChunks(bytes) {
            var output = pngSignature
            for chunk in png.chunks where !isFreeText(chunk, in: bytes) { output += bytes[chunk.range] }
            return Data(output)
        }
        if let jpeg = jpegSegments(bytes) {
            var output: [UInt8] = [0xFF, 0xD8]
            for segment in jpeg.segments where segment.marker != 0xFE { output += bytes[segment.range] }
            output += bytes[jpeg.trailing]
            return Data(output)
        }
        return nil
    }

    private struct Chunk { let type: String; let range: Range<Int> }
    /// Whole chunks (length, type, data, CRC) after the signature, up to and including IEND, and what follows IEND.
    private static func pngChunks(_ bytes: [UInt8]) -> (chunks: [Chunk], trailing: Range<Int>)? {
        guard bytes.count >= 8, Array(bytes[0..<8]) == pngSignature else { return nil }
        var chunks: [Chunk] = [], offset = 8
        while offset + 12 <= bytes.count {
            let length = bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            let end = offset + 12 + length
            guard length >= 0, end <= bytes.count, let type = String(bytes: bytes[offset + 4..<offset + 8], encoding: .ascii)
            else { return nil }
            chunks.append(Chunk(type: type, range: offset..<end))
            offset = end
            if type == "IEND" { return (chunks, end..<bytes.count) }
        }
        return nil
    }

    private struct Segment { let marker: UInt8; let range: Range<Int> }
    /// Every marker segment after SOI up to and including EOI, and what follows EOI. A scan (SOS) segment runs to the
    /// next marker, so its entropy-coded data, restart markers and any segments between progressive scans (tables,
    /// comments) are all seen. nil when the file ends before EOI or a length is inconsistent.
    private static func jpegSegments(_ bytes: [UInt8]) -> (segments: [Segment], trailing: Range<Int>)? {
        guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var segments: [Segment] = [], offset = 2
        while offset < bytes.count {
            guard bytes[offset] == 0xFF else { return nil }
            var at = offset + 1
            while at < bytes.count, bytes[at] == 0xFF { at += 1 } // Fill bytes before a marker.
            guard at < bytes.count else { return nil }
            let marker = bytes[at]
            if marker == 0xD9 { // EOI
                segments.append(Segment(marker: marker, range: offset..<(at + 1)))
                return (segments, (at + 1)..<bytes.count)
            }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { // Standalone markers carry no length.
                segments.append(Segment(marker: marker, range: offset..<(at + 1)))
                offset = at + 1
                continue
            }
            guard marker != 0x00, marker != 0xD8, at + 2 < bytes.count else { return nil }
            let length = Int(bytes[at + 1]) << 8 | Int(bytes[at + 2])
            var end = at + 1 + length
            guard length >= 2, end <= bytes.count else { return nil }
            if marker == 0xDA {
                // Entropy-coded data: 0xFF 0x00 is a stuffed byte and RSTn belongs to the scan; any other marker ends it.
                var p = end
                while p + 1 < bytes.count {
                    if bytes[p] == 0xFF {
                        let next = bytes[p + 1]
                        if next == 0x00 || (0xD0...0xD7).contains(next) { p += 2; continue }
                        if next == 0xFF { p += 1; continue }
                        break
                    }
                    p += 1
                }
                guard p + 1 < bytes.count else { return nil } // Scan never ended with a marker: truncated.
                end = p
            }
            segments.append(Segment(marker: marker, range: offset..<end))
            offset = end
        }
        return nil
    }
}
