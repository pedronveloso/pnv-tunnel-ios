import Foundation
import Network
import dnssd

/// Looks site names up outside the VPN: each query is bound to the Wi-Fi, Ethernet or
/// cellular interface, so it goes to that network's DNS even while the tunnel is up.
/// Through the VPN's resolver the answers would be the ones for the far end.
enum SiteResolver {
    private static let timeout: TimeInterval = 4
    /// Addresses per site, from its name and its `www.` name. Sites that don't answer in
    /// time are missing. Calls back on a background queue, always within a few seconds.
    static func resolve(_ hosts: [String], completion: @escaping ([String: SiteAnswer]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard !hosts.isEmpty, let interface = physicalInterface() else { return completion([:]) }
            let names = hosts.flatMap { host in
                host.hasPrefix("www.") ? [(host, host)] : [(host, host), (host, "www." + host)]
            }
            let lock = NSLock()
            var found: [String: Set<String>] = [:]
            var incomplete = Set(hosts)
            var pending = Dictionary(names.map { ($0.0, 1) }, uniquingKeysWith: +)
            var finished = false
            let group = DispatchGroup()
            // One deadline for the lot, so a long list on a dead network can't stall a connect.
            let deadline = DispatchTime.now() + timeout
            // All at once, so a long list gets the same time for its last site as its first.
            for (host, name) in names {
                group.enter()
                Query.run(name, interface: interface, deadline: deadline) { addresses, answered in
                    lock.withLock {
                        guard !finished else { return }
                        found[host, default: []].formUnion(addresses)
                        if answered {
                            pending[host, default: 0] -= 1
                            if pending[host] == 0 { incomplete.remove(host) }
                        }
                    }
                    group.leave()
                }
            }
            _ = group.wait(timeout: deadline + 0.5)
            let result = lock.withLock {
                finished = true
                return Dictionary(uniqueKeysWithValues: found.filter { !$0.value.isEmpty }.map {
                    ($0.key, SiteAnswer(addresses: $0.value.sorted(), complete: !incomplete.contains($0.key)))
                })
            }
            completion(result)
        }
    }

    /// The index of the network in use under the VPN.
    private static func physicalInterface() -> UInt32? {
        let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.other, .loopback])
        let signal = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var index: UInt32?
        monitor.pathUpdateHandler = { path in
            lock.withLock {
                index = path.status == .satisfied ? path.availableInterfaces.first.map { UInt32($0.index) } : nil
            }
            signal.signal()
        }
        monitor.start(queue: DispatchQueue(label: "\(AppConfig.bundleID).resolver-path"))
        _ = signal.wait(timeout: .now() + 2)
        monitor.cancel()
        return lock.withLock { index }
    }

    /// One name, both address families. Everything happens on `queue`.
    private final class Query {
        private static let queue = DispatchQueue(label: "\(AppConfig.bundleID).resolver")
        private var service: DNSServiceRef?
        private var addresses = Set<String>()
        private var completion: ((Set<String>, Bool) -> Void)?
        /// The answer came, rather than the time running out.
        private var answered = false
        private var settle: DispatchWorkItem?

        static func run(_ name: String, interface: UInt32, deadline: DispatchTime,
                        completion: @escaping (Set<String>, Bool) -> Void) {
            queue.async {
                let query = Query()
                query.completion = completion
                // Retained until finish(), which every path below reaches.
                let context = Unmanaged.passRetained(query).toOpaque()
                let started = DNSServiceGetAddrInfo(
                    // Intermediates, so a name that doesn't exist says so instead of running out the clock.
                    &query.service, DNSServiceFlags(kDNSServiceFlagsReturnIntermediates), interface,
                    DNSServiceProtocol(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6), name,
                    { _, flags, _, error, _, address, _, context in
                        guard let context else { return }
                        let query = Unmanaged<Query>.fromOpaque(context).takeUnretainedValue()
                        query.answer(error: error, flags: flags, address: address)
                    }, context)
                guard started == kDNSServiceErr_NoError, let service = query.service,
                      DNSServiceSetDispatchQueue(service, queue) == kDNSServiceErr_NoError else { return query.finish() }
                queue.asyncAfter(deadline: deadline) { query.finish() }
            }
        }

        private func answer(error: DNSServiceErrorType, flags: DNSServiceFlags, address: UnsafePointer<sockaddr>?) {
            if error == kDNSServiceErr_NoError, flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0, let address {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                               nil, 0, NI_NUMERICHOST) == 0,
                   let route = MainlandChinaRoutes.serviceHostRoute(String(cString: buffer)) {
                    addresses.insert(route.address)
                }
            }
            // The other family's answer, or the end of a chain of aliases, follows shortly;
            // nothing says which was the last. A negative answer waits longer.
            guard flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0, completion != nil else { return }
            let wait = addresses.isEmpty ? 1.0 : 0.4
            settle?.cancel()
            let work = DispatchWorkItem {
                self.answered = true
                self.finish()
            }
            settle = work
            Self.queue.asyncAfter(deadline: .now() + wait, execute: work)
        }

        private func finish() {
            guard let completion else { return }
            self.completion = nil
            settle?.cancel()
            settle = nil
            if let service { DNSServiceRefDeallocate(service) }
            service = nil
            completion(addresses, answered)
            // Balances passRetained. Later, so a callback already running stays valid.
            Self.queue.async { Unmanaged.passUnretained(self).release() }
        }
    }
}
