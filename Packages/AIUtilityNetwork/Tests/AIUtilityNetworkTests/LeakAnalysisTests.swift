import Foundation
import Testing
@testable import AIUtilityNetwork

/// Documentation addresses only (RFC 5737 / RFC 3849), private-use AS numbers.
private let homeIP = "198.51.100.20"
private let exitIP = "203.0.113.10"
private let matchingWebCandidate = ICECandidate(address: exitIP, port: 50000, kind: .srflx, isMDNS: false)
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
        #expect(severities(findings, .webRTC) == [.info])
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
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP, v6: "2001:db8::20"), stun: allSTUN(exitIP),
                                 webRTC: [matchingWebCandidate], dns: allDNS("203.0.113.53"), geo: geo)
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

    /// Everything complete and matching unless a test overrides a probe.
    private func almostClear(stun: [String: STUN.Endpoint?] = allSTUN(exitIP), webRTC: [ICECandidate]? = [matchingWebCandidate],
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

    @Test func completedPageWithoutComparablePublicCandidatesIsNotClear() {
        let hidden = ICECandidate(address: "fixture.local", port: 50001, kind: .host, isMDNS: true)
        let relay = ICECandidate(address: exitIP, port: 50002, kind: .relay, isMDNS: false)
        let cases: [[ICECandidate]] = [[], [hidden], [relay]]
        for candidates in cases {
            var o = almostClear(webRTC: candidates)
            for tunnel in [vpn, TunnelState(vpnInterfaces: [], httpProxy: true)] {
                o.tunnel = tunnel
                let findings = LeakAnalysis.findings(o)
                #expect(o.webRTCComplete && o.webRTCGaps.isEmpty)
                #expect(severities(findings, .webRTC) == [.inconclusive])
                #expect(severities(findings, .dns) == [.clear])
                #expect(severities(findings, .ipv6) == [.clear])
                #expect(findings.first { $0.kind == .webRTC }?.detail.contains("没有提供可比较的公网候选地址") == true)
                #expect(LeakAnalysis.verdict(o) == .inconclusive)
            }
        }
    }

    @Test func emptyPageDoesNotHideNativeMismatch() {
        let o = almostClear(stun: allSTUN(homeIP), webRTC: [])
        let finding = LeakAnalysis.findings(o).first { $0.kind == .webRTC }
        #expect(finding?.severity == .warning)
        #expect(finding?.confirmedExposure == false)
        #expect(LeakAnalysis.verdict(o) == .anomaly)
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

    // MARK: Public host candidates and mixed families (review N02)

    @Test func publicHostCandidateDifferentFromTheExitIsAnAnomaly() {
        // STUN went through the VPN, but the page reads the real public address from a host candidate.
        let host = ICECandidate("candidate:3 1 udp 2122260223 \(homeIP) 50002 typ host")
        let o = almostClear(webRTC: [host].compactMap { $0 })
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .webRTC) == [.warning])
        #expect(LeakAnalysis.verdict(o) == .anomaly)
        #expect(findings.first?.title == "发现异常")
        let detail = findings.first { $0.kind == .webRTC }?.detail ?? ""
        // The evidence keeps its source: the page's host candidate, not the app's own STUN query.
        #expect(detail.contains("网页 WebRTC 本机（host）候选：" + homeIP))
        #expect(!detail.contains("App 原生 STUN："))
    }

    @Test func nativeSTUNEvidenceIsLabelledAsNative() {
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP), stun: ["Cloudflare STUN": STUN.Endpoint(address: homeIP, port: 5000)],
                                 webRTC: [], dns: allDNS("203.0.113.53"), geo: geo)
        let detail = LeakAnalysis.findings(o).first { $0.kind == .webRTC }?.detail ?? ""
        #expect(detail.contains("App 原生 STUN：" + homeIP))
        #expect(!detail.contains("网页 WebRTC 本机"))
    }

    @Test func publicHostCandidateEqualToTheExitIsExplained() {
        let host = ICECandidate("candidate:3 1 udp 2122260223 \(exitIP) 50002 typ host")
        let o = almostClear(webRTC: [host].compactMap { $0 })
        #expect(severities(LeakAnalysis.findings(o), .webRTC) == [.clear])
        #expect(LeakAnalysis.verdict(o) == .clear)
    }

    @Test func publicHostCandidateInAnotherFamilyIsNotClear() {
        // HTTPS only over IPv4 while the page reads a public IPv6 host address: cannot be compared, never clear.
        let host = ICECandidate("candidate:4 1 udp 2122194687 2001:db8::10 50003 typ host")
        let o = almostClear(webRTC: [host].compactMap { $0 }, egress: egress(exitIP))
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .webRTC) == [.inconclusive])
        #expect(findings.first { $0.kind == .webRTC }?.detail.contains("网页 WebRTC 本机（host）候选：2001:db8::10") == true)
        #expect(LeakAnalysis.verdict(o) != .clear)
        #expect(findings.first?.severity != .clear)
    }

    @Test func partlyComparableMixedFamiliesAreNotClear() {
        // Every IPv4 answer matches the exit, but one STUN server answered over IPv6 and HTTPS had no IPv6 exit.
        var stun = allSTUN(exitIP)
        stun.updateValue(STUN.Endpoint(address: "2001:db8::10", port: 5000), forKey: STUN.servers[1].name)
        let reflexive = ICECandidate("candidate:1 1 udp 1677729535 \(exitIP) 50000 typ srflx raddr 0.0.0.0 rport 0")
        let o = almostClear(stun: stun, webRTC: [reflexive].compactMap { $0 }, egress: egress(exitIP))
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .webRTC) == [.inconclusive])
        #expect(findings.first { $0.kind == .webRTC }?.detail.contains("App 原生 STUN：2001:db8::10") == true)
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
        #expect(findings.first?.title == "证据不足")
    }

    @Test func mixedFamiliesStillReportTheComparableAnomaly() {
        // An IPv6 address that cannot be compared does not hide an IPv4 one that differs from the exit.
        let v6 = ICECandidate("candidate:4 1 udp 2122194687 2001:db8::10 50003 typ host")
        let v4 = ICECandidate("candidate:3 1 udp 2122260223 \(homeIP) 50002 typ host")
        let o = almostClear(webRTC: [v6, v4].compactMap { $0 }, egress: egress(exitIP))
        #expect(severities(LeakAnalysis.findings(o), .webRTC) == [.warning])
        #expect(LeakAnalysis.verdict(o) == .anomaly)
    }

    @Test func bothFamiliesComparableAndMatchingIsClear() {
        let v6 = ICECandidate("candidate:4 1 udp 2122194687 2001:db8::20 50003 typ host")
        let v4 = ICECandidate("candidate:1 1 udp 1677729535 \(exitIP) 50000 typ srflx raddr 0.0.0.0 rport 0")
        let o = almostClear(webRTC: [v6, v4].compactMap { $0 })
        #expect(severities(LeakAnalysis.findings(o), .webRTC) == [.clear])
        #expect(LeakAnalysis.verdict(o) == .clear)
    }

    @Test func relayCandidateIsNeverClear() {
        // The page configures no relay server, so a relay address cannot be explained or compared.
        let relay = ICECandidate("candidate:5 1 udp 41885439 203.0.113.77 50004 typ relay raddr 0.0.0.0 rport 0")
        let o = almostClear(webRTC: [relay].compactMap { $0 })
        #expect(severities(LeakAnalysis.findings(o), .webRTC) == [.inconclusive])
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
    }

    @Test func nonPublicSTUNAnswerIsNotClear() {
        // A STUN server on the internet answered with a shared (CGNAT) address: unexplained, so never clear, and
        // never a leak warning either (it is nobody's exit). Not sent for a geo lookup.
        var stun = allSTUN(exitIP)
        stun.updateValue(STUN.Endpoint(address: "100.64.0.8", port: 5000), forKey: STUN.servers[1].name)
        let o = almostClear(stun: stun)
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .webRTC) == [.inconclusive])
        #expect(findings.first { $0.kind == .webRTC }?.detail.contains("App 原生 STUN：100.64.0.8") == true)
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
        #expect(!LeakAnalysis.geoLookupAddresses(o).contains("100.64.0.8"))
    }

    @Test func nonPublicReflexiveCandidateIsNotClear() {
        let reflexive = ICECandidate("candidate:1 1 udp 1677729535 192.168.1.30 50000 typ srflx raddr 0.0.0.0 rport 0")
        let o = almostClear(webRTC: [reflexive].compactMap { $0 })
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .webRTC) == [.inconclusive])
        #expect(findings.first { $0.kind == .webRTC }?.detail.contains("网页 WebRTC 反射（srflx）候选：192.168.1.30") == true)
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
    }

    @Test func privateHostCandidateStaysALANNote() {
        // A private host address is the LAN note's business, not an unexplained UDP address.
        let lan = ICECandidate("candidate:2 1 udp 2122260223 192.168.1.20 50001 typ host")
        let candidates = [lan].compactMap { $0 }
        let o = almostClear(webRTC: candidates)
        #expect(severities(LeakAnalysis.findings(o), .webRTC) == [.inconclusive, .info])
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
        let matching = almostClear(webRTC: candidates + [matchingWebCandidate])
        #expect(severities(LeakAnalysis.findings(matching), .webRTC) == [.clear, .info])
        #expect(LeakAnalysis.verdict(matching) == .clear)
    }

    @Test func publicHostCandidateWithoutVPNIsOnlyInformation() {
        let host = ICECandidate("candidate:3 1 udp 2122260223 \(homeIP) 50002 typ host")
        let o = LeakObservations(tunnel: direct, egress: egress(exitIP), stun: allSTUN(exitIP), webRTC: [host].compactMap { $0 }, geo: geo)
        #expect(severities(LeakAnalysis.findings(o), .webRTC) == [.info])
        #expect(LeakAnalysis.verdict(o) == .notApplicable)
    }

    @Test func geoLookupIncludesPublicHostCandidatesAfterTheExits() {
        let host = ICECandidate("candidate:3 1 udp 2122260223 \(homeIP) 50002 typ host")
        let lan = ICECandidate("candidate:2 1 udp 2122260223 192.168.1.20 50001 typ host")
        let hidden = ICECandidate("candidate:6 1 udp 2122260223 4f1c6d7e-1111-2222-3333-444455556666.local 50005 typ host")
        let o = almostClear(webRTC: [host, lan, hidden].compactMap { $0 })
        let addresses = LeakAnalysis.geoLookupAddresses(o)
        #expect(addresses.contains(homeIP))
        #expect(!addresses.contains("192.168.1.20"))
        #expect(!addresses.contains { $0.hasSuffix(".local") })
        // The web exits and resolvers come first, so a long candidate list cannot push them out of the lookup.
        let crowded = LeakAnalysis.geoLookupAddresses(o, limit: 2)
        #expect(crowded.allSatisfy { [exitIP, "2001:db8::20", "203.0.113.53"].contains($0) })
    }

    // MARK: Incomplete WebRTC gathering (app review item 11)

    @Test func truncatedOrUnreadableGatheringIsNotClear() {
        for gap in [WebRTCGathering.Gap.truncated, .unparsed, .failed] {
            // `webRTCComplete` left at its default: the recorded gap alone keeps the check from being clear.
            let o = LeakObservations(tunnel: vpn, egress: egress(exitIP, v6: "2001:db8::20"), stun: allSTUN(exitIP),
                                     webRTC: [], webRTCGaps: [gap], dns: allDNS("203.0.113.53"), geo: geo)
            let findings = LeakAnalysis.findings(o)
            #expect(severities(findings, .webRTC) == [.inconclusive])
            #expect(findings.first { $0.kind == .webRTC }?.detail.contains(gap.summary) == true)
            #expect(LeakAnalysis.verdict(o) == .inconclusive)
        }
    }
}

/// Network review items N04–N06 and L04: one address in several texts, observed facts kept apart from
/// suspected and confirmed exposure, partial region / network evidence, and split routing per address family.
@Suite("Leak analysis evidence")
struct LeakEvidenceTests {
    /// A second exit of the same VPN (same network as `exitIP`, another country) and one with no geo at all.
    private static let otherExit = "203.0.113.11"
    private static let unknownExit = "203.0.113.12"
    private static let sameNetworkGeo: [String: IPGeo] = geo.merging([
        otherExit: IPGeo(ip: otherExit, countryCode: "CC", country: "Other", asn: 64500, organization: "Exit Hosting"),
        "203.0.113.13": IPGeo(ip: "203.0.113.13", countryCode: "BB", country: "Exit", asn: 64500, organization: "Exit Hosting"),
        "203.0.113.54": IPGeo(ip: "203.0.113.54", countryCode: "CC", country: "Other", asn: 64500, organization: "Exit Hosting"),
    ]) { first, _ in first }

    private func complete(egress observations: [EgressObservation.Source: EgressObservation?] = egress(exitIP, v6: "2001:db8::20"),
                          stun: [String: STUN.Endpoint?] = allSTUN(exitIP), webRTC: [ICECandidate] = [matchingWebCandidate],
                          dns: [String: DNSWhoami.Answer?] = allDNS("203.0.113.53"), geo table: [String: IPGeo] = geo) -> LeakObservations {
        LeakObservations(tunnel: vpn, egress: observations, stun: stun, webRTC: webRTC, dns: dns, geo: table)
    }

    private func finding(_ o: LeakObservations, _ kind: LeakFinding.Kind) -> LeakFinding? {
        LeakAnalysis.findings(o).first { $0.kind == kind }
    }

    // MARK: N04 one address, several texts

    @Test func equivalentIPv6TextsAreOneAddress() {
        // Exit, STUN answer, WebRTC candidate and geo key all name 2001:db8::20, each written differently.
        var stun = allSTUN(exitIP)
        stun.updateValue(STUN.Endpoint(address: "2001:DB8:0:0:0:0:0:20", port: 5000), forKey: STUN.servers[1].name)
        let host = ICECandidate("candidate:4 1 udp 2122194687 2001:db8:0::20 50003 typ host")
        var table = geo
        table["2001:DB8::0020"] = table.removeValue(forKey: "2001:db8::20")
        let o = complete(egress: egress(exitIP, v6: "2001:0db8::0020"), stun: stun, webRTC: [host].compactMap { $0 }, geo: table)
        let findings = LeakAnalysis.findings(o)
        #expect(severities(findings, .webRTC) == [.clear])
        #expect(severities(findings, .ipv6) == [.clear])
        #expect(LeakAnalysis.verdict(o) == .clear)
        #expect(LeakAnalysis.geoLookupAddresses(o).filter { $0.contains(":") } == ["2001:db8::20"])
    }

    @Test func equivalentResolverTextsAreOneResolver() {
        let answer = DNSWhoami.answer(fromRecords: [["ns", "2001:DB8::53"], ["ns", "2001:db8:0:0::53"]])
        #expect(answer?.resolvers == ["2001:db8::53"])
    }

    @Test func normalizationKeepsNonAddressesAndIsStable() {
        let hidden = ICECandidate("candidate:6 1 udp 2122260223 4f1c6d7e-1111-2222-3333-444455556666.local 50005 typ host")
        let o = complete(webRTC: [hidden].compactMap { $0 })
        #expect(o.normalized().webRTC?.first?.address == "4f1c6d7e-1111-2222-3333-444455556666.local")
        #expect(o.normalized().normalized() == o.normalized())
    }

    // MARK: N05 observed, suspected, confirmed

    @Test func nativeOnlyDifferenceIsSuspectedNotConfirmed() {
        let o = complete(stun: ["Cloudflare STUN": STUN.Endpoint(address: homeIP, port: 5000), "Google STUN": STUN.Endpoint(address: homeIP, port: 5001)])
        let udp = finding(o, .webRTC)
        #expect(udp?.severity == .warning)
        #expect(udp?.confirmedExposure == false)
        #expect(udp?.title == "UDP 疑似绕过 VPN / 代理")
        #expect(udp?.detail.contains("疑似") == true)
        #expect(udp?.detail.contains("已确认") == false)
        let summary = LeakAnalysis.findings(o).first
        #expect(summary?.title == "发现异常")
        #expect(summary?.detail.contains("疑似异常：UDP / WebRTC") == true)
        #expect(summary?.detail.contains("已确认") == false)
        #expect(summary?.detail.contains("发现流量没有经过") == false)
    }

    @Test func addressThePageReadIsConfirmed() {
        let reflexive = ICECandidate("candidate:1 1 udp 1677729535 \(homeIP) 50000 typ srflx raddr 0.0.0.0 rport 0")
        let o = complete(webRTC: [reflexive].compactMap { $0 })
        let udp = finding(o, .webRTC)
        #expect(udp?.severity == .warning)
        #expect(udp?.confirmedExposure == true)
        #expect(udp?.title == "网页 WebRTC 可读到出口以外的地址")
        #expect(udp?.detail.contains("已确认") == true)
        #expect(LeakAnalysis.findings(o).first?.detail.contains("已确认") == true)
        #expect(LeakAnalysis.verdict(o) == .anomaly)
    }

    @Test func multiExitVPNSeenByTheWebIsClear() {
        // Two exits of one VPN, in two countries: each probe saw one of them, so everything is explained.
        var observations = egress(exitIP, v6: "2001:db8::20")
        observations.updateValue(EgressObservation(source: .ipSB, ip: Self.otherExit, country: "CC", detail: nil), forKey: .ipSB)
        var stun = allSTUN(exitIP)
        stun.updateValue(STUN.Endpoint(address: Self.otherExit, port: 5000), forKey: STUN.servers[1].name)
        let o = complete(egress: observations, stun: stun, dns: allDNS("203.0.113.54"), geo: Self.sameNetworkGeo)
        #expect(LeakAnalysis.verdict(o) == .clear)
        #expect(severities(LeakAnalysis.findings(o), .dns) == [.clear])
    }

    @Test func udpExitOnTheVPNsNetworkIsNotALeakButNotClear() {
        // UDP left through another exit of the same network the web exit belongs to (not seen over HTTPS).
        var stun = allSTUN(exitIP)
        stun.updateValue(STUN.Endpoint(address: "203.0.113.13", port: 5000), forKey: STUN.servers[1].name)
        let o = complete(stun: stun, geo: Self.sameNetworkGeo)
        let udp = finding(o, .webRTC)
        #expect(udp?.severity == .inconclusive)
        #expect(udp?.detail.contains("同一 VPN / 代理的另一个出口") == true)
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
    }

    @Test func vpnsOwnResolverElsewhereIsNotALeakButNotClear() {
        // The resolver is in another country, on the exit's network: likely the VPN's own DNS in another place.
        let o = complete(dns: allDNS("203.0.113.54"), geo: Self.sameNetworkGeo)
        let dns = finding(o, .dns)
        #expect(dns?.severity == .inconclusive)
        #expect(dns?.detail.contains("异地 DNS") == true)
        #expect(LeakAnalysis.verdict(o) == .inconclusive)
    }

    @Test func resolverElsewhereOnAnotherNetworkIsSuspected() {
        let o = complete(dns: allDNS("198.51.100.53"))
        let dns = finding(o, .dns)
        #expect(dns?.severity == .warning)
        #expect(dns?.title == "DNS 疑似泄漏")
        #expect(dns?.confirmedExposure == false)
        #expect(dns?.detail.contains("观测到") == true)
        #expect(LeakAnalysis.verdict(o) == .anomaly)
    }

    @Test func ipv6OnAnotherNetworkIsSuspected() {
        let o = complete(egress: egress(exitIP, v6: "2001:db8::10"))
        let ipv6 = finding(o, .ipv6)
        #expect(ipv6?.severity == .warning)
        #expect(ipv6?.title == "IPv6 疑似绕过 VPN / 代理")
        #expect(ipv6?.confirmedExposure == false)
    }

    // MARK: N06 regions as codes, every reference exit complete

    @Test func countryNamesAreNeverComparedWithCodes() {
        // The exit's geo and service give only a country name: no comparable region, neither a leak nor clear.
        var table = geo
        table[exitIP] = IPGeo(ip: exitIP, countryCode: nil, country: "Exit Country", asn: 64500, organization: "Exit Hosting")
        table["2001:db8::20"] = IPGeo(ip: "2001:db8::20", countryCode: nil, country: "Exit Country", asn: 64500, organization: "Exit Hosting")
        let observations: [EgressObservation.Source: EgressObservation?] = [
            .cloudflareDefault: EgressObservation(source: .cloudflareDefault, ip: exitIP, country: "XX", detail: nil),
            .ipSB: EgressObservation(source: .ipSB, ip: exitIP, country: "Exit Country", detail: nil),
            .cloudflareIPv6: EgressObservation(source: .cloudflareIPv6, ip: "2001:db8::20", country: nil, detail: nil),
        ]
        for resolver in ["198.51.100.53", "203.0.113.53"] {
            let o = complete(egress: observations, dns: allDNS(resolver), geo: table)
            #expect(severities(LeakAnalysis.findings(o), .dns) == [.inconclusive], "\(resolver)")
            #expect(LeakAnalysis.verdict(o) == .inconclusive)
        }
    }

    @Test func lowerCaseCodesAreCodes() {
        var table = geo
        table["203.0.113.53"] = IPGeo(ip: "203.0.113.53", countryCode: "bb", country: nil, asn: 64500, organization: nil)
        #expect(severities(LeakAnalysis.findings(complete(geo: table)), .dns) == [.clear])
    }

    @Test func exitWithoutRegionBlocksBothClearAndWarning() {
        var observations = egress(exitIP, v6: "2001:db8::20")
        observations.updateValue(EgressObservation(source: .ipSB, ip: Self.unknownExit, country: nil, detail: nil), forKey: .ipSB)
        // Matching resolver: an exit with unknown region keeps DNS from being clear.
        let matching = complete(egress: observations)
        #expect(severities(LeakAnalysis.findings(matching), .dns) == [.inconclusive])
        #expect(LeakAnalysis.verdict(matching) != .clear)
        // Resolver elsewhere: it may be in the unknown exit's region, so no definite warning either.
        let elsewhere = complete(egress: observations, dns: allDNS("198.51.100.53"))
        let dns = finding(elsewhere, .dns)
        #expect(dns?.severity == .inconclusive)
        #expect(dns?.detail.contains(Self.unknownExit) == true)
    }

    @Test func ipv6NeedsEveryIPv4ExitsNetwork() {
        var observations = egress(exitIP, v6: "2001:db8::20")
        observations.updateValue(EgressObservation(source: .ipSB, ip: Self.unknownExit, country: nil, detail: nil), forKey: .ipSB)
        #expect(severities(LeakAnalysis.findings(complete(egress: observations)), .ipv6) == [.inconclusive])
        observations.updateValue(EgressObservation(source: .cloudflareIPv6, ip: "2001:db8::10", country: nil, detail: nil), forKey: .cloudflareIPv6)
        let other = finding(complete(egress: observations), .ipv6)
        #expect(other?.severity == .inconclusive)
        #expect(other?.detail.contains(Self.unknownExit) == true)
    }

    // MARK: L04 split routing per family

    @Test func splitRoutingComparesOneFamily() {
        // Domestic site over IPv6, foreign exits only IPv4: nothing to compare, no split-routing claim.
        let v6Only = LeakObservations(tunnel: vpn, egress: egress(exitIP, domestic: "2001:db8::10"), geo: geo)
        #expect(severities(LeakAnalysis.findings(v6Only), .splitRouting).isEmpty)
        // Dual stack: the domestic IPv4 address is compared with the IPv4 exit only, and the detail says so.
        let dual = LeakObservations(tunnel: vpn, egress: egress(exitIP, v6: "2001:db8::20", domestic: homeIP), geo: geo)
        let split = finding(dual, .splitRouting)
        #expect(split?.severity == .info)
        #expect(split?.detail.contains("IPv4") == true)
        #expect(split?.detail.contains(exitIP) == true)
        #expect(split?.detail.contains("2001:db8::20") == false)
        // Same IPv4 address at home and abroad while IPv6 differs: not split routing.
        let same = LeakObservations(tunnel: vpn, egress: egress(exitIP, v6: "2001:db8::20", domestic: exitIP), geo: geo)
        #expect(severities(LeakAnalysis.findings(same), .splitRouting).isEmpty)
    }

    // MARK: Stricter address classes never make a check clear

    @Test func specialHostCandidatesAreNotSkippedAsLAN() {
        // Non-public but not local-network addresses (benchmarking range, a global address with a zone ID): the page
        // read them, nothing explains them, so UDP cannot be clear.
        for address in ["198.18.0.1", "192.0.0.8", "2001:db8::5%en0"] {
            let host = ICECandidate("candidate:3 1 udp 2122260223 \(address) 50002 typ host")
            let o = complete(webRTC: [host].compactMap { $0 })
            #expect(o.webRTC?.count == 1, "\(address)")
            #expect(severities(LeakAnalysis.findings(o), .webRTC) == [.inconclusive], "\(address)")
            #expect(LeakAnalysis.verdict(o) != .clear, "\(address)")
        }
        // Local-network host candidates (also link-local with a zone ID) stay the LAN check's.
        for address in ["192.168.1.20", "100.64.0.9", "fe80::1%en0", "fd00::9"] {
            let host = ICECandidate("candidate:3 1 udp 2122260223 \(address) 50002 typ host")
            let o = complete(webRTC: [host].compactMap { $0 })
            #expect(severities(LeakAnalysis.findings(o), .webRTC) == [.inconclusive, .info], "\(address)")
            #expect(LeakAnalysis.verdict(o) == .inconclusive, "\(address)")
        }
    }

    @Test func exitRegionNeedsOneUsableCode() {
        // No geo code for the exit: the services that saw it must agree on one code.
        var table = geo
        table[exitIP] = IPGeo(ip: exitIP, countryCode: nil, country: nil, asn: 64500, organization: "Exit Hosting")
        func observations(_ first: String?, _ second: String?) -> [EgressObservation.Source: EgressObservation?] {
            [.cloudflareDefault: EgressObservation(source: .cloudflareDefault, ip: exitIP, country: first, detail: nil),
             .ipSB: EgressObservation(source: .ipSB, ip: exitIP, country: second, detail: nil),
             .cloudflareIPv6: EgressObservation(source: .cloudflareIPv6, ip: "2001:db8::20", country: nil, detail: nil)]
        }
        let agreeing = complete(egress: observations("BB", "bb"), geo: table)
        #expect(severities(LeakAnalysis.findings(agreeing), .dns) == [.clear])
        let conflicting = complete(egress: observations("BB", "CC"), geo: table)
        #expect(severities(LeakAnalysis.findings(conflicting), .dns) == [.inconclusive])
        #expect(LeakAnalysis.verdict(conflicting) == .inconclusive)
        // A geo answer without a usable code ("XX": unknown) leaves the region unknown, whatever the services said.
        table[exitIP] = IPGeo(ip: exitIP, countryCode: "XX", country: nil, asn: 64500, organization: "Exit Hosting")
        let unknown = complete(egress: observations("BB", "BB"), geo: table)
        #expect(severities(LeakAnalysis.findings(unknown), .dns) == [.inconclusive])
        #expect(LeakAnalysis.verdict(unknown) == .inconclusive)
    }
}

@Suite("WebRTC candidate collection")
struct WebRTCCandidateCollectorTests {
    private static func line(_ n: Int) -> String {
        "candidate:\(n) 1 udp 2122260223 probe-\(n).local \(50000 + n) typ host"
    }

    @Test func endOfGatheringIsComplete() {
        var collector = WebRTCCandidateCollector()
        collector.add(Self.line(1))
        collector.add("candidate:2 1 udp 1677729535 203.0.113.10 50000 typ srflx raddr 0.0.0.0 rport 0")
        let gathering = collector.gathering(endedBy: nil)
        #expect(gathering.candidates.count == 2)
        #expect(gathering.complete)
    }

    @Test func timeoutKeepsWhatArrived() {
        // The app's own time limit fired before the page reported the end: the anomaly seen so far survives.
        var collector = WebRTCCandidateCollector()
        collector.add("candidate:1 1 udp 1677729535 198.51.100.20 50000 typ srflx raddr 0.0.0.0 rport 0")
        let gathering = collector.gathering(endedBy: .timedOut)
        #expect(gathering.candidates.map(\.address) == ["198.51.100.20"])
        #expect(!gathering.complete)
        #expect(gathering.gaps == [.timedOut])
        let o = LeakObservations(tunnel: vpn, egress: egress(exitIP), stun: allSTUN(exitIP), webRTC: gathering.candidates,
                                 webRTCComplete: gathering.complete, webRTCGaps: gathering.gaps, geo: geo)
        #expect(LeakAnalysis.verdict(o) == .anomaly)
    }

    @Test func tooManyCandidatesMarksTruncation() {
        var collector = WebRTCCandidateCollector()
        for n in 0..<(WebRTCCandidateCollector.maxCandidates + 1) { collector.add(Self.line(n)) }
        let gathering = collector.gathering(endedBy: nil)
        #expect(gathering.candidates.count == WebRTCCandidateCollector.maxCandidates)
        #expect(gathering.gaps == [.truncated])
        #expect(!gathering.complete)
    }

    @Test func overlongLineIsDroppedAndMarked() {
        var collector = WebRTCCandidateCollector()
        let long = "candidate:1 1 udp 1677729535 198.51.100.20 50000 typ srflx raddr 0.0.0.0 rport 0 "
            + String(repeating: "x", count: WebRTCCandidateCollector.maxLineLength)
        collector.add(long)
        let gathering = collector.gathering(endedBy: nil)
        #expect(gathering.candidates.isEmpty)
        #expect(gathering.gaps == [.truncated])
    }

    @Test func unreadableLineIsMarked() {
        var collector = WebRTCCandidateCollector()
        collector.add("candidate:1 1 udp 1677729535 not-an-address 50000 typ srflx")
        collector.addUnreadable()
        let gathering = collector.gathering(endedBy: .failed)
        #expect(gathering.gaps == [.unparsed, .failed])
        #expect(!gathering.complete)
    }

    @Test func legacyCompleteFlagStillMeansTimeLimit() {
        #expect(WebRTCGathering(candidates: [], complete: false).gaps == [.timedOut])
        #expect(WebRTCGathering(candidates: [], complete: true).complete)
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
