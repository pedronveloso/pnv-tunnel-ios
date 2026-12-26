import Foundation
import NetworkExtension

/// What the gateway sent, as plain values.
struct GatewayConfig: Equatable {
    var gateway: String?
    var address: String?
    var netmask: String?
    var address6: String?
    var dns: [String] = []
    var domain: String?
    var splitDNS: [String] = []
    var includes: [String] = []
    var excludes: [String] = []
    var mtu = 0
}

/// Turns the gateway's settings and the profile's split tunneling into iOS tunnel
/// settings. Pure, so the routes can be tested without a gateway.
enum TunnelRoutes {
    static func settings(_ cfg: GatewayConfig, routing: VPNProfile.Routing, server: String,
                         chinaRoutes: MainlandChinaRoutes?) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: cfg.gateway ?? server)
        let custom = routing.custom ? routing.routes : nil
        let includes = cfg.includes
        let tunnelAll = custom == nil && includes.isEmpty
        let dns = cfg.dns
        let dnsRoutes = custom != nil && routing.vpnDNS ? dns.compactMap(VPNSubnet.init) : []
        let selected = (custom ?? []) + dnsRoutes
        let gatewayDNSHosts = chinaRoutes == nil ? [] : dns.compactMap(VPNSubnet.init)
        let dnsHostSet = Set(gatewayDNSHosts)
        let gatewayExclusions = cfg.excludes

        let v4 = NEIPv4Settings(addresses: [cfg.address ?? "0.0.0.0"], subnetMasks: [cfg.netmask ?? "255.255.255.255"])
        let gatewayV4Routes: [NEIPv4Route] = tunnelAll ? [.default()] : includes.compactMap(ipv4Route)
        v4.includedRoutes = custom == nil ? gatewayV4Routes + gatewayDNSHosts.filter { !$0.ipv6 }.map(route4)
            : selected.filter { !$0.ipv6 }.map(route4)
        let chinaV4Exclusions = (chinaRoutes?.ipv4 ?? []).filter { !dnsHostSet.contains($0) }.map(route4)
        v4.excludedRoutes = custom == nil ? gatewayExclusions.compactMap(ipv4Route) + chinaV4Exclusions : []
        settings.ipv4Settings = v4

        let chinaV6Exclusions = (chinaRoutes?.ipv6 ?? []).filter { !dnsHostSet.contains($0) }.map(route6)
        let gatewayV6Exclusions = gatewayExclusions.compactMap(VPNSubnet.init).filter(\.ipv6).map(route6)
        if let a6 = cfg.address6, let slash = a6.firstIndex(of: "/"), let len = Int(a6[a6.index(after: slash)...]) {
            let v6 = NEIPv6Settings(addresses: [String(a6[..<slash])], networkPrefixLengths: [NSNumber(value: len)])
            let routes = custom == nil ? includes.compactMap(VPNSubnet.init) : selected
            let included: [NEIPv6Route] = tunnelAll ? [.default()] : routes.filter(\.ipv6).map(route6)
            v6.includedRoutes = included + gatewayDNSHosts.filter(\.ipv6).map(route6)
            if custom == nil { v6.excludedRoutes = gatewayV6Exclusions + chinaV6Exclusions }
            settings.ipv6Settings = v6
        } else if tunnelAll || selected.contains(where: \.ipv6) {
            // No IPv6 on the VPN. Route IPv6 into the tunnel anyway so it's dropped,
            // as Cisco does ("Drop All Traffic"), instead of leaking around the VPN.
            let v6 = NEIPv6Settings(addresses: ["fd00:ca::1"], networkPrefixLengths: [128])
            v6.includedRoutes = tunnelAll ? [.default()] : selected.filter(\.ipv6).map(route6)
            if custom == nil { v6.excludedRoutes = chinaV6Exclusions }
            settings.ipv6Settings = v6
        }

        if !dns.isEmpty, custom == nil || routing.vpnDNS {
            let d = NEDNSSettings(servers: dns)
            if let domain = cfg.domain { d.searchDomains = domain.split(separator: " ").map(String.init) }
            d.matchDomains = tunnelAll || custom != nil ? [""] : (cfg.splitDNS.isEmpty ? d.searchDomains : cfg.splitDNS)
            settings.dnsSettings = d
        }
        if cfg.mtu > 0 { settings.mtu = NSNumber(value: cfg.mtu) }
        return settings
    }

    /// Addresses that must stay in the tunnel: its DNS servers, the gateway, its own.
    static func protectedRoutes(in settings: NEPacketTunnelNetworkSettings) -> Set<VPNSubnet> {
        let addresses = (settings.dnsSettings?.servers ?? []) + [settings.tunnelRemoteAddress]
            + (settings.ipv4Settings?.addresses ?? []) + (settings.ipv6Settings?.addresses ?? [])
        return Set(addresses.compactMap(VPNSubnet.init))
    }

    /// What these settings send into the tunnel by name, rather than by default.
    static func includedRoutes(in settings: NEPacketTunnelNetworkSettings) -> [VPNSubnet] {
        let v4 = (settings.ipv4Settings?.includedRoutes ?? []).map {
            VPNSubnet("\($0.destinationAddress)/\(prefix($0.destinationSubnetMask))")
        }
        let v6 = (settings.ipv6Settings?.includedRoutes ?? []).map {
            VPNSubnet("\($0.destinationAddress)/\($0.destinationNetworkPrefixLength.intValue)")
        }
        return (v4 + v6).compactMap { $0 }.filter { $0.prefix > 0 }
    }

    private static func prefix(_ mask: String) -> Int {
        mask.split(separator: ".").reduce(0) { $0 + (UInt8($1) ?? 0).nonzeroBitCount }
    }

    /// `base` with more destinations left out: the mainland China service addresses, one
    /// each, and the direct websites, by block. Only ever adds exclusions.
    static func adding(to base: NEPacketTunnelNetworkSettings, serviceRoutes: Set<VPNSubnet>,
                       siteAddresses: [VPNSubnet]) -> NEPacketTunnelNetworkSettings {
        // With chosen networks only, everything else is already direct.
        guard !serviceRoutes.isEmpty || !siteAddresses.isEmpty else { return base }
        let protected = protectedRoutes(in: base)
        let extra = Set(serviceRoutes.subtracting(protected))
            .union(DirectSites.ranges(siteAddresses, protected: protected, included: includedRoutes(in: base)))
            .sorted { ($0.address, $0.prefix) < ($1.address, $1.prefix) }

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: base.tunnelRemoteAddress)
        settings.mtu = base.mtu
        settings.dnsSettings = base.dnsSettings

        if let ipv4 = base.ipv4Settings {
            let updated = NEIPv4Settings(addresses: ipv4.addresses, subnetMasks: ipv4.subnetMasks)
            let existing = ipv4.excludedRoutes ?? []
            let listed = Set(existing.map { "\($0.destinationAddress) \($0.destinationSubnetMask)" })
            updated.includedRoutes = ipv4.includedRoutes
            updated.excludedRoutes = existing + extra.filter { !$0.ipv6 }.map(route4)
                .filter { !listed.contains("\($0.destinationAddress) \($0.destinationSubnetMask)") }
            settings.ipv4Settings = updated
        }
        if let ipv6 = base.ipv6Settings {
            let updated = NEIPv6Settings(addresses: ipv6.addresses, networkPrefixLengths: ipv6.networkPrefixLengths)
            let existing = ipv6.excludedRoutes ?? []
            let listed = Set(existing.map { "\($0.destinationAddress) \($0.destinationNetworkPrefixLength)" })
            updated.includedRoutes = ipv6.includedRoutes
            updated.excludedRoutes = existing + extra.filter(\.ipv6).map(route6)
                .filter { !listed.contains("\($0.destinationAddress) \($0.destinationNetworkPrefixLength)") }
            settings.ipv6Settings = updated
        }
        return settings
    }

    static func route4(_ subnet: VPNSubnet) -> NEIPv4Route {
        NEIPv4Route(destinationAddress: subnet.address, subnetMask: mask(subnet.prefix))
    }

    static func route6(_ subnet: VPNSubnet) -> NEIPv6Route {
        NEIPv6Route(destinationAddress: subnet.address, networkPrefixLength: NSNumber(value: subnet.prefix))
    }

    private static func mask(_ bits: Int) -> String {
        let mask = bits == 0 ? 0 : UInt32.max << (32 - UInt32(bits))
        return [24, 16, 8, 0].map { String((mask >> UInt32($0)) & 0xff) }.joined(separator: ".")
    }

    /// "10.0.0.0/255.0.0.0" or "10.0.0.0/8" → route. IPv6 entries are skipped.
    private static func ipv4Route(_ route: String) -> NEIPv4Route? {
        let parts = route.split(separator: "/").map(String.init)
        guard parts.count == 2, !parts[0].contains(":") else { return nil }
        if parts[1].contains(".") { return NEIPv4Route(destinationAddress: parts[0], subnetMask: parts[1]) }
        guard let bits = Int(parts[1]), (0...32).contains(bits) else { return nil }
        return NEIPv4Route(destinationAddress: parts[0], subnetMask: mask(bits))
    }
}
