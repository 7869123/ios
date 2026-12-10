import Foundation

public enum MediaError: Error, Codable, Sendable, Equatable {
    public enum Restriction: String, Codable, Sendable { case membership, payment, region, drm, permission }
    case invalidInput, invalidURL, unsupportedSource, invalidSelection, invalidState
    case notFound, outputMissing, requiresLogin, notConfigured
    case accessRestricted(Restriction)
    case rateLimited(retryAfter: TimeInterval?)
    case network, timeout, storageFull, storageUnavailable
    case parsingChanged, unsupportedFormat, unsupportedPlatform
    case resourceLimitExceeded, integrityMismatch, cleanupFailed, cancelled

    static func safe(_ error: any Error) -> MediaError {
        if let value = error as? MediaError { return value }
        if error is CancellationError { return .cancelled }
        if let value = error as? URLError {
            if value.code == .cancelled { return .cancelled }
            if value.code == .timedOut { return .timeout }
            if value.code == .userAuthenticationRequired || value.code == .userCancelledAuthentication { return .requiresLogin }
            if [URLError.Code.serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired].contains(value.code) {
                return .accessRestricted(.permission)
            }
            return .network
        }
        let value = error as NSError
        if value.domain == NSCocoaErrorDomain {
            if value.code == CocoaError.Code.fileWriteOutOfSpace.rawValue { return .storageFull }
            return .storageUnavailable
        }
        return .network
    }
}

public enum MediaSource: String, Codable, Sendable, CaseIterable { case bilibili, x, pixiv, direct }

public struct MediaItemID: Codable, Sendable, Hashable {
    public let source: MediaSource
    public let value: String
    public init(source: MediaSource, value: String) throws(MediaError) {
        guard !value.isEmpty, value.utf8.count <= 256,
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { throw .invalidInput }
        self.source = source; self.value = value
    }
}

public struct MediaVariant: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable { case image, video, audio, ugoira }
    public let id: String
    public let kind: Kind
    public let qualityLabel: String
    public let width: Int?
    public let height: Int?
    public let estimatedBytes: Int64?
    public let fileExtension: String
    public let requiresAssembly: Bool
    public init(id: String, kind: Kind, qualityLabel: String, width: Int? = nil, height: Int? = nil,
                estimatedBytes: Int64? = nil, fileExtension: String, requiresAssembly: Bool = false) throws(MediaError) {
        guard !id.isEmpty, id.utf8.count <= 256, qualityLabel.utf8.count <= 256,
              width.map({ $0 > 0 && $0 <= 100_000 }) ?? true,
              height.map({ $0 > 0 && $0 <= 100_000 }) ?? true,
              estimatedBytes.map({ $0 > 0 }) ?? true,
              Self.extensions.contains(fileExtension) else { throw .invalidInput }
        self.id = id; self.kind = kind; self.qualityLabel = qualityLabel
        self.width = width; self.height = height; self.estimatedBytes = estimatedBytes
        self.fileExtension = fileExtension; self.requiresAssembly = requiresAssembly
    }
    static let extensions: Set<String> = ["jpg", "png", "gif", "webp", "mp4", "mov", "webm", "mp3", "wav", "ogg", "zip", "json"]
    func validate() throws(MediaError) {
        _ = try MediaVariant(id: id, kind: kind, qualityLabel: qualityLabel, width: width, height: height,
                             estimatedBytes: estimatedBytes, fileExtension: fileExtension, requiresAssembly: requiresAssembly)
    }
}

public struct MediaItem: Sendable, Identifiable {
    public let id: MediaItemID
    public let title: String
    public let variants: [MediaVariant]
    public init(id: MediaItemID, title: String, variants: [MediaVariant]) throws(MediaError) {
        guard !variants.isEmpty, variants.count <= 64, title.utf8.count <= 512,
              !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              Set(variants.map(\.id)).count == variants.count else { throw .invalidInput }
        _ = try MediaItemID(source: id.source, value: id.value)
        for variant in variants { try variant.validate() }
        self.id = id; self.title = title; self.variants = variants
    }
}

public enum MediaSelection: Sendable, Hashable, Codable {
    case automatic
    case variant(itemID: MediaItemID, variantID: String)
}

public struct SiteOptions: Sendable, Hashable, Codable {
    public var bilibili: BilibiliOptions
    public var pixiv: PixivOptions
    public init(bilibili: BilibiliOptions = .init(), pixiv: PixivOptions = .init()) {
        self.bilibili = bilibili; self.pixiv = pixiv
    }
    enum CodingKeys: String, CodingKey { case bilibili, pixiv }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        bilibili = try values.decodeIfPresent(BilibiliOptions.self, forKey: .bilibili) ?? .init()
        pixiv = try values.decodeIfPresent(PixivOptions.self, forKey: .pixiv) ?? .init()
    }
    func effective(source: MediaSource, ugoira: Bool = false) -> SiteOptions {
        SiteOptions(bilibili: source == .bilibili ? bilibili : .init(),
                    pixiv: source == .pixiv && ugoira ? pixiv : .init())
    }
}

public struct BilibiliOptions: Sendable, Hashable, Codable {
    public var allParts: Bool
    public init(allParts: Bool = false) { self.allParts = allParts }
    enum CodingKeys: String, CodingKey { case allParts }
    public init(from decoder: any Decoder) throws {
        allParts = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Bool.self, forKey: .allParts) ?? false
    }
}

public struct PixivOptions: Sendable, Hashable, Codable {
    public var keepUgoiraArchive: Bool
    public init(keepUgoiraArchive: Bool = false) { self.keepUgoiraArchive = keepUgoiraArchive }
    enum CodingKeys: String, CodingKey { case keepUgoiraArchive }
    public init(from decoder: any Decoder) throws {
        keepUgoiraArchive = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Bool.self, forKey: .keepUgoiraArchive) ?? false
    }
}

public enum MediaAssembly: Sendable, Equatable {
    case passthrough, muxAudioVideo, ugoiraToGIF(keepOriginalArchive: Bool)
}

/// One Ugoira frame: the file name inside the frame archive and its original delay.
public struct UgoiraFrame: Sendable, Hashable, Codable {
    public let file: String
    public let delayMilliseconds: Int
    public init(file: String, delayMilliseconds: Int) throws(MediaError) {
        guard !file.isEmpty, file.utf8.count <= 255, !file.contains("/"), !file.contains("\\"), file != "..",
              delayMilliseconds > 0, delayMilliseconds <= 600_000 else { throw .invalidInput }
        self.file = file; self.delayMilliseconds = delayMilliseconds
    }
}

/// Post-download processing (for example Ugoira frames to GIF), supplied by the platform layer
/// (`AIUtilityMediaApple.UgoiraAssembler`). Inputs are the downloaded component files in plan order,
/// already size- and type-checked; the result must be a new file inside `outputDirectory`.
public protocol MediaAssembler: Sendable {
    func assemble(_ job: AssemblyJob) async throws(MediaError) -> AssemblyResult
}

public struct AssemblyJob: Sendable {
    public let assembly: MediaAssembly
    public let inputs: [URL]
    public let ugoiraFrames: [UgoiraFrame]
    public let outputDirectory: URL
    public let maxOutputBytes: Int64
    public init(assembly: MediaAssembly, inputs: [URL], ugoiraFrames: [UgoiraFrame], outputDirectory: URL, maxOutputBytes: Int64) {
        self.assembly = assembly; self.inputs = inputs; self.ugoiraFrames = ugoiraFrames
        self.outputDirectory = outputDirectory; self.maxOutputBytes = maxOutputBytes
    }
}

public struct AssemblyResult: Sendable {
    public let file: URL
    public let fileExtension: String
    public init(file: URL, fileExtension: String) { self.file = file; self.fileExtension = fileExtension }
}

/// Sensitive requests are memory-only and never participate in reflection/logging.
public struct MediaComponent: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let id: String
    private let url: URL
    private let context: RequestContext
    /// Identifier the site guarantees to change whenever the bytes behind this component change (2026-12-09), set
    /// only by resolvers that know such an identifier. A saved part is reused, and a task deduplicated, only when every
    /// component has one and it is unchanged; the request address, dimensions and stated size alone never prove that.
    public let contentVersion: String?
    /// Hosts the site serves this component from (2026-12-10, review P2-10): every redirect hop must stay on them.
    private let hosts: MediaHosts?
    /// Other addresses of the same bytes the site listed (Bilibili backup CDNs), tried in order within one attempt
    /// when the address before them fails to transfer (review P3-08). At most `maxAlternates`.
    private let alternates: [URL]
    /// Byte count the site's API stated for this component (Bilibili `durl.size`; review P2-11), nil when none.
    /// Not verified against the live site, so on its own it never fails a download: it is enforced only when the HTTP
    /// response itself declares the same total (`DownloadManager.statedSizeMismatch`).
    let statedBytes: Int64?
    static let maxAlternates = 2
    public init(id: String, url: URL, contentVersion: String? = nil) throws(MediaError) {
        try self.init(id: id, url: url, context: .none, contentVersion: contentVersion)
    }
    init(id: String, url: URL, context: RequestContext, contentVersion: String? = nil, hosts: MediaHosts? = nil,
         alternates: [URL] = [], statedBytes: Int64? = nil) throws(MediaError) {
        try URLSafety.validate(url)
        guard !id.isEmpty, id.count <= 128, alternates.count <= Self.maxAlternates, statedBytes.map({ $0 > 0 }) ?? true else {
            throw .invalidInput
        }
        if let contentVersion { guard !contentVersion.isEmpty, contentVersion.count <= 256 else { throw .invalidInput } }
        for address in [url] + alternates {
            try URLSafety.validate(address)
            if let hosts { guard hosts.allows(address.host?.lowercased() ?? "") else { throw .invalidInput } }
        }
        self.id = id; self.url = url; self.context = context; self.contentVersion = contentVersion
        self.hosts = hosts; self.alternates = alternates; self.statedBytes = statedBytes
    }
    func requestURL() -> URL { url }
    func requestContext() -> RequestContext { context }
    func allowedHosts() -> MediaHosts? { hosts }
    func alternateURLs() -> [URL] { alternates }
    public var description: String { "MediaComponent([redacted])" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["request": "[redacted]"]) }
}

public struct MediaTransferPlan: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let itemID: MediaItemID
    public let variant: MediaVariant
    public let effectiveOptions: SiteOptions
    public let components: [MediaComponent]
    public let assembly: MediaAssembly
    /// Frame order and original per-frame delays for `.ugoiraToGIF`; empty otherwise.
    public let ugoiraFrames: [UgoiraFrame]
    public init(itemID: MediaItemID, variant: MediaVariant, effectiveOptions: SiteOptions = .init(),
                components: [MediaComponent], assembly: MediaAssembly = .passthrough,
                ugoiraFrames: [UgoiraFrame] = []) throws(MediaError) {
        guard !components.isEmpty, components.count <= 64,
              Set(components.map(\.id)).count == components.count else { throw .invalidInput }
        try variant.validate()
        if case .ugoiraToGIF = assembly {
            guard !ugoiraFrames.isEmpty, ugoiraFrames.count <= 10_000 else { throw .invalidInput }
        } else if !ugoiraFrames.isEmpty { throw .invalidInput }
        self.itemID = itemID; self.variant = variant; self.effectiveOptions = effectiveOptions
        self.components = components; self.assembly = assembly; self.ugoiraFrames = ugoiraFrames
    }
    public var description: String { "MediaTransferPlan([redacted])" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["requests": "[redacted]"]) }
}

public struct DownloadID: Codable, Sendable, Hashable {
    public let rawValue: UUID
    public init(rawValue: UUID = UUID()) { self.rawValue = rawValue }
}
public struct DownloadProgress: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable { case transfer, processing }
    public let attemptID: UUID
    public let phase: Phase
    public let bytesWritten: Int64
    public let totalBytes: Int64?
    public var fraction: Double? { totalBytes.flatMap { $0 > 0 ? min(1, Double(bytesWritten) / Double($0)) : nil } }
}
public struct DownloadedFile: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public let fileName: String
    public let relativePath: String
    public let bytes: Int64
    public let kind: MediaVariant.Kind
    public let fileIdentity: UInt64?
    init(id: UUID, fileName: String, relativePath: String, bytes: Int64, kind: MediaVariant.Kind, fileIdentity: UInt64? = nil) {
        self.id = id; self.fileName = fileName; self.relativePath = relativePath
        self.bytes = bytes; self.kind = kind; self.fileIdentity = fileIdentity
    }
}
/// `queued(position:)` (2026-12-10, review P3-17): the place among tasks waiting to start, 1 for the next one, in
/// queue order; 0 for the task the queue has already picked (`DownloadQueueSnapshot.activeID`) but not yet started.
/// The UI shows the number as it is.
public enum DownloadState: Codable, Sendable, Equatable {
    case queued(position: Int), resolving, running(DownloadProgress), waitingToRetry(attempt: Int, delay: TimeInterval)
    case processing(DownloadProgress), committing, cancelling, interrupted
    case completed(files: [DownloadedFile]), duplicate(existing: DownloadID)
    case deletionIncomplete(remainingFiles: [DownloadedFile]), failed(MediaError), cancelled
    var terminal: Bool {
        switch self {
        case .completed, .duplicate, .deletionIncomplete, .failed, .cancelled, .interrupted: true
        default: false
        }
    }
    var files: [DownloadedFile] {
        switch self { case .completed(let files), .deletionIncomplete(let files): files; default: [] }
    }
}
/// Per-part record of a task that resolves to several outputs (Pixiv pages, X images and videos; a Bilibili link is
/// one part). Each part is saved on its own as soon as it is downloaded, so it survives a later failure, cancellation
/// or restart; a retry downloads only the missing parts. A part is one output file, or for Pixiv Ugoira the GIF (plus the kept archive),
/// which is assembled only once every frame archive of that work has been downloaded in one attempt.
public struct DownloadParts: Codable, Sendable, Equatable {
    /// Parts already saved for good.
    public let completed: Int
    /// Parts in the task's latest resolution; nil before the link was resolved.
    public let total: Int?
    /// Files of the saved parts, in part order. Exportable through `fileURL(for:)` whatever the task's state.
    public let files: [DownloadedFile]
}
public struct DownloadSnapshot: Codable, Sendable, Equatable, Identifiable {
    /// Shown until a task's link has been resolved in this run. Real titles are memory-only (never on disk), so
    /// after a restart finished tasks show this again.
    public static let genericTitle = "Media download"
    public let id: DownloadID
    public let source: MediaSource?
    public let title: String
    public let state: DownloadState
    public let attemptID: UUID
    public let revision: UInt64
    public let createdAt: Date
    public let updatedAt: Date
    public let effectiveOptions: SiteOptions?
    /// Saved parts and how many the task has (2026-12-05); nil when nothing is known yet (or for older records).
    public let parts: DownloadParts?
    /// Files the task still owns that are not part of its current result (`state` files and `parts.files`): parts of
    /// an earlier version that a retry downloaded again, or outputs of an earlier generation (2026-12-09). They may be
    /// missing on disk. Exportable through `fileURL(for:)`, and `deleteFiles(for:)` removes them with the rest of the
    /// task's files. nil when the task owns nothing else.
    public let retainedFiles: [DownloadedFile]?
    /// Files an interrupted save had already published that recovery could not remove yet (2026-12-09). The record
    /// keeps them; the next launch, `retry(_:)` and `deleteFiles(for:)` try again, and `retry` is refused with
    /// `cleanupFailed` while any is left. 0 for running tasks and when nothing is waiting.
    public let pendingRollback: Int
}
public struct DownloadQueueSnapshot: Sendable, Equatable {
    public let revision: UInt64
    public let tasks: [DownloadSnapshot]
    public let activeID: DownloadID?
    public let blockingError: MediaError?
    /// Tasks whose stored file ownership contradicts other records (damaged manifest), found when the manager started
    /// (2026-12-09). Their files stay exportable; recovery skipped destructive steps for them and `deleteFiles(for:)`
    /// refuses them with `integrityMismatch`. Some may no longer have a row (history cleared).
    public let ownershipConflicts: [DownloadID]
}
/// Files a task owns, listed whether or not its record is still in the history (2026-12-09): after
/// `clearHistory(keepingFiles: false)` or a restart, this is how the files are found again to export or delete.
public struct OwnedDownload: Sendable, Equatable, Identifiable {
    public let id: DownloadID
    public let files: [DownloadedFile]
    /// False once the task's record has been cleared from the history.
    public let listed: Bool
}
public struct DownloadRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: DownloadID
    public let source: MediaSource?
    public let state: DownloadState
    public let attemptID: UUID
    public let effectiveOptions: SiteOptions?
    public let createdAt: Date
    public let updatedAt: Date
    /// Same as `DownloadSnapshot.parts` (2026-12-05).
    public let parts: DownloadParts?
    /// Same as `DownloadSnapshot.retainedFiles` (2026-12-09).
    public let retainedFiles: [DownloadedFile]?
}
public struct EnqueueReceipt: Sendable, Equatable {
    /// `recheckQueued` (2026-12-09, replaces `alreadyCompleted`): the link matches a completed task whose files are
    /// intact. That task is queued again and resolved anew: parts whose trusted content version (`MediaComponent`) is
    /// unchanged are reused without downloading, everything else is downloaded again and earlier files stay owned.
    public enum Disposition: Sendable, Equatable { case created, alreadyQueued, recheckQueued, retryRequired }
    public let id: DownloadID
    public let disposition: Disposition
}
public enum CancelResult: Sendable, Equatable { case accepted, alreadyTerminal, tooLate, notFound }
public struct DownloadCapabilities: Sendable, Equatable {
    public let sources: Set<MediaSource>
    public let supportsDownloadResume: Bool
    public let supportsAllBilibiliParts: Bool
    public let assemblies: Set<String>
    public let localTools: Set<String>
}
public struct FileDeletionFailure: Sendable, Equatable {
    public let fileID: UUID
    public let error: MediaError
}
public struct DeleteResult: Sendable, Equatable {
    public let id: DownloadID
    public let deleted: [DownloadedFile]
    public let alreadyMissing: [DownloadedFile]
    public let failed: [FileDeletionFailure]
    public var fullyDeleted: Bool { failed.isEmpty }
}

public struct DownloadPolicy: Sendable {
    public let requestTimeout: TimeInterval
    public let taskTimeout: TimeInterval
    public let minimumRequestInterval: TimeInterval
    public let maxRetries: Int
    public let maxRedirects: Int
    public let maxOutputs: Int
    public let maxFileBytes: Int64
    public let maxTaskBytes: Int64
    public let minimumFreeBytes: Int64
    public let maxMetadataBytes: Int
    public let maxRequestsPerTask: Int
    public var maxConcurrent: Int { 1 }
    public init(requestTimeout: TimeInterval = 30, taskTimeout: TimeInterval = 1800,
                minimumRequestInterval: TimeInterval = 2, maxRetries: Int = 2, maxRedirects: Int = 5,
                maxOutputs: Int = 64, maxFileBytes: Int64 = 1_073_741_824,
                maxTaskBytes: Int64 = 2_147_483_648, minimumFreeBytes: Int64 = 134_217_728,
                maxMetadataBytes: Int = 4_194_304, maxRequestsPerTask: Int = 128) {
        self.requestTimeout = requestTimeout; self.taskTimeout = taskTimeout
        self.minimumRequestInterval = minimumRequestInterval; self.maxRetries = maxRetries
        self.maxRedirects = maxRedirects; self.maxOutputs = maxOutputs
        self.maxFileBytes = maxFileBytes; self.maxTaskBytes = maxTaskBytes; self.minimumFreeBytes = minimumFreeBytes
        self.maxMetadataBytes = maxMetadataBytes; self.maxRequestsPerTask = maxRequestsPerTask
    }
    /// Upper bound of `minimumFreeBytes` (1 TiB, review P3-05): added to a file's expected size (at most
    /// `maxFileBytes`, 8 GiB) before the free-space check, the sum stays far inside Int64.
    static let maxMinimumFreeBytes: Int64 = 1_099_511_627_776
    func validate() throws(MediaError) {
        guard requestTimeout.isFinite, requestTimeout > 0, requestTimeout <= 300,
              taskTimeout.isFinite, taskTimeout > 0, taskTimeout <= 7200,
              minimumRequestInterval.isFinite, minimumRequestInterval >= 0, minimumRequestInterval <= 300,
              (0...5).contains(maxRetries), (0...10).contains(maxRedirects), (1...64).contains(maxOutputs),
              maxFileBytes > 0, maxFileBytes <= 8_589_934_592, maxTaskBytes >= maxFileBytes,
              maxTaskBytes <= 34_359_738_368, minimumFreeBytes >= 0, minimumFreeBytes <= Self.maxMinimumFreeBytes,
              (1...4_194_304).contains(maxMetadataBytes), (1...1024).contains(maxRequestsPerTask) else { throw .invalidInput }
    }
}
