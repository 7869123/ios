import Foundation
import Testing
@testable import AIUtilityNetwork

/// Documentation addresses only (RFC 5737 / RFC 3849), private-use AS numbers.
private let homeIP = "198.51.100.20"
private let exitIP = "203.0.113.10"
private let geo: [String: IPGeo] = [
    homeIP: IPGeo(ip: homeIP, countryCode: "AA", country: "Home", asn: 64501, organization: "Home ISP"),
    exitIP: IPGeo(ip: exitIP, countryCode: "BB", country: "Exit", asn: 64500, organization: "Exit Hosting"),
    "198.51.100.53": IPGeo(ip: "198.51.100.53", countryCode: "AA", country: "Home", asn: 64501, organization: "Home ISP"),
    "203.0.113.53": IPGeo(ip: "203.0.113.53", countryCode: "BB", country: "Exit", asn: 64500, organization: "Exit Hosting"),
    "2001:db8::10": IPGeo(ip: "2001:db8::10", countryCode: "AA", country: "Home", asn: 64501, organization: "Home ISP"),
    "2001:db8::20": IPGeo(ip: "2001:db8::20", countryCode: "BB", country: "Exit", asn: 64500, organization: "Exit Hosting"),
]
private let vpn = TunnelState.classify(scopedInterfaces: ["utun4", "en0"], httpProxyEnabled: false)
private let direct = TunnelState.classify(scopedInterfaces: ["en0"], httpProxyEnabled: false)

private func egress(_ ip: String, v6: String? = nil, domestic: String? = nil) -> [EgressObservation.Source: EgressObservation?] {
    var result: [EgressObservation.Source: EgressObservation?] = [
        .cloudflareDefault: EgressObservation(source: .cloudflareDefault, ip: ip, country: geo[ip]?.countryCode, detail: nil),
        .cloudflareIPv4: EgressObservation(source: .cloudflareIPv4, ip: ip, country: geo[ip]?.countryCode, detail: nil),
        .ipSB: EgressObservation(source: .ipSB, ip: ip, country: geo[ip]?.countryCode, detail: nil),
    ]
    result.updateValue(v6.map { EgressObservation(source: .cloudflareIPv6, ip: $0, country: nil, detail: nil) }, forKey: .cloudflareIPv6)
    result.updateValue(domestic.map { EgressObservation(source: .ipipDomestic, ip: $0, country: "示例地区", detail: nil) }, forKey: .ipipDomestic)
    return result
}

/// Every STUN server answered with `ip`.
private func allSTUN(_ ip: String) -> [String: STUN.Endpoint?] {
    var result: [String: STUN.Endpoint?] = [:]
    for server in STUN.servers { result.updateValue(STUN.Endpoint(address: ip, port: 5000), forKey: server.name) }
    return result
}

/// Every DNS diagnostic name answered by `resolver`.
private func allDNS(_ resolver: String) -> [String: DNSWhoami.Answer?] {
    var result: [String: DNSWhoami.Answer?] = [:]
    for name in DNSWhoami.names { result.updateValue(DNSWhoami.Answer(resolver: resolver, clientSubnet: nil), forKey: name) }
    return result
}

private func severities(_ findings: [LeakFinding], _ kind: LeakFinding.Kind) -> [LeakFinding.Severity] {
    findings.filter { $0.kind == kind }.map(\.severity)
}

@Suite("Leak analysis")
struct LeakAnalysisTests {
    @Test func consistentDirectConnectionHasNoWarning() {
        let o = LeakObservations(tunnel: direct, egress: egress(homeIP), stun: allSTUN(homeIP),
                                 webRTC: [], dns: ["whoami.ds.akahelp.net": DNSWhoami.Answer(resolver: "198.51.100.53", clientSubnet: nil)],
                                 geo: geo)
        let findings = LeakAnalysis.findings(o)
        #expect(findings.first?.kind == .summary)
        #expect(findings.first?.title == "未开 VPN / 代理，不判断泄漏")
        #expect(findings.first?.severity == .info) // Never shown as passed without a VPN / proxy.
        #expect(LeakAnalysis.verdict(o) == .notApplicable)
        #expect(findings.allSatisfy { $0.severity != .warning })
        #expect(severities(findings, .webRTC) == [.clear])
        #expect(severities(findings, .dns) == [.info])
    }

    @Test func udpBypassingTheVPNIsAWarning() {
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP), stun: ["Cloudflare STUN": STUN.Endpoint(address: homeIP, port: 5000)],
                                 dns: allDNS("203.0.113.53"), geo: geo)
        let findings = LeakAnalysis.findings(o)
        #expect(findings.first?.severity == .warning)
        #expect(findings.first?.title == "发现异常")
        #expect(LeakAnalysis.verdict(o) == .anomaly)
        #expect(severities(findings, .webRTC) == [.warning])
        #expect(findings.first { $0.kind == .webRTC }?.detail.contains(homeIP + "（AA AS64501 Home ISP）") == true)
        #expect(severities(findings, .dns) == [.clear])
    }

    @Test func sameUDPDifferenceWithoutVPNIsOnlyInformation() {
        let o = LeakObservations(tunnel: direct, egress: egress(exitIP), stun: ["Cloudflare STUN": STUN.Endpoint(address: homeIP, port: 5000)],
                                 geo: geo)
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .webRTC) == [.info])
        #expect(findings.first?.severity == .info)
    }

    @Test func webRTCReflexiveCandidateCounts() {
        let candidate = ICECandidate("candidate:1 1 udp 1677729535 \(homeIP) 50000 typ srflx raddr 0.0.0.0 rport 0")
        let lan = ICECandidate("candidate:2 1 udp 2122260223 192.168.1.20 50001 typ host")
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP), webRTC: [candidate, lan].compactMap { $0 }, geo: geo)
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .webRTC) == [.warning, .info])
    }

    @Test func otherFamilyIsNotComparedAcrossFamilies() {
        // HTTPS only over IPv4; a v6 STUN answer cannot be compared with it.
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP), stun: ["Google STUN": STUN.Endpoint(address: "2001:db8::10", port: 5000)],
                                 geo: geo)
        #expect(severities(LeakAnalysis.findings(o), .webRTC) == [.inconclusive])
    }

    @Test func resolverOutsideTheExitCountryIsADNSWarning() {
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP),
                                 dns: ["whoami.ds.akahelp.net": DNSWhoami.Answer(resolver: "198.51.100.53", clientSubnet: nil),
                                       "whoami.ipv6.akahelp.net": nil],
                                 geo: geo)
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .dns) == [.warning])
        #expect(findings.first?.title == "发现异常")
    }

    @Test func noDNSAnswerIsReported() {
        let o = LeakObservations(tunnel: direct, egress: egress(homeIP), dns: ["whoami.ds.akahelp.net": nil], geo: geo)
        let dns = LeakAnalysis.findings(o).first { $0.kind == .dns }
        #expect(dns?.title == "DNS：证据不足")
        #expect(dns?.severity == .inconclusive)
    }

    @Test func ipv6OnAnotherNetworkUnderVPN() {
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP, v6: "2001:db8::10"), geo: geo)
        #expect(severities(LeakAnalysis.findings(o), .ipv6) == [.warning])
        let withoutVPN = LeakObservations(tunnel: direct, egress: egress(exitIP, v6: "2001:db8::10"), geo: geo)
        #expect(severities(LeakAnalysis.findings(withoutVPN), .ipv6).isEmpty)
    }

    @Test func splitRoutingIsInformationOnly() {
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP, domestic: homeIP),
                                 stun: ["Cloudflare STUN": STUN.Endpoint(address: exitIP, port: 5000)], geo: geo)
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .splitRouting) == [.info])
        // UDP matches, but DNS and IPv6 had nothing to compare: the VPN being on is not evidence.
        #expect(findings.first?.title == "证据不足")
        #expect(findings.first?.severity == .inconclusive)
        #expect(findings.first?.detail.contains("DNS、IPv6") == true)
        #expect(findings.first?.detail.contains("utun4") == true)
    }

    @Test func nothingReachableStillGivesASummary() {
        let findings = LeakAnalysis.findings(LeakObservations(tunnel: direct))
        #expect(findings.first?.kind == .summary)
        #expect(findings.allSatisfy { $0.severity != .warning && $0.severity != .clear })
    }

    @Test func vpnWithEveryProbeFailingIsNeverClear() {
        let o = LeakObservations(tunnel: vpn, stun: ["Cloudflare STUN": nil, "Google STUN": nil],
                                 dns: ["whoami.ds.akahelp.net": nil])
        let findings = LeakAnalysis.findings(o)
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
        #expect(findings.first?.title == "证据不足")
        #expect(findings.first?.severity == .inconclusive)
        #expect(findings.allSatisfy { $0.severity != .clear })
        #expect(severities(findings, .webRTC) == [.inconclusive])
        #expect(severities(findings, .dns) == [.inconclusive])
        #expect(severities(findings, .ipv6) == [.inconclusive])
    }

    @Test func vpnWithEveryCheckComparableAndMatchingIsClear() {
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP, v6: "2001:db8::20"), stun: allSTUN(exitIP), webRTC: [],
                                 dns: allDNS("203.0.113.53"), geo: geo)
        let findings = LeakAnalysis.findings(o)
        #expect(LeakAnalysis.verdict(o) == .clear)
        #expect(findings.first?.title == "未发现异常")
        #expect(findings.first?.severity == .clear)
        #expect(severities(findings, .webRTC) == [.clear])
        #expect(severities(findings, .dns) == [.clear])
        #expect(severities(findings, .ipv6) == [.clear])
    }

    @Test func oneTimedOutCheckKeepsTheVerdictInconclusive() {
        // Same as the clear case, but UDP had no answer (STUN timed out, WebRTC gave nothing).
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP, v6: "2001:db8::20"), stun: ["Cloudflare STUN": nil],
                                 dns: ["whoami.ds.akahelp.net": DNSWhoami.Answer(resolver: "203.0.113.53", clientSubnet: nil)], geo: geo)
        let findings = LeakAnalysis.findings(o)
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
        #expect(findings.first?.detail.contains("UDP / WebRTC") == true)
        #expect(severities(findings, .webRTC) == [.inconclusive])
    }

    @Test func missingGeoOrASNIsNotComparable() {
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP, v6: "2001:db8::99"),
                                 stun: ["Cloudflare STUN": STUN.Endpoint(address: exitIP, port: 5000)],
                                 dns: ["whoami.ds.akahelp.net": DNSWhoami.Answer(resolver: "203.0.113.99", clientSubnet: nil)], geo: geo)
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .dns) == [.inconclusive])
        #expect(severities(findings, .ipv6) == [.inconclusive])
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
    }

    /// Everything complete and matching (the clear case), with one probe left unfinished.
    private func almostClear(stun: [String: STUN.Endpoint?] = allSTUN(exitIP), webRTC: [ICECandidate]? = [],
                             dns: [String: DNSWhoami.Answer?] = allDNS("203.0.113.53"),
                             egress observations: [EgressObservation.Source: EgressObservation?] = egress(exitIP, v6: "2001:db8::20")) -> LeakObservations {
        LeakObservations(tunnel: vpn, egress: observations, stun: stun, webRTC: webRTC, dns: dns, geo: geo)
    }

    @Test func oneSTUNServerFailingIsNotClear() {
        var stun = allSTUN(exitIP)
        stun.updateValue(nil, forKey: STUN.servers[1].name)
        let findings = LeakAnalysis.findings(almostClear(stun: stun))
        #expect(severities(findings, .webRTC) == [.inconclusive])
        #expect(findings.first { $0.kind == .webRTC }?.detail.contains(STUN.servers[1].name) == true)
        #expect(LeakAnalysis.verdict(almostClear(stun: stun)) == .inconclusive)
    }

    @Test func missingSTUNServerCountsAsUnfinished() {
        let o = almostClear(stun: [STUN.servers[0].name: STUN.Endpoint(address: exitIP, port: 5000)])
        #expect(severities(LeakAnalysis.findings(o), .webRTC) == [.inconclusive])
    }

    @Test func noWebRTCResultIsNotClear() {
        let o = almostClear(webRTC: nil)
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .webRTC) == [.inconclusive])
        #expect(findings.first { $0.kind == .webRTC }?.detail.contains("网页 WebRTC") == true)
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
    }

    @Test func webRTCThatTimedOutIsNotClear() {
        // The page reported at its 6 s limit: what it had matches, but gathering never finished.
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP, v6: "2001:db8::20"), stun: allSTUN(exitIP),
                                 webRTC: [], webRTCComplete: false, dns: allDNS("203.0.113.53"), geo: geo)
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .webRTC) == [.inconclusive])
        #expect(findings.first { $0.kind == .webRTC }?.detail.contains("到时限仍没有收集完") == true)
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
    }

    @Test func webRTCAnomalyFoundBeforeTheTimeoutStillCounts() {
        let leak = ICECandidate("candidate:1 1 udp 1677729535 \(homeIP) 50000 typ srflx raddr 0.0.0.0 rport 0")
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP, v6: "2001:db8::20"), stun: allSTUN(exitIP),
                                 webRTC: [leak].compactMap { $0 }, webRTCComplete: false, dns: allDNS("203.0.113.53"), geo: geo)
        #expect(severities(LeakAnalysis.findings(o), .webRTC) == [.warning])
        #expect(LeakAnalysis.verdict(o) == .anomaly)
    }

    @Test func oneDNSNameFailingIsNotClear() {
        var dns = allDNS("203.0.113.53")
        dns.updateValue(nil, forKey: DNSWhoami.names[2])
        let o = almostClear(dns: dns)
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .dns) == [.inconclusive])
        #expect(findings.first { $0.kind == .dns }?.detail.contains(DNSWhoami.names[2]) == true)
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
    }

    @Test func partialFailureDoesNotHideAnAnomaly() {
        // One STUN server sees the home address, the other failed: still an anomaly.
        var stun: [String: STUN.Endpoint?] = [:]
        stun.updateValue(STUN.Endpoint(address: homeIP, port: 5000), forKey: STUN.servers[0].name)
        stun.updateValue(nil, forKey: STUN.servers[1].name)
        let o = almostClear(stun: stun)
        #expect(severities(LeakAnalysis.findings(o), .webRTC) == [.warning])
        #expect(LeakAnalysis.verdict(o) == .anomaly)
    }

    @Test func ipv6UsesAnyIPv4ExitAsReference() {
        // The Cloudflare IPv4 probe failed and the default route went over IPv6; ip.sb still saw the IPv4 exit.
        let observations: [EgressObservation.Source: EgressObservation?] = [
            .cloudflareDefault: EgressObservation(source: .cloudflareDefault, ip: "2001:db8::20", country: "BB", detail: nil),
            .cloudflareIPv4: nil,
            .cloudflareIPv6: EgressObservation(source: .cloudflareIPv6, ip: "2001:db8::20", country: "BB", detail: nil),
            .ipSB: EgressObservation(source: .ipSB, ip: exitIP, country: "BB", detail: nil),
        ]
        #expect(severities(LeakAnalysis.findings(almostClear(egress: observations)), .ipv6) == [.clear])
        var leaking = observations
        leaking.updateValue(EgressObservation(source: .cloudflareIPv6, ip: "2001:db8::10", country: "AA", detail: nil), forKey: .cloudflareIPv6)
        #expect(severities(LeakAnalysis.findings(almostClear(egress: leaking)), .ipv6) == [.warning])
    }

    @Test func noWebExitMakesUDPInconclusive() {
        let o = LeakObservations(tunnel: vpn, stun: ["Cloudflare STUN": STUN.Endpoint(address: homeIP, port: 5000)], geo: geo)
        #expect(severities(LeakAnalysis.findings(o), .webRTC) == [.inconclusive])
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
    }
}

@Suite("Review samples")
struct ReviewSampleTests {
    @Test func leakSampleShowsEverySeverity() {
        let findings = LeakAnalysis.findings(NetworkReviewSamples.leak)
        #expect(findings.first?.severity == .warning)
        #expect(Set(findings.map(\.severity)) == [.clear, .info, .inconclusive, .warning])
        #expect(NetworkReviewSamples.leak.webRTC?.count == 2)
    }
}
