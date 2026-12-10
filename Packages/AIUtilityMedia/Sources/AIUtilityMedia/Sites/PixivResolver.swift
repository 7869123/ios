import Foundation

/// Pixiv artworks through the public web API (`/ajax/illust/...`) without an account. Each page is
/// one item with its original image. R-18 / restricted works and works whose originals are hidden
/// from anonymous visitors fail with `.requiresLogin`. Ugoira yields its original frame archive plus
/// the frame list (file names and millisecond delays) with `.ugoiraToGIF` assembly; the download
/// manager turns it into a GIF through the platform assembler, and refuses it (`unsupportedPlatform`)
/// when none is configured instead of delivering a bare archive as the default result.
actor PixivResolver: MediaResolver {
    nonisolated let source = MediaSource.pixiv
    static let referer = "https://www.pixiv.net/"
    static let maxPages = 64
    private let client: NetworkClient
    private var originals: [MediaItemID: URL] = [:]
    private var frames: [MediaItemID: [UgoiraFrame]] = [:]
    init(client: NetworkClient) { self.client = client }

    nonisolated func canResolve(_ url: URL) -> Bool { Self.artworkID(url) != nil }

    static func artworkID(_ url: URL) -> String? {
        guard URLSafety.source(url) == .pixiv else { return nil }
        let parts = url.path.split(separator: "/")
        if parts == ["member_illust.php"] {
            let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "illust_id" }?.value
            return id.flatMap { SiteJSON.digits(Substring($0), maxLength: 12) }
        }
        // "/artworks/123" or a language prefix such as "/en/artworks/123".
        let tail = parts.count == 3 && (2...5).contains(parts[0].count) && parts[0].allSatisfy({ $0.isLetter || $0 == "-" })
            ? Array(parts.dropFirst()) : Array(parts)
        guard tail.count == 2, tail[0] == "artworks" else { return nil }
        return SiteJSON.digits(tail[1], maxLength: 12)
    }

    /// `body` is read leniently: error responses carry an empty array or object there.
    struct Envelope<Body: Decodable & Sendable>: Decodable, Sendable {
        let error: Bool
        let body: Body?
        enum CodingKeys: String, CodingKey { case error, body }
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            error = try container.decode(Bool.self, forKey: .error)
            body = error ? nil : try container.decodeIfPresent(Body.self, forKey: .body)
        }
    }
    struct Illust: Decodable, Sendable {
        struct URLs: Decodable, Sendable { let original: String? }
        let illustId: String
        let illustTitle: String?
        let illustType: Int
        let xRestrict: Int?
        let pageCount: Int
        let width: Int?
        let height: Int?
        let urls: URLs?
    }
    struct Page: Decodable, Sendable {
        struct URLs: Decodable, Sendable { let original: String? }
        let urls: URLs
        let width: Int?
        let height: Int?
    }
    struct UgoiraMeta: Decodable, Sendable {
        struct Frame: Decodable, Sendable { let file: String; let delay: Int }
        let originalSrc: String?
        let frames: [Frame]
    }

    func resolve(_ url: URL) async throws(MediaError) -> [MediaItem] {
        originals = [:]; frames = [:]
        guard let id = Self.artworkID(url) else { throw .unsupportedSource }
        let context = RequestContext(referer: Self.referer)
        let base = "https://www.pixiv.net/ajax/illust/" + id
        let envelope = try await SiteJSON.fetch(Envelope<Illust>.self, URL(string: base)!, client: client, context: context, site: .pixiv)
        guard !envelope.error, let illust = envelope.body else { throw .notFound }
        guard illust.illustId == id else { throw .parsingChanged }
        if (illust.xRestrict ?? 0) > 0 { throw .requiresLogin }
        guard illust.pageCount >= 1 else { throw .parsingChanged }
        guard illust.pageCount <= Self.maxPages else { throw .resourceLimitExceeded }
        let title = Self.title(illust.illustTitle, id: id)

        if illust.illustType == 2 {
            let meta = try await SiteJSON.fetch(Envelope<UgoiraMeta>.self, URL(string: base + "/ugoira_meta")!,
                                                client: client, context: context, site: .pixiv)
            guard !meta.error, let body = meta.body else { throw .requiresLogin }
            guard !body.frames.isEmpty, body.frames.allSatisfy({ $0.delay > 0 }) else { throw .parsingChanged }
            let archive = try SiteJSON.url(body.originalSrc, hosts: Self.isImageHost)
            let itemID = try MediaItemID(source: .pixiv, value: id + "-ugoira")
            let variant = try MediaVariant(id: "ugoira", kind: .ugoira, qualityLabel: "Ugoira → GIF",
                                           width: illust.width.flatMap(Self.positive), height: illust.height.flatMap(Self.positive),
                                           fileExtension: "gif", requiresAssembly: true)
            var list: [UgoiraFrame] = []
            for frame in body.frames { list.append(try UgoiraFrame(file: frame.file, delayMilliseconds: frame.delay)) }
            guard Set(list.map { $0.file }).count == list.count else { throw .parsingChanged }
            originals[itemID] = archive
            frames[itemID] = list
            return [try MediaItem(id: itemID, title: title, variants: [variant])]
        }

        var pages: [(URL, Int?, Int?)] = []
        if illust.pageCount == 1 {
            guard let original = illust.urls?.original else { throw .requiresLogin }
            pages = [(try SiteJSON.url(original, hosts: Self.isImageHost), illust.width, illust.height)]
        } else {
            let list = try await SiteJSON.fetch(Envelope<[Page]>.self, URL(string: base + "/pages")!, client: client, context: context, site: .pixiv)
            guard !list.error, let body = list.body else { throw .requiresLogin }
            guard body.count == illust.pageCount else { throw .parsingChanged }
            for page in body {
                guard let original = page.urls.original else { throw .requiresLogin }
                pages.append((try SiteJSON.url(original, hosts: Self.isImageHost), page.width, page.height))
            }
        }
        var items: [MediaItem] = []
        for (index, page) in pages.enumerated() {
            let itemID = try MediaItemID(source: .pixiv, value: "\(id)-p\(index)")
            let variant = try MediaVariant(id: "original", kind: .image, qualityLabel: "Original",
                                           width: page.1.flatMap(Self.positive), height: page.2.flatMap(Self.positive),
                                           fileExtension: SiteJSON.fileExtension(of: page.0, fallback: "jpg"))
            let pageTitle = pages.count > 1 ? "\(title) (\(index + 1)/\(pages.count))" : title
            items.append(try MediaItem(id: itemID, title: pageTitle, variants: [variant]))
            originals[itemID] = page.0
        }
        return items
    }

    func prepare(item: MediaItem, variantID: String, options: SiteOptions) async throws(MediaError) -> MediaTransferPlan {
        guard let url = originals[item.id], let variant = item.variants.first(where: { $0.id == variantID }) else {
            throw .invalidSelection
        }
        let component = try MediaComponent(id: variant.kind == .ugoira ? "archive" : "file", url: url,
                                           context: RequestContext(referer: Self.referer),
                                           contentVersion: Self.contentVersion(url), hosts: .pixivImage)
        if variant.kind == .ugoira {
            return try MediaTransferPlan(itemID: item.id, variant: variant,
                                         effectiveOptions: options.effective(source: .pixiv, ugoira: true), components: [component],
                                         assembly: .ugoiraToGIF(keepOriginalArchive: options.pixiv.keepUgoiraArchive),
                                         ugoiraFrames: frames[item.id] ?? [])
        }
        return try MediaTransferPlan(itemID: item.id, variant: variant, effectiveOptions: options.effective(source: .pixiv),
                                     components: [component])
    }

    static func isImageHost(_ host: String) -> Bool { host == "i.pximg.net" }
    /// Trusted content version of an original image or Ugoira archive (2026-12-09): pximg paths carry the time the
    /// work was last changed (`/img/YYYY/MM/DD/hh/mm/ss/<file>`), and replacing a page changes it. Any other shape: nil.
    static func contentVersion(_ url: URL) -> String? {
        let parts = url.path.split(separator: "/").map(String.init)
        guard url.host == "i.pximg.net", let img = parts.firstIndex(of: "img"), img >= 1, parts.count == img + 8 else { return nil }
        let stamp = parts[(img + 1)...(img + 6)], lengths = [4, 2, 2, 2, 2, 2]
        guard zip(stamp, lengths).allSatisfy({ part, length in part.count == length && part.allSatisfy(\.isASCII) && part.allSatisfy(\.isNumber) }),
              let file = parts.last, !file.isEmpty else { return nil }
        return "pixiv:" + parts[img...].joined(separator: "/")
    }

    static func positive(_ value: Int) -> Int? { value > 0 && value <= 100_000 ? value : nil }
    static func title(_ text: String?, id: String) -> String {
        let cleaned = SiteJSON.displayTitle(text)
        return cleaned.isEmpty ? "Pixiv \(id)" : cleaned
    }
}
