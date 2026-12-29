import Darwin
import Foundation
import Logging
import Vapor

struct SocktainerDNSServerKey: StorageKey {
    typealias Value = SocktainerDNSServer
}

/// UDP DNS server that resolves container service names and forwards unknown queries to
/// `upstreamHost` — the vmnet gateway resolver in production (so names resolve as on the host:
/// VPN split DNS, `/etc/resolver/*`) or the configured `--dns-upstream` /
/// `SOCKTAINER_DNS_UPSTREAM` override; 1.1.1.1 only when no upstream is known.
///
/// Runs on 0.0.0.0:2054 (covers all interfaces including vmnet gateways).
/// Port 2053 is reserved by Apple Container's own DNS handler.
/// Container names are registered after start via register(hostname:ips:) and
/// unregistered on container removal via unregisterIfOwned(hostname:expectedIP:).
///
/// A container on several networks is registered once per network, as CIDRs. Every
/// network's forwarder sidecar relays to this one server, so an A query is answered with
/// the address whose subnet contains the querying sidecar's address. A name with no entry
/// there is answered only from a network that some container on the sidecar's network is
/// also attached to; otherwise it doesn't resolve, as on Docker (#579).
final class SocktainerDNSServer: @unchecked Sendable {
    private struct Subnet: Hashable {
        let network: [UInt8]
        let prefixLength: UInt8
    }

    /// `subnet` is nil for a bare-IP registration. `owner` is the container's primary
    /// address (by default the first of the registering batch), so `unregisterIfOwned`
    /// removes all of a container's addresses, and entries sharing an owner tell which
    /// networks that container is on. `container` is the registering container's id, when
    /// known, so a container that re-registers with a new address (a restart's fresh lease)
    /// replaces its own earlier entry instead of leaving it behind.
    private struct AddressEntry {
        let ip: [UInt8]
        let subnet: Subnet?
        let owner: [UInt8]
        let container: String?
    }

    private let lock = NSLock()
    private var entries: [String: [AddressEntry]] = [:]  // normalized hostname → addresses, first-registered first
    private var log = Logger(label: "socktainer.dns")
    /// Upstream used until (or unless) the gateway or a configured override is known.
    static let defaultUpstreamHost = "1.1.1.1"
    private var _upstreamHost = SocktainerDNSServer.defaultUpstreamHost
    /// Upstream for non-container names: the vmnet gateway or the configured
    /// `--dns-upstream` / `SOCKTAINER_DNS_UPSTREAM` override. Lock-guarded: startup may set it after the
    /// server is already answering queries.
    var upstreamHost: String {
        get { lock.withLock { _upstreamHost } }
        set { lock.withLock { _upstreamHost = newValue } }
    }
    private var _upstreamPort = 53
    private var _listeningPort: Int?
    private var selfForwardReported = false
    /// Sets host and port as one atomic pair, so a concurrent forward never sees a mixed upstream.
    func setUpstream(host: String, port: Int) {
        lock.withLock {
            _upstreamHost = host
            _upstreamPort = port
        }
    }
    /// Host and port read as one consistent pair.
    func upstreamSnapshot() -> (host: String, port: Int) {
        lock.withLock { (host: _upstreamHost, port: _upstreamPort) }
    }
    private var _systemResolvers: [DNSUpstream] = []
    /// Host resolvers followed in `auto` mode, tried in order (empty: use `upstreamHost`/`upstreamPort`).
    /// Lock-guarded: the system DNS watcher replaces it live.
    var systemResolvers: [DNSUpstream] {
        get { lock.withLock { _systemResolvers } }
        set { lock.withLock { _systemResolvers = newValue } }
    }
    private var _hasConfiguredUpstream = false
    /// True when `--dns-upstream` / `SOCKTAINER_DNS_UPSTREAM` is in effect (an address or `auto`).
    /// Container creation uses it to give `default`-network containers the DNS sidecar and to keep
    /// an explicit `HostConfig.Dns`, since those only help when the server can reach a working upstream.
    var hasConfiguredUpstream: Bool {
        get { lock.withLock { _hasConfiguredUpstream } }
        set { lock.withLock { _hasConfiguredUpstream = newValue } }
    }
    /// Port the server is bound to, once `start(...)` succeeds.
    var listeningPort: Int? { lock.withLock { _listeningPort } }
    /// Upstream port (default 53). Lock-guarded for consistency with `upstreamHost`.
    var upstreamPort: Int {
        get { lock.withLock { _upstreamPort } }
        set { lock.withLock { _upstreamPort = newValue } }
    }

    func register(hostname: String, ip: String) {
        register(hostname: hostname, ips: [ip])
    }

    /// Registers one container's addresses for `hostname`, each optionally a CIDR such as
    /// "192.168.1.5/24". An address replaces the same owner's entry on that subnet and is
    /// kept alongside other owners' entries there (bare IPs share one slot). Lookups answer
    /// with the newest entry, so when two containers share a name on one network (Compose
    /// replicas, a recreate) the older one resurfaces if the newer is unregistered, instead
    /// of the name vanishing while a container that holds it still runs (#579).
    ///
    /// `owner` is the container's primary address, which `unregisterIfOwned` is later called
    /// with. It defaults to the first of `ips`; pass it when `ips` holds only some of the
    /// container's networks, as for a network-scoped alias. `container` identifies the
    /// registering container, so its entry on a subnet is replaced even after its address
    /// changed.
    func register(hostname: String, ips: [String], owner explicitOwner: String? = nil, container: String? = nil) {
        let parsed = ips.compactMap(Self.parseIPv4WithSubnet)
        guard let first = parsed.first?.address else { return }
        let owner = explicitOwner.flatMap { Self.parseIPv4($0) } ?? first
        lock.lock()
        defer { lock.unlock() }
        let key = Self.normalize(hostname)
        var routes = entries[key] ?? []
        for (addr, subnet) in parsed {
            routes.removeAll { entry in
                guard entry.subnet == subnet else { return false }
                if subnet == nil || entry.owner == owner { return true }
                if let container, entry.container == container { return true }
                return false
            }
            routes.append(AddressEntry(ip: addr, subnet: subnet, owner: owner, container: container))
        }
        entries[key] = routes
        log.info("[dns] registered \(key) → \(ips.joined(separator: ", "))")
    }

    func unregister(hostname: String) {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.normalize(hostname)
        if entries.removeValue(forKey: key) != nil {
            log.info("[dns] unregistered \(key)")
        }
    }

    /// Unregisters the addresses `hostname` holds for the container whose first registered
    /// address is `expectedIP` — atomically, so a concurrent re-registration between a
    /// caller's ownership check and its unregister call can't be dropped. Addresses
    /// registered by another container under the same name are left untouched.
    func unregisterIfOwned(hostname: String, expectedIP: String) {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.normalize(hostname)
        guard let expected = Self.parseIPv4(expectedIP), var routes = entries[key] else { return }
        let before = routes.count
        routes.removeAll { $0.owner == expected }
        guard routes.count != before else { return }
        entries[key] = routes.isEmpty ? nil : routes
        log.info("[dns] unregistered \(key)")
    }

    /// One address per hostname, the first registered. Used for env-var rewriting at
    /// create time, which has no querying network to scope by.
    func listEntries() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return entries.compactMapValues { routes in
            routes.first.map { Self.format($0.ip) }
        }
    }

    /// The address of `hostname` for a query from `clientIP` (the querying sidecar), in order:
    /// the newest entry on the subnet containing `clientIP`; else the newest entry on a subnet
    /// that some container on `clientIP`'s subnet is also attached to; else a bare-IP entry.
    /// Nil otherwise: the name isn't on any network the querying side can reach.
    /// `hostname` must already be normalized.
    ///
    /// The sidecar relays queries without the client's own address, so the client's other
    /// networks are approximated by those of its sidecar network's members.
    func lookupAddress(_ hostname: String, clientIP: [UInt8]) -> [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        guard let routes = entries[hostname] else { return nil }
        if let match = routes.last(where: { Self.contains($0.subnet, clientIP) }) {
            return match.ip
        }
        let reachable = reachableSubnetsLocked(from: clientIP)
        if let shared = routes.last(where: { $0.subnet.map(reachable.contains) ?? false }) {
            return shared.ip
        }
        return routes.first { $0.subnet == nil }?.ip
    }

    /// Every subnet a container with an address on `clientIP`'s subnet is attached to.
    /// Caller holds `lock`.
    private func reachableSubnetsLocked(from clientIP: [UInt8]) -> Set<Subnet> {
        var members = Set<[UInt8]>()
        for routes in entries.values {
            for route in routes where Self.contains(route.subnet, clientIP) {
                members.insert(route.owner)
            }
        }
        guard !members.isEmpty else { return [] }
        var subnets = Set<Subnet>()
        for routes in entries.values {
            for route in routes where members.contains(route.owner) {
                if let subnet = route.subnet { subnets.insert(subnet) }
            }
        }
        return subnets
    }

    private static func contains(_ subnet: Subnet?, _ ip: [UInt8]) -> Bool {
        guard let subnet else { return false }
        return networkAddress(ip, prefixLength: subnet.prefixLength) == subnet.network
    }

    /// True when `hostname` resolves for a query from `clientIP` — the same scope as an A
    /// answer, so an AAAA query for a name the client can't see is forwarded like its A query.
    private func hasEntry(_ hostname: String, clientIP: [UInt8]) -> Bool {
        lookupAddress(hostname, clientIP: clientIP) != nil
    }

    /// Tries to bind to `preferredPort`, then `preferredPort+1`, `+2`, up to `maxAttempts`.
    /// Returns the port that was successfully bound, or nil if all attempts failed. The socket is bound before this
    /// returns, so the port is held and queries sent to it queue until the server loop reads them.
    /// The resolved port must be passed to NetworkDNSManager so Corefiles reference the right one.
    @discardableResult
    func start(preferredPort: Int = 2054, maxAttempts: Int = 10) -> Int? {
        for offset in 0..<maxAttempts {
            let port = preferredPort + offset
            guard DNSPort.isValid(port) else { break }
            if let fd = bindSocket(port: port) {
                lock.withLock { _listeningPort = port }
                log.info("[dns] listening on 0.0.0.0:\(port)")
                Thread.detachNewThread { self.serverLoop(fd: fd) }
                return port
            }
            log.warning("[dns] port \(port) unavailable")
        }
        log.error("[dns] no available port among the \(maxAttempts) from \(preferredPort) on")
        return nil
    }

    /// Returns a UDP socket bound to 0.0.0.0:`port`, or nil if the port can't be bound.
    private func bindSocket(port: Int) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            log.error("[dns] socket() failed: \(String(cString: strerror(errno)))")
            return nil
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bound else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private func serverLoop(fd: Int32) {
        defer { Darwin.close(fd) }

        var buf = [UInt8](repeating: 0, count: 512)

        // Two-tier dispatch: local lookups (in-table A/AAAA/NODATA) are answered
        // inline so the Rust DNS forwarder sidecar receives the response within
        // microseconds — before any per-task scheduling latency. Upstream queries
        // (external multi-label names that need the upstream) are still dispatched to
        // avoid blocking the recvfrom loop for the 2-second socket timeout.
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    recvfrom(fd, &buf, buf.count, 0, sockPtr, &clientLen)
                }
            }
            guard n > 12 else { continue }

            let packet = Array(buf[0..<n])
            let capturedAddr = clientAddr
            let capturedLen = clientLen
            // For containers this is the forwarder sidecar on the network the query came from.
            let clientIP = withUnsafeBytes(of: capturedAddr.sin_addr.s_addr) { Array($0) }

            // Fast path: local resolution — answer inline without dispatch latency.
            if let local = handleLocalQuery(packet, clientIP: clientIP) {
                var addr = capturedAddr
                _ = local.withUnsafeBytes { ptr in
                    withUnsafePointer(to: &addr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, ptr.baseAddress!, local.count, 0, $0, capturedLen)
                        }
                    }
                }
                continue
            }

            // Slow path: upstream query — dispatch so recvfrom stays responsive.
            DispatchQueue.global(qos: .userInitiated).async {
                guard let response = self.handleQuery(packet, clientIP: clientIP) else { return }
                var addr = capturedAddr
                _ = response.withUnsafeBytes { ptr in
                    withUnsafePointer(to: &addr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, ptr.baseAddress!, response.count, 0, $0, capturedLen)
                        }
                    }
                }
            }
        }
    }

    /// Returns a local response without touching the network. Returns nil if the query
    /// needs to be forwarded upstream, letting the caller fall through to the slow path.
    private func handleLocalQuery(_ packet: [UInt8], clientIP: [UInt8]) -> [UInt8]? {
        guard packet.count >= 12 else { return nil }
        let flags = (UInt16(packet[2]) << 8) | UInt16(packet[3])
        guard (flags & 0x8000) == 0, (flags & 0x7800) == 0 else { return nil }
        // RFC 9619: QDCOUNT > 1 is FORMERR.
        let qd = (UInt16(packet[4]) << 8) | UInt16(packet[5])
        guard qd <= 1 else { return buildFormerrResponse(packet: packet) }
        guard let (qname, qtype, questionEnd) = parseQuestion(packet, offset: 12) else { return nil }
        // Response skeleton: header + question, any additional sections dropped.
        let responsePacket = makeResponsePacket(packet, questionEnd: questionEnd)
        let normalized = Self.normalize(qname)
        let isSingleLabel = !normalized.contains(".")
        if qtype == 1 {
            if let ip = lookupAddress(normalized, clientIP: clientIP) {
                log.info("[dns] A \(normalized) → \(ip[0]).\(ip[1]).\(ip[2]).\(ip[3]) (local)")
                return buildAResponse(packet: responsePacket, ip: ip)
            }
            if isSingleLabel {
                log.info("[dns] \(normalized) not in table (local NXDOMAIN)")
                return buildNxdomainResponse(packet: responsePacket)
            }
        } else if qtype == 28 {
            if isSingleLabel { return buildNodataResponse(packet: responsePacket) }
            if hasEntry(normalized, clientIP: clientIP) { return buildNodataResponse(packet: responsePacket) }
        }
        // Any other single-label query type (HTTPS/SVCB/SRV/TXT/…) is answered NODATA
        // locally rather than forwarded: a single-label name has no public meaning, so
        // forwarding it upstream only invites an authoritative NXDOMAIN that poisons the
        // resolver's parallel A+AAAA lookups.
        if isSingleLabel { return buildNodataResponse(packet: responsePacket) }
        return nil
    }

    private func handleQuery(_ packet: [UInt8], clientIP: [UInt8]) -> [UInt8]? {
        guard packet.count >= 12 else { return nil }

        // Only handle standard queries (QR=0, OPCODE=0)
        let flags = (UInt16(packet[2]) << 8) | UInt16(packet[3])
        guard (flags & 0x8000) == 0, (flags & 0x7800) == 0 else { return nil }

        // QDCOUNT > 1 → FORMERR is answered in handleLocalQuery (fast path).
        guard let (qname, qtype, questionEnd) = parseQuestion(packet, offset: 12) else {
            // Malformed question — no end to strip; forward as-is.
            return forwardToUpstream(packet)
        }

        // Response skeleton: header + question, any additional sections dropped.
        let responsePacket = makeResponsePacket(packet, questionEnd: questionEnd)

        let normalized = Self.normalize(qname)

        // Single-label names are container names, not real internet domains — never forward
        // them upstream, whose authoritative NXDOMAIN can poison concurrent A+AAAA resolvers.
        let isSingleLabel = !normalized.contains(".")

        if qtype == 1 {  // A record
            if let ip = lookupAddress(normalized, clientIP: clientIP) {
                log.info("[dns] A \(normalized) → \(ip[0]).\(ip[1]).\(ip[2]).\(ip[3]) (local)")
                return buildAResponse(packet: responsePacket, ip: ip)
            }
            if isSingleLabel {
                log.info("[dns] \(normalized) not in table (local NXDOMAIN)")
                return buildNxdomainResponse(packet: responsePacket)
            }
        } else if qtype == 28 {  // AAAA — container names are IPv4-only
            // For single-label names return NODATA unconditionally; forwarding upstream
            // would yield an authoritative NXDOMAIN that poisons concurrent A+AAAA resolvers.
            if isSingleLabel { return buildNodataResponse(packet: responsePacket) }
            if hasEntry(normalized, clientIP: clientIP) { return buildNodataResponse(packet: responsePacket) }
        }

        // Forward without EDNS0: our 512-byte recv buffer can't hold a large response.
        return forwardToUpstream(makeQueryPacket(packet, questionEnd: questionEnd))
    }

    private func parseQuestion(_ packet: [UInt8], offset: Int) -> (String, UInt16, Int)? {
        var pos = offset
        var labels: [String] = []
        while pos < packet.count {
            let len = Int(packet[pos])
            pos += 1
            if len == 0 { break }
            if (len & 0xC0) == 0xC0 { return nil }
            guard pos + len <= packet.count else { return nil }
            labels.append(String(bytes: packet[pos..<(pos + len)], encoding: .utf8) ?? "")
            pos += len
        }
        guard pos + 4 <= packet.count else { return nil }
        let qtype = (UInt16(packet[pos]) << 8) | UInt16(packet[pos + 1])
        pos += 4
        return (labels.joined(separator: "."), qtype, pos)
    }

    /// DNS response header: QR=1, the query's RD echoed, AN/NS/AR counts zeroed.
    private func makeResponseHeader(_ packet: [UInt8]) -> [UInt8] {
        var response = Array(packet.prefix(12))
        let rd = (UInt16(packet[2]) << 8 | UInt16(packet[3])) & 0x0100
        let rflags: UInt16 = 0x8000 | rd  // QR=1
        response[2] = UInt8(rflags >> 8)
        response[3] = UInt8(rflags & 0xFF)
        response[6] = 0  // ANCOUNT=0
        response[7] = 0
        response[8] = 0  // NSCOUNT=0
        response[9] = 0
        response[10] = 0  // ARCOUNT=0
        response[11] = 0
        return response
    }

    /// Header + question skeleton shared by the answer builders (additional records
    /// dropped), so the answer lands directly after the question, where clients parse it.
    private func makeResponsePacket(_ packet: [UInt8], questionEnd: Int) -> [UInt8] {
        makeResponseHeader(packet) + Array(packet[12..<questionEnd])
    }

    /// Query skeleton forwarded upstream: header + question with any additional records
    /// (e.g. an EDNS0 OPT) dropped and other counts zeroed, so the packet stays well-formed.
    private func makeQueryPacket(_ packet: [UInt8], questionEnd: Int) -> [UInt8] {
        var query = Array(packet.prefix(12))
        query[6] = 0  // ANCOUNT=0
        query[7] = 0
        query[8] = 0  // NSCOUNT=0
        query[9] = 0
        query[10] = 0  // ARCOUNT=0
        query[11] = 0
        query += Array(packet[12..<questionEnd])
        return query
    }

    private func buildAResponse(packet: [UInt8], ip: [UInt8]) -> [UInt8] {
        var response = packet
        response[2] |= 0x04  // AA=1 (Authoritative Answer)
        response[7] = 1  // ANCOUNT=1
        response += [
            0xC0, 0x0C,  // NAME: pointer to offset 12
            0x00, 0x01,  // TYPE: A
            0x00, 0x01,  // CLASS: IN
            0x00, 0x00, 0x00, 0x1E,  // TTL: 30s
            0x00, 0x04,  // RDLENGTH: 4
            ip[0], ip[1], ip[2], ip[3],
        ]
        return response
    }

    private func buildNodataResponse(packet: [UInt8]) -> [UInt8] {
        var response = packet
        response[2] |= 0x04  // AA=1
        return response
    }

    // Non-authoritative NXDOMAIN (no AA bit) so clients retry rather than cache permanently.
    private func buildNxdomainResponse(packet: [UInt8]) -> [UInt8] {
        var response = packet
        response[3] |= 0x03  // RCODE=3 (NXDOMAIN)
        return response
    }

    // FORMERR (RCODE=1): header only, question dropped, so counts stay consistent.
    private func buildFormerrResponse(packet: [UInt8]) -> [UInt8] {
        var response = makeResponseHeader(packet)
        response[3] |= 0x01  // RCODE=1 (FORMERR)
        response[4] = 0  // QDCOUNT=0
        response[5] = 0
        return response
    }

    private func forwardToUpstream(_ packet: [UInt8]) -> [UInt8]? {
        let resolvers = systemResolvers
        guard !resolvers.isEmpty else {
            let (host, port) = upstreamSnapshot()
            return forward(packet, to: DNSUpstream(host: host, port: port))
        }
        var fallback: [UInt8]?
        for resolver in resolvers {
            guard let response = forward(packet, to: resolver) else { continue }
            if Self.shouldTryNextResolver(after: response) {
                fallback = fallback ?? response
                continue
            }
            return response
        }
        return fallback
    }

    /// SERVFAIL and REFUSED mean this resolver cannot answer; with several resolvers the next
    /// one may. NXDOMAIN and NODATA are real answers and end the search.
    static func shouldTryNextResolver(after response: [UInt8]) -> Bool {
        guard response.count > 3 else { return false }
        let rcode = response[3] & 0x0F
        return rcode == 2 || rcode == 5
    }

    private func forward(_ packet: [UInt8], to target: DNSUpstream) -> [UInt8]? {
        let (host, upstreamPortValue) = (target.host, target.port)
        // A host address that appears after startup (e.g. a named-network gateway) can make the
        // upstream point back at this server. Answer SERVFAIL rather than forward in a loop.
        if let ownPort = listeningPort, upstreamPortValue == ownPort,
            DNSUpstream(host: host, port: upstreamPortValue)
                .pointsAtSelf(dnsPort: ownPort, localAddresses: DNSUpstream.localIPv4Addresses())
        {
            let firstReport = lock.withLock { () -> Bool in
                defer { selfForwardReported = true }
                return !selfForwardReported
            }
            if firstReport {
                log.error("[dns] upstream \(host):\(upstreamPortValue) points at this DNS server — answering SERVFAIL instead of forwarding")
            }
            guard packet.count >= 4 else { return nil }
            var response = packet
            response[2] |= 0x80  // QR=1
            response[3] = (response[3] & 0xF0) | 0x02  // RCODE=2 (SERVFAIL)
            return response
        }

        let sockfd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sockfd >= 0 else { return nil }
        defer { Darwin.close(sockfd) }

        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(sockfd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var upstream = sockaddr_in()
        upstream.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        upstream.sin_family = sa_family_t(AF_INET)
        guard let port = UInt16(exactly: upstreamPortValue) else { return nil }
        upstream.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &upstream.sin_addr) == 1 else { return nil }

        let connected = withUnsafePointer(to: &upstream) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sockfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }

        let sent = packet.withUnsafeBytes { send(sockfd, $0.baseAddress!, packet.count, 0) }
        guard sent == packet.count else { return nil }

        var buf = [UInt8](repeating: 0, count: 512)
        let received = recv(sockfd, &buf, buf.count, 0)
        guard received > 0 else { return nil }
        return Array(buf[0..<received])
    }

    static func normalize(_ hostname: String) -> String {
        var s = hostname.lowercased()
        while s.hasSuffix(".") { s = String(s.dropLast()) }
        return s
    }

    private static func parseIPv4(_ ip: String) -> [UInt8]? {
        let bare = String(ip.split(separator: "/").first ?? ip[...])
        var addr = in_addr()
        guard inet_pton(AF_INET, bare, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: addr.s_addr) { Array($0) }
    }

    /// A bare address, or one with an invalid prefix, parses with a nil subnet.
    private static func parseIPv4WithSubnet(_ ip: String) -> (address: [UInt8], subnet: Subnet?)? {
        let parts = ip.split(separator: "/", maxSplits: 1)
        guard let first = parts.first, let addr = parseIPv4(String(first)) else { return nil }
        guard parts.count == 2, let prefixLength = UInt8(parts[1]), prefixLength <= 32 else {
            return (addr, nil)
        }
        return (addr, Subnet(network: networkAddress(addr, prefixLength: prefixLength), prefixLength: prefixLength))
    }

    private static func networkAddress(_ ip: [UInt8], prefixLength: UInt8) -> [UInt8] {
        var remaining = Int(prefixLength)
        var result = [UInt8](repeating: 0, count: 4)
        for i in 0..<4 {
            if remaining >= 8 {
                result[i] = ip[i]
            } else if remaining > 0 {
                result[i] = ip[i] & UInt8(0xFF - (0xFF >> remaining))
            }
            remaining -= 8
        }
        return result
    }

    private static func format(_ ip: [UInt8]) -> String {
        "\(ip[0]).\(ip[1]).\(ip[2]).\(ip[3])"
    }
}
