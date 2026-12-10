import Foundation

/// Helpers shared by the site resolvers. Site APIs are only read anonymously: no cookies, tokens,
/// accounts or signatures are sent, and content that needs login, payment, membership or a region is
/// reported with the matching `MediaError` instead of being worked around.
enum SiteJSON {
    static func decode<T: Decodable & Sendable>(_ type: T.Type, from data: Data) throws(MediaError) -> T {
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw .parsingChanged }
    }

    /// Fetches and decodes, mapping transport errors to safe `MediaError`s.
    /// `site` is the resolver's site: its API, page and media hosts share request spacing and throttling (review P2-12).
    static func fetch<T: Decodable & Sendable>(_ type: T.Type, _ url: URL, client: NetworkClient,
                                    context: RequestContext, site: MediaSource) async throws(MediaError) -> T {
        let data: Data
        do { data = try await client.fetchJSON(url, context: context, site: site) } catch { throw MediaError.safe(error) }
        return try decode(T.self, from: data)
    }

    static func url(_ string: String?, hosts: (String) -> Bool) throws(MediaError) -> URL {
        guard let string, let url = URL(string: string), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), hosts(host) else { throw .parsingChanged }
        try URLSafety.validate(url)
        return url
    }

    /// File extension of a media URL path, limited to the formats a variant may declare.
    static func fileExtension(of url: URL, fallback: String) -> String {
        let ext = url.pathExtension.lowercased()
        let normalised = ext == "jpeg" ? "jpg" : ext
        return MediaVariant.extensions.contains(normalised) ? normalised : fallback
    }

    /// Site titles may contain zero-width joiners (emoji sequences), zero-width spaces, BOMs, direction marks, tabs or
    /// newlines; MediaItem rejects control/format characters, which used to fail the whole download as "invalid
    /// input". Line breaks and tabs become spaces, other control/format scalars are dropped, length is bounded to
    /// 400 UTF-8 bytes (whole characters only).
    static func displayTitle(_ text: String?) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in (text ?? "").unicodeScalars {
            if scalar == "\n" || scalar == "\r" || scalar == "\t" { scalars.append(" ") }
            else if !CharacterSet.controlCharacters.contains(scalar) { scalars.append(scalar) }
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        return truncated(cleaned, maxBytes: 400)
    }

    /// The longest prefix of whole characters within `maxBytes` UTF-8 bytes (2026-12-10, review P3-09): counting
    /// characters let titles of many-scalar characters (combining marks) pass `MediaItem`'s 512-byte limit.
    static func truncated(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var result = "", used = 0
        for character in text {
            let size = character.utf8.count
            guard used + size <= maxBytes else { break }
            result.append(character); used += size
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    static func digits(_ text: Substring, maxLength: Int = 20) -> String? {
        guard !text.isEmpty, text.count <= maxLength, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return String(text)
    }
}
