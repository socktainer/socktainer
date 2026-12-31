import ContainerAPIClient
import ContainerResource
import ContainerizationOCI
import Darwin
import Foundation
import Logging
import SocktainerDNSImage
import Testing

@testable import socktainer

@Suite("SocktainerDNSServer")
struct SocktainerDNSServerTests {

    // MARK: - Registration

    @Test("Register and retrieve a hostname")
    func registerAndRetrieve() {
        let server = SocktainerDNSServer()
        server.register(hostname: "postgres", ip: "192.168.1.10")
        let entries = server.listEntries()
        #expect(entries["postgres"] == "192.168.1.10")
    }

    @Test("Unregister removes the hostname")
    func unregisterRemoves() {
        let server = SocktainerDNSServer()
        server.register(hostname: "redis", ip: "192.168.1.20")
        server.unregister(hostname: "redis")
        #expect(server.listEntries()["redis"] == nil)
    }

    @Test("Unregistering unknown hostname is a no-op")
    func unregisterUnknownIsNoOp() {
        let server = SocktainerDNSServer()
        server.unregister(hostname: "nonexistent")  // must not crash
        #expect(server.listEntries().isEmpty)
    }

    @Test("unregisterIfOwned removes a hostname registered to the expected IP")
    func unregisterIfOwnedRemovesMatch() {
        let server = SocktainerDNSServer()
        server.register(hostname: "redis", ip: "192.168.1.20")
        server.unregisterIfOwned(hostname: "redis", expectedIP: "192.168.1.20")
        #expect(server.listEntries()["redis"] == nil)
    }

    @Test("unregisterIfOwned leaves a hostname registered to a different IP untouched")
    func unregisterIfOwnedSkipsMismatch() {
        let server = SocktainerDNSServer()
        server.register(hostname: "redis", ip: "192.168.1.99")
        server.unregisterIfOwned(hostname: "redis", expectedIP: "192.168.1.20")
        #expect(server.listEntries()["redis"] == "192.168.1.99")
    }

    @Test("unregisterIfOwned strips a CIDR suffix from expectedIP, matching register's parsing")
    func unregisterIfOwnedStripsCIDRSuffix() {
        let server = SocktainerDNSServer()
        server.register(hostname: "db", ip: "192.168.1.5")
        server.unregisterIfOwned(hostname: "db", expectedIP: "192.168.1.5/24")
        #expect(server.listEntries()["db"] == nil)
    }

    @Test("unregisterIfOwned on an unregistered hostname is a no-op")
    func unregisterIfOwnedUnknownIsNoOp() {
        let server = SocktainerDNSServer()
        server.unregisterIfOwned(hostname: "nonexistent", expectedIP: "192.168.1.20")  // must not crash
        #expect(server.listEntries().isEmpty)
    }

    // MARK: - Normalization

    @Test("Hostname lookup is case-insensitive")
    func caseInsensitive() {
        let server = SocktainerDNSServer()
        server.register(hostname: "MyService", ip: "10.0.0.1")
        let entries = server.listEntries()
        #expect(entries["myservice"] == "10.0.0.1")
    }

    @Test("Trailing dot is stripped on normalize")
    func trailingDotStripped() {
        #expect(SocktainerDNSServer.normalize("postgres.") == "postgres")
        #expect(SocktainerDNSServer.normalize("db..") == "db")
        #expect(SocktainerDNSServer.normalize("svc") == "svc")
    }

    // MARK: - IP parsing

    @Test("CIDR suffix is stripped before parsing IP")
    func cidrSuffixStripped() {
        let server = SocktainerDNSServer()
        // Apple Container returns IPs as "192.168.1.5/24" — the slash must be stripped
        server.register(hostname: "db", ip: "192.168.1.5/24")
        #expect(server.listEntries()["db"] == "192.168.1.5")
    }

    @Test("Invalid IP is ignored gracefully")
    func invalidIPIgnored() {
        let server = SocktainerDNSServer()
        server.register(hostname: "broken", ip: "not-an-ip")
        #expect(server.listEntries()["broken"] == nil)
    }

    // MARK: - Port selection

    @Test("The search for a free port stops at 65535")
    func stopsAtLastPort() throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(65535).bigEndian
        // Fails when something else holds the port, which does as well.
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        #expect(SocktainerDNSServer().start(preferredPort: 65535) == nil)
    }

    @Test("start() returns the resolved port")
    func startReturnsPort() {
        let server = SocktainerDNSServer()
        // Pick an unlikely port range for testing; just verify start() returns a non-nil Int
        let port = server.start(preferredPort: 19900, maxAttempts: 5)
        #expect(port != nil)
        if let p = port {
            #expect(p >= 19900 && p < 19905)
        }
    }

    @Test("start() falls back when preferred port is taken")
    func startFallsBack() throws {
        // Bind a socket on 19800 to simulate the port being taken
        let blocker = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard blocker >= 0 else { return }
        defer { Darwin.close(blocker) }
        var yes: Int32 = 1
        setsockopt(blocker, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(19800).bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(blocker, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bound else { return }  // skip if bind fails (e.g. CI port conflict)

        let server = SocktainerDNSServer()
        let port = server.start(preferredPort: 19800, maxAttempts: 5)
        #expect(port != nil)
        if let p = port {
            #expect(p != 19800)  // must have fallen back
            #expect(p > 19800 && p < 19805)
        }
    }

    // Regression: start() used to probe the port, return it, and bind on the server thread later, so another socket
    // could take the port in between and the server never listened.
    @Test("start() holds the port when it returns")
    func startHoldsPortOnReturn() throws {
        let server = SocktainerDNSServer()
        guard let port = server.start(preferredPort: 19910, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let stolen = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        #expect(!stolen, "port \(port) was free after start() returned it")
        server.register(hostname: "probe", ip: "10.0.0.5")
        #expect(dnsResponseTail(type: 1, names: ["probe"], port: port)?.ip == "10.0.0.5")
    }

    // Regression: with probe-then-bind, concurrent start() calls on one range could each probe the same free port and
    // both return it; only one server then listened. SocktainerDNSServer has no stop, so every server started here
    // keeps its socket and thread until the test process exits; five rounds keep that to 40, and still failed the old
    // code on every run. Each round's range has room for 4x its servers, so ports held by other processes don't fail it.
    @Test("Concurrent start() calls on one port range get distinct ports")
    func concurrentStartsGetDistinctPorts() {
        let servers = 8
        let range = servers * 4
        for round in 0..<5 {
            let preferredPort = 29000 + round * range
            let results = LockedPorts()
            DispatchQueue.concurrentPerform(iterations: servers) { _ in
                results.append(SocktainerDNSServer().start(preferredPort: preferredPort, maxAttempts: range))
            }
            let bound = results.ports.compactMap { $0 }
            #expect(bound.count == servers, "round \(round): a start() call found no port")
            #expect(Set(bound).count == bound.count, "round \(round): start() handed out a port twice: \(bound.sorted())")
        }
    }

    private final class LockedPorts: @unchecked Sendable {
        private let lock = NSLock()
        private var _ports: [Int?] = []
        var ports: [Int?] { lock.withLock { _ports } }
        func append(_ port: Int?) { lock.withLock { _ports.append(port) } }
    }

    // MARK: - Multiple entries

    @Test("Multiple hostnames can coexist independently")
    func multipleEntries() {
        let server = SocktainerDNSServer()
        server.register(hostname: "postgres", ip: "10.0.0.1")
        server.register(hostname: "redis", ip: "10.0.0.2")
        server.register(hostname: "api", ip: "10.0.0.3")
        let entries = server.listEntries()
        #expect(entries.count == 3)
        #expect(entries["postgres"] == "10.0.0.1")
        #expect(entries["redis"] == "10.0.0.2")
        #expect(entries["api"] == "10.0.0.3")
    }

    @Test("Re-registering a hostname overwrites the IP")
    func reregistrationOverwrites() {
        let server = SocktainerDNSServer()
        server.register(hostname: "db", ip: "10.0.0.1")
        server.register(hostname: "db", ip: "10.0.0.99")
        #expect(server.listEntries()["db"] == "10.0.0.99")
    }
}

// MARK: - DNS query behaviour

/// Sends a minimal DNS query (one question per `names` entry) via UDP and returns the RCODE.
/// Starts a stub upstream on loopback that answers every query with RCODE=5 (REFUSED), a code
/// neither a real resolver nor the local fast path would return, and returns its port.
///
/// The worker thread owns the socket: it closes it when `recvfrom` times out (2 s without a
/// query), so the fd is never closed while the worker can still use it, and can't be reused
/// by a parallel test's socket underneath it.
private func startRefusingUpstreamStub() throws -> Int {
    let stub = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    try #require(stub >= 0)
    var handedOff = false
    defer { if !handedOff { Darwin.close(stub) } }
    var tv = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(stub, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(stub, $0, len) == 0 && getsockname(stub, $0, &len) == 0 }
    }
    try #require(bound)
    let stubPort = Int(UInt16(bigEndian: addr.sin_port))
    let stubThread = Thread {
        defer { Darwin.close(stub) }
        var buf = [UInt8](repeating: 0, count: 512)
        var from = sockaddr_in()
        var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        while true {
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(stub, &buf, buf.count, 0, $0, &fromLen) }
            }
            guard n >= 12 else { return }
            buf[2] |= 0x80  // QR=1
            buf[3] = (buf[3] & 0xF0) | 0x05  // RCODE=5
            _ = withUnsafePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(stub, buf, n, 0, $0, fromLen) }
            }
        }
    }
    handedOff = true
    stubThread.start()
    return stubPort
}

private func dnsRcode(type: UInt16, names: [String], port: Int) -> UInt8? {
    guard
        let response = sendDnsQuery(makeDnsQuery(names: names, type: type, edns0: false), port: port),
        response.count >= 4
    else { return nil }
    return response[3] & 0x0F
}

/// Builds a DNS query packet (ID 0x1234, RD=1): one question per `names` entry
/// (QDCOUNT = names.count), optionally with an EDNS0 OPT additional record
/// (ARCOUNT=1, UDP payload 4096) like real resolvers send.
private func makeDnsQuery(names: [String], type: UInt16, edns0: Bool) -> [UInt8] {
    func qnameBytes(_ name: String) -> [UInt8] {
        var qname = [UInt8]()
        for label in name.split(separator: ".") {
            let bytes = Array(label.utf8)
            qname.append(UInt8(bytes.count))
            qname.append(contentsOf: bytes)
        }
        qname.append(0)
        return qname
    }

    var packet = [UInt8]()
    packet += [0x12, 0x34, 0x01, 0x00]  // ID + RD=1 query
    packet += [UInt8(names.count >> 8), UInt8(names.count & 0xFF)]  // QDCOUNT
    packet += [0x00, 0x00]  // ANCOUNT=0
    packet += [0x00, 0x00]  // NSCOUNT=0
    if edns0 {
        packet += [0x00, 0x01]  // ARCOUNT=1
    } else {
        packet += [0x00, 0x00]  // ARCOUNT=0
    }
    for name in names {
        packet += qnameBytes(name)
        packet += [UInt8(type >> 8), UInt8(type & 0xFF), 0x00, 0x01]  // QTYPE + QCLASS IN
    }
    if edns0 {
        // EDNS0 OPT record: root name, TYPE=41, CLASS=4096 (UDP payload), TTL=0, RDLEN=0
        packet += [0x00, 0x00, 0x29, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
    }
    return packet
}

/// Sends raw query bytes via UDP to 127.0.0.1:port and returns the raw response.
/// Retries up to 5 times with 50 ms gaps to handle the race between Thread.detachNewThread
/// and the server loop reaching recvfrom(). Returns nil only if all attempts time out.
private func sendDnsQuery(_ packet: [UInt8], port: Int) -> [UInt8]? {
    var dst = sockaddr_in()
    dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    dst.sin_family = sa_family_t(AF_INET)
    dst.sin_port = in_port_t(port).bigEndian
    inet_pton(AF_INET, "127.0.0.1", &dst.sin_addr)

    for attempt in 0..<5 {
        if attempt > 0 { Thread.sleep(forTimeInterval: 0.05) }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { continue }
        defer { Darwin.close(fd) }
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let sent = packet.withUnsafeBytes { ptr in
            withUnsafePointer(to: &dst) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, ptr.baseAddress!, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent > 0 else { continue }
        var buf = [UInt8](repeating: 0, count: 512)
        let n = recv(fd, &buf, buf.count, 0)
        if n >= 12 { return Array(buf[0..<n]) }
    }
    return nil
}

/// Sends an EDNS0-OPT query and returns the response's ARCOUNT, the first A answer's IP,
/// and the bytes remaining after the question and answer sections. ARCOUNT and remaining
/// are 0 for a well-formed response — an echoed OPT record or trailing bytes would make
/// them nonzero.
private func dnsResponseTail(type: UInt16, names: [String], port: Int) -> (arcount: Int, ip: String, remaining: Int)? {
    guard
        let response = sendDnsQuery(makeDnsQuery(names: names, type: type, edns0: true), port: port),
        response.count >= 12
    else { return nil }
    let qd = Int((UInt16(response[4]) << 8) | UInt16(response[5]))
    let an = Int((UInt16(response[6]) << 8) | UInt16(response[7]))
    let arcount = Int((UInt16(response[10]) << 8) | UInt16(response[11]))
    var pos = 12
    var ip = ""
    func skipName() {
        while pos < response.count {
            let len = Int(response[pos])
            pos += 1
            if len == 0 { break }
            if (len & 0xC0) == 0xC0 {
                pos += 1
                break
            }  // compression pointer (2 bytes total)
            pos += len
        }
    }
    for _ in 0..<qd {
        skipName()
        pos += 4
    }
    for _ in 0..<an {
        skipName()
        guard pos + 10 <= response.count else { break }
        let answerType = Int((UInt16(response[pos]) << 8) | UInt16(response[pos + 1]))
        let rdlen = Int((UInt16(response[pos + 8]) << 8) | UInt16(response[pos + 9]))
        pos += 10
        // Capture the first A record's rdata; skip AAAA and other types.
        if answerType == 1 && rdlen == 4 && ip.count == 0 {
            guard pos + 4 <= response.count else { break }
            ip = response[pos..<pos + rdlen].map(String.init).joined(separator: ".")
        }
        pos += rdlen
    }
    return (arcount, ip, response.count - pos)
}

@Suite("SocktainerDNSServer — query behaviour")
struct SocktainerDNSQueryTests {

    @Test("A query for registered single-label name returns RCODE 0 (NOERROR)")
    func aQueryKnownNameReturnsNoerror() throws {
        let server = SocktainerDNSServer()
        guard let port = server.start(preferredPort: 19700, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }
        server.register(hostname: "supabase_db_supabase", ip: "192.168.67.3")
        let rcode = dnsRcode(type: 1, names: ["supabase_db_supabase"], port: port)
        #expect(rcode == 0, "A for known name must succeed (RCODE=0)")
    }

    @Test("A query for unknown single-label name returns local NXDOMAIN (RCODE 3)")
    func aQueryUnknownNameReturnsNxdomain() throws {
        let server = SocktainerDNSServer()
        guard let port = server.start(preferredPort: 19710, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }
        // Warmup: register a dummy entry — the lock acquisition gives the server thread time to start.
        server.register(hostname: "_warmup", ip: "127.0.0.1")
        let rcode = dnsRcode(type: 1, names: ["no-such-container"], port: port)
        #expect(rcode == 3, "A for unknown single-label name must return NXDOMAIN without forwarding upstream")
    }

    @Test("AAAA query for single-label name returns NODATA (RCODE 0, no answers)")
    func aaaaQuerySingleLabelReturnsNodata() throws {
        let server = SocktainerDNSServer()
        guard let port = server.start(preferredPort: 19720, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }
        server.register(hostname: "db", ip: "192.168.67.3")
        // NODATA is RCODE=0 with zero answer records; the test checks RCODE only.
        let rcode = dnsRcode(type: 28, names: ["db"], port: port)
        #expect(rcode == 0, "AAAA for single-label name must return NODATA (RCODE=0), not an upstream NXDOMAIN")
    }

    @Test("AAAA query for unknown single-label name returns NODATA (RCODE 0)")
    func aaaaQueryUnknownSingleLabelReturnsNodata() throws {
        let server = SocktainerDNSServer()
        guard let port = server.start(preferredPort: 19730, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }
        server.register(hostname: "_warmup", ip: "127.0.0.1")
        let rcode = dnsRcode(type: 28, names: ["unknown-svc"], port: port)
        #expect(rcode == 0, "AAAA for unknown single-label name must return NODATA, never forward upstream")
    }

    @Test("Multi-label query is forwarded to the configured upstream, not 1.1.1.1 (#410)")
    func multiLabelQueryForwardsToConfiguredUpstream() throws {
        let stubPort = try startRefusingUpstreamStub()

        let server = SocktainerDNSServer()
        server.upstreamHost = "127.0.0.1"
        server.upstreamPort = stubPort
        guard let port = server.start(preferredPort: 19780, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }
        let rcode = dnsRcode(type: 1, names: ["host.internal.example"], port: port)
        #expect(rcode == 5, "multi-label name must be answered by the configured upstream")
    }

    @Test("AAAA for a registered dotted name is NODATA only where its A record resolves (#579)")
    func aaaaForOutOfScopeDottedNameIsForwarded() throws {
        let stubPort = try startRefusingUpstreamStub()

        let server = SocktainerDNSServer()
        server.upstreamHost = "127.0.0.1"
        server.upstreamPort = stubPort
        guard let port = server.start(preferredPort: 19920, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }
        // The test client sends from 127.0.0.1: one name is on its network, one isn't.
        server.register(hostname: "api.reachable.test", ips: ["127.0.0.9/8"])
        server.register(hostname: "api.elsewhere.test", ips: ["192.168.10.5/24"])

        #expect(dnsRcode(type: 28, names: ["api.reachable.test"], port: port) == 0, "in scope: local NODATA")
        #expect(
            dnsRcode(type: 28, names: ["api.elsewhere.test"], port: port) == 5,
            "out of scope: forwarded like its A query, so the public name can still resolve")
    }

    @Test("setUpstream updates host and port as one pair")
    func setUpstreamIsAtomicPair() {
        let server = SocktainerDNSServer()
        server.setUpstream(host: "10.1.2.3", port: 5353)
        let snapshot = server.upstreamSnapshot()
        #expect(snapshot.host == "10.1.2.3")
        #expect(snapshot.port == 5353)
        #expect(server.upstreamHost == "10.1.2.3")
        #expect(server.upstreamPort == 5353)
    }

    @Test("Concurrent setUpstream never exposes a mixed host/port pair")
    func setUpstreamConcurrentSnapshotsAreConsistent() {
        let server = SocktainerDNSServer()
        let pairA = (host: "10.0.0.1", port: 1111)
        let pairB = (host: "10.0.0.2", port: 2222)
        server.setUpstream(host: pairA.host, port: pairA.port)
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _mixed = 0
            func recordMixed() { lock.withLock { _mixed += 1 } }
            var mixed: Int { lock.withLock { _mixed } }
        }
        let counter = Counter()
        // Even iterations write alternating pairs; odd iterations read and check the snapshot.
        DispatchQueue.concurrentPerform(iterations: 20_000) { i in
            if i.isMultiple(of: 2) {
                let pair = (i / 2).isMultiple(of: 2) ? pairA : pairB
                server.setUpstream(host: pair.host, port: pair.port)
            } else {
                let snapshot = server.upstreamSnapshot()
                let consistent =
                    (snapshot.host == pairA.host && snapshot.port == pairA.port)
                    || (snapshot.host == pairB.host && snapshot.port == pairB.port)
                if !consistent { counter.recordMixed() }
            }
        }
        #expect(counter.mixed == 0, "every snapshot must be one complete pair")
    }

    @Test("Upstream that points back at the server answers SERVFAIL instead of looping")
    func selfReferencingUpstreamAnswersServfail() throws {
        let server = SocktainerDNSServer()
        guard let port = server.start(preferredPort: 19790, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }
        // Simulates a host address that starts matching the upstream after startup.
        server.upstreamHost = "127.0.0.1"
        server.upstreamPort = port
        let rcode = dnsRcode(type: 1, names: ["host.internal.example"], port: port)
        #expect(rcode == 2, "a self-referencing upstream must be answered SERVFAIL, not forwarded")
    }

    @Test("Query with QDCOUNT > 1 returns FORMERR (RCODE 1)")
    func qdcountGreaterThanOneReturnsFormerr() throws {
        let server = SocktainerDNSServer()
        guard let port = server.start(preferredPort: 19770, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }

        // Two questions in one query — RFC 9619: must be refused with FORMERR.
        let rcode = dnsRcode(type: 1, names: ["redis", "db"], port: port)
        #expect(rcode == 1, "QDCOUNT > 1 must be answered with FORMERR (RCODE=1)")
    }

    // Regression: NS & AR sections should be dropped when their count is set to 0.
    @Test("A query with EDNS0 OPT for a registered name returns a well-formed response")
    func aQueryWithOPTForRegisteredNameReturnsWellFormedResponse() throws {
        let server = SocktainerDNSServer()
        guard let port = server.start(preferredPort: 19740, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }
        server.register(hostname: "redis", ip: "192.168.1.10")

        guard let tail = dnsResponseTail(type: 1, names: ["redis"], port: port) else {
            Issue.record("No response for EDNS0 A query")
            return
        }
        #expect(tail.arcount == 0, "response must not echo the query's OPT record")
        #expect(tail.ip == "192.168.1.10", "response must return the correct ip in the answer section")
        #expect(tail.remaining == 0, "no bytes may remain after the question and answer sections")
    }

    @Test("AAAA query with EDNS0 OPT for a single-label name returns a well-formed NODATA")
    func aaaaQueryWithOPTForSingleLabelReturnsWellFormedNodata() throws {
        let server = SocktainerDNSServer()
        guard let port = server.start(preferredPort: 19750, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }
        server.register(hostname: "db", ip: "192.168.67.3")

        guard let tail = dnsResponseTail(type: 28, names: ["db"], port: port) else {
            Issue.record("No response for EDNS0 AAAA query")
            return
        }
        #expect(tail.arcount == 0, "response must not echo the query's OPT record")
        #expect(tail.remaining == 0, "no bytes may remain after the question and answer sections")
    }

    @Test("A query with EDNS0 OPT for an unknown single-label name returns a well-formed NXDOMAIN")
    func aQueryWithOPTForUnknownSingleLabelReturnsWellFormedNxdomain() throws {
        let server = SocktainerDNSServer()
        guard let port = server.start(preferredPort: 19760, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }

        guard let tail = dnsResponseTail(type: 1, names: ["no-such-container"], port: port) else {
            Issue.record("No response for EDNS0 A query")
            return
        }
        #expect(tail.arcount == 0, "response must not echo the query's OPT record")
        #expect(tail.remaining == 0, "no bytes may remain after the question and answer sections")
    }
}

// MARK: - Multi-homed hostname resolution
//
// A container on two networks is registered once per network. Every network's forwarder
// sidecar relays to the same server, so the answer must be the address on the network
// the query came from, which the querying peer can reach.

@Suite("SocktainerDNSServer — multi-homed hostname resolution")
struct SocktainerDNSMultiHomedTests {

    @Test("Returns the address on the querying client's subnet")
    func lookupAddressPrefersQueryingClientsSubnet() {
        let server = SocktainerDNSServer()
        server.register(hostname: "web", ips: ["192.168.10.5/24", "192.168.20.7/24"])

        #expect(server.lookupAddress("web", clientIP: [192, 168, 20, 42]) == [192, 168, 20, 7])
        #expect(server.lookupAddress("web", clientIP: [192, 168, 10, 99]) == [192, 168, 10, 5])
    }

    @Test("Two containers sharing a name on one network: the newest answers, the other survives its removal (#579)")
    func sharedNameOnOneNetworkKeepsBothOwners() {
        let server = SocktainerDNSServer()
        // Compose replicas: both carry the service name on the project network.
        server.register(hostname: "web", ips: ["192.168.10.5/24"], owner: "192.168.10.5")
        server.register(hostname: "web", ips: ["192.168.10.6/24"], owner: "192.168.10.6")
        #expect(server.lookupAddress("web", clientIP: [192, 168, 10, 99]) == [192, 168, 10, 6])

        server.unregisterIfOwned(hostname: "web", expectedIP: "192.168.10.6")
        #expect(
            server.lookupAddress("web", clientIP: [192, 168, 10, 99]) == [192, 168, 10, 5],
            "the remaining replica still answers")

        server.unregisterIfOwned(hostname: "web", expectedIP: "192.168.10.5")
        #expect(server.lookupAddress("web", clientIP: [192, 168, 10, 99]) == nil)
    }

    @Test("A container re-registering with a new address replaces its own old entry")
    func reregistrationWithNewAddressReplacesOwnEntry() {
        let server = SocktainerDNSServer()
        server.register(hostname: "web", ips: ["192.168.10.5/24"], owner: "192.168.10.5", container: "web-1")
        server.register(hostname: "web", ips: ["192.168.10.6/24"], owner: "192.168.10.6", container: "web-2")
        // web-1 restarts with a fresh lease, without being unregistered first.
        server.register(hostname: "web", ips: ["192.168.10.7/24"], owner: "192.168.10.7", container: "web-1")
        server.unregisterIfOwned(hostname: "web", expectedIP: "192.168.10.7")
        #expect(
            server.lookupAddress("web", clientIP: [192, 168, 10, 99]) == [192, 168, 10, 6],
            "web-1's pre-restart address must not resurface")
    }

    @Test("A container re-registering on a subnet replaces only its own entry there")
    func reregistrationReplacesOnlyOwnEntry() {
        let server = SocktainerDNSServer()
        server.register(hostname: "web", ips: ["192.168.10.5/24"], owner: "192.168.10.5")
        server.register(hostname: "web", ips: ["192.168.10.6/24"], owner: "192.168.10.6")
        server.register(hostname: "web", ips: ["192.168.10.5/24"], owner: "192.168.10.5")
        #expect(server.lookupAddress("web", clientIP: [192, 168, 10, 99]) == [192, 168, 10, 5], "re-registered last, so newest")
        server.unregisterIfOwned(hostname: "web", expectedIP: "192.168.10.5")
        #expect(server.lookupAddress("web", clientIP: [192, 168, 10, 99]) == [192, 168, 10, 6])
    }

    @Test("Registering a second network for a hostname does not evict the first")
    func registeringSecondNetworkKeepsFirst() {
        let server = SocktainerDNSServer()
        server.register(hostname: "web", ip: "192.168.10.5/24")
        server.register(hostname: "web", ip: "192.168.20.7/24")

        #expect(server.lookupAddress("web", clientIP: [192, 168, 10, 99]) == [192, 168, 10, 5])
        #expect(server.lookupAddress("web", clientIP: [192, 168, 20, 42]) == [192, 168, 20, 7])
    }

    @Test("Re-registering on one subnet replaces only that subnet's entry")
    func reregisteringSameSubnetOverwritesInPlace() {
        let server = SocktainerDNSServer()
        server.register(hostname: "web", ips: ["192.168.10.5/24", "192.168.20.7/24"])
        server.register(hostname: "web", ip: "192.168.10.55/24")

        #expect(server.lookupAddress("web", clientIP: [192, 168, 10, 99]) == [192, 168, 10, 55])
        #expect(server.lookupAddress("web", clientIP: [192, 168, 20, 42]) == [192, 168, 20, 7], "netB's entry must be untouched")
    }

    @Test("Doesn't answer a client whose network shares nothing with the name's networks (#579)")
    func noAnswerWhenNoSubnetIsReachable() {
        let server = SocktainerDNSServer()
        server.register(hostname: "web", ips: ["192.168.10.5/24", "192.168.20.7/24"])

        #expect(server.lookupAddress("web", clientIP: [10, 0, 0, 1]) == nil)
        #expect(server.listEntries()["web"] == "192.168.10.5")
    }

    @Test("Answers from a network that a container on the client's network is also on")
    func answersFromNetworkSharedWithClientsNetwork() {
        let server = SocktainerDNSServer()
        // "client" is on 30 and 20; "web" is on 10 and 20. A query relayed from 30 gets web's 20 address.
        server.register(hostname: "client", ips: ["192.168.30.4/24", "192.168.20.4/24"])
        server.register(hostname: "web", ips: ["192.168.10.5/24", "192.168.20.7/24"])

        #expect(server.lookupAddress("web", clientIP: [192, 168, 30, 2]) == [192, 168, 20, 7])
    }

    @Test("A bare-IP registration still answers any client")
    func bareIPAnswersAnyClient() {
        let server = SocktainerDNSServer()
        server.register(hostname: "legacy", ip: "192.168.10.5")
        #expect(server.lookupAddress("legacy", clientIP: [10, 0, 0, 1]) == [192, 168, 10, 5])
    }

    @Test("An explicit owner lets unregisterIfOwned remove a name registered on only some networks")
    func explicitOwnerRemovesPartialRegistration() {
        let server = SocktainerDNSServer()
        server.register(hostname: "db", ips: ["192.168.20.7/24"], owner: "192.168.10.5/24")
        server.unregisterIfOwned(hostname: "db", expectedIP: "192.168.10.5")
        #expect(server.listEntries()["db"] == nil)
    }

    @Test("unregisterIfOwned with the first address removes every address of that container")
    func unregisterIfOwnedRemovesAllOfOwnersAddresses() {
        let server = SocktainerDNSServer()
        server.register(hostname: "web", ips: ["192.168.10.5/24", "192.168.20.7/24"])
        server.unregisterIfOwned(hostname: "web", expectedIP: "192.168.10.5")
        #expect(server.listEntries()["web"] == nil, "no address on the second network may be left behind")
    }

    @Test("unregisterIfOwned leaves another container's addresses under the same name")
    func unregisterIfOwnedKeepsOtherOwners() {
        let server = SocktainerDNSServer()
        server.register(hostname: "web", ips: ["192.168.10.5/24"])
        server.register(hostname: "web", ips: ["192.168.20.7/24"])
        server.unregisterIfOwned(hostname: "web", expectedIP: "192.168.10.5")

        #expect(server.listEntries()["web"] == "192.168.20.7")
        #expect(server.lookupAddress("web", clientIP: [192, 168, 20, 99]) == [192, 168, 20, 7])
    }

    // The test client always sends from 127.0.0.1. The loopback entry is registered first
    // for one name and last for the other, so neither first- nor last-registered wins both.
    @Test("End-to-end: query is answered with the address on the client's subnet")
    func endToEndAnswersFromMatchingSubnet() throws {
        let server = SocktainerDNSServer()
        guard let port = server.start(preferredPort: 19790, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }
        server.register(hostname: "web", ips: ["127.0.0.9/8", "10.99.0.7/24"])
        server.register(hostname: "api", ips: ["10.99.0.8/24", "127.0.0.10/8"])

        #expect(dnsResponseTail(type: 1, names: ["web"], port: port)?.ip == "127.0.0.9")
        #expect(dnsResponseTail(type: 1, names: ["api"], port: port)?.ip == "127.0.0.10")
    }
}

// MARK: - EmbeddedDNSImage / SocktainerDNSImage

@Suite("EmbeddedDNSImage")
struct EmbeddedDNSImageTests {

    @Test("SocktainerDNSImage carries a gzip archive that archiveURL() materializes to disk")
    func archiveMaterializesFromEmbeddedBytes() throws {
        let data = SocktainerDNSImage.archiveData
        #expect(!data.isEmpty)
        #expect(Array(data.prefix(2)) == [0x1f, 0x8b], "embedded archive must be gzip")

        let url = try SocktainerDNSImage.archiveURL()
        #expect(try Data(contentsOf: url) == data, "materialized file must match the embedded archive")
    }

    @Test("EmbeddedDNSImage.tag matches SocktainerDNSImage.reference")
    func tagMatchesPackageReference() {
        #expect(EmbeddedDNSImage.tag == SocktainerDNSImage.reference)
        #expect(EmbeddedDNSImage.tag == "socktainer-dns:embedded", "image tag must match what NetworkDNSManager registers")
    }

    // Regression for the permanent-failure-caching bug (CodeRabbit review): a transient
    // error in perform() must not poison every future call. After a failure the gate resets
    // so the next caller can retry — without this, DNS sidecar creation never recovers
    // from a momentary resource error without a process restart.
    @Test("ImportGate.ensureOnce resets after failure so the next caller can retry")
    func importGateResetsAfterFailure() async throws {
        struct ImportError: Error {}
        let gate = EmbeddedDNSImage.ImportGate()

        // First call: fails.
        await #expect(throws: ImportError.self) {
            try await gate.ensureOnce { throw ImportError() }
        }

        // Second call: must succeed — gate must have cleared the failed task.
        let retryCount = ActorCounter()
        let image = try await gate.ensureOnce {
            await retryCount.increment()
            return makeTestImage()
        }
        #expect(await retryCount.value == 1, "gate must allow retry after a prior failure")
        #expect(image.reference == EmbeddedDNSImage.tag, "gate must return the image produced by the retried perform")
    }

    @Test("ImportGate.ensureOnce returns the image produced by perform")
    func importGateReturnsPerformImage() async throws {
        let gate = EmbeddedDNSImage.ImportGate()
        let image = try await gate.ensureOnce { makeTestImage(reference: EmbeddedDNSImage.tag) }
        #expect(image.reference == EmbeddedDNSImage.tag)
    }

    // Regression for the concurrent first-use race (Finding #1 in CodeRabbit review):
    // without ImportGate, two networks starting simultaneously both missed the
    // ClientImage.get check and both called load(), nondeterministic on a fresh store.
    // This test proves that ImportGate.ensureOnce coalesces concurrent callers so the
    // perform closure executes exactly once even when two tasks race through it.
    @Test("ImportGate.ensureOnce executes perform exactly once under concurrent callers")
    func importGateCoalescesConcurrentCallers() async throws {
        let gate = EmbeddedDNSImage.ImportGate()
        let callCount = ActorCounter()

        // Start two tasks concurrently; both will race into ensureOnce.
        async let t1: ClientImage = gate.ensureOnce {
            await callCount.increment()
            // Brief yield so the second task has a chance to arrive while the first is
            // in-flight, proving the "in-flight task" branch of ensureOnce is exercised.
            try await Task.sleep(nanoseconds: 10_000_000)
            return makeTestImage()
        }
        async let t2: ClientImage = gate.ensureOnce {
            await callCount.increment()
            try await Task.sleep(nanoseconds: 10_000_000)
            return makeTestImage()
        }
        let r1 = try await t1
        let r2 = try await t2

        let count = await callCount.value
        #expect(count == 1, "perform must execute exactly once — concurrent callers must coalesce, not each run the body")
        #expect(r1.reference == r2.reference, "coalesced callers must all receive the single leader's image")
    }
}

private func makeTestImage(reference: String = EmbeddedDNSImage.tag) -> ClientImage {
    ClientImage(
        description: ImageDescription(
            reference: reference,
            descriptor: Descriptor(
                mediaType: "application/vnd.oci.image.index.v1+json",
                digest: "sha256:" + String(repeating: "0", count: 64),
                size: 0
            )
        )
    )
}

// MARK: - Helpers

private actor ActorCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

// MARK: - firstNamedNetwork (plain docker run --network parity)

@Suite("ContainerCreateRoute.firstNamedNetwork")
struct FirstNamedNetworkTests {

    @Test("Compose EndpointsConfig key is returned when present")
    func composePath() {
        let result = ContainerCreateRoute.firstNamedNetwork(
            endpointsConfigKeys: ["myapp_default"],
            networkMode: nil
        )
        #expect(result == "myapp_default")
    }

    @Test("HostConfig.NetworkMode is returned when EndpointsConfig is absent")
    func networkModePath() {
        let result = ContainerCreateRoute.firstNamedNetwork(
            endpointsConfigKeys: [],
            networkMode: "user-net"
        )
        #expect(result == "user-net")
    }

    @Test("EndpointsConfig takes precedence over NetworkMode")
    func endpointsConfigWins() {
        let result = ContainerCreateRoute.firstNamedNetwork(
            endpointsConfigKeys: ["compose-net"],
            networkMode: "mode-net"
        )
        #expect(result == "compose-net")
    }

    @Test("Reserved modes return nil")
    func reservedModesReturnNil() {
        for mode in ["default", "bridge", "host", "none"] {
            let result = ContainerCreateRoute.firstNamedNetwork(
                endpointsConfigKeys: [],
                networkMode: mode
            )
            #expect(result == nil, "mode '\(mode)' must not trigger DNS setup")
        }
    }

    @Test("Empty networkMode returns nil")
    func emptyNetworkModeReturnsNil() {
        let result = ContainerCreateRoute.firstNamedNetwork(
            endpointsConfigKeys: [],
            networkMode: ""
        )
        #expect(result == nil)
    }

    @Test("No config at all returns nil")
    func noConfigReturnsNil() {
        let result = ContainerCreateRoute.firstNamedNetwork(
            endpointsConfigKeys: [],
            networkMode: nil
        )
        #expect(result == nil)
    }

    @Test("Reserved names in EndpointsConfig return nil")
    func reservedEndpointsConfigKeysReturnNil() {
        for mode in ["default", "bridge", "host", "none"] {
            let result = ContainerCreateRoute.firstNamedNetwork(
                endpointsConfigKeys: [mode],
                networkMode: nil
            )
            #expect(result == nil, "EndpointsConfig key '\(mode)' must not trigger DNS setup")
        }
    }

    @Test("EndpointsConfig skips reserved and returns first valid key")
    func endpointsConfigSkipsReserved() {
        let result = ContainerCreateRoute.firstNamedNetwork(
            endpointsConfigKeys: ["default", "user-net"],
            networkMode: nil
        )
        #expect(result == "user-net", "must skip 'default' and return the first non-reserved key")
    }
}

// MARK: - sidecarNetwork (DNS forwarder ensured on container start, not only create)

@Suite("ContainerStartRoute.sidecarNetwork")
struct SidecarNetworkTests {

    @Test("Returns the first user-defined network the container is attached to")
    func returnsNamedNetwork() {
        let result = ContainerStartRoute.sidecarNetwork(configuredNetworks: ["stackdemo_default"], roleLabel: nil)
        #expect(result == "stackdemo_default")
    }

    @Test("Reserved networks return nil")
    func reservedNetworksReturnNil() {
        for net in ["default", "bridge", "host", "none"] {
            let result = ContainerStartRoute.sidecarNetwork(configuredNetworks: [net], roleLabel: nil)
            #expect(result == nil, "network '\(net)' has no DNS forwarder and must not trigger ensure")
        }
    }

    @Test("Skips reserved and returns the first user-defined network")
    func skipsReserved() {
        let result = ContainerStartRoute.sidecarNetwork(configuredNetworks: ["default", "user-net"], roleLabel: nil)
        #expect(result == "user-net")
    }

    @Test("No networks returns nil")
    func noNetworksReturnsNil() {
        #expect(ContainerStartRoute.sidecarNetwork(configuredNetworks: [], roleLabel: nil) == nil)
    }

    @Test("Empty network names are skipped")
    func emptyNamesSkipped() {
        #expect(ContainerStartRoute.sidecarNetwork(configuredNetworks: [""], roleLabel: nil) == nil)
    }

    @Test("A DNS sidecar container returns nil even on a user network")
    func dnsSidecarReturnsNil() {
        let result = ContainerStartRoute.sidecarNetwork(
            configuredNetworks: ["stackdemo_default"],
            roleLabel: NetworkDNSManager.dnsRole
        )
        #expect(result == nil, "a DNS sidecar must not ensure another sidecar for its own network")
    }
}

// MARK: - ContainerStartRoute.dnsAttachmentIP (cache/cleanup IP must match the registered IP)

@Suite("ContainerStartRoute.dnsAttachmentIP")
struct DNSAttachmentIPTests {

    @Test("Skips a reserved first attachment and returns the named network's IP")
    func skipsReservedFirstAttachment() throws {
        let snapshot = try makeContainerSnapshot(
            nativeId: "web-1",
            networks: [(network: "bridge", ip: "192.168.65.10"), (network: "stackdemo_default", ip: "192.168.65.20")],
            labels: [:]
        )
        let result = ContainerStartRoute.dnsAttachmentIP(in: snapshot)
        #expect(result == "192.168.65.20", "must match the IP dnsServer.register(hostname:ip:) is actually called with")
    }

    @Test("A single named network returns its own IP")
    func singleNamedNetwork() throws {
        let snapshot = try makeContainerSnapshot(nativeId: "web-1", ip: "192.168.65.20", network: "stackdemo_default", labels: [:])
        #expect(ContainerStartRoute.dnsAttachmentIP(in: snapshot) == "192.168.65.20")
    }

    @Test("Only reserved networks returns nil")
    func onlyReservedNetworksReturnsNil() throws {
        let snapshot = try makeContainerSnapshot(nativeId: "web-1", ip: "192.168.65.10", network: "bridge", labels: [:])
        #expect(ContainerStartRoute.dnsAttachmentIP(in: snapshot) == nil)
    }

    @Test("Nil snapshot returns nil")
    func nilSnapshotReturnsNil() {
        #expect(ContainerStartRoute.dnsAttachmentIP(in: nil) == nil)
    }
}

// MARK: - ContainerStartRoute.dnsAttachmentCIDRs (every attachment a multi-homed container is registered on)

@Suite("ContainerStartRoute.dnsAttachmentCIDRs")
struct DNSAttachmentCIDRsTests {

    @Test("A container on two named networks returns a CIDR for each")
    func multiHomedContainerReturnsBothCIDRs() throws {
        let snapshot = try makeContainerSnapshot(
            nativeId: "web-1",
            networks: [(network: "netA", ip: "192.168.10.5"), (network: "netB", ip: "192.168.20.7")],
            labels: [:]
        )
        let result = ContainerStartRoute.dnsAttachmentCIDRs(in: snapshot)
        #expect(result == ["192.168.10.5/24", "192.168.20.7/24"], "must carry a CIDR for every named-network attachment, not just the first")
    }

    @Test("Reserved attachments are excluded, named ones kept")
    func reservedAttachmentsExcluded() throws {
        let snapshot = try makeContainerSnapshot(
            nativeId: "web-1",
            networks: [(network: "bridge", ip: "192.168.65.10"), (network: "stackdemo_default", ip: "192.168.65.20")],
            labels: [:]
        )
        #expect(ContainerStartRoute.dnsAttachmentCIDRs(in: snapshot) == ["192.168.65.20/24"])
    }

    @Test("Only reserved networks returns an empty list")
    func onlyReservedNetworksReturnsEmpty() throws {
        let snapshot = try makeContainerSnapshot(nativeId: "web-1", ip: "192.168.65.10", network: "bridge", labels: [:])
        #expect(ContainerStartRoute.dnsAttachmentCIDRs(in: snapshot).isEmpty)
    }

    @Test("Nil snapshot returns an empty list")
    func nilSnapshotReturnsEmpty() {
        #expect(ContainerStartRoute.dnsAttachmentCIDRs(in: nil).isEmpty)
    }
}

// MARK: - ContainerStartRoute.registerDNSAliasesOnResume (daemon-restart re-registration)

@Suite("ContainerStartRoute.registerDNSAliasesOnResume")
struct RegisterDNSAliasesOnResumeTests {

    @Test("Re-registers on a named network even when the first attachment is reserved")
    func reRegistersPastReservedFirstAttachment() throws {
        let container = try makeContainerSnapshot(
            nativeId: "web-1",
            networks: [(network: "bridge", ip: "192.168.65.10"), (network: "stackdemo_default", ip: "192.168.65.20")],
            labels: [:]
        )
        let dnsServer = SocktainerDNSServer()
        ContainerStartRoute.registerDNSAliasesOnResume(container: container, dnsServer: dnsServer, logger: Logger(label: "test"))
        #expect(dnsServer.listEntries()["web-1"] == "192.168.65.20")
    }

    @Test("A container on only reserved networks is not registered")
    func onlyReservedNetworksSkipsRegistration() throws {
        let container = try makeContainerSnapshot(nativeId: "web-1", ip: "192.168.65.10", network: "bridge", labels: [:])
        let dnsServer = SocktainerDNSServer()
        ContainerStartRoute.registerDNSAliasesOnResume(container: container, dnsServer: dnsServer, logger: Logger(label: "test"))
        #expect(dnsServer.listEntries().isEmpty)
    }

    @Test("Also registers socktainer.dns.names and Compose service/project aliases")
    func registersAllAliases() throws {
        let container = try makeContainerSnapshot(
            nativeId: "db-1",
            ip: "192.168.65.20",
            network: "stackdemo_default",
            labels: [
                "socktainer.dns.names": "postgres,pg",
                "com.docker.compose.service": "db",
                "com.docker.compose.project": "stackdemo",
            ]
        )
        let dnsServer = SocktainerDNSServer()
        ContainerStartRoute.registerDNSAliasesOnResume(container: container, dnsServer: dnsServer, logger: Logger(label: "test"))
        let entries = dnsServer.listEntries()
        #expect(entries["db-1"] == "192.168.65.20")
        #expect(entries["postgres"] == "192.168.65.20")
        #expect(entries["pg"] == "192.168.65.20")
        #expect(entries["db"] == "192.168.65.20")
        #expect(entries["db.stackdemo"] == "192.168.65.20")
    }

    @Test("Re-registers a multi-homed container on every named network")
    func reRegistersEveryNamedNetwork() throws {
        let container = try makeContainerSnapshot(
            nativeId: "web-1",
            networks: [(network: "netA", ip: "192.168.10.5"), (network: "netB", ip: "192.168.20.7")],
            labels: ["com.docker.compose.service": "web"]
        )
        let dnsServer = SocktainerDNSServer()
        ContainerStartRoute.registerDNSAliasesOnResume(container: container, dnsServer: dnsServer, logger: Logger(label: "test"))
        #expect(dnsServer.lookupAddress("web", clientIP: [192, 168, 20, 2]) == [192, 168, 20, 7])
        #expect(dnsServer.lookupAddress("web-1", clientIP: [192, 168, 10, 2]) == [192, 168, 10, 5])
    }

    // The test client always sends from 127.0.0.1, so it plays a peer that shares only the
    // container's second network.
    @Test("End-to-end: a peer on the second network gets the second network's address")
    func endToEndPeerOnSecondNetworkGetsItsAddress() throws {
        let container = try makeContainerSnapshot(
            nativeId: "web-1",
            networks: [(network: "netA", ip: "10.99.0.7"), (network: "netB", ip: "127.0.0.9")],
            labels: ["com.docker.compose.service": "web"]
        )
        let dnsServer = SocktainerDNSServer()
        guard let port = dnsServer.start(preferredPort: 19795, maxAttempts: 5) else {
            Issue.record("Could not bind DNS server port")
            return
        }
        ContainerStartRoute.registerDNSAliasesOnResume(container: container, dnsServer: dnsServer, logger: Logger(label: "test"))

        #expect(dnsResponseTail(type: 1, names: ["web"], port: port)?.ip == "127.0.0.9")
        #expect(dnsResponseTail(type: 1, names: ["web-1"], port: port)?.ip == "127.0.0.9")
    }
}
