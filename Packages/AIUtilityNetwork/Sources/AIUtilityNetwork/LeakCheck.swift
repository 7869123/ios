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
        self.address = address; self.port = port; self.kind = kind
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
    public let candidates: [ICECandidate]
    /// True when the page saw the end of candidate gathering; false when it reported what it had at its time limit.
    public let complete: Bool
    public init(candidates: [ICECandidate], complete: Bool) { self.candidates = candidates; self.complete = complete }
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
    /// DNS resolver per query name (nil: no answer).
    public var dns: [String: DNSWhoami.Answer?]
    /// Geo of every address involved, by address.
    public var geo: [String: IPGeo]

    public init(tunnel: TunnelState, egress: [EgressObservation.Source: EgressObservation?] = [:], stun: [String: STUN.Endpoint?] = [:],
                webRTC: [ICECandidate]? = nil, webRTCComplete: Bool = true, dns: [String: DNSWhoami.Answer?] = [:],
                geo: [String: IPGeo] = [:]) {
        self.tunnel = tunnel; self.egress = egress; self.stun = stun; self.webRTC = webRTC; self.webRTCComplete = webRTCComplete
        self.dns = dns; self.geo = geo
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
    public var id: String { kind.rawValue + title }
}

/// The overall answer. A VPN or proxy being on is never evidence by itself.
public enum LeakVerdict: Sendable, Equatable {
    /// At least one comparison showed traffic leaving outside the VPN / proxy.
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
            summary = LeakFinding(kind: .summary, severity: .warning, title: "发现异常",
                                  detail: "至少一项检查发现流量没有经过 VPN / 代理，见下方标红的项目。" + tunnel)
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

    static func checks(_ o: LeakObservations) -> [LeakFinding] {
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
        if o.webRTC == nil { unfinished.append("网页 WebRTC") }
        else if !o.webRTCComplete { unfinished.append("网页 WebRTC（到时限仍没有收集完）") }
        return unfinished
    }

    /// DNS diagnostic names with no answer (or never queried).
    static func unfinishedDNSProbes(_ o: LeakObservations) -> [String] {
        DNSWhoami.names.filter { name in (o.dns[name] ?? nil) == nil }
    }

    private static func webRTCFindings(_ o: LeakObservations, https: [EgressObservation], tunnelOn: Bool) -> [LeakFinding] {
        var out: [LeakFinding] = []
        let unfinished = unfinishedUDPProbes(o)
        let httpsIPs = Set(https.map(\.ip))
        let stunIPs: [String] = o.stun.values.compactMap { $0?.address }
        let candidates: [ICECandidate] = o.webRTC ?? []
        let reflexive: [String] = candidates.filter { $0.kind == .srflx && !$0.isMDNS }.map(\.address)
        let udp = Set(stunIPs + reflexive).filter { IPAddressText.isPublic($0) }
        // Compared within one family: a v6 STUN answer is not a leak just because HTTPS went over v4.
        let httpsFamilies = Set(httpsIPs.compactMap { IPAddressText.family($0) })
        let unexpected = udp.filter { ip in
            guard let family = IPAddressText.family(ip), httpsFamilies.contains(family) else { return false }
            return !httpsIPs.contains(ip)
        }.sorted()

        let comparable = udp.filter { ip in IPAddressText.family(ip).map { httpsFamilies.contains($0) } ?? false }
        if httpsIPs.isEmpty {
            out.append(LeakFinding(kind: .webRTC, severity: .inconclusive, title: "WebRTC / UDP：证据不足",
                                   detail: "没有取到网页（HTTPS）出口，无法比较 UDP 是否走了别的出口。"))
        } else if !unexpected.isEmpty {
            let seen = "通过 UDP（STUN / WebRTC）看到的地址：" + describe(unexpected, o)
            let web = "，网页（HTTPS）看到的是：" + describe(httpsIPs.sorted(), o)
            let meaning = tunnelOn
                ? "。开着 VPN / 代理时，说明 UDP 流量没有走代理，网页里的 WebRTC 会暴露这个地址。"
                : "。没有开 VPN / 代理时，通常是运营商对 UDP 用了不同的出口，不算泄漏。"
            out.append(LeakFinding(kind: .webRTC, severity: tunnelOn ? .warning : .info,
                                   title: tunnelOn ? "WebRTC / UDP 可能泄漏真实 IP" : "UDP 出口与网页出口不同",
                                   detail: seen + web + meaning))
        } else if !comparable.isEmpty, !unfinished.isEmpty {
            out.append(LeakFinding(kind: .webRTC, severity: .inconclusive, title: "WebRTC / UDP：证据不足",
                                   detail: "已取到的 UDP 地址与网页出口一致（" + describe(comparable.sorted(), o) + "），但"
                                    + unfinished.joined(separator: "、") + "没有完成，它们可能看到别的地址，不能判断。"))
        } else if !comparable.isEmpty {
            out.append(LeakFinding(kind: .webRTC, severity: .clear, title: "WebRTC / UDP 未发现异常",
                                   detail: "STUN 和网页 WebRTC 都完成了，UDP 看到的地址与网页出口一致：" + describe(comparable.sorted(), o) + "。"))
        } else if !udp.isEmpty {
            out.append(LeakFinding(kind: .webRTC, severity: .inconclusive, title: "WebRTC / UDP：证据不足",
                                   detail: "UDP 只取到与网页出口不同地址族的地址（" + describe(udp.sorted(), o)
                                    + "），两者无法比较。"))
        } else {
            out.append(LeakFinding(kind: .webRTC, severity: .inconclusive, title: "WebRTC / UDP：证据不足",
                                   detail: "STUN 没有回应，网页里的 WebRTC 也没有给出公网地址。可能是 UDP 被拦截，也可能是探测超时或失败，无法判断 UDP 是否绕过。"))
        }
        let exposesLAN = candidates.contains { $0.kind == .host && !$0.isMDNS && !IPAddressText.isPublic($0.address) }
        if exposesLAN {
            out.append(LeakFinding(kind: .webRTC, severity: .info, title: "WebRTC 列出了局域网地址",
                                   detail: "网页里的 WebRTC 给出了本机局域网地址（没有用 mDNS 名称隐藏）。"))
        }
        return out
    }

    private static func dnsFindings(_ o: LeakObservations, https: [EgressObservation], tunnelOn: Bool) -> [LeakFinding] {
        let resolvers: [String] = Set(o.dns.values.compactMap { $0?.resolver }).sorted()
        guard !resolvers.isEmpty else {
            return [LeakFinding(kind: .dns, severity: .inconclusive, title: "DNS：证据不足",
                                detail: "检测用的域名没有解析成功（可能被网络拦截，也可能超时），没有取到 DNS 解析器，无法判断。")]
        }
        guard tunnelOn else {
            return [LeakFinding(kind: .dns, severity: .info, title: "DNS 解析器", detail: describe(resolvers, o) + "。")]
        }
        var exitCountries = Set<String>()
        for observation in https {
            if let code = o.geo[observation.ip]?.countryCode ?? observation.country { exitCountries.insert(code.uppercased()) }
        }
        var resolverCountries = Set<String>()
        var unknown: [String] = []
        for resolver in resolvers {
            if let code = o.geo[resolver]?.countryCode { resolverCountries.insert(code.uppercased()) } else { unknown.append(resolver) }
        }
        let elsewhere = resolverCountries.subtracting(exitCountries).sorted()
        if !exitCountries.isEmpty, !elsewhere.isEmpty {
            let detail = "DNS 解析器在 " + elsewhere.joined(separator: "、") + "，网页出口在 "
                + exitCountries.sorted().joined(separator: "、") + "。解析器：" + describe(resolvers, o)
                + "。域名查询可能没有走 VPN / 代理，本地网络可能看到你访问了哪些网站。"
            return [LeakFinding(kind: .dns, severity: .warning, title: "DNS 可能泄漏", detail: detail)]
        }
        guard !exitCountries.isEmpty, unknown.isEmpty else {
            return [LeakFinding(kind: .dns, severity: .inconclusive, title: "DNS：证据不足",
                                detail: "解析器：" + describe(resolvers, o) + "。缺少解析器或网页出口的地区信息，无法比较。")]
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

    private static func ipv6Findings(_ o: LeakObservations, https: [EgressObservation], tunnelOn: Bool) -> [LeakFinding] {
        guard tunnelOn else { return [] }
        func lacking(_ reason: String) -> [LeakFinding] {
            [LeakFinding(kind: .ipv6, severity: .inconclusive, title: "IPv6：证据不足", detail: reason)]
        }
        // Every web exit counts as a reference, not just the Cloudflare IPv4 probe (ip.sb or the default route may
        // be the only IPv4 exit that answered).
        let v6 = https.filter { IPAddressText.family($0.ip) == .v6 }
        let v4 = https.filter { IPAddressText.family($0.ip) == .v4 }
        guard !v6.isEmpty else {
            return lacking("没有取到 IPv6 出口（网络没有 IPv6、被 VPN 拦截，或探测失败都会这样），没有检查 IPv6 是否绕过。")
        }
        guard !v4.isEmpty else { return lacking("没有取到 IPv4 出口，无法与 IPv6 出口比较。") }
        let v6IPs = Set(v6.map(\.ip)).sorted()
        let v4IPs = Set(v4.map(\.ip)).sorted()
        let asn4 = Set(v4IPs.compactMap { o.geo[$0]?.asn })
        guard !asn4.isEmpty else { return lacking("缺少 IPv4 出口的网络归属（ASN），无法比较。") }
        let elsewhere = v6IPs.filter { ip in o.geo[ip]?.asn.map { !asn4.contains($0) } ?? false }
        if !elsewhere.isEmpty {
            let detail = "IPv6 出口 " + describe(elsewhere, o) + " 与 IPv4 出口 " + describe(v4IPs, o)
                + " 属于不同网络，IPv6 流量可能没有经过 VPN / 代理。"
            return [LeakFinding(kind: .ipv6, severity: .warning, title: "IPv6 可能绕过 VPN / 代理", detail: detail)]
        }
        guard v6IPs.allSatisfy({ o.geo[$0]?.asn != nil }) else {
            return lacking("缺少 IPv6 出口的网络归属（ASN），无法比较。")
        }
        return [LeakFinding(kind: .ipv6, severity: .clear, title: "IPv6 未发现异常",
                            detail: "IPv6 出口 " + describe(v6IPs, o) + " 与 IPv4 出口 " + describe(v4IPs, o) + " 属于同一网络。")]
    }

    private static func splitRoutingFindings(_ o: LeakObservations, https: [EgressObservation]) -> [LeakFinding] {
        guard let domestic = o.egress[.ipipDomestic] ?? nil, let foreign = https.map(\.ip).sorted().first,
              !https.contains(where: { $0.ip == domestic.ip }) else { return [] }
        let place = domestic.country.map { "（" + $0 + "）" } ?? ""
        let detail = "国内网站看到 " + domestic.ip + place + "，国外网站看到 " + foreign + "。使用分流规则的代理通常如此，不算泄漏。"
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
        if Task.isCancelled { throw .cancelled }

        var addresses = Set<String>()
        for case let observation? in observations.egress.values where observation.source != .ipipDomestic { addresses.insert(observation.ip) }
        for case let endpoint? in observations.stun.values { addresses.insert(endpoint.address) }
        for case let answer? in observations.dns.values { addresses.insert(answer.resolver) }
        for candidate in observations.webRTC ?? [] where candidate.kind == .srflx && !candidate.isMDNS { addresses.insert(candidate.address) }
        let lookup = egress
        let publicAddresses = addresses.filter { IPAddressText.isPublic($0) }.sorted().prefix(12)
        observations.geo = await withTaskGroup(of: IPGeo?.self, returning: [String: IPGeo].self) { group in
            for ip in publicAddresses { group.addTask { await lookup.geo(ip) } }
            var geo: [String: IPGeo] = [:]
            for await value in group { if let value { geo[value.ip] = value } }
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
