import Foundation
import Network

/// A site that skips the VPN. `host` is a domain name, or an IP address for a route
/// added from a test of a bare address.
struct DirectSite: Codable, Hashable, Identifiable {
    var host: String
    var on = true
    /// Addresses added from a site test, kept whatever a lookup finds.
    var extras: [String] = []

    var id: String { host }
    var isAddress: Bool { DirectSites.address(host) != nil }
    /// What the service is called, for a site that ships with the app.
    var name: String? { MainlandChinaRoutes.presets.first { $0.1 == host }?.0 }
}

/// What the last lookups found, per site. Written by the tunnel only, so it can't
/// race the app's edits to the list.
struct DirectAddresses: Codable, Equatable {
    var lookedUpAt: Date?
    var hosts: [String: [String]] = [:]

    /// A site that found nothing this time keeps what it had. One whose lookup ran out
    /// of time only adds to it, since part of the answer may be missing.
    mutating func remember(_ fresh: [String: SiteAnswer], at date: Date = Date()) {
        var answered = false
        for (host, answer) in fresh where !answer.addresses.isEmpty {
            var addresses = answer.addresses
            if !answer.complete { addresses += (hosts[host] ?? []).filter { !addresses.contains($0) } }
            hosts[host] = Array(addresses.prefix(DirectSites.maximumAddressesPerSite))
            answered = true
        }
        if answered { lookedUpAt = date }
    }
}

/// What one lookup of a site found.
struct SiteAnswer: Equatable {
    var addresses: [String]
    /// Every name asked answered, or said it doesn't exist, in time.
    var complete = true
}

/// A profile's direct websites. Names are never matched against traffic: they are
/// turned into addresses, and those are left out of the tunnel.
struct DirectSites: Codable, Equatable {
    var enabled = false
    var sites: [DirectSite] = []

    static let maximumSites = 128
    static let maximumAddresses = 256
    /// What one name may resolve to, so a bad answer can't take much out of the VPN.
    static let maximumAddressesPerSite = 16
    static let blockPrefix4 = 24
    static let blockPrefix6 = 48

    /// Names to look up: those switched on.
    var activeHosts: [String] {
        enabled ? sites.filter { $0.on && !$0.isAddress }.map(\.host) : []
    }

    /// The public addresses of the sites in use: what was looked up, and what was added.
    func addresses(_ found: DirectAddresses) -> [VPNSubnet] {
        guard enabled else { return [] }
        let active = sites.filter(\.on)
        // Added addresses first, so the limit never drops one of them.
        let literals = active.flatMap(\.extras) + active.flatMap { found.hosts[$0.host] ?? [] }
        var seen = Set<VPNSubnet>()
        var result: [VPNSubnet] = []
        for route in literals.compactMap(MainlandChinaRoutes.serviceHostRoute)
        where result.count < Self.maximumAddresses && seen.insert(route).inserted {
            result.append(route)
        }
        return result
    }

    /// The /24 or /48 around a single address. A site answers with other servers of the
    /// same network depending on who asks, so the address a lookup finds is often not
    /// the one an app gets.
    static func block(_ host: VPNSubnet) -> VPNSubnet {
        let length = host.ipv6 ? blockPrefix6 : blockPrefix4
        guard host.prefix > length else { return host }
        return VPNSubnet("\(host.address)/\(length)") ?? host
    }

    /// The ranges to leave out of the tunnel for `addresses`. A block holding an address
    /// that must stay in the tunnel (a DNS server, the gateway) is never excluded: the
    /// single addresses in it are, instead.
    ///
    /// Likewise a block that overlaps one of the gateway's own ranges (`included`): a
    /// longer exclusion would take the rest of that range's neighbours out of the VPN.
    static func ranges(_ addresses: [VPNSubnet], protected: Set<VPNSubnet>,
                       included: [VPNSubnet] = []) -> [VPNSubnet] {
        // Halves and other huge ranges are a way of sending everything, not a network.
        let networks = included.filter { $0.prefix >= ($0.ipv6 ? 12 : 8) }
        var seen = Set<VPNSubnet>()
        var result: [VPNSubnet] = []
        for host in addresses {
            let block = block(host)
            let holdsProtected = protected.contains { block.contains($0) }
            if holdsProtected, protected.contains(where: { host.contains($0) || $0.contains(host) }) { continue }
            let overlapsIncluded = networks.contains { block.contains($0) || $0.contains(block) }
            let range = holdsProtected || overlapsIncluded ? host : block
            if seen.insert(range).inserted { result.append(range) }
        }
        return result
    }

    // MARK: Editing

    /// The list a profile starts with: the sample sites, with the whole feature off.
    static var starter: DirectSites {
        DirectSites(sites: MainlandChinaRoutes.presets.map { DirectSite(host: $0.1) })
    }

    /// Routes saved by earlier versions become sites. They applied only in mainland China
    /// mode, so the feature starts on only there; samples are listed switched off, so
    /// nothing new goes direct.
    static func migrating(_ saved: [SavedDirectRoute], mainlandChina: Bool) -> DirectSites {
        guard !saved.isEmpty else { return starter }
        var sites: [DirectSite] = []
        for route in saved {
            let host = route.hostname.flatMap(hostname) ?? route.address
            if let index = sites.firstIndex(where: { $0.host == host }) {
                if !sites[index].extras.contains(route.address) { sites[index].extras.append(route.address) }
            } else {
                sites.append(DirectSite(host: host, extras: [route.address]))
            }
        }
        let listed = Set(sites.map(\.host))
        sites += starter.sites.filter { !listed.contains($0.host) }.map { DirectSite(host: $0.host, on: false) }
        return DirectSites(enabled: mainlandChina, sites: sites)
    }

    /// Adds sites at the end of the list, switching on any already there.
    /// Returns false when the list is full.
    @discardableResult
    mutating func list(_ hosts: [String]) -> Bool {
        for host in hosts {
            if let index = sites.firstIndex(where: { $0.host == host }) {
                sites[index].on = true
            } else {
                guard sites.count < Self.maximumSites else { return false }
                sites.append(DirectSite(host: host))
            }
        }
        return true
    }

    /// Keeps `address` with `host` (listing it if needed), so it goes direct whatever a lookup finds.
    @discardableResult
    mutating func add(address: String, to host: String) -> Bool {
        guard let route = MainlandChinaRoutes.serviceHostRoute(address), list([host]),
              let index = sites.firstIndex(where: { $0.host == host }) else { return false }
        if !sites[index].extras.contains(route.address) { sites[index].extras.append(route.address) }
        return true
    }

    // MARK: Parsing

    static func address(_ text: String) -> VPNSubnet? {
        guard !text.contains("/"), !text.contains("%"),
              IPv4Address(text) != nil && text.split(separator: ".").count == 4 || IPv6Address(text) != nil
        else { return nil }
        return VPNSubnet(text)
    }

    /// A bare lower-case ASCII hostname from what was typed or pasted, or nil. A scheme,
    /// credentials, port, path, a leading `*.` and surrounding dots are dropped.
    static func hostname(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        text = String(text.prefix { !"/?#".contains($0) })
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        if !text.hasPrefix("[") { text = String(text.prefix { $0 != ":" }) }
        if text.hasPrefix("*.") { text.removeFirst(2) }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !text.isEmpty else { return nil }
        if !text.allSatisfy(\.isASCII) {
            // Punycode, which iOS 17's URL parser applies to the host.
            guard let encoded = URLComponents(string: "https://" + text)?.encodedHost else { return nil }
            text = encoded
        }
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        guard text.utf8.count <= 253, labels.count >= 2,
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && !label.hasPrefix("-") && !label.hasSuffix("-") &&
                      label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }),
              // A numeric last label is an address, not a name.
              !labels.last!.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return text
    }
}

extension VPNSubnet {
    /// Whether `other` lies wholly inside this range.
    func contains(_ other: VPNSubnet) -> Bool {
        ipv6 == other.ipv6 && other.prefix >= prefix && VPNSubnet("\(other.address)/\(prefix)") == self
    }
}

/// Where the list and the lookups are kept: the Keychain the app and tunnel share.
enum DirectSitesStore {
    private static func listAccount(_ id: UUID) -> String { "profile.\(id.uuidString).direct-sites" }
    private static func foundAccount(_ id: UUID) -> String { "profile.\(id.uuidString).direct-addresses" }

    /// Throws if the Keychain can't be read, so a locked phone never looks like an empty
    /// list. A profile without a list gets one from its earlier saved routes, which are
    /// left in place.
    static func load(profileID: UUID, mainlandChina: Bool) throws -> DirectSites {
        if let json = try KeychainItem.readChecked(listAccount(profileID)) {
            return try JSONDecoder().decode(DirectSites.self, from: Data(json.utf8))
        }
        let saved = try SavedDirectRoute.load(profileID: profileID)
        let sites = DirectSites.migrating(saved, mainlandChina: mainlandChina)
        // Only a migration is stored at once: the starter list can be rebuilt any time.
        if !saved.isEmpty { try save(sites, profileID: profileID) }
        return sites
    }

    static func save(_ sites: DirectSites, profileID: UUID) throws {
        guard KeychainItem.encode(sites, as: listAccount(profileID)) else { throw StorageError() }
    }

    static func found(profileID: UUID) -> DirectAddresses {
        KeychainItem.decode(DirectAddresses.self, from: foundAccount(profileID)) ?? .init()
    }

    static func save(_ found: DirectAddresses, profileID: UUID) {
        KeychainItem.encode(found, as: foundAccount(profileID))
    }

    static func forget(profileID: UUID) {
        KeychainItem.delete(listAccount(profileID))
        KeychainItem.delete(foundAccount(profileID))
        SavedDirectRoute.forget(profileID: profileID)
    }

    struct StorageError: LocalizedError {
        var errorDescription: String? { "Couldn’t save the direct websites. Try again." }
    }
}
