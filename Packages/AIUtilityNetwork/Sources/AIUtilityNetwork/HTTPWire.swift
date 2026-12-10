import Foundation

/// Hand-written HTTP/1.1 over a raw TCP connection, for the China Academy of ICT test nodes: they speak plain
/// HTTP on an IP address and port, which URLSession (App Transport Security) would refuse, and the measuring
/// code needs exact control of headers and byte counts.
public enum HTTPWire {
    public struct Response: Sendable, Equatable {
        public let status: Int
        /// Header names in lower case.
        public let headers: [String: String]
        public let body: Data
        public init(status: Int, headers: [String: String] = [:], body: Data) {
            self.status = status; self.headers = headers; self.body = body
        }
    }

    /// Request bytes: request line, headers in the given order, blank line, then the body (if any).
    public static func request(_ method: String, _ target: String, headers: [(String, String)], body: Data = Data()) -> Data {
        var text = method + " " + target + " HTTP/1.1\r\n"
        for (name, value) in headers { text += name + ": " + value + "\r\n" }
        text += "\r\n"
        return Data(text.utf8) + body
    }

    /// Offset just past the blank line that ends the header block, if it has arrived.
    public static func headerEnd(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for index in 0...(bytes.count - 4)
        where bytes[index] == 13 && bytes[index + 1] == 10 && bytes[index + 2] == 13 && bytes[index + 3] == 10 {
            return index + 4
        }
        return nil
    }

    /// Status code from "HTTP/1.1 200 OK".
    public static func status(ofHead head: [UInt8]) -> Int? {
        let line = String(decoding: head.prefix { $0 != 13 && $0 != 10 }, as: UTF8.self)
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let code = Int(parts[1]), (100...599).contains(code) else { return nil }
        return code
    }

    /// A complete response read until the server closed the connection (`Connection: close`).
    public static func parse(_ data: Data) -> Response? {
        let bytes = [UInt8](data)
        guard let end = headerEnd(bytes), let code = status(ofHead: Array(bytes[..<end])) else { return nil }
        var headers: [String: String] = [:]
        let head = String(decoding: bytes[..<end], as: UTF8.self)
        for line in head.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var body = Array(bytes[end...])
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            guard let decoded = dechunk(body) else { return nil }
            body = decoded
        } else if let length = headers["content-length"].flatMap({ Int($0) }) {
            guard length >= 0, body.count >= length else { return nil }
            body = Array(body.prefix(length))
        }
        return Response(status: code, headers: headers, body: Data(body))
    }

    /// Chunked transfer coding (RFC 9112 7.1): hex size line (optional extensions after ";"), exactly that many data
    /// bytes followed by CRLF, ..., then a zero-size chunk, optional trailer lines and the empty line that ends the
    /// message. Anything else (a size that is not plain hex, data running past the end, a missing CRLF after the data,
    /// no final empty line) makes the whole body invalid. Lengths are compared with what is left, never added, so no
    /// declared size can overflow.
    static func dechunk(_ bytes: [UInt8]) -> [UInt8]? {
        /// Offset of the CR of the first CRLF at or after `start`, nil when no complete line is there.
        func lineEnd(from start: Int) -> Int? {
            var end = start
            while end + 1 < bytes.count {
                if bytes[end] == 13 && bytes[end + 1] == 10 { return end }
                end += 1
            }
            return nil
        }
        var out: [UInt8] = [], index = 0
        while true {
            guard let end = lineEnd(from: index) else { return nil }
            let line = String(decoding: bytes[index..<end], as: UTF8.self)
            let sizeText = (line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "")
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            // At most 15 hex digits: below 2^60, so the value always fits.
            guard (1...15).contains(sizeText.count), sizeText.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let size = Int(sizeText, radix: 16) else { return nil }
            index = end + 2
            if size == 0 {
                // Trailer fields (ignored), then the empty line.
                while true {
                    guard let trailerEnd = lineEnd(from: index) else { return nil }
                    if trailerEnd == index { return out }
                    index = trailerEnd + 2
                }
            }
            // The data and its CRLF must both be there.
            guard bytes.count - index >= 2, size <= bytes.count - index - 2 else { return nil }
            out += bytes[index..<(index + size)]
            index += size
            guard bytes[index] == 13, bytes[index + 1] == 10 else { return nil }
            index += 2
        }
    }
}

/// A response body read under a byte limit and an overall deadline (N08): a declared length over the limit is refused
/// before anything is read, the body arrives in pieces and reading stops as soon as one more piece would pass the
/// limit (peak memory stays near the limit, not at whatever the server sends), and `withDeadline` bounds the whole
/// exchange, not only the gaps between packets.
enum BoundedBody {
    /// Reads `next` until it returns nil. Throws `.unexpectedResponse` when `declaredLength` or the bytes read would
    /// exceed `limit`; `next` is not called again after that.
    static func collect(limit: Int, declaredLength: Int64? = nil, next: () async throws -> Data?) async throws -> Data {
        if let declaredLength, declaredLength > Int64(limit) { throw NetworkToolError.unexpectedResponse }
        var body = Data()
        while let chunk = try await next() {
            guard chunk.count <= limit - body.count else { throw NetworkToolError.unexpectedResponse }
            body.append(chunk)
        }
        return body
    }

    /// Runs `operation`, or throws `.timeout` once `seconds` have passed and cancels it (the operation must end when
    /// cancelled: URLSession byte streams and the raw TCP waits do).
    static func withDeadline<T: Sendable>(seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let nanoseconds = UInt64((seconds.isFinite ? min(max(0, seconds), 3_600) : 3_600) * 1_000_000_000)
        return try await withThrowingTaskGroup(of: T.self, returning: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: nanoseconds)
                throw NetworkToolError.timeout
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw NetworkToolError.timeout }
            return first
        }
    }
}

#if canImport(Darwin)
extension BoundedBody {
    /// GET through its own ephemeral URLSession (no cookies, no cache). The status must pass `accepts`; the body is
    /// limited to `limit` bytes and the request is cancelled as soon as it would pass it; connecting, headers and
    /// body together end after `seconds` (resource timeout and `withDeadline`).
    static func fetch(_ request: URLRequest, limit: Int, seconds: TimeInterval,
                      accepts: @escaping @Sendable (Int) -> Bool) async throws -> Data {
        try await withDeadline(seconds: seconds) {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = seconds; configuration.timeoutIntervalForResource = seconds
            configuration.urlCache = nil; configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
            let session = URLSession(configuration: configuration)
            // Cancels whatever is still running (a body past the limit, the deadline): nothing reads on afterwards.
            defer { session.invalidateAndCancel() }
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw NetworkToolError.unexpectedResponse }
            guard accepts(http.statusCode) else { throw NetworkToolError.httpStatus(http.statusCode) }
            let declared = http.expectedContentLength
            var iterator = bytes.makeAsyncIterator()
            return try await collect(limit: limit, declaredLength: declared >= 0 ? declared : nil) {
                var chunk = Data()
                while chunk.count < 4_096, let byte = try await iterator.next() { chunk.append(byte) }
                return chunk.isEmpty ? nil : chunk
            }
        }
    }
}
#endif
