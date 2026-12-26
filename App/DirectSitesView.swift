import SwiftUI

/// A profile's direct websites: the list, and a test of each site. Edits are saved as
/// they're made and applied to a live connection.
struct DirectSitesView: View {
    @EnvironmentObject private var vpn: VPNController
    let profileID: UUID
    /// The split tunneling being shown, which the editor may not have saved yet.
    let routing: VPNProfile.Routing

    @State private var sites = DirectSites()
    @State private var found = DirectAddresses()
    @State private var loaded = false
    @State private var probes: [String: Probe] = [:]
    @State private var tried: [String] = []
    @State private var input = ""
    @State private var expanded: Set<String> = []
    @State private var error: String?
    @State private var notice: String?
    /// Edits the connection hasn't taken yet.
    @State private var dirty = false
    @State private var applying: Task<Void, Never>?
    /// The connection the results belong to.
    @State private var testedConnection: Date?
    @State private var refreshingChina = false
    @FocusState private var typing: Bool

    enum Probe: Equatable {
        case testing
        case done(RouteProbe.Result)
    }

    private var connected: Bool {
        vpn.isConnected && vpn.activeProfile?.id == profileID &&
            !(vpn.snapshot.map { RouteProbe.vpnAddresses($0.address) } ?? []).isEmpty
    }

    private var testing: Bool { probes.values.contains(.testing) }
    private var mainlandChina: Bool { routing.mode == .mainlandChinaDirect }

    private var protected: Set<VPNSubnet> {
        Set((vpn.snapshot?.protectedRouteAddresses ?? []).compactMap(VPNSubnet.init))
    }

    private var included: [VPNSubnet] {
        (vpn.snapshot?.includedRoutes ?? []).compactMap(VPNSubnet.init)
    }

    private var listedResults: [RouteProbe.Result] {
        sites.sites.compactMap { site in
            if case .done(let result) = probes[site.host] { result } else { nil }
        }
    }

    var body: some View {
        List {
            if let error {
                Section { Text(error).foregroundStyle(.red) }
            }
            if routing.custom {
                Section {
                    Label("This profile only sends chosen networks through the VPN, so there is nothing to leave out.",
                          systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Send these sites direct", isOn: Binding(
                    get: { sites.enabled },
                    set: { on in edit { $0.enabled = on } }
                ))
            } footer: {
                Text(mainlandChina
                    ? "Listed sites skip the VPN in every app. Mainland China addresses already go direct, with or without this list."
                    : "Listed sites skip the VPN in every app. Everything else follows the VPN server’s routes.")
            }
            testSection
            sitesSection
            addSection
            if !triedOutside.isEmpty {
                Section("Tried, not in the list") {
                    ForEach(triedOutside, id: \.self) { triedRow($0) }
                }
            }
            if mainlandChina {
                Section {
                    Button("Refresh China service addresses and test") { refreshChina() }
                        .disabled(!connected || testing || refreshingChina)
                    if refreshingChina { ProgressView("Refreshing and testing…") }
                } footer: {
                    Text("Looks up mainland China services again, adds the addresses that still used the VPN, and tests the sample sites.")
                }
            }
            Section {
            } footer: {
                Text("""
                    A site is turned into addresses, looked up outside the VPN, and the block around each one \
                    (/24, or /48 for IPv6) is kept out of the VPN. A site that changes address, or an app that \
                    looks names up with its own secure DNS, can still go through the VPN. Only the exact name \
                    and its www. name are looked up.

                    Each test is one connection to port 443 from this app. Other apps can use other servers.
                    """)
            }
        }
        .navigationTitle("Direct websites")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(!loaded)
        .onAppear(perform: load)
        .onDisappear {
            // Leaving must not leave the connection without the last edits.
            if dirty { applyNow() }
        }
        .onChange(of: vpn.snapshot?.connectedAt) { _, date in
            found = DirectSitesStore.found(profileID: profileID)
            if let date, date != testedConnection { clearResults() }
        }
        .onChange(of: vpn.isConnected) { _, isConnected in
            if !isConnected { clearResults() }
        }
    }

    // MARK: Sections

    @ViewBuilder private var testSection: some View {
        Section {
            if !connected {
                Label("Connect this profile to test its sites.", systemImage: "network.slash")
                    .foregroundStyle(.secondary)
            }
            let running = sites.sites.filter { probes[$0.host] == .testing }.count
            let results = listedResults
            Button {
                test(sites.sites.map(\.host))
            } label: {
                if running > 0 {
                    HStack {
                        ProgressView()
                        Text("Testing \(results.count + 1) of \(results.count + running)…")
                    }
                } else {
                    Label("Test all \(sites.sites.count)", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .disabled(!connected || testing || sites.sites.isEmpty)
            if running == 0, !results.isEmpty {
                Text(summary(results)).accessibilityLabel("Results: \(summary(results))")
                let addable = results.filter(canAdd)
                if !addable.isEmpty {
                    Button("Add all \(addable.count) that used the VPN") { send(addable) }
                }
            }
            if let notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
                if !sites.enabled {
                    Button("Turn on direct websites") { edit { $0.enabled = true } }
                }
            }
        }
    }

    private var sitesSection: some View {
        Section {
            ForEach(sites.sites) { site in
                siteRow(site)
            }
            .onDelete { offsets in edit { $0.sites.remove(atOffsets: offsets) } }
            if sites.sites.isEmpty {
                Text("No sites. Add one below.").foregroundStyle(.secondary)
            }
        } header: {
            let count = sites.sites.filter(\.on).reduce(0) { $0 + addresses(of: $1).count }
            Text("\(sites.sites.count) \(sites.sites.count == 1 ? "site" : "sites") · \(count) \(count == 1 ? "address" : "addresses")")
        } footer: {
            if let date = found.lookedUpAt {
                Text("Addresses looked up \(date.formatted(.relative(presentation: .named))). They are looked up again each time the VPN connects.")
            } else {
                Text("Addresses are looked up when the VPN connects.")
            }
        }
    }

    private var addSection: some View {
        Section {
            TextField("example.cn", text: $input)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.done)
                .focused($typing)
                .onSubmit(add)
            Button("Add to list", systemImage: "plus", action: add)
                .disabled(newHosts.isEmpty)
            Button("Test without adding", systemImage: "arrow.triangle.2.circlepath", action: testInput)
                .disabled(!connected || testTarget == nil)
        } header: {
            Text("Add a site")
        } footer: {
            Text(inputHint)
        }
    }

    // MARK: Rows

    private func siteRow(_ site: DirectSite) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                testButton(site.host)
                Button {
                    if expanded.contains(site.host) { expanded.remove(site.host) } else { expanded.insert(site.host) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(site.name ?? site.host)
                        if site.name != nil {
                            Text(site.host).font(.footnote).foregroundStyle(.secondary)
                        }
                        Text(status(site)).font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(expanded.contains(site.host) ? "Hides the addresses" : "Shows the addresses")
                Toggle("Send \(site.host) direct", isOn: Binding(
                    get: { site.on },
                    set: { on in
                        edit { list in
                            if let index = list.sites.firstIndex(where: { $0.host == site.host }) { list.sites[index].on = on }
                        }
                    }
                ))
                .labelsHidden()
            }
            resultView(site.host)
            if expanded.contains(site.host) {
                ForEach(addresses(of: site), id: \.self) { address in
                    Text(address).font(.footnote.monospaced()).textSelection(.enabled)
                }
            }
        }
    }

    private func triedRow(_ host: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                testButton(host)
                Text(host).frame(maxWidth: .infinity, alignment: .leading)
                if DirectSites.hostname(host) != nil {
                    Button("Add") { edit { $0.list([host]) } }.buttonStyle(.borderless)
                }
            }
            resultView(host)
        }
    }

    @ViewBuilder private func testButton(_ host: String) -> some View {
        if probes[host] == .testing {
            ProgressView().frame(width: 32, height: 44).accessibilityLabel("Testing \(host)")
        } else {
            Button("Test \(host)", systemImage: "arrow.triangle.2.circlepath") { test([host]) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .frame(width: 32, height: 44)
                .disabled(!connected)
        }
    }

    @ViewBuilder private func resultView(_ host: String) -> some View {
        if case .done(let result) = probes[host] {
            let (label, icon, color): (String, String, Color) = switch result.outcome {
            case .direct: ("Direct", "arrow.up.right.circle.fill", .green)
            case .vpn: ("VPN", "shield.fill", .vpnTint)
            case .unknown: ("Route unconfirmed", "questionmark.circle", .secondary)
            case .unreachable: ("No answer", "exclamationmark.circle", .red)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Label(label, systemImage: icon).font(.subheadline.weight(.semibold)).foregroundStyle(color)
                    if let ip = result.remoteIP, ip != host {
                        Text(ip).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if let ip = result.publicAddress, result.outcome == .vpn {
                    if isCovered(ip) {
                        Text(sites.enabled ? "In your direct list. Test again in a moment." : "In your list, but direct websites is off.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if canAdd(result) {
                        Button("Add \(ip) to direct") { send([result]) }
                            .font(.subheadline)
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    private func status(_ site: DirectSite) -> String {
        if !site.on { return "Off" }
        let count = addresses(of: site).count
        if count > 0 { return "\(count) \(count == 1 ? "address" : "addresses")" }
        return found.lookedUpAt == nil ? "Not looked up yet" : "No address found yet"
    }

    private func addresses(of site: DirectSite) -> [String] {
        var seen = Set<String>()
        return ((found.hosts[site.host] ?? []) + site.extras).filter { seen.insert($0).inserted }
    }

    private func summary(_ results: [RouteProbe.Result]) -> String {
        let parts: [(RouteProbe.Outcome, String)] = [(.direct, "direct"), (.vpn, "VPN"),
                                                     (.unreachable, "no answer"), (.unknown, "unconfirmed")]
        return parts.compactMap { outcome, word in
            let count = results.filter { $0.outcome == outcome }.count
            return count > 0 ? "\(count) \(word)" : nil
        }.joined(separator: " · ")
    }

    // MARK: Input

    private var words: [String] {
        input.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace }).map(String.init)
    }

    private var newHosts: [String] {
        let hosts = words.map { DirectSites.hostname($0) }
        guard !hosts.isEmpty, hosts.allSatisfy({ $0 != nil }) else { return [] }
        var seen = Set(sites.sites.filter(\.on).map(\.host))
        return hosts.compactMap { $0 }.filter { seen.insert($0).inserted }
    }

    private var testTarget: String? {
        guard words.count == 1, let word = words.first else { return nil }
        return DirectSites.address(word) != nil ? word : DirectSites.hostname(word)
    }

    private var inputHint: String {
        if words.isEmpty { return "Only this exact name and its www. name go direct. Add other hosts separately." }
        if words.count == 1, DirectSites.address(words[0]) != nil { return "An address can be tested, but not added here." }
        if words.contains(where: { DirectSites.hostname($0) == nil }) { return "Enter domain names, like example.cn." }
        return newHosts.isEmpty ? "Already in your list." : "Will add: \(newHosts.joined(separator: ", "))"
    }

    private func add() {
        let hosts = newHosts
        guard !hosts.isEmpty else { return }
        var full = false
        edit { full = !$0.list(hosts) }
        if full {
            error = "The list is full. Remove a site and try again."
            return
        }
        input = ""
        typing = false
    }

    private func testInput() {
        guard connected, let target = testTarget else { return }
        typing = false
        if !sites.sites.contains(where: { $0.host == target }) {
            tried = [target] + tried.filter { $0 != target }
        }
        test([target])
    }

    private var triedOutside: [String] {
        let listed = Set(sites.sites.map(\.host))
        return tried.filter { !listed.contains($0) }
    }

    // MARK: Tests

    private func test(_ hosts: [String]) {
        guard connected, let snapshot = vpn.snapshot else { return }
        if testedConnection != snapshot.connectedAt { clearResults() }
        testedConnection = snapshot.connectedAt
        notice = nil
        let vpnAddresses = RouteProbe.vpnAddresses(snapshot.address)
        // A few at a time: a long list opened all at once would time out on itself.
        let queue = hosts.filter { probes[$0] != .testing }
        for host in queue { probes[host] = .testing }
        Task {
            await withTaskGroup(of: RouteProbe.Result.self) { group in
                for (index, host) in queue.enumerated() {
                    if index >= 8, let result = await group.next() { finish(result, snapshot: snapshot) }
                    group.addTask { await RouteProbe.run(host, vpnAddresses: vpnAddresses) }
                }
                for await result in group { finish(result, snapshot: snapshot) }
            }
        }
    }

    private func finish(_ result: RouteProbe.Result, snapshot: TunnelSnapshot) {
        // An answer from another connection says nothing about this one.
        guard vpn.isConnected, vpn.snapshot?.connectedAt == snapshot.connectedAt,
              vpn.snapshot?.address == snapshot.address else {
            probes[result.destination] = nil
            return
        }
        probes[result.destination] = .done(result)
    }

    private func refreshChina() {
        guard connected, let snapshot = vpn.snapshot else { return }
        clearResults()
        testedConnection = snapshot.connectedAt
        refreshingChina = true
        error = nil
        Task {
            defer { refreshingChina = false }
            let check = await vpn.refreshAndTestMainlandRoutes(snapshot: snapshot)
            for result in check.results { finish(result, snapshot: snapshot) }
            if !check.updated { error = "Couldn’t update the service routes on this connection." }
            tried = check.results.map(\.destination)
        }
    }

    private func clearResults() {
        probes = [:]
        testedConnection = nil
        notice = nil
    }

    private func isCovered(_ address: String) -> Bool {
        guard sites.enabled || !sites.sites.isEmpty, let route = VPNSubnet(address) else { return false }
        var list = sites
        list.enabled = true
        return DirectSites.ranges(list.addresses(found), protected: protected, included: included)
            .contains { $0.contains(route) }
    }

    /// Through the VPN, at a public address that can be left out and isn't yet.
    private func canAdd(_ result: RouteProbe.Result) -> Bool {
        guard result.outcome == .vpn, let ip = result.publicAddress, let route = VPNSubnet(ip),
              !protected.contains(route) else { return false }
        return !isCovered(ip)
    }

    /// Keeps the addresses that went through the VPN, listing their sites. Never turns
    /// the feature on by itself.
    private func send(_ results: [RouteProbe.Result]) {
        var added = 0
        edit { list in
            for result in results where canAdd(result) {
                let host = DirectSites.hostname(result.destination) ?? result.destination
                if let ip = result.publicAddress, list.add(address: ip, to: host) { added += 1 }
            }
        }
        guard added > 0 else { return }
        notice = sites.enabled
            ? "\(added) \(added == 1 ? "address" : "addresses") added. Test again in a moment."
            : "\(added) \(added == 1 ? "address" : "addresses") added, but direct websites is off."
    }

    // MARK: Storage

    private func load() {
        do {
            let saved = vpn.profiles.first { $0.id == profileID }?.routing ?? routing
            sites = try DirectSitesStore.load(profileID: profileID,
                                              mainlandChina: saved.mode == .mainlandChinaDirect)
            found = DirectSitesStore.found(profileID: profileID)
            loaded = true
        } catch {
            self.error = "Couldn’t load the direct websites. Unlock your iPhone and open this again."
        }
    }

    private func edit(_ change: (inout DirectSites) -> Void) {
        guard loaded else { return }
        var updated = sites
        change(&updated)
        guard updated != sites else { return }
        do {
            try DirectSitesStore.save(updated, profileID: profileID)
        } catch {
            self.error = error.localizedDescription
            return
        }
        sites = updated
        error = nil
        vpn.directSitesChanged()
        dirty = true
        applying?.cancel()
        // Once edits stop coming, and no test is running, so a change of routes doesn't
        // cut a connection being tried.
        applying = Task {
            repeat {
                try? await Task.sleep(for: .milliseconds(600))
                if Task.isCancelled { return }
            } while testing
            applyNow()
        }
    }

    private func applyNow() {
        applying?.cancel()
        dirty = false
        let id = profileID
        // Not cancelled with the view: the change must reach the tunnel.
        Task {
            if await !vpn.applyDirectSites(profileID: id) {
                error = "Saved. Reconnect to apply the change."
            }
            found = DirectSitesStore.found(profileID: id)
        }
    }
}
