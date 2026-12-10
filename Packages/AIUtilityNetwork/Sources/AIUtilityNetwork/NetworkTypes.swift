import Foundation

/// Classified failures; never carries server text, addresses or headers.
public enum NetworkToolError: Error, Sendable, Equatable {
    case network
    case timeout
    case cancelled
    /// The service answered with something this code does not understand (format change or captive portal).
    case unexpectedResponse
    /// HTTP status that is neither success nor a known refusal.
    case httpStatus(Int)
    case unsupportedPlatform
    /// The provider is not available yet (for example China Academy of ICT, pending its request format).
    case notConfigured
    /// No test node answered or granted a session (all busy, refused, or none listed for this network).
    case noServer
    /// The node list named only addresses this app will not connect to (not a public unicast IP literal), so the
    /// list cannot be trusted (possibly altered on the way, for example on a plain-HTTP fallback server).
    case untrustedNode

    static func classify(_ error: any Error) -> NetworkToolError {
        if let error = error as? NetworkToolError { return error }
        if error is CancellationError { return .cancelled }
        if let url = error as? URLError {
            switch url.code {
            case .cancelled: return .cancelled
            case .timedOut: return .timeout
            default: return .network
            }
        }
        return .network
    }
}

/// Which family an address belongs to; leak comparisons are made within one family.
public enum IPFamily: String, Sendable, Codable { case v4, v6 }

public enum IPAddressText {
    /// A literal address parsed strictly into bytes (see `IPLiteral`), with the zone ID of an IPv6 address
    /// ("fe80::1%en0": letters, digits, ".", "_", "-", at most 32) split off. nil for anything else.
    static func parse(_ text: String) -> (literal: IPLiteral, zone: String?)? {
        guard let percent = text.firstIndex(of: "%") else {
            guard let literal = IPLiteral(text) else { return nil }
            return (literal: literal, zone: nil)
        }
        let zone = String(text[text.index(after: percent)...])
        guard (1...32).contains(zone.utf8.count),
              zone.utf8.allSatisfy({ (byte: UInt8) -> Bool in
                  switch byte {
                  case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2E, 0x5F, 0x2D: true
                  default: false
                  }
              }),
              let literal = IPLiteral(String(text[..<percent])), literal.family == .v6 else { return nil }
        return (literal: literal, zone: zone)
    }

    /// "v4" / "v6" for a literal address, nil for anything else (host names, mDNS ".local" names, garbage).
    public static func family(_ text: String) -> IPFamily? { parse(text)?.literal.family }

    /// The one text for an address however it was written: dotted quad, or RFC 5952 IPv6 (lower case, longest
    /// zero run shortened, IPv4-mapped tail dotted), with the zone ID kept. "2001:DB8:0:0::1" and "2001:db8::1"
    /// give the same result, so addresses are compared in this form. nil for anything that is not an address.
    public static func canonical(_ text: String) -> String? {
        guard let parsed = parse(text) else { return nil }
        return parsed.literal.text + (parsed.zone.map { "%" + $0 } ?? "")
    }

    /// Whether the address can be an internet (egress) address, judged on its bytes. Not public: IPv4 0/8,
    /// 10/8, 100.64/10 (CGNAT), 127/8, 169.254/16, 172.16/12, 192.0.0/24, 192.168/16, 198.18/15 and 224/3
    /// (multicast, reserved, broadcast); IPv6 outside global unicast 2000::/3 (::, ::1, IPv4-mapped and
    /// -compatible, NAT64, link-local, site-local, unique-local, multicast) and any address with a zone ID.
    /// Documentation ranges (192.0.2/24, 198.51.100/24, 203.0.113/24, 2001:db8::/32) count as public here: they
    /// never appear on the internet, and tests and review samples use them as stand-ins for public addresses.
    public static func isPublic(_ text: String) -> Bool {
        guard let parsed = parse(text), parsed.zone == nil else { return false }
        let b = parsed.literal.bytes
        guard b.count == 4 else { return b[0] & 0xE0 == 0x20 }
        switch (b[0], b[1], b[2]) {
        case (0, _, _), (10, _, _), (127, _, _), (224...255, _, _): return false
        case (100, 64...127, _), (169, 254, _), (172, 16...31, _), (192, 168, _): return false
        case (192, 0, 0), (198, 18...19, _): return false
        default: return true
        }
    }
}

/// A literal IP address parsed strictly into its 4 or 16 bytes. Accepts only plain dotted-quad IPv4 (no leading
/// zeros, no shortened or numeric forms) and RFC 4291 IPv6 text (optionally with a dotted IPv4 tail); rejects
/// host names, ports, brackets, zone IDs ("%en0") and surrounding spaces.
public struct IPLiteral: Sendable, Hashable {
    public let bytes: [UInt8]

    public init?(_ text: String) {
        let utf8 = Array(text.utf8)
        if utf8.contains(0x3A) {
            guard let bytes = Self.parseV6(text, utf8: utf8) else { return nil }
            self.bytes = bytes
        } else {
            guard let bytes = Self.parseV4(utf8[...]) else { return nil }
            self.bytes = bytes
        }
    }

    /// From raw network-order bytes (4 for IPv4, 16 for IPv6), for example a STUN mapped address.
    init?(bytes: [UInt8]) {
        guard bytes.count == 4 || bytes.count == 16 else { return nil }
        self.bytes = bytes
    }

    public var family: IPFamily { bytes.count == 4 ? .v4 : .v6 }

    /// Canonical text: dotted quad, or RFC 5952 IPv6 (lower case, longest zero run shortened, mapped IPv4 dotted).
    public var text: String {
        if bytes.count == 4 { return bytes.map { String($0) }.joined(separator: ".") }
        if Self.isMapped(bytes) { return "::ffff:" + bytes[12...].map { String($0) }.joined(separator: ".") }
        let groups = (0..<8).map { UInt16(bytes[$0 * 2]) << 8 | UInt16(bytes[$0 * 2 + 1]) }
        var best = (start: -1, length: 0), run = (start: -1, length: 0)
        for (index, group) in groups.enumerated() {
            if group == 0 {
                run = run.start < 0 ? (start: index, length: 1) : (start: run.start, length: run.length + 1)
                if run.length > best.length { best = run }
            } else {
                run = (start: -1, length: 0)
            }
        }
        let hex = groups.map { String($0, radix: 16) }
        guard best.length >= 2 else { return hex.joined(separator: ":") }
        let head = hex[..<best.start].joined(separator: ":")
        let tail = hex[(best.start + best.length)...].joined(separator: ":")
        return head + "::" + tail
    }

    /// A public unicast address: something a speed-test node may be. IPv4 excludes 0/8, 10/8, 100.64/10, 127/8,
    /// 169.254/16, 172.16/12, 192.0.0/24, 192.0.2/24, 192.88.99/24, 192.168/16, 198.18/15, 198.51.100/24,
    /// 203.0.113/24 and 224/3 (multicast, 240/4 reserved, broadcast). IPv6 must be global unicast 2000::/3, which
    /// leaves out ::, ::1, IPv4-compatible ::/96, ULA fc00::/7, link-local fe80::/10, multicast ff00::/8, discard
    /// 100::/64, NAT64 64:ff9b::/96 and SRv6 5f00::/16; within it 2001::/23 (Teredo, benchmarking, ORCHID ...) and
    /// documentation 2001:db8::/32 and 3fff::/20 are excluded. IPv4-mapped (::ffff:0:0/96) and 6to4 (2002::/16)
    /// addresses are judged by the IPv4 address they carry.
    public var isPublicUnicast: Bool {
        if bytes.count == 4 { return Self.isPublicV4(bytes[...]) }
        if Self.isMapped(bytes) { return Self.isPublicV4(bytes[12...]) }
        guard bytes[0] & 0xE0 == 0x20 else { return false }
        let first = UInt16(bytes[0]) << 8 | UInt16(bytes[1]), second = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        if first == 0x2001 && (second < 0x0200 || second == 0x0DB8) { return false }
        if first == 0x2002 { return Self.isPublicV4(bytes[2..<6]) }
        if first == 0x3FFF && second < 0x1000 { return false }
        return true
    }

    private static func isMapped(_ bytes: [UInt8]) -> Bool {
        bytes.count == 16 && bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
    }

    private static func isPublicV4(_ bytes: ArraySlice<UInt8>) -> Bool {
        let b = Array(bytes)
        guard b.count == 4 else { return false }
        switch (b[0], b[1], b[2]) {
        case (0, _, _), (10, _, _), (127, _, _), (224...255, _, _): return false
        case (100, 64...127, _), (169, 254, _), (172, 16...31, _), (192, 168, _): return false
        case (192, 0, 0), (192, 0, 2), (192, 88, 99), (198, 18...19, _), (198, 51, 100), (203, 0, 113): return false
        default: return true
        }
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    private static func isHex(_ byte: UInt8) -> Bool {
        isDigit(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
    }

    /// Exactly four decimal parts 0...255, each without leading zeros.
    private static func parseV4(_ utf8: ArraySlice<UInt8>) -> [UInt8]? {
        let parts = utf8.split(separator: 0x2E, omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [UInt8] = []
        for part in parts {
            guard (1...3).contains(part.count), part.allSatisfy(isDigit) else { return nil }
            if part.count > 1 && part.first == 0x30 { return nil }
            let value = part.reduce(0) { $0 * 10 + Int($1 - 0x30) }
            guard value <= 255 else { return nil }
            out.append(UInt8(value))
        }
        return out
    }

    private static func parseV6(_ text: String, utf8: [UInt8]) -> [UInt8]? {
        guard utf8.count <= 45, utf8.allSatisfy({ isHex($0) || $0 == 0x3A || $0 == 0x2E }) else { return nil }
        let halves = text.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }
        /// 16-bit groups of one side of "::"; only the last item may be a dotted IPv4 address (two groups).
        func groups(_ part: String, allowIPv4Tail: Bool) -> [UInt16]? {
            if part.isEmpty { return [] }
            let items = Array(part.utf8).split(separator: 0x3A, omittingEmptySubsequences: false)
            var out: [UInt16] = []
            for (index, item) in items.enumerated() {
                if allowIPv4Tail && index == items.count - 1 && item.contains(0x2E) {
                    guard let v4 = parseV4(item) else { return nil }
                    out.append(UInt16(v4[0]) << 8 | UInt16(v4[1]))
                    out.append(UInt16(v4[2]) << 8 | UInt16(v4[3]))
                } else {
                    guard (1...4).contains(item.count), item.allSatisfy(isHex) else { return nil }
                    out.append(item.reduce(UInt16(0)) { $0 << 4 | UInt16(hexValue($1)) })
                }
            }
            return out
        }
        let all: [UInt16]
        if halves.count == 1 {
            guard let only = groups(halves[0], allowIPv4Tail: true), only.count == 8 else { return nil }
            all = only
        } else {
            guard let head = groups(halves[0], allowIPv4Tail: false), let tail = groups(halves[1], allowIPv4Tail: true),
                  head.count + tail.count <= 7 else { return nil }
            all = head + Array(repeating: 0, count: 8 - head.count - tail.count) + tail
        }
        return all.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }

    private static func hexValue(_ byte: UInt8) -> UInt8 {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        default: byte - 0x61 + 10
        }
    }
}
