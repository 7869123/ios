import Foundation

/// Bilibili videos through the public web API without an account. One part (分 P) per link: `?p=N`
/// or the first part. The download is the single progressive MP4 the public player API offers to
/// anonymous visitors (`fnval=1`, usually up to 480p/720p), so no audio/video assembly is needed.
/// Higher qualities, paid, member-only, region-locked or hidden videos are not worked around: they
/// fail with `.requiresLogin` / `.accessRestricted(...)` / `.notFound`.
actor BilibiliResolver: MediaResolver {
    nonisolated let source = MediaSource.bilibili
    static let referer = "https://www.bilibili.com/"
    private let client: NetworkClient
    private var parts: [MediaItemID: (bvid: String, cid: Int)] = [:]
    init(client: NetworkClient) { self.client = client }

    enum VideoID: Equatable { case bvid(String), aid(String) }

    nonisolated func canResolve(_ url: URL) -> Bool { Self.videoID(url) != nil }

    static func videoID(_ url: URL) -> VideoID? {
        guard URLSafety.source(url) == .bilibili, url.host?.lowercased() != "b23.tv" else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 2, parts[0] == "video" else { return nil }
        let value = parts[1]
        if value.hasPrefix("BV"), value.count == 12, value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
            return .bvid(String(value))
        }
        if value.lowercased().hasPrefix("av"), let digits = SiteJSON.digits(value.dropFirst(2), maxLength: 19) {
            return .aid(digits)
        }
        return nil
    }

    /// The part a link names with `?p=N`, 1 when it names none. A `p` that is present but not a whole number in
    /// 1...1000 (empty, zero, negative, letters) is the user's explicit choice that cannot be honoured: it fails with
    /// `invalidInput` instead of silently downloading part 1 (2026-12-10, review P2-09).
    static func requestedPart(_ url: URL) throws(MediaError) -> Int {
        guard let item = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "p" }) else {
            return 1
        }
        guard let digits = SiteJSON.digits(Substring(item.value ?? ""), maxLength: 4), let part = Int(digits),
              (1...1000).contains(part) else { throw .invalidInput }
        return part
    }

    /// `data` is only decoded for code 0; error responses may carry null or unrelated objects.
    struct Envelope<Body: Decodable & Sendable>: Decodable, Sendable {
        let code: Int
        let data: Body?
        enum CodingKeys: String, CodingKey { case code, data }
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            code = try container.decode(Int.self, forKey: .code)
            data = code == 0 ? try container.decodeIfPresent(Body.self, forKey: .data) : nil
        }
    }
    struct View: Decodable, Sendable {
        struct Part: Decodable, Sendable { let cid: Int; let page: Int; let part: String?; let duration: Int? }
        let bvid: String
        let title: String?
        let pages: [Part]
    }
    struct PlayURL: Decodable, Sendable {
        struct Segment: Decodable, Sendable { let url: String; let size: Int64?; let backup_url: [String]? }
        let durl: [Segment]?
        let is_preview: Int?
    }

    /// Public API codes (anything else is treated as a changed format, never as success).
    static func error(for code: Int) -> MediaError {
        switch code {
        case -404, 62002, 62004: .notFound
        case -403, 62012: .accessRestricted(.permission)
        case -10403: .accessRestricted(.region)
        case -101: .requiresLogin
        case -412, -509, -799: .rateLimited(retryAfter: nil)
        case -400: .invalidURL
        default: .parsingChanged
        }
    }

    func resolve(_ url: URL) async throws(MediaError) -> [MediaItem] {
        parts = [:]
        guard let id = Self.videoID(url) else { throw .unsupportedSource }
        let wanted = try Self.requestedPart(url) // Checked before any request.
        let query: String
        switch id {
        case .bvid(let value): query = "bvid=" + value
        case .aid(let value): query = "aid=" + value
        }
        let view = try await SiteJSON.fetch(Envelope<View>.self,
                                            URL(string: "https://api.bilibili.com/x/web-interface/view?" + query)!,
                                            client: client, context: RequestContext(referer: Self.referer), site: .bilibili)
        guard view.code == 0 else { throw Self.error(for: view.code) }
        guard let data = view.data, !data.pages.isEmpty, data.bvid.hasPrefix("BV"), data.bvid.count == 12 else {
            throw .parsingChanged
        }
        if case .bvid(let value) = id, value != data.bvid { throw .parsingChanged }
        guard let part = data.pages.first(where: { $0.page == wanted }) else { throw .notFound }
        guard part.cid > 0 else { throw .parsingChanged }
        let itemID = try MediaItemID(source: .bilibili, value: "\(data.bvid)-p\(part.page)")
        let variant = try MediaVariant(id: "mp4", kind: .video, qualityLabel: "MP4", fileExtension: "mp4")
        var title = SiteJSON.displayTitle(data.title)
        if title.isEmpty { title = data.bvid }
        let name = SiteJSON.displayTitle(part.part)
        if data.pages.count > 1, !name.isEmpty { title += " · P\(part.page) " + name }
        title = SiteJSON.truncated(title, maxBytes: 480)
        parts[itemID] = (data.bvid, part.cid)
        return [try MediaItem(id: itemID, title: title, variants: [variant])]
    }

    func prepare(item: MediaItem, variantID: String, options: SiteOptions) async throws(MediaError) -> MediaTransferPlan {
        guard let part = parts[item.id], let variant = item.variants.first(where: { $0.id == variantID }), variant.id == "mp4" else {
            throw .invalidSelection
        }
        let url = URL(string: "https://api.bilibili.com/x/player/playurl?bvid=\(part.bvid)&cid=\(part.cid)&qn=64&fnval=1&fnver=0&platform=html5")!
        let play = try await SiteJSON.fetch(Envelope<PlayURL>.self, url, client: client, context: RequestContext(referer: Self.referer),
                                            site: .bilibili)
        guard play.code == 0 else { throw Self.error(for: play.code) }
        guard let data = play.data else { throw .parsingChanged }
        // A preview means the full video needs payment or membership.
        if (data.is_preview ?? 0) != 0 { throw .accessRestricted(.payment) }
        guard let segments = data.durl, !segments.isEmpty else { throw .parsingChanged }
        // Several segments would need joining; not supported rather than delivering a partial video.
        guard segments.count == 1 else { throw .unsupportedFormat }
        // Some networks (e.g. outside mainland China) get a primary address on a host outside the list;
        // the player API also lists backups, used when the primary one is not acceptable. The next acceptable ones
        // (at most two) are tried within the same attempt when the transfer from the one before fails (review P3-08).
        var candidates: [URL] = []
        for text in [segments[0].url] + (segments[0].backup_url ?? []) {
            guard let address = try? SiteJSON.url(text, hosts: Self.isVideoHost), !candidates.contains(address) else { continue }
            candidates.append(address)
        }
        guard let media = candidates.first else { throw .parsingChanged }
        let alternates = Array(candidates.dropFirst().prefix(MediaComponent.maxAlternates))
        let size = segments[0].size.flatMap { $0 > 0 ? $0 : nil }
        let sized = try MediaVariant(id: variant.id, kind: .video, qualityLabel: variant.qualityLabel,
                                     estimatedBytes: size, fileExtension: "mp4")
        // The plan carries the size the player API reported, for the free-space check. That it is the exact byte
        // count of the file is not verified against the live site, so it only fails a download when the CDN's own
        // Content-Length / Content-Range total states the same number (review P2-11, `statedSizeMismatch`).
        let component = try MediaComponent(id: "file", url: media, context: RequestContext(referer: Self.referer),
                                           hosts: .bilibiliVideo, alternates: alternates, statedBytes: size)
        return try MediaTransferPlan(itemID: item.id, variant: sized, effectiveOptions: options.effective(source: .bilibili),
                                     components: [component])
    }

    static func isVideoHost(_ host: String) -> Bool {
        host.hasSuffix(".bilivideo.com") || host.hasSuffix(".bilivideo.cn") || host.hasSuffix(".hdslb.com")
            // Bilibili's own overseas mirrors on Akamai (upos-…-mirrorakam.akamaized.net), not every Akamai customer.
            || (host.hasSuffix("-mirrorakam.akamaized.net") && host.hasPrefix("upos-"))
    }
}
