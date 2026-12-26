import NetworkExtension
import XCTest

final class TunnelRoutesTests: XCTestCase {
    private func bundledList() throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "MainlandChinaCIDRs", withExtension: "txt"))
        return try Data(contentsOf: url)
    }

    /// Every range in the bundled file, normalized, as written by the file itself.
    private func bundledRanges() throws -> Set<VPNSubnet> {
        let text = try XCTUnwrap(String(data: bundledList(), encoding: .utf8))
        let lines = text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }
        let ranges = lines.compactMap { VPNSubnet($0.trimmingCharacters(in: .whitespaces)) }
        XCTAssertEqual(ranges.count, lines.count)
        XCTAssertGreaterThan(ranges.count, 5000)
        return Set(ranges)
    }

    private func excluded(_ settings: NEPacketTunnelNetworkSettings) -> Set<VPNSubnet> {
        let v4 = (settings.ipv4Settings?.excludedRoutes ?? []).map { route -> VPNSubnet? in
            let bits = route.destinationSubnetMask.split(separator: ".")
                .reduce(0) { $0 + (UInt8($1) ?? 0).nonzeroBitCount }
            return VPNSubnet("\(route.destinationAddress)/\(bits)")
        }
        let v6 = (settings.ipv6Settings?.excludedRoutes ?? []).map {
            VPNSubnet("\($0.destinationAddress)/\($0.destinationNetworkPrefixLength.intValue)")
        }
        return Set((v4 + v6).compactMap { $0 })
    }

    private func subnets(_ text: String...) -> Set<VPNSubnet> { Set(text.compactMap(VPNSubnet.init)) }

    private var gateway: GatewayConfig {
        GatewayConfig(gateway: "203.0.114.10", address: "10.8.0.2", netmask: "255.255.255.0",
                      address6: "fd00::2/64", dns: ["10.8.0.1"], mtu: 1400)
    }

    private func mainlandChina() -> VPNProfile.Routing {
        var routing = VPNProfile.Routing()
        routing.mode = .mainlandChinaDirect
        return routing
    }

    private func chinaSettings(_ cfg: GatewayConfig) throws -> NEPacketTunnelNetworkSettings {
        TunnelRoutes.settings(cfg, routing: mainlandChina(), server: "vpn.example.com",
                              chinaRoutes: try MainlandChinaRoutes(data: bundledList()))
    }

    // MARK: Mainland China goes direct

    func testEveryBundledRangeIsExcluded() throws {
        let excluded = excluded(try chinaSettings(gateway))
        XCTAssertEqual(try bundledRanges().subtracting(excluded), [])
    }

    func testBundledRangesStayExcludedWithoutVPNIPv6() throws {
        var cfg = gateway
        cfg.address6 = nil
        let settings = try chinaSettings(cfg)
        XCTAssertEqual(try bundledRanges().subtracting(excluded(settings)), [])
        // IPv6 that isn't mainland China is still caught by the tunnel and dropped.
        XCTAssertEqual(settings.ipv6Settings?.includedRoutes?.map(\.destinationAddress), ["::"])
    }

    func testBundledRangesStayExcludedOnSplitTunnelGateway() throws {
        var cfg = gateway
        cfg.includes = ["10.0.0.0/255.0.0.0"]
        cfg.excludes = ["192.0.2.0/255.255.255.0"]
        let excluded = excluded(try chinaSettings(cfg))
        XCTAssertEqual(try bundledRanges().subtracting(excluded), [])
        XCTAssertTrue(excluded.isSuperset(of: subnets("192.0.2.0/24")))
    }

    func testSitesAndServiceRoutesOnlyAddExclusions() throws {
        let base = try chinaSettings(gateway)
        let merged = TunnelRoutes.adding(to: base, serviceRoutes: subnets("93.184.216.34"),
                                         siteAddresses: [VPNSubnet("151.101.1.140")!, VPNSubnet("2606:4700::1111")!])
        let after = excluded(merged)
        XCTAssertEqual(excluded(base).subtracting(after), [])
        XCTAssertEqual(try bundledRanges().subtracting(after), [])
        XCTAssertEqual(after.subtracting(excluded(base)),
                       subnets("93.184.216.34/32", "151.101.1.0/24", "2606:4700::/48"))
        XCTAssertEqual(merged.ipv4Settings?.includedRoutes?.count, base.ipv4Settings?.includedRoutes?.count)
        XCTAssertEqual(merged.dnsSettings?.servers, base.dnsSettings?.servers)
    }

    /// A DNS server inside a mainland range stays in the tunnel by its own, longer route.
    func testDNSServerInsideABundledRangeStaysInTheTunnel() throws {
        var cfg = gateway
        cfg.dns = ["1.0.1.53"] // inside 1.0.1.0/24
        let settings = try chinaSettings(cfg)
        XCTAssertTrue(settings.ipv4Settings?.includedRoutes?.contains {
            $0.destinationAddress == "1.0.1.53" && $0.destinationSubnetMask == "255.255.255.255"
        } == true)
        XCTAssertEqual(try bundledRanges().subtracting(excluded(settings)), [])
    }

    // MARK: Direct websites

    func testSiteBlockHoldingATunnelDNSServerIsNeverExcluded() {
        var cfg = gateway
        cfg.dns = ["198.51.101.53"]
        let base = TunnelRoutes.settings(cfg, routing: .init(), server: "vpn.example.com", chinaRoutes: nil)
        let merged = TunnelRoutes.adding(to: base, serviceRoutes: [],
                                         siteAddresses: [VPNSubnet("198.51.101.7")!, VPNSubnet("198.51.101.53")!,
                                                         VPNSubnet("203.0.114.80")!])
        // The DNS server's block and the gateway's block are both left alone: only the
        // single addresses, and never the protected ones.
        XCTAssertEqual(excluded(merged), subnets("198.51.101.7/32", "203.0.114.80/32"))
    }

    func testChosenNetworksGetNoExclusionsFromTheGateway() {
        let routing = VPNProfile.Routing(custom: true, networks: "10.0.0.0/8")
        var cfg = gateway
        cfg.excludes = ["192.0.2.0/24"]
        let settings = TunnelRoutes.settings(cfg, routing: routing, server: "vpn.example.com", chinaRoutes: nil)
        XCTAssertEqual(excluded(settings), [])
    }

    func testBlocks() {
        XCTAssertEqual(DirectSites.block(VPNSubnet("151.101.1.140")!), VPNSubnet("151.101.1.0/24"))
        XCTAssertEqual(DirectSites.block(VPNSubnet("2606:4700:10::1")!), VPNSubnet("2606:4700:10::/48"))
        XCTAssertEqual(DirectSites.block(VPNSubnet("10.0.0.0/8")!), VPNSubnet("10.0.0.0/8"))
    }

    func testAddressesOfSitesInUse() {
        var list = DirectSites(enabled: true, sites: [
            DirectSite(host: "a.example.cn", extras: ["151.101.1.140"]),
            DirectSite(host: "b.example.cn", on: false, extras: ["151.101.2.140"]),
        ])
        let found = DirectAddresses(hosts: ["a.example.cn": ["93.184.216.34", "10.0.0.1", "198.18.0.1"],
                                            "b.example.cn": ["93.184.216.35"],
                                            "removed.example.cn": ["93.184.216.36"]])
        XCTAssertEqual(Set(list.addresses(found)), subnets("151.101.1.140", "93.184.216.34"))
        list.enabled = false
        XCTAssertEqual(list.addresses(found), [])
        XCTAssertEqual(list.activeHosts, [])
    }

    func testFailedLookupsKeepTheLastAnswers() {
        var found = DirectAddresses(lookedUpAt: .distantPast, hosts: ["a.example.cn": ["93.184.216.34"]])
        found.remember([:])
        XCTAssertEqual(found.lookedUpAt, .distantPast)
        found.remember(["b.example.cn": SiteAnswer(addresses: ["93.184.216.35"]),
                        "a.example.cn": SiteAnswer(addresses: [])])
        XCTAssertEqual(found.hosts, ["a.example.cn": ["93.184.216.34"], "b.example.cn": ["93.184.216.35"]])
        XCTAssertNotEqual(found.lookedUpAt, .distantPast)
        // Half an answer adds; a whole one replaces.
        found.remember(["a.example.cn": SiteAnswer(addresses: ["93.184.216.40"], complete: false)])
        XCTAssertEqual(found.hosts["a.example.cn"], ["93.184.216.40", "93.184.216.34"])
        found.remember(["a.example.cn": SiteAnswer(addresses: ["93.184.216.41"])])
        XCTAssertEqual(found.hosts["a.example.cn"], ["93.184.216.41"])
        found.remember(["a.example.cn": SiteAnswer(addresses: (1...40).map { "93.184.216.\($0)" })])
        XCTAssertEqual(found.hosts["a.example.cn"]?.count, DirectSites.maximumAddressesPerSite)
    }

    func testSiteBlockNeverWidensOverTheGatewaysOwnRanges() {
        var cfg = gateway
        cfg.includes = ["131.107.0.0/255.255.0.0", "198.51.101.0/255.255.255.0"]
        let base = TunnelRoutes.settings(cfg, routing: .init(), server: "vpn.example.com", chinaRoutes: nil)
        let merged = TunnelRoutes.adding(to: base, serviceRoutes: [],
                                         siteAddresses: [VPNSubnet("131.107.5.9")!, VPNSubnet("198.51.101.7")!,
                                                         VPNSubnet("151.101.1.140")!])
        XCTAssertEqual(excluded(merged), subnets("131.107.5.9/32", "198.51.101.7/32", "151.101.1.0/24"))
        // Two halves mean everything, not a network to keep whole.
        let all = DirectSites.ranges([VPNSubnet("151.101.1.140")!], protected: [],
                                     included: [VPNSubnet("128.0.0.0/1")!])
        XCTAssertEqual(all, [VPNSubnet("151.101.1.0/24")!])
    }

    func testSavedRoutesAreMigratedWithoutLosingAny() {
        let saved = [SavedDirectRoute(address: "93.184.216.34", hostname: "a.example.cn"),
                     SavedDirectRoute(address: "93.184.216.99", hostname: "a.example.cn"),
                     SavedDirectRoute(address: "151.101.1.140", hostname: nil),
                     SavedDirectRoute(address: "2606:4700::1111", hostname: "im.qq.com")]
        let list = DirectSites.migrating(saved, mainlandChina: true)
        XCTAssertTrue(list.enabled)
        XCTAssertEqual(list.sites.prefix(3).map(\.host), ["a.example.cn", "151.101.1.140", "im.qq.com"])
        XCTAssertTrue(list.sites.prefix(3).allSatisfy(\.on))
        XCTAssertTrue(list.sites.dropFirst(3).allSatisfy { !$0.on && $0.extras.isEmpty })
        XCTAssertEqual(Set(list.sites.map(\.host)).count, list.sites.count)
        // Each saved address is still direct.
        let ranges = DirectSites.ranges(list.addresses(.init()), protected: [])
        for route in saved {
            XCTAssertTrue(ranges.contains { $0.contains(VPNSubnet(route.address)!) }, route.address)
        }
        XCTAssertFalse(DirectSites.migrating(saved, mainlandChina: false).enabled)
    }

    func testNewProfilesStartWithTheSamplesAndTheFeatureOff() {
        let list = DirectSites.migrating([], mainlandChina: true)
        XCTAssertFalse(list.enabled)
        XCTAssertEqual(list.sites.map(\.host), MainlandChinaRoutes.presets.map(\.1))
    }

    func testHostnames() {
        XCTAssertEqual(DirectSites.hostname(" HTTPS://user@Www.Example.CN:443/path?q#f "), "www.example.cn")
        XCTAssertEqual(DirectSites.hostname("*.example.cn."), "example.cn")
        XCTAssertEqual(DirectSites.hostname("bücher.example"), "xn--bcher-kva.example")
        XCTAssertEqual(DirectSites.hostname("例子.cn"), "xn--fsqu00a.cn")
        for bad in ["", "localhost", "1.2.3.4", "a..cn", "-a.cn", "a b.cn", "[::1]", "example.123"] {
            XCTAssertNil(DirectSites.hostname(bad), bad)
        }
        XCTAssertNotNil(DirectSites.address("1.2.3.4"))
        XCTAssertNotNil(DirectSites.address("2606:4700::1111"))
        XCTAssertNil(DirectSites.address("1.2.3.0/24"))
        XCTAssertNil(DirectSites.address("example.cn"))
    }

    func testAddingFromATestListsTheSite() {
        var list = DirectSites()
        XCTAssertTrue(list.add(address: "151.101.1.140", to: "a.example.cn"))
        XCTAssertFalse(list.add(address: "192.168.1.1", to: "b.example.cn"))
        XCTAssertEqual(list.sites, [DirectSite(host: "a.example.cn", extras: ["151.101.1.140"])])
        XCTAssertFalse(list.enabled)
    }
}
