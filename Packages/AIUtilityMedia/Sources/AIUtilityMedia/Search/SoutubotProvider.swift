import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 搜图 Bot 酱 (soutubot.moe). Uses the same request its web page sends: `POST /api/search` with a
/// multipart form (`file`, `factor`, `metadata_mode`, `top_k`), no account, cookie, key or signature.
/// This endpoint is not documented as a public API: its shape was taken from the web page's own
/// request, so any unexpected response is `.parsingChanged` and the feature is labelled untested.
/// `similarity` carries the site's own score, which is not a percentage.
public struct SoutubotProvider: ReverseImageSearchProvider {
    public let service = ReverseSearchService.soutubot
    static let endpoint = URL(string: "https://soutubot.moe/api/search")!
    static let maxResponseBytes = 4 * 1_048_576
    private let transport: any SearchUploadTransport
    private let strict: Bool
    private let perLibrary: Int
    private let maxResults: Int

    /// `strict` matches the web page's strict mode (factor 1.4 instead of 1.2).
    public init(strict: Bool = false, perLibrary: Int = 5, maxResults: Int = 12) {
        self.init(transport: URLSessionSearchTransport(), strict: strict, perLibrary: perLibrary, maxResults: maxResults)
    }
    init(transport: any SearchUploadTransport, strict: Bool = false, perLibrary: Int = 5, maxResults: Int = 12) {
        self.transport = transport; self.strict = strict
        self.perLibrary = min(50, max(1, perLibrary)); self.maxResults = min(50, max(1, maxResults))
    }

    public func search(image: Data) async throws(MediaError) -> ReverseSearchResult {
        guard !image.isEmpty else { throw .invalidInput }
        guard image.count <= SauceNAOProvider.maxUploadBytes else { throw .resourceLimitExceeded }
        guard let format = SauceNAOProvider.imageFormat(image) else { throw .unsupportedFormat }
        guard !Task.isCancelled else { throw .cancelled }
        let (request, body) = makeRequest(image: image, ext: format.ext, mime: format.mime)
        let reply: SearchReply
        do { reply = try await transport.post(request, body: body, maxResponseBytes: Self.maxResponseBytes) }
        catch let error as MediaError { throw error }
        catch { throw MediaError.safe(error) }
        guard !Task.isCancelled else { throw .cancelled }
        return try parseReply(status: reply.status, data: reply.body)
    }

    /// The exact request the web page sends (also used by the live diagnostics).
    func makeRequest(image: Data, ext: String, mime: String) -> (URLRequest, Data) {
        let form = MultipartForm(fields: [("factor", strict ? "1.4" : "1.2"), ("metadata_mode", "display"),
                                          ("top_k", String(perLibrary))],
                                 file: (name: "file", fileName: "image.\(ext)", mime: mime, data: image))
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        request.setValue("AIUtility/1.0", forHTTPHeaderField: "User-Agent")
        return (request, form.body)
    }

    /// Matches only, for diagnostics; the app uses `parseReply`, which also reports partial answers.
    func parse(status: Int, data: Data) throws(MediaError) -> [ReverseSearchMatch] {
        try parseReply(status: status, data: data).matches
    }

    /// `status` "ok" with a `results` list is a complete answer (an empty list really means no matches). "partial",
    /// `partial: true` or a failed entry in `api_results` keeps the matches but marks the answer incomplete; when
    /// every listed source failed and nothing came back it is a service error, not "no matches". A missing
    /// `results` list or an unknown status is a changed format.
    func parseReply(status: Int, data: Data) throws(MediaError) -> ReverseSearchResult {
        switch status {
        case 200: break
        case 400, 415, 422: throw .unsupportedFormat
        case 403: throw .accessRestricted(.permission)
        case 413: throw .resourceLimitExceeded
        case 429: throw .rateLimited(retryAfter: nil)
        case 500...599: throw .network
        default: throw .parsingChanged
        }
        let response: SoutubotResponse
        do { response = try JSONDecoder().decode(SoutubotResponse.self, from: data) } catch { throw .parsingChanged }
        guard response.status == "ok" || response.status == "partial" else {
            throw response.results == nil ? .parsingChanged : .network
        }
        guard let results = response.results else { throw .parsingChanged }
        let sources = response.api_results ?? []
        let failedSources = sources.filter { !Self.answered($0.status) }.count
        let complete = response.status == "ok" && response.partial != true && failedSources == 0
        if results.isEmpty, !sources.isEmpty, failedSources == sources.count { throw .network }
        var matches: [ReverseSearchMatch] = []
        for hit in results {
            guard let match = Self.match(hit) else { continue }
            matches.append(match)
            if matches.count == 200 { break } // Bound the work; the response order is not guaranteed best-first.
        }
        // Sort before cutting to maxResults, so a high score late in the response is not dropped.
        return ReverseSearchResult(matches: Array(matches.sorted { ($0.similarity ?? 0) > ($1.similarity ?? 0) }.prefix(maxResults)),
                                   isComplete: complete)
    }

    /// Source statuses that mean the source answered (with or without matches).
    private static func answered(_ status: String?) -> Bool {
        guard let status = status?.lowercased() else { return true }
        return ["ok", "success", "empty", "no_result", "no_results"].contains(status)
    }

    /// One hit can list several path segments (for example a work and the gallery or chapter it belongs to). All of
    /// them are used: links are merged in segment order without duplicates; title, author, source name and thumbnail
    /// come from the first segment that has them.
    private static func match(_ hit: SoutubotResponse.Hit) -> ReverseSearchMatch? {
        let segments = Array((hit.path_segments ?? []).prefix(8))
        guard !segments.isEmpty else { return nil }
        var linkTexts: [String?] = []
        for segment in segments {
            linkTexts += [segment.source_url, segment.page_url, segment.chapter_url, segment.metadata?.post?.post_url]
            linkTexts += (segment.metadata?.mirrors ?? []).map { $0.post_url }
        }
        var links: [URL] = []
        for text in linkTexts.compactMap({ $0 }) {
            guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  url.host != nil, !links.contains(url) else { continue }
            links.append(url)
            if links.count == 8 { break }
        }
        func first<T>(_ value: (SoutubotResponse.Hit.Segment) -> T?) -> T? {
            for segment in segments { if let found = value(segment) { return found } }
            return nil
        }
        let author: String? = first { segment in
            let creators = (segment.metadata?.creators ?? []).compactMap { $0.name }
            let artists = (segment.metadata?.tags?.artists ?? []).compactMap { $0.text }
            return SauceNAOProvider.clean((creators.isEmpty ? artists : creators).prefix(4).joined(separator: ", "))
        }
        let thumbnail: URL? = first { segment in
            guard let url = segment.thumbnail_url.flatMap(URL.init(string:)), url.scheme?.lowercased() == "https" else { return nil }
            return url
        }
        let sourceName: String? = first { segment in SauceNAOProvider.clean(segment.metadata?.source?.name) }
        let sourceKey: String? = first { segment in SauceNAOProvider.clean(segment.source_key) }
        let title: String? = first { segment in SauceNAOProvider.clean(segment.metadata?.title?.primary) }
        return ReverseSearchMatch(service: .soutubot, similarity: hit.score.flatMap { $0.isFinite ? $0 : nil },
                                  indexName: sourceName ?? sourceKey ?? "搜图 Bot 酱",
                                  title: title, author: author, links: links, thumbnail: thumbnail)
    }
}

/// Only the fields the app shows; everything else in the response is ignored.
private struct SoutubotResponse: Decodable {
    struct Hit: Decodable {
        struct Segment: Decodable {
            struct Metadata: Decodable {
                struct Source: Decodable { let name: String? }
                struct Title: Decodable { let primary: String? }
                struct Creator: Decodable { let name: String? }
                struct Post: Decodable { let post_url: String? }
                struct Tags: Decodable {
                    struct Tag: Decodable { let text: String? }
                    let artists: [Tag]?
                }
                let source: Source?
                let title: Title?
                let creators: [Creator]?
                let post: Post?
                let mirrors: [Post]?
                let tags: Tags?
            }
            let source_key: String?
            let metadata: Metadata?
            let thumbnail_url: String?
            let source_url: String?
            let page_url: String?
            let chapter_url: String?
        }
        let score: Double?
        let path_segments: [Segment]?
    }
    struct APIResult: Decodable {
        let status: String?
        private enum CodingKeys: String, CodingKey { case status }
        init(from decoder: any Decoder) throws {
            status = try? decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .status)
        }
    }
    let status: String?
    let partial: Bool?
    let api_results: [APIResult]?
    let results: [Hit]?

    private enum CodingKeys: String, CodingKey { case status, partial, api_results, results }
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        status = try container.decodeIfPresent(String.self, forKey: .status)
        results = try container.decodeIfPresent([Hit].self, forKey: .results)
        // The completeness hints are read leniently: an unexpected shape there means nothing is known about partial
        // failures, not that the whole answer (and its matches) is unreadable.
        partial = try? container.decodeIfPresent(Bool.self, forKey: .partial)
        api_results = try? container.decodeIfPresent([APIResult].self, forKey: .api_results)
    }
}

/// multipart/form-data body with text fields and one file.
struct MultipartForm {
    let boundary: String
    let body: Data
    var contentType: String { "multipart/form-data; boundary=\(boundary)" }
    init(fields: [(String, String)], file: (name: String, fileName: String, mime: String, data: Data)) {
        var body = Data()
        let boundary = "AIUtility-" + UUID().uuidString
        self.boundary = boundary
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(file.name)\"; filename=\"\(file.fileName)\"\r\n".utf8))
        body.append(Data("Content-Type: \(file.mime)\r\n\r\n".utf8))
        body.append(file.data)
        body.append(Data("\r\n".utf8))
        for (name, value) in fields {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        self.body = body
    }
}
