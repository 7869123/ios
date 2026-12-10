import Foundation

/// Lightweight container checks run on every downloaded file after its signature matched (2026-12-10, review P2-11):
/// a file that stops early (truncated transfer, incomplete container) is refused with `integrityMismatch`.
/// Only the framing is read (JPEG markers, PNG chunks, GIF blocks, RIFF size, MP4/MOV boxes, ZIP end record and
/// central directory start); pixels and samples are never decoded, so a structurally complete file can still fail to
/// play. WebM, MP3 and Ogg keep the signature check only.
extension MediaFormat {
    func isStructurallyComplete(_ url: URL, size: Int64) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var reader = ForwardReader(handle: handle, size: size)
        switch self {
        case .jpeg: return try Self.jpegComplete(&reader)
        case .png: return try Self.pngComplete(&reader)
        case .gif: return try Self.gifComplete(&reader)
        case .webp, .wav: return try Self.riffComplete(&reader, size: size)
        case .mp4, .mov: return try Self.boxesComplete(&reader, size: size)
        case .zip: return try Self.zipComplete(handle, size: size)
        case .webm, .mp3, .ogg: return true
        }
    }

    /// Markers from SOI to EOI; entropy-coded data after each SOS runs to the next marker that is neither byte
    /// stuffing (FF 00) nor a restart marker. Bytes after EOI (for example an appended motion-photo video) are allowed.
    static func jpegComplete(_ reader: inout ForwardReader) throws -> Bool {
        guard try reader.bytes(2) == [0xFF, 0xD8] else { return false }
        var pending: UInt8?
        while true {
            let marker: UInt8
            if let value = pending {
                marker = value; pending = nil
            } else {
                guard try reader.byte() == 0xFF, var value = try reader.byte() else { return false }
                while value == 0xFF {
                    guard let next = try reader.byte() else { return false }
                    value = next
                }
                marker = value
            }
            switch marker {
            case 0xD9: return true
            case 0x01, 0xD0...0xD7: continue
            default:
                guard let field = try reader.bytes(2) else { return false }
                let length = Int64(field[0]) << 8 | Int64(field[1])
                guard length >= 2, try reader.skip(length - 2) else { return false }
                guard marker == 0xDA else { continue }
                scan: while true {
                    guard let value = try reader.byte() else { return false }
                    guard value == 0xFF else { continue scan }
                    var next = try reader.byte()
                    while next == 0xFF { next = try reader.byte() }
                    guard let found = next else { return false }
                    if found == 0x00 || (0xD0...0xD7).contains(found) { continue scan }
                    pending = found
                    break scan
                }
            }
        }
    }

    /// Chunks after the signature, each fully present, up to IEND.
    static func pngComplete(_ reader: inout ForwardReader) throws -> Bool {
        guard try reader.skip(8) else { return false }
        while let header = try reader.bytes(8) {
            let length = Int64(be32(header, 0))
            guard length <= 0x7FFF_FFFF, try reader.skip(length + 4) else { return false }
            if header[4] == 0x49, header[5] == 0x45, header[6] == 0x4E, header[7] == 0x44 { return true } // IEND
        }
        return false
    }

    /// Screen descriptor, colour tables, extension and image blocks with their sub-blocks, up to the trailer (0x3B).
    static func gifComplete(_ reader: inout ForwardReader) throws -> Bool {
        guard let header = try reader.bytes(13) else { return false }
        if header[10] & 0x80 != 0 { guard try reader.skip(colourTable(header[10])) else { return false } }
        while let block = try reader.byte() {
            switch block {
            case 0x3B:
                return true
            case 0x21:
                guard try reader.byte() != nil, try subBlocks(&reader) else { return false }
            case 0x2C:
                guard let descriptor = try reader.bytes(9) else { return false }
                if descriptor[8] & 0x80 != 0 { guard try reader.skip(colourTable(descriptor[8])) else { return false } }
                // LZW minimum code size, then the image data sub-blocks.
                guard try reader.byte() != nil, try subBlocks(&reader) else { return false }
            default:
                return false
            }
        }
        return false
    }
    private static func colourTable(_ flags: UInt8) -> Int64 { 3 * (Int64(1) << (Int64(flags & 0x07) + 1)) }
    private static func subBlocks(_ reader: inout ForwardReader) throws -> Bool {
        while let length = try reader.byte() {
            if length == 0 { return true }
            guard try reader.skip(Int64(length)) else { return false }
        }
        return false
    }

    /// RIFF (WebP, WAV): the file holds at least the size its header declares.
    static func riffComplete(_ reader: inout ForwardReader, size: Int64) throws -> Bool {
        guard let header = try reader.bytes(12) else { return false }
        let declared = Int64(le32(header, 4))
        return declared >= 4 && size >= declared + 8
    }

    /// ISO base media / QuickTime: top-level boxes tile the file exactly and include the movie box (moov).
    static func boxesComplete(_ reader: inout ForwardReader, size: Int64) throws -> Bool {
        var movie = false
        while reader.offset < size {
            guard let header = try reader.bytes(8) else { return false }
            var length = Int64(be32(header, 0)), used: Int64 = 8
            if length == 1 {
                guard let large = try reader.bytes(8), large[0] & 0x80 == 0 else { return false }
                length = large.reduce(Int64(0)) { $0 << 8 | Int64($1) }
                used = 16
            } else if length == 0 {
                length = size - reader.offset + 8 // The last box runs to the end of the file.
            }
            guard length >= used, try reader.skip(length - used) else { return false }
            if header[4] == 0x6D, header[5] == 0x6F, header[6] == 0x6F, header[7] == 0x76 { movie = true } // moov
        }
        return movie
    }

    /// End-of-central-directory record at the end (with its comment), a central directory that fits before it and,
    /// when it lists entries, starts with a central-directory signature. ZIP64 sizes are accepted without walking.
    static func zipComplete(_ handle: FileHandle, size: Int64) throws -> Bool {
        guard size >= 22 else { return false }
        let tailLength = min(size, 22 + 65_535), tailStart = size - tailLength
        try handle.seek(toOffset: UInt64(tailStart))
        guard let data = try handle.read(upToCount: Int(tailLength)), Int64(data.count) == tailLength else { return false }
        let tail = [UInt8](data)
        var index = tail.count - 22
        while index >= 0 {
            defer { index -= 1 }
            guard tail[index] == 0x50, tail[index + 1] == 0x4B, tail[index + 2] == 0x05, tail[index + 3] == 0x06,
                  index + 22 + Int(le16(tail, index + 20)) == tail.count else { continue }
            let entries = Int64(le16(tail, index + 10))
            let directorySize = Int64(le32(tail, index + 12)), directoryOffset = Int64(le32(tail, index + 16))
            if directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF || entries == 0xFFFF { return true }
            let end = tailStart + Int64(index)
            guard directoryOffset + directorySize <= end else { return false }
            guard entries > 0 else { return true }
            guard directorySize >= 46 * entries else { return false }
            try handle.seek(toOffset: UInt64(directoryOffset))
            guard let signature = try handle.read(upToCount: 4) else { return false }
            return [UInt8](signature) == [0x50, 0x4B, 0x01, 0x02]
        }
        return false
    }

    static func be32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        let high = UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16
        return high | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
    }
    static func le32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        let low = UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8
        return low | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
    }
    static func le16(_ bytes: [UInt8], _ at: Int) -> UInt16 { UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8 }
}

/// Forward-only reader over a downloaded file with a bounded buffer; `skip` seeks past large spans (video data).
struct ForwardReader {
    private let handle: FileHandle
    let size: Int64
    private(set) var offset: Int64 = 0
    private var buffer: [UInt8] = []
    private var index = 0
    static let chunk = 65_536
    init(handle: FileHandle, size: Int64) { self.handle = handle; self.size = size }
    mutating func byte() throws -> UInt8? {
        if index >= buffer.count {
            guard offset < size else { return nil }
            let data = try handle.read(upToCount: Self.chunk) ?? Data()
            guard !data.isEmpty else { return nil }
            buffer = [UInt8](data); index = 0
        }
        let value = buffer[index]
        index += 1; offset += 1
        return value
    }
    mutating func bytes(_ count: Int) throws -> [UInt8]? {
        var values: [UInt8] = []
        values.reserveCapacity(count)
        while values.count < count {
            guard let value = try byte() else { return nil }
            values.append(value)
        }
        return values
    }
    /// False when fewer than `count` bytes are left.
    mutating func skip(_ count: Int64) throws -> Bool {
        guard count >= 0, count <= size - offset else { return false }
        let buffered = Int64(buffer.count - index)
        if count <= buffered { index += Int(count); offset += count; return true }
        offset += count; buffer = []; index = 0
        try handle.seek(toOffset: UInt64(offset))
        return true
    }
}
