import Foundation

/// ICE candidates gathered by a WebRTC peer connection (in a web view), as browsers expose them.
public struct ICECandidate: Sendable, Equatable {
    public enum Kind: String, Sendable { case host, srflx, prflx, relay }
    public let address: String
    public let port: Int
    public let kind: Kind
    public let isMDNS: Bool

    /// "candidate:842163049 1 udp 1677729535 203.0.113.5 50000 typ srflx raddr 0.0.0.0 rport 0 ..."
    public init?(_ line: String) {
        let text = line.hasPrefix("a=") ? String(line.dropFirst(2)) : line
        let fields = text.split(separator: " ").map(String.init)
        guard fields.count >= 8, fields[0].lowercased().hasPrefix("candidate:"),
              let typIndex = fields.firstIndex(of: "typ"), typIndex + 1 < fields.count,
              let kind = Kind(rawValue: fields[typIndex + 1].lowercased()), let port = Int(fields[5]) else { return nil }
        let address = fields[4]
        isMDNS = address.lowercased().hasSuffix(".local")
        guard isMDNS || IPAddressText.family(address) != nil, address.count <= 64 else { return nil }
        // An IP address is kept in canonical form, so it compares equal however the browser wrote it.
        self.address = isMDNS ? address : IPAddressText.canonical(address) ?? address
        self.port = port; self.kind = kind
    }

    init(address: String, port: Int, kind: Kind, isMDNS: Bool) {
        self.address = address; self.port = port; self.kind = kind; self.isMDNS = isMDNS
    }
}

/// Whether traffic is meant to go through a VPN or a proxy, from the system proxy settings.
public struct TunnelState: Sendable, Equatable {
    public let vpnInterfaces: [String]
    public let httpProxy: Bool
    public var vpnActive: Bool { !vpnInterfaces.isEmpty }

    /// `__SCOPED__` keys name the interfaces with their own settings; utun/ipsec/ppp/tap/tun are tunnels.
    public static func classify(scopedInterfaces: [String], httpProxyEnabled: Bool) -> TunnelState {
        let tunnels = scopedInterfaces.filter { name in
            ["utun", "ipsec", "ppp", "tap", "tun"].contains { name.lowercased().hasPrefix($0) }
        }.sorted()
        return TunnelState(vpnInterfaces: tunnels, httpProxy: httpProxyEnabled)
    }

    public init(vpnInterfaces: [String], httpProxy: Bool) {
        self.vpnInterfaces = vpnInterfaces; self.httpProxy = httpProxy
    }

    #if canImport(Darwin)
    public static func current() -> TunnelState {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
            return TunnelState(vpnInterfaces: [], httpProxy: false)
        }
        let scoped = (settings["__SCOPED__"] as? [String: Any]).map { Array($0.keys) } ?? []
        let proxy = (settings["HTTPEnable"] as? Int == 1) || (settings["HTTPSEnable"] as? Int == 1)
            || (settings["ProxyAutoConfigEnable"] as? Int == 1)
        return classify(scopedInterfaces: scoped, httpProxyEnabled: proxy)
    }
    #endif
}

/// What the web view's WebRTC gathering produced.
public struct WebRTCGathering: Sendable, Equatable {
    /// Why the candidates may not be everything the page could see. Each is recorded on its own.
    public enum Gap: String, Sendable, Hashable, CaseIterable {
        /// The page's or the app's time limit ended gathering before its end was seen.
        case timedOut
        /// More candidates, or longer lines, than the app keeps: some were dropped.
        case truncated
        /// A candidate line could not be read; it may have carried an address.
        case unparsed
        /// The page reported an error after gathering had started.
        case failed

        public var summary: String {
            switch self {
            case .timedOut: "到时限仍没有收集完"
            case .truncated: "候选太多或太长，只保留了一部分"
            case .unparsed: "有候选无法解析"
            case .failed: "收集中途出错"
            }
        }
    }

    /// What arrived before gathering ended, whatever ended it.
    public let candidates: [ICECandidate]
    public let gaps: Set<Gap>
    /// True only when the page saw the end of candidate gathering and nothing was dropped or unreadable.
    public var complete: Bool { gaps.isEmpty }

    public init(candidates: [ICECandidate], gaps: Set<Gap>) { self.candidates = candidates; self.gaps = gaps }
    /// `complete: false` records a time limit.
    public init(candidates: [ICECandidate], complete: Bool) { self.init(candidates: candidates, gaps: complete ? [] : [.timedOut]) }
}

/// Collects the candidate lines the page reports one at a time. What arrived before a time limit is kept, and
/// anything dropped (over the limits) or unreadable is recorded so the gathering is not reported as complete.
public struct WebRTCCandidateCollector: Sendable, Equatable {
    public static let maxCandidates = 50
    public static let maxLineLength = 300

    public private(set) var candidates: [ICECandidate] = []
    public private(set) var gaps: Set<WebRTCGathering.Gap> = []

    public init() {}

    /// A line over the length limit is dropped whole (a cut line could yield a wrong address), never parsed.
    public mutating func add(_ line: String) {
        guard line.count <= Self.maxLineLength, candidates.count < Self.maxCandidates else { gaps.insert(.truncated); return }
        guard let candidate = ICECandidate(line) else { gaps.insert(.unparsed); return }
        candidates.append(candidate)
    }

    /// A message that should have carried a candidate line but did not.
    public mutating func addUnreadable() { gaps.insert(.unparsed) }

    /// `endedBy` nil: the page saw the end of gathering. Otherwise what ended it early (`.timedOut`, `.failed`).
    public func gathering(endedBy gap: WebRTCGathering.Gap?) -> WebRTCGathering {
        var all = gaps
        if let gap { all.insert(gap) }
        return WebRTCGathering(candidates: candidates, gaps: all)
    }
}

/// Everything one leak check observed; addresses only, no page content.
public struct LeakObservations: Sendable, Equatable {
    public var tunnel: TunnelState
    /// HTTPS egress per source (nil: that source failed).
    public var egress: [EgressObservation.Source: EgressObservation?]
    /// Native UDP STUN results per server name (nil: no answer).
    public var stun: [String: STUN.Endpoint?]
    /// Server-reflexive / host candidates from the web view's WebRTC (nil: WebRTC unavailable or blocked).
    public var webRTC: [ICECandidate]?
    /// False when the page's gathering hit its time limit: the candidates are what it had by then, so a missing
    /// address proves nothing (an address it did see still counts).
    public var webRTCComplete: Bool
    /// Why the WebRTC candidates are incomplete (time limit, truncation, unreadable lines); any entry also
    /// makes the gathering incomplete.
    public var webRTCGaps: Set<WebRTCGathering.Gap>
    /// DNS resolver per query name (nil: no answer).
    public var dns: [String: DNSWhoami.Answer?]
    /// Geo of every address involved, by address.
    public var geo: [String: IPGeo]

    public init(tunnel: TunnelState, egress: [EgressObservation.Source: EgressObservation?] = [:], stun: [String: STUN.Endpoint?] = [:],
                webRTC: [ICECandidate]? = nil, webRTCComplete: Bool = true, webRTCGaps: Set<WebRTCGathering.Gap> = [],
                dns: [String: DNSWhoami.Answer?] = [:], geo: [String: IPGeo] = [:]) {
        self.tunnel = tunnel; self.egress = egress; self.stun = stun; self.webRTC = webRTC; self.webRTCComplete = webRTCComplete
        self.webRTCGaps = webRTCGaps; self.dns = dns; self.geo = geo
    }

    /// The same observations with every address in canonical form (`IPAddressText.canonical`), geo keys
    /// included, so one address written two ways ("2001:DB8:0::1", "2001:db8::1") is one address. Text that is
    /// not an address (an mDNS name) is kept as it is. Applying it twice changes nothing.
    public func normalized() -> LeakObservations {
        func canonical(_ ip: String) -> String { IPAddressText.canonical(ip) ?? ip }
        var copy = self
        var egress: [EgressObservation.Source: EgressObservation?] = [:]
        for (source, observation) in self.egress {
            egress.updateValue(observation.map {
                EgressObservation(source: $0.source, ip: canonical($0.ip), country: $0.country, detail: $0.detail)
            }, forKey: source)
        }
        copy.egress = egress
        var stun: [String: STUN.Endpoint?] = [:]
        for (name, endpoint) in self.stun {
            stun.updateValue(endpoint.map { STUN.Endpoint(address: canonical($0.address), port: $0.port) }, forKey: name)
        }
        copy.stun = stun
        copy.webRTC = webRTC?.map { candidate in
            candidate.isMDNS ? candidate
                : ICECandidate(address: canonical(candidate.address), port: candidate.port, kind: candidate.kind, isMDNS: false)
        }
        var dns: [String: DNSWhoami.Answer?] = [:]
        for (name, answer) in self.dns {
            dns.updateValue(answer.flatMap {
                DNSWhoami.Answer(resolvers: $0.resolvers.map(canonical), clientSubnets: $0.clientSubnets)
            }, forKey: name)
        }
        copy.dns = dns
        copy.geo = Dictionary(geo.map { (canonical($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        return copy
    }
}

public struct LeakFinding: Sendable, Equatable, Identifiable {
    /// `clear` only when the check had comparable evidence that matched; a probe that failed, timed out or gave only
    /// results that cannot be compared is `inconclusive`, never `clear`.
    public enum Severity: Int, Sendable, Comparable {
        case clear, info, inconclusive, warning
        public static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
    }
    public enum Kind: String, Sendable { case webRTC, dns, ipv6, splitRouting, summary }
    public let kind: Kind
    public let severity: Severity
    public let title: String
    public let detail: String
    /// True only for a warning whose evidence is direct: the web page itself read an address other than the web
    /// exit. Other warnings are differences the probes observed, which suggest but do not prove a bypass.
    public internal(set) var confirmedExposure = false
    public var id: String { kind.rawValue + title }
}

/// The overall answer. A VPN or proxy being on is never evidence by itself.
public enum LeakVerdict: Sendable, Equatable {
    /// At least one comparison found an unexplained difference from the web exit (a suspected bypass), or the web
    /// page read an address other than the exit (a confirmed exposure); `LeakFinding.confirmedExposure` tells which.
    case anomaly
    /// VPN / proxy on, and UDP, DNS and IPv6 each had comparable evidence that matched the web exit.
    case clear
    /// VPN / proxy on, nothing anomalous, but at least one of those checks lacked comparable evidence.
    case inconclusive
    /// No VPN / proxy detected: exit information only, no leak judgement.
    case notApplicable
}

/// Plain rules over the observations. A difference only counts as a leak while a VPN or proxy is on: without
/// one, every path is expected to show the same real address.
public enum LeakAnalysis {
    /// The checks that must all be `clear` for the overall `clear` verdict.
    static let requiredChecks: [LeakFinding.Kind] = [.webRTC, .dns, .ipv6]

    public static func verdict(_ o: LeakObservations) -> LeakVerdict { verdict(checks(o), tunnelOn: isTunnelOn(o)) }

    public static func findings(_ o: LeakObservations) -> [LeakFinding] {
        var out = checks(o)
        let result = verdict(out, tunnelOn: isTunnelOn(o))
        let tunnel: String
        if o.tunnel.vpnActive {
            tunnel = "检测到 VPN 接口：" + o.tunnel.vpnInterfaces.joined(separator: "、") + "。"
        } else if o.tunnel.httpProxy {
            tunnel = "检测到系统 HTTP 代理。"
        } else {
            tunnel = "未检测到 VPN 或系统代理（App 自带的代理和路由器上的代理从手机上看不到）。"
        }
        let summary: LeakFinding
        switch result {
        case .anomaly:
            // Kept apart: what the web page itself read (confirmed) and differences the probes observed (suspected).
            let flagged = out.filter { $0.severity == .warning }
            var detail = ""
            if flagged.contains(where: \.confirmedExposure) {
                detail += "已确认：网页可以通过 WebRTC 直接读到网页出口以外的地址。"
            }
            let suspected = flagged.filter { !$0.confirmedExposure }.map { checkName($0.kind) }
            if !suspected.isEmpty {
                detail += "疑似异常：" + suspected.joined(separator: "、") + " 的结果与网页出口不一致。观测到的差异不能单独证明流量绕过了 VPN / 代理"
                    + "（多出口的 VPN / 代理、VPN 自带的异地 DNS 也会这样），请结合 VPN / 代理的设置判断。"
            }
            summary = LeakFinding(kind: .summary, severity: .warning, title: "发现异常",
                                  detail: detail + "见下方标红的项目。" + tunnel)
        case .clear:
            summary = LeakFinding(kind: .summary, severity: .clear, title: "未发现异常",
                                  detail: "UDP、DNS、IPv6 三项都取到了可以比较的结果，均与网页出口一致。" + tunnel
                                    + "这只说明这几项观测没有发现泄漏。")
        case .inconclusive:
            let missing = requiredChecks.filter { kind in !out.contains { $0.kind == kind && $0.severity == .clear } }
                .map(checkName).joined(separator: "、")
            summary = LeakFinding(kind: .summary, severity: .inconclusive, title: "证据不足",
                                  detail: "没有发现异常，但" + missing + "没有取到可以比较的结果，不能判断是否泄漏。开着 VPN / 代理本身不能说明没有泄漏。" + tunnel)
        case .notApplicable:
            summary = LeakFinding(kind: .summary, severity: .info, title: "未开 VPN / 代理，不判断泄漏",
                                  detail: "下面只列出当前网络的出口信息。" + tunnel)
        }
        out.insert(summary, at: 0)
        return out
    }

    static func isTunnelOn(_ o: LeakObservations) -> Bool { o.tunnel.vpnActive || o.tunnel.httpProxy }

    static func checks(_ observations: LeakObservations) -> [LeakFinding] {
        let o = observations.normalized()
        let tunnelOn = isTunnelOn(o)
        let https: [EgressObservation] = o.egress.values.compactMap { $0 }.filter { $0.source != .ipipDomestic }
        return webRTCFindings(o, https: https, tunnelOn: tunnelOn) + dnsFindings(o, https: https, tunnelOn: tunnelOn)
            + ipv6Findings(o, https: https, tunnelOn: tunnelOn) + splitRoutingFindings(o, https: https)
    }

    static func verdict(_ checks: [LeakFinding], tunnelOn: Bool) -> LeakVerdict {
        if checks.contains(where: { $0.severity == .warning }) { return .anomaly }
        guard tunnelOn else { return .notApplicable }
        let allClear = requiredChecks.allSatisfy { kind in
            let mine = checks.filter { $0.kind == kind }
            return mine.contains { $0.severity == .clear } && !mine.contains { $0.severity == .inconclusive }
        }
        return allClear ? .clear : .inconclusive
    }

    private static func checkName(_ kind: LeakFinding.Kind) -> String {
        switch kind {
        case .webRTC: "UDP / WebRTC"
        case .dns: "DNS"
        case .ipv6: "IPv6"
        case .splitRouting: "分流"
        case .summary: "结论"
        }
    }

    /// "203.0.113.5（JP AS64500 Example）" when the geo lookup returned something.
    static func describe(_ ip: String, _ o: LeakObservations) -> String {
        guard let g = o.geo[ip] else { return ip }
        var parts: [String] = []
        if let country = g.countryCode ?? g.country { parts.append(country) }
        if let asn = g.asn { parts.append("AS\(asn)") }
        if let organization = g.organization { parts.append(organization) }
        return parts.isEmpty ? ip : ip + "（" + parts.joined(separator: " ") + "）"
    }

    static func describe(_ ips: [String], _ o: LeakObservations) -> String {
        ips.isEmpty ? "未取到" : ips.map { describe($0, o) }.joined(separator: "、")
    }

    /// UDP probes that did not complete: a STUN server with no answer (or never queried), or no WebRTC result
    /// at all. A probe that did not finish might have seen another address, so its check cannot be clear.
    static func unfinishedUDPProbes(_ o: LeakObservations) -> [String] {
        var unfinished = STUN.servers.map { $0.name }.filter { name in (o.stun[name] ?? nil) == nil }
        let reasons = webRTCIncompleteReasons(o)
        if o.webRTC == nil { unfinished.append("网页 WebRTC") }
        else if !reasons.isEmpty { unfinished.append("网页 WebRTC（" + reasons.joined(separator: "、") + "）") }
        return unfinished
    }

    /// Why the page's WebRTC candidates are not the complete set; empty when gathering finished with nothing
    /// dropped. A gathering marked incomplete without a recorded reason reads as a time limit.
    public static func webRTCIncompleteReasons(_ o: LeakObservations) -> [String] {
        if o.webRTCGaps.isEmpty { return o.webRTCComplete ? [] : [WebRTCGathering.Gap.timedOut.summary] }
        return WebRTCGathering.Gap.allCases.filter { o.webRTCGaps.contains($0) }.map(\.summary)
    }

    /// Where a public UDP address was seen. The app's own STUN queries and the web page's WebRTC are kept apart:
    /// only the page's candidates are what a website can read directly.
    enum UDPSource: Int, CaseIterable, Sendable {
        case nativeSTUN, webHost, webReflexive, webRelay

        var label: String {
            switch self {
            case .nativeSTUN: "App 原生 STUN"
            case .webHost: "网页 WebRTC 本机（host）候选"
            case .webReflexive: "网页 WebRTC 反射（srflx）候选"
            case .webRelay: "网页 WebRTC 中继（relay）候选"
            }
        }

        var isWeb: Bool { self != .nativeSTUN }
    }

    /// Every address UDP showed beyond the local network, with where it was seen: every STUN answer and every
    /// reflexive or relay candidate (public or not: a STUN server on the internet should only ever see a public
    /// address, so any other answer is unexplained), and every host candidate that is not a local-network address
    /// (`isLocalNetwork`): public ones count as much as server-reflexive ones because the page reads them directly,
    /// and other non-public ones stay as addresses that cannot be compared. Local host candidates are the LAN check's.
    static func udpAddresses(_ o: LeakObservations) -> [String: Set<UDPSource>] {
        var out: [String: Set<UDPSource>] = [:]
        for case let endpoint? in o.stun.values {
            out[endpoint.address, default: []].insert(.nativeSTUN)
        }
        for candidate in o.webRTC ?? [] where !candidate.isMDNS {
            if candidate.kind == .host && isLocalNetwork(candidate.address) { continue }
            let source: UDPSource = switch candidate.kind {
            case .host: .webHost
            case .srflx, .prflx: .webReflexive
            case .relay: .webRelay
            }
            out[candidate.address, default: []].insert(source)
        }
        return out
    }

    /// An address only the local network uses: IPv4 0/8, 10/8, 100.64/10, 127/8, 169.254/16, 172.16/12 and
    /// 192.168/16; IPv6 ::, ::1, link-local fe80::/10 (with or without a zone ID) and unique-local fc00::/7. Other
    /// non-public addresses (192.0.0/24, benchmarking 198.18/15, multicast, NAT64, a global address with a zone
    /// ID ...) are not explained by being local, so a host candidate with one is not skipped as a LAN address.
    public static func isLocalNetwork(_ address: String) -> Bool {
        guard let parsed = IPAddressText.parse(address) else { return false }
        let b = parsed.literal.bytes
        if b.count == 4 {
            switch (b[0], b[1]) {
            case (0, _), (10, _), (127, _), (100, 64...127), (169, 254), (172, 16...31), (192, 168): return true
            default: return false
            }
        }
        if b[0] == 0xFE && b[1] & 0xC0 == 0x80 { return true } // fe80::/10, the only scope a zone ID belongs to
        guard parsed.zone == nil else { return false }
        return b[0] & 0xFE == 0xFC || (b[0..<15].allSatisfy { $0 == 0 } && b[15] <= 1)
    }

    /// "App 原生 STUN：A；网页 WebRTC 本机（host）候选：B": the given addresses grouped by where they were seen.
    static func describeUDP(_ ips: [String], _ sources: [String: Set<UDPSource>], _ o: LeakObservations) -> String {
        let parts: [String] = UDPSource.allCases.compactMap { source in
            let seen = ips.filter { sources[$0]?.contains(source) == true }
            return seen.isEmpty ? nil : source.label + "：" + describe(seen, o)
        }
        return parts.isEmpty ? "未取到" : parts.joined(separator: "；")
    }

    /// Addresses sent for a geo lookup, at most `limit`, in canonical form: the web exits and DNS resolvers first
    /// (the DNS and IPv6 checks compare their geo), then every public UDP address, WebRTC host candidates included.
    public static func geoLookupAddresses(_ observations: LeakObservations, limit: Int = 12) -> [String] {
        let o = observations.normalized()
        var first = Set<String>()
        for case let observation? in o.egress.values where observation.source != .ipipDomestic { first.insert(observation.ip) }
        for case let answer? in o.dns.values { first.formUnion(answer.resolvers) }
        let udp = Set(udpAddresses(o).keys).filter { IPAddressText.isPublic($0) }
        let ordered = first.filter { IPAddressText.isPublic($0) }.sorted() + udp.subtracting(first).sorted()
        return Array(ordered.prefix(limit))
    }

    /// DNS diagnostic names with no answer (or never queried).
    static func unfinishedDNSProbes(_ o: LeakObservations) -> [String] {
        DNSWhoami.names.filter { name in (o.dns[name] ?? nil) == nil }
    }

    /// An ISO 3166 alpha-2 country code ("JP"), upper-cased, or nil for anything else: a country name ("Japan"),
    /// Cloudflare's "XX" (unknown) or "T1" (Tor), empty text. Names are not turned into codes, so a name and a
    /// code are never compared with each other: an exit or resolver known only by name has no comparable region.
    static func regionCode(_ text: String?) -> String? {
        guard let code = text?.trimmingCharacters(in: .whitespaces).uppercased(), code.utf8.count == 2,
              code.utf8.allSatisfy({ (0x41...0x5A).contains($0) }), code != "XX", code != "ZZ" else { return nil }
        return code
    }

    /// Each web exit address once, with its region code (nil: unknown). A country code from the geo lookup decides
    /// (one that is not a usable code, such as "XX", leaves the region unknown); without one, every service that
    /// saw this exit and reported a code must report the same code, otherwise the region is unknown.
    static func exitRegions(_ https: [EgressObservation], _ o: LeakObservations) -> [(ip: String, region: String?)] {
        Set(https.map(\.ip)).sorted().map { ip -> (ip: String, region: String?) in
            if let code = o.geo[ip]?.countryCode { return (ip: ip, region: regionCode(code)) }
            let reported = Set(https.filter { $0.ip == ip }.compactMap { regionCode($0.country) })
            return (ip: ip, region: reported.count == 1 ? reported.first : nil)
        }
    }

    private static func webRTCFindings(_ o: LeakObservations, https: [EgressObservation], tunnelOn: Bool) -> [LeakFinding] {
        var out: [LeakFinding] = []
        let unfinished = unfinishedUDPProbes(o)
        let httpsIPs = Set(https.map(\.ip))
        let candidates: [ICECandidate] = o.webRTC ?? []
        let sources = udpAddresses(o)
        let udp = Set(sources.keys)
        // Compared within one family: a v6 STUN answer is not a leak just because HTTPS went over v4. A relay
        // address belongs to a relay server (the page configures none), so it is never compared with the exit,
        // and neither is a non-public answer (it cannot be anyone's internet exit).
        let httpsFamilies = Set(httpsIPs.compactMap { IPAddressText.family($0) })
        let comparable = udp.filter { ip in
            guard IPAddressText.isPublic(ip), let family = IPAddressText.family(ip), httpsFamilies.contains(family) else { return false }
            return sources[ip]?.contains { $0 != .webRelay } == true
        }
        let unexpected = comparable.filter { !httpsIPs.contains($0) }.sorted()
        let matched = comparable.filter { httpsIPs.contains($0) }.sorted()
        // A native answer cannot supply missing evidence about what the page itself observed.
        // A relay sharing the native address is still not a comparable page candidate.
        let hasComparablePageAddress = comparable.contains { ip in
            sources[ip]?.contains { $0 == .webHost || $0 == .webReflexive } == true
        }
        // Every address must be explained (equal to a web exit). Any that cannot be compared keeps the
        // check from being clear, whichever family it is in and whichever probe saw it.
        let uncompared = udp.subtracting(comparable).sorted()
        let uncomparedText = uncompared.isEmpty ? "" : "还有无法与网页出口比较的地址（" + describeUDP(uncompared, sources, o)
            + "；网页出口没有同一地址族的地址，或是中继地址、非公网地址）"
        // A different address on the same network (ASN) as a web exit of its family may be another exit of the
        // same VPN / proxy: still unexplained (never clear), but no evidence of a bypass either.
        let sameNetwork = unexpected.filter { ip in
            guard let asn = o.geo[ip]?.asn, let family = IPAddressText.family(ip) else { return false }
            return httpsIPs.contains { IPAddressText.family($0) == family && o.geo[$0]?.asn == asn }
        }
        let suspicious = unexpected.filter { !sameNetwork.contains($0) }
        let sameNetworkText = sameNetwork.isEmpty ? "" : "与网页出口不同、但和网页出口属于同一网络（ASN）的地址（"
            + describeUDP(sameNetwork, sources, o) + "），可能是同一 VPN / 代理的另一个出口"
        let web = "网页（HTTPS）出口是：" + describe(httpsIPs.sorted(), o) + "。"

        if httpsIPs.isEmpty {
            out.append(LeakFinding(kind: .webRTC, severity: .inconclusive, title: "WebRTC / UDP：证据不足",
                                   detail: "没有取到网页（HTTPS）出口，无法比较 UDP 是否走了别的出口。"))
        } else if !unexpected.isEmpty, !tunnelOn {
            var detail = "通过 UDP 看到、与网页出口不同的地址：" + describeUDP(unexpected, sources, o) + "。" + web
                + "没有开 VPN / 代理时，通常是运营商对 UDP 用了不同的出口，或本机有多个公网地址，不算泄漏。"
            if !uncompared.isEmpty { detail += "另外" + uncomparedText + "。" }
            out.append(LeakFinding(kind: .webRTC, severity: .info, title: "UDP 出口与网页出口不同", detail: detail))
        } else if !suspicious.isEmpty {
            // What the page read is a fact about what any web page can learn; what only the app's own STUN query
            // saw shows a different UDP path, but not that a web page sees it.
            let pageSeen = suspicious.filter { ip in sources[ip]?.contains { $0.isWeb } == true }
            let appOnly = suspicious.filter { !pageSeen.contains($0) }
            var detail = "观测到：通过 UDP 看到、与网页出口不同的地址：" + describeUDP(suspicious, sources, o) + "。" + web
            if !pageSeen.isEmpty {
                detail += "已确认：网页里的 WebRTC 直接读到了 " + describe(pageSeen, o)
                    + "，网页用同样的方法就能取得这个地址（本次在 App 内置的网页组件里测得）。"
            }
            if !appOnly.isEmpty {
                detail += "疑似：App 原生 STUN 看到的 " + describe(appOnly, o) + " 说明 App 发出的 UDP 走了另一个出口，"
                    + "可能没有经过 VPN / 代理，也可能是 VPN / 代理对 UDP 用了别的出口；本次网页 WebRTC 没有给出这个地址，网页能否读到取决于浏览器。"
            }
            if !sameNetwork.isEmpty { detail += "另外还有" + sameNetworkText + "。" }
            if !uncompared.isEmpty { detail += "另外" + uncomparedText + "。" }
            out.append(LeakFinding(kind: .webRTC, severity: .warning,
                                   title: pageSeen.isEmpty ? "UDP 疑似绕过 VPN / 代理" : "网页 WebRTC 可读到出口以外的地址",
                                   detail: detail, confirmedExposure: !pageSeen.isEmpty))
        } else if !sameNetwork.isEmpty {
            var detail = "通过 UDP 看到" + sameNetworkText + "。" + web + "无法确认这些地址是否绕过 VPN / 代理。"
            if !uncompared.isEmpty { detail += "另外" + uncomparedText + "。" }
            if !unfinished.isEmpty { detail += "此外" + unfinished.joined(separator: "、") + "没有完成。" }
            out.append(LeakFinding(kind: .webRTC, severity: .inconclusive, title: "WebRTC / UDP：证据不足", detail: detail))
        } else if !uncompared.isEmpty {
            let known = matched.isEmpty ? "" : "可以比较的 UDP 地址与网页出口一致（" + describeUDP(matched, sources, o) + "），但"
            let pending = unfinished.isEmpty ? "" : "此外" + unfinished.joined(separator: "、") + "没有完成。"
            out.append(LeakFinding(kind: .webRTC, severity: .inconclusive, title: "WebRTC / UDP：证据不足",
                                   detail: known + uncomparedText + "，这些地址是否绕过 VPN / 代理无法判断。" + pending))
        } else if !matched.isEmpty, !unfinished.isEmpty {
            out.append(LeakFinding(kind: .webRTC, severity: .inconclusive, title: "WebRTC / UDP：证据不足",
                                   detail: "已取到的 UDP 地址与网页出口一致（" + describeUDP(matched, sources, o) + "），但"
                                    + unfinished.joined(separator: "、") + "没有完成，它们可能看到别的地址，不能判断。"))
        } else if !matched.isEmpty, !hasComparablePageAddress {
            out.append(LeakFinding(kind: .webRTC, severity: tunnelOn ? .inconclusive : .info,
                                   title: tunnelOn ? "WebRTC / UDP：证据不足" : "WebRTC / UDP 出口信息",
                                   detail: "App 原生 STUN 的结果与网页出口一致（" + describeUDP(matched, sources, o)
                                    + "），但网页 WebRTC 收集完成后没有提供可比较的公网候选地址，无法判断网页能看到的公网出口。"))
        } else if !matched.isEmpty {
            out.append(LeakFinding(kind: .webRTC, severity: .clear, title: "WebRTC / UDP 未发现异常",
                                   detail: "STUN 和网页 WebRTC 都完成了，看到的公网地址都与网页出口一致："
                                    + describeUDP(matched, sources, o) + "。"))
        } else {
            out.append(LeakFinding(kind: .webRTC, severity: .inconclusive, title: "WebRTC / UDP：证据不足",
                                   detail: "STUN 没有回应，网页里的 WebRTC 也没有给出公网地址。可能是 UDP 被拦截，也可能是探测超时或失败，无法判断 UDP 是否绕过。"))
        }
        let exposesLAN = candidates.contains { $0.kind == .host && !$0.isMDNS && isLocalNetwork($0.address) }
        if exposesLAN {
            out.append(LeakFinding(kind: .webRTC, severity: .info, title: "WebRTC 列出了局域网地址",
                                   detail: "网页里的 WebRTC 给出了本机局域网地址（没有用 mDNS 名称隐藏）。"))
        }
        return out
    }

    /// Regions are compared as ISO country codes only, and every web exit must have one: a resolver outside the
    /// known exits' regions while another exit's region is unknown proves nothing (it may be that exit's region).
    private static func dnsFindings(_ o: LeakObservations, https: [EgressObservation], tunnelOn: Bool) -> [LeakFinding] {
        let resolvers: [String] = Set(o.dns.values.compactMap { $0 }.flatMap(\.resolvers)).sorted()
        guard !resolvers.isEmpty else {
            return [LeakFinding(kind: .dns, severity: .inconclusive, title: "DNS：证据不足",
                                detail: "检测用的域名没有解析成功（可能被网络拦截，也可能超时），没有取到 DNS 解析器，无法判断。")]
        }
        guard tunnelOn else {
            return [LeakFinding(kind: .dns, severity: .info, title: "DNS 解析器", detail: describe(resolvers, o) + "。")]
        }
        func lacking(_ reason: String) -> [LeakFinding] {
            [LeakFinding(kind: .dns, severity: .inconclusive, title: "DNS：证据不足", detail: "解析器：" + describe(resolvers, o) + "。" + reason)]
        }
        let exits = exitRegions(https, o)
        guard !exits.isEmpty else { return lacking("没有取到网页（HTTPS）出口，无法比较。") }
        let exitRegionSet = Set(exits.compactMap { $0.region })
        let regionsText = exitRegionSet.sorted().joined(separator: "、")
        let unknownExits = exits.filter { $0.region == nil }.map { $0.ip }
        let missingText = "缺少地区信息（国家 / 地区代码），无法比较。"
        guard !exitRegionSet.isEmpty else { return lacking("网页出口 " + describe(unknownExits, o) + " " + missingText) }
        var outside: [String] = [], unknownResolvers: [String] = []
        for resolver in resolvers {
            guard let region = regionCode(o.geo[resolver]?.countryCode) else { unknownResolvers.append(resolver); continue }
            if !exitRegionSet.contains(region) { outside.append(resolver) }
        }
        // A resolver on a web exit's network may be the VPN / proxy's own DNS in another place.
        let exitASNs = Set(exits.compactMap { o.geo[$0.ip]?.asn })
        let sameNetwork = outside.filter { resolver in o.geo[resolver]?.asn.map { exitASNs.contains($0) } ?? false }
        let suspicious = outside.filter { !sameNetwork.contains($0) }
        if !suspicious.isEmpty {
            guard unknownExits.isEmpty else {
                return lacking("解析器 " + describe(suspicious, o) + " 不在已知网页出口的地区（" + regionsText + "），但网页出口 "
                    + describe(unknownExits, o) + " 缺少地区信息，解析器可能和它在同一地区，无法判断。")
            }
            let places = Set(suspicious.compactMap { regionCode(o.geo[$0]?.countryCode) }).sorted().joined(separator: "、")
            let detail = "观测到：DNS 解析器在 " + places + "，网页出口在 " + regionsText + "。解析器：" + describe(suspicious, o)
                + "。疑似：域名查询可能没有走 VPN / 代理，本地网络可能看到你访问了哪些网站；VPN / 代理自带的异地 DNS 也会出现这种差异，请结合 VPN 设置判断。"
            return [LeakFinding(kind: .dns, severity: .warning, title: "DNS 疑似泄漏", detail: detail)]
        }
        if !sameNetwork.isEmpty {
            return lacking("解析器 " + describe(sameNetwork, o) + " 不在网页出口的地区（" + regionsText
                + "），但和网页出口属于同一网络（ASN），可能是 VPN / 代理自带的异地 DNS，无法确认是否泄漏。")
        }
        guard unknownExits.isEmpty, unknownResolvers.isEmpty else {
            var missing: [String] = []
            if !unknownResolvers.isEmpty { missing.append("解析器 " + describe(unknownResolvers, o)) }
            if !unknownExits.isEmpty { missing.append("网页出口 " + describe(unknownExits, o)) }
            return lacking(missing.joined(separator: "、") + " " + missingText)
        }
        let unfinished = unfinishedDNSProbes(o)
        guard unfinished.isEmpty else {
            return [LeakFinding(kind: .dns, severity: .inconclusive, title: "DNS：证据不足",
                                detail: "已取到的解析器（" + describe(resolvers, o) + "）与网页出口在同一地区，但 "
                                    + unfinished.joined(separator: "、") + " 没有回应，没回应的那条可能走了别的解析器，不能判断。")]
        }
        return [LeakFinding(kind: .dns, severity: .clear, title: "DNS 未发现异常",
                            detail: describe(resolvers, o) + "，与网页出口在同一地区。")]
    }

    /// Every IPv4 exit is a reference and must have an ASN: an IPv6 exit outside the known IPv4 networks while
    /// another IPv4 exit's network is unknown proves nothing (it may be that network).
    private static func ipv6Findings(_ o: LeakObservations, https: [EgressObservation], tunnelOn: Bool) -> [LeakFinding] {
        guard tunnelOn else { return [] }
        func lacking(_ reason: String) -> [LeakFinding] {
            [LeakFinding(kind: .ipv6, severity: .inconclusive, title: "IPv6：证据不足", detail: reason)]
        }
        // Every web exit counts as a reference, not just the Cloudflare IPv4 probe (ip.sb or the default route may
        // be the only IPv4 exit that answered).
        let v6IPs = Set(https.map(\.ip).filter { IPAddressText.family($0) == .v6 }).sorted()
        let v4IPs = Set(https.map(\.ip).filter { IPAddressText.family($0) == .v4 }).sorted()
        guard !v6IPs.isEmpty else {
            return lacking("没有取到 IPv6 出口（网络没有 IPv6、被 VPN 拦截，或探测失败都会这样），没有检查 IPv6 是否绕过。")
        }
        guard !v4IPs.isEmpty else { return lacking("没有取到 IPv4 出口，无法与 IPv6 出口比较。") }
        let asn4 = Set(v4IPs.compactMap { o.geo[$0]?.asn })
        let unknown4 = v4IPs.filter { o.geo[$0]?.asn == nil }
        guard !asn4.isEmpty else { return lacking("缺少 IPv4 出口的网络归属（ASN），无法比较。") }
        let elsewhere = v6IPs.filter { ip in o.geo[ip]?.asn.map { !asn4.contains($0) } ?? false }
        if !elsewhere.isEmpty {
            guard unknown4.isEmpty else {
                return lacking("IPv6 出口 " + describe(elsewhere, o) + " 与已知的 IPv4 出口 " + describe(v4IPs.filter { !unknown4.contains($0) }, o)
                    + " 属于不同网络，但 IPv4 出口 " + describe(unknown4, o) + " 缺少网络归属（ASN），它可能和 IPv6 出口属于同一网络，无法判断。")
            }
            let detail = "观测到：IPv6 出口 " + describe(elsewhere, o) + " 与 IPv4 出口 " + describe(v4IPs, o)
                + " 属于不同网络。疑似：IPv6 流量可能没有经过 VPN / 代理；IPv4 和 IPv6 从不同服务商出口的 VPN / 代理也会这样，请结合 VPN 设置判断。"
            return [LeakFinding(kind: .ipv6, severity: .warning, title: "IPv6 疑似绕过 VPN / 代理", detail: detail)]
        }
        guard v6IPs.allSatisfy({ o.geo[$0]?.asn != nil }) else {
            return lacking("缺少 IPv6 出口的网络归属（ASN），无法比较。")
        }
        guard unknown4.isEmpty else {
            return lacking("缺少 IPv4 出口 " + describe(unknown4, o) + " 的网络归属（ASN），无法比较。")
        }
        return [LeakFinding(kind: .ipv6, severity: .clear, title: "IPv6 未发现异常",
                            detail: "IPv6 出口 " + describe(v6IPs, o) + " 与 IPv4 出口 " + describe(v4IPs, o) + " 属于同一网络。")]
    }

    /// The domestic site's view against the foreign exits of the same family only: an IPv4 address differing from
    /// an IPv6 exit says nothing about split routing.
    private static func splitRoutingFindings(_ o: LeakObservations, https: [EgressObservation]) -> [LeakFinding] {
        guard let domestic = o.egress[.ipipDomestic] ?? nil, let family = IPAddressText.family(domestic.ip) else { return [] }
        let foreign = Set(https.map(\.ip).filter { IPAddressText.family($0) == family }).sorted()
        guard !foreign.isEmpty, !foreign.contains(domestic.ip) else { return [] }
        let name = family == .v4 ? "IPv4" : "IPv6"
        let place = domestic.country.map { "（" + $0 + "）" } ?? ""
        let detail = "国内网站看到的 " + name + " 地址是 " + domestic.ip + place + "，国外网站看到的 " + name + " 出口是 "
            + foreign.joined(separator: "、") + "。使用分流规则的代理通常如此，不算泄漏。"
        return [LeakFinding(kind: .splitRouting, severity: .info, title: "国内外出口不同（分流）", detail: detail)]
    }
}

#if canImport(Network) && canImport(dnssd)
/// Runs every probe once. WebRTC candidates come from the caller (a web view in the app).
public struct LeakCheckRunner: Sendable {
    public let egress: EgressLookup
    public init(egress: EgressLookup = EgressLookup(fetch: EgressLookup.urlSessionFetch)) { self.egress = egress }

    public func run(webRTC: @escaping @Sendable () async -> WebRTCGathering?) async throws(NetworkToolError) -> LeakObservations {
        var observations = LeakObservations(tunnel: TunnelState.current())
        async let egressResults = egress.observe()
        async let stunResults = Self.stunAll()
        async let dnsResults = Self.dnsAll()
        async let gathering = webRTC()
        observations.egress = await egressResults
        observations.stun = await stunResults
        observations.dns = await dnsResults
        let gathered = await gathering
        observations.webRTC = gathered?.candidates
        observations.webRTCComplete = gathered?.complete ?? false
        observations.webRTCGaps = gathered?.gaps ?? []
        if Task.isCancelled { throw .cancelled }
        // One text per address from here on, so the geo results match the addresses they describe.
        observations = observations.normalized()

        let lookup = egress
        let publicAddresses = LeakAnalysis.geoLookupAddresses(observations)
        observations.geo = await withTaskGroup(of: (String, IPGeo?).self, returning: [String: IPGeo].self) { group in
            for ip in publicAddresses { group.addTask { (ip, await lookup.geo(ip)) } }
            var geo: [String: IPGeo] = [:]
            // Kept under the address asked about, and only when the service answered for that address (not, say,
            // for the address the request came from).
            for await (ip, value) in group where value.flatMap({ IPAddressText.canonical($0.ip) }) == ip { geo[ip] = value }
            return geo
        }
        if Task.isCancelled { throw .cancelled }
        return observations
    }

    private static func stunAll() async -> [String: STUN.Endpoint?] {
        await withTaskGroup(of: (String, STUN.Endpoint?).self, returning: [String: STUN.Endpoint?].self) { group in
            for server in STUN.servers {
                group.addTask { (server.name, (try? await STUNClient.query(host: server.host, port: server.port)) ?? nil) }
            }
            var results: [String: STUN.Endpoint?] = [:]
            for await (name, endpoint) in group { results.updateValue(endpoint, forKey: name) }
            return results
        }
    }

    private static func dnsAll() async -> [String: DNSWhoami.Answer?] {
        await withTaskGroup(of: (String, DNSWhoami.Answer?).self, returning: [String: DNSWhoami.Answer?].self) { group in
            for name in DNSWhoami.names {
                group.addTask { (name, (try? await DNSWhoami.query(name)) ?? nil) }
            }
            var results: [String: DNSWhoami.Answer?] = [:]
            for await (name, answer) in group { results.updateValue(answer, forKey: name) }
            return results
        }
    }
}
#endif
