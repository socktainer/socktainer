import ContainerAPIClient
import ContainerResource
import ContainerizationOCI
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

@Suite("Compose DNS — service name registration")
struct ComposeDNSTests {

    // MARK: - Start route registers compose DNS aliases

    @Test("Start registers service and service.project aliases when compose labels present")
    func startRegistersComposeDNSAliases() async throws {
        let nativeId = "compose-db-container"
        let ip = "192.168.65.20"
        let snapshot = try makeSnapshot(
            nativeId: nativeId, ip: ip,
            labels: [
                "com.docker.compose.service": "db",
                "com.docker.compose.project": "myapp",
            ])
        let dnsServer = SocktainerDNSServer()

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: ComposeMock(snapshot: snapshot)))

            try await app.testing().test(.POST, "/v1.51/containers/abc123/start") { res async in
                #expect(res.status == .noContent)
            }
        }

        let entries = dnsServer.listEntries()
        #expect(entries["db"] == ip, "short service name must be registered with correct IP")
        #expect(entries["db.myapp"] == ip, "qualified service.project alias must be registered")
        #expect(entries[nativeId] == ip, "the container's own name must register in the compose-label path too")
    }

    @Test("Start skips a reserved network listed first and registers on the DNS-forwarded network instead")
    func startSkipsReservedNetworkWhenNonReservedAttachmentExists() async throws {
        let nativeId = "multi-network-ctr"
        let reservedIP = "192.168.64.10"
        let namedIP = "192.168.65.30"
        let snapshot = try makeMultiNetworkSnapshot(
            nativeId: nativeId,
            attachments: [(network: "bridge", ip: reservedIP), (network: "myapp_default", ip: namedIP)],
            labels: ["com.docker.compose.service": "web"]
        )
        let dnsServer = SocktainerDNSServer()

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: ComposeMock(snapshot: snapshot)))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { _ async in }
        }

        let entries = dnsServer.listEntries()
        #expect(entries[nativeId] == namedIP, "container name must resolve to the DNS-forwarded network's IP, not the reserved network listed first")
        #expect(entries["web"] == namedIP, "compose alias must also use the DNS-forwarded network's IP")
    }

    @Test("Start registers the service name only on networks whose endpoint carried it (#579)")
    func startRegistersServiceNameOnlyWhereSent() async throws {
        let nativeId = "alias-a-test-1"
        let sharedIP = "192.168.253.3"
        let projectIP = "192.168.252.3"
        let snapshot = try makeMultiNetworkSnapshot(
            nativeId: nativeId,
            attachments: [(network: "shared-net", ip: sharedIP), (network: "alias-a_default", ip: projectIP)],
            labels: [
                "com.docker.compose.service": "test",
                "com.docker.compose.project": "alias-a",
                "socktainer.dns.names": "alias-a-test-1,test,alias-a-test-1",
                NetworkScopedDNSNames.label: #"{"alias-a_default":["alias-a-test-1","test"],"shared-net":["alias-a-test-1"]}"#,
            ]
        )
        let dnsServer = SocktainerDNSServer()

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: ComposeMock(snapshot: snapshot)))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { _ async in }
        }

        // A peer whose sidecar is on shared-net, and which is on no other network of this container.
        let peerOnShared: [UInt8] = [192, 168, 253, 99]
        #expect(dnsServer.lookupAddress("alias-a-test-1", clientIP: peerOnShared) == [192, 168, 253, 3])
        #expect(dnsServer.lookupAddress("test.alias-a", clientIP: peerOnShared) == [192, 168, 253, 3])
        #expect(
            dnsServer.lookupAddress("test", clientIP: [192, 168, 252, 99]) == [192, 168, 252, 3],
            "the service name resolves on the network it was sent for")

        // Cleanup by the primary (first) address removes the names whichever networks they were on.
        ContainerAliasCleanup.unregisterAllAliases(
            nativeId: nativeId, labels: snapshot.configuration.labels, cachedIP: sharedIP, dnsServer: dnsServer)
        #expect(dnsServer.listEntries().isEmpty)
    }

    @Test("Start registers only service alias when project label is absent")
    func startRegistersServiceOnlyWithoutProject() async throws {
        let snapshot = try makeSnapshot(
            nativeId: "compose-cache", ip: "192.168.65.21",
            labels: ["com.docker.compose.service": "cache"])
        let dnsServer = SocktainerDNSServer()

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: ComposeMock(snapshot: snapshot)))

            try await app.testing().test(.POST, "/v1.51/containers/abc456/start") { _ async in }
        }

        let entries = dnsServer.listEntries()
        #expect(entries["cache"] != nil, "short service name must be registered")
        #expect(
            entries.keys.filter { $0.hasPrefix("cache.") }.isEmpty,
            "no qualified alias without project label")
    }

    @Test("Start registers only the container name (no compose aliases) when compose labels are absent")
    func startRegistersContainerNameWithoutLabels() async throws {
        let snapshot = try makeSnapshot(nativeId: "plain-container", ip: "192.168.65.22", labels: [:])
        let dnsServer = SocktainerDNSServer()

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: ComposeMock(snapshot: snapshot)))

            try await app.testing().test(.POST, "/v1.51/containers/abc789/start") { _ async in }
        }

        // Docker resolves a container by its name regardless of Compose; the name is
        // registered, but no compose-style aliases are invented.
        let entries = dnsServer.listEntries()
        #expect(entries == ["plain-container": "192.168.65.22"], "only the container name is registered")
    }

    @Test("Start registers the container's own name alongside socktainer.dns.names aliases")
    func startRegistersContainerNameWithDNSNames() async throws {
        // Mirrors Supabase: services dial the database by its container name
        // (`supabase_db_<project>`), while only short aliases land in socktainer.dns.names.
        let nativeId = "supabase_db_proj"
        let ip = "192.168.65.21"
        let snapshot = try makeSnapshot(
            nativeId: nativeId, ip: ip,
            labels: ["socktainer.dns.names": "db,db.supabase.internal"])
        let dnsServer = SocktainerDNSServer()

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: ComposeMock(snapshot: snapshot)))

            try await app.testing().test(.POST, "/v1.51/containers/abc790/start") { res async in
                #expect(res.status == .noContent)
            }
        }

        let entries = dnsServer.listEntries()
        #expect(entries[nativeId] == ip, "the container name must be resolvable (the bug this fixes)")
        #expect(entries["db"] == ip, "short alias from socktainer.dns.names is still registered")
        #expect(entries["db.supabase.internal"] == ip, "qualified alias from socktainer.dns.names is still registered")
    }

    // MARK: - Delete route unregisters compose DNS aliases

    @Test("Delete unregisters the container name plus service and service.project aliases")
    func deleteUnregistersComposeDNSAliases() async throws {
        let nativeId = "compose-web"
        let ip = "192.168.65.30"
        let snapshot = try makeSnapshot(
            nativeId: nativeId, ip: ip,
            labels: [
                "com.docker.compose.service": "web",
                "com.docker.compose.project": "shop",
            ])
        let dnsServer = SocktainerDNSServer()
        // The start route registers all three (container name + both aliases);
        // delete must remove all three together.
        dnsServer.register(hostname: nativeId, ip: ip)
        dnsServer.register(hostname: "web", ip: ip)
        dnsServer.register(hostname: "web.shop", ip: ip)
        #expect(dnsServer.listEntries()[nativeId] != nil)
        #expect(dnsServer.listEntries()["web"] != nil)
        #expect(dnsServer.listEntries()["web.shop"] != nil)

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerDeleteRoute(client: ComposeMock(snapshot: snapshot)))

            try await app.testing().test(.DELETE, "/v1.51/containers/abc000") { res async in
                #expect(res.status == .noContent)
                // 204 No Content must carry an empty body.
                #expect(res.body.readableBytes == 0)
            }
        }

        #expect(dnsServer.listEntries()[nativeId] == nil, "container name must be unregistered on delete")
        #expect(dnsServer.listEntries()["web"] == nil, "service alias must be unregistered on delete")
        #expect(dnsServer.listEntries()["web.shop"] == nil, "qualified alias must be unregistered on delete")
    }

    @Test("Delete unregisters aliases via the cached IP when the live snapshot reports no network")
    func deleteUsesCachedIPWhenLiveSnapshotHasNoNetwork() async throws {
        let nativeId = "compose-web-stopped"
        let ip = "192.168.65.40"

        let proc = ProcessConfiguration(
            executable: "/bin/sh", arguments: [], environment: [],
            workingDirectory: "/", terminal: false, user: .id(uid: 0, gid: 0)
        )
        let img = ImageDescription(
            reference: "alpine:latest",
            descriptor: Descriptor(mediaType: "application/vnd.oci.image.index.v1+json", digest: "sha256:abc", size: 0)
        )
        var config = ContainerConfiguration(id: nativeId, image: img, process: proc)
        config.labels = ["com.docker.compose.service": "web", "com.docker.compose.project": "shop"]
        // A genuinely stopped container: Apple Container reports an empty live network
        // list, unlike this file's other fixtures which keep one attachment regardless
        // of status.
        let snapshot = ContainerSnapshot(configuration: config, status: .stopped, networks: [])

        // ContainerDeleteRoute looks up ContainerInfoCache by the URL path id (the hex
        // digest a real client would use), not by container.id.
        let requestId = "abc999"
        await ContainerInfoCache.shared.set(hexId: requestId, nativeId: nativeId, image: "alpine:latest", labels: config.labels, ip: ip)

        let dnsServer = SocktainerDNSServer()
        dnsServer.register(hostname: nativeId, ip: ip)
        dnsServer.register(hostname: "web", ip: ip)
        dnsServer.register(hostname: "web.shop", ip: ip)

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerDeleteRoute(client: ComposeMock(snapshot: snapshot)))

            try await app.testing().test(.DELETE, "/v1.51/containers/\(requestId)") { res async in
                #expect(res.status == .noContent)
            }
        }

        #expect(dnsServer.listEntries()[nativeId] == nil, "container name must be unregistered using the cached IP")
        #expect(dnsServer.listEntries()["web"] == nil, "service alias must be unregistered using the cached IP")
        #expect(dnsServer.listEntries()["web.shop"] == nil, "qualified alias must be unregistered using the cached IP")
    }

    @Test("Delete preserves alias when another container has taken ownership")
    func deletePreservesAliasOwnedByAnotherContainer() async throws {
        let snapshot = try makeSnapshot(
            nativeId: "compose-web-old", ip: "192.168.65.30",
            labels: [
                "com.docker.compose.service": "web",
                "com.docker.compose.project": "shop",
            ])
        let dnsServer = SocktainerDNSServer()
        // Simulate a second container claiming the same aliases before the first is deleted
        dnsServer.register(hostname: "web", ip: "192.168.65.31")
        dnsServer.register(hostname: "web.shop", ip: "192.168.65.31")

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerDeleteRoute(client: ComposeMock(snapshot: snapshot)))

            try await app.testing().test(.DELETE, "/v1.51/containers/abc001") { res async in
                #expect(res.status == .noContent)
            }
        }

        let entries = dnsServer.listEntries()
        #expect(entries["web"] == "192.168.65.31", "alias owned by another container must be preserved")
        #expect(entries["web.shop"] == "192.168.65.31", "qualified alias owned by another container must be preserved")
    }

    @Test("Delete unregisters the container's own name")
    func deleteUnregistersContainerName() async throws {
        let nativeId = "supabase_db_proj"
        let ip = "192.168.65.21"
        let snapshot = try makeSnapshot(
            nativeId: nativeId, ip: ip,
            labels: ["socktainer.dns.names": "db"])
        let dnsServer = SocktainerDNSServer()
        dnsServer.register(hostname: nativeId, ip: ip)
        dnsServer.register(hostname: "db", ip: ip)

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerDeleteRoute(client: ComposeMock(snapshot: snapshot)))

            try await app.testing().test(.DELETE, "/v1.51/containers/abc002") { res async in
                #expect(res.status == .noContent)
            }
        }

        let entries = dnsServer.listEntries()
        #expect(entries[nativeId] == nil, "container name must be unregistered on delete")
        #expect(entries["db"] == nil, "alias must be unregistered on delete")
    }

    @Test("Delete preserves the container's own name when another container has taken ownership")
    func deletePreservesNativeNameOwnedByAnotherContainer() async throws {
        let nativeId = "supabase_db_proj"
        let snapshot = try makeSnapshot(
            nativeId: nativeId, ip: "192.168.65.21",
            labels: ["socktainer.dns.names": "db"])
        let dnsServer = SocktainerDNSServer()
        // A replacement container has claimed the same native name (and alias) before
        // this one is deleted — the ownership check must leave both entries intact.
        dnsServer.register(hostname: nativeId, ip: "192.168.65.99")
        dnsServer.register(hostname: "db", ip: "192.168.65.99")

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerDeleteRoute(client: ComposeMock(snapshot: snapshot)))

            try await app.testing().test(.DELETE, "/v1.51/containers/abc003") { res async in
                #expect(res.status == .noContent)
            }
        }

        let entries = dnsServer.listEntries()
        #expect(entries[nativeId] == "192.168.65.99", "container name owned by another container must be preserved")
        #expect(entries["db"] == "192.168.65.99", "alias owned by another container must be preserved")
    }

    // MARK: - Network connect/disconnect return 200

    @Test("POST /networks/{id}/connect returns 200")
    func networkConnectReturns200() async throws {
        let snapshot = try makeSnapshot(nativeId: "net-connect", ip: "192.168.65.50", labels: [:])
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: NetworkConnectRoute(client: ComposeMock(snapshot: snapshot)))

            try await app.testing().test(
                .POST, "/v1.51/networks/myapp_default/connect",
                beforeRequest: { req in try req.content.encode(["Container": "net-connect"], as: .json) }
            ) { res async in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("POST /networks/{id}/disconnect returns 200")
    func networkDisconnectReturns200() async throws {
        let snapshot = try makeSnapshot(nativeId: "net-disconnect", ip: "192.168.65.51", labels: [:])
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: NetworkDisconnectRoute(client: ComposeMock(snapshot: snapshot)))

            try await app.testing().test(
                .POST, "/v1.51/networks/myapp_default/disconnect",
                beforeRequest: { req in try req.content.encode(["Container": "net-disconnect"], as: .json) }
            ) { res async in
                #expect(res.status == .ok)
            }
        }
    }
}

// MARK: - Helpers

/// Constructs a ContainerSnapshot with a real Attachment (decoded from JSON) so that
/// DNS registration code can extract the IP from networks.first.ipv4Address.
/// `network` defaults to `"myapp_default"` — a named Compose network — because registration
/// is suppressed on reserved networks (default/bridge/host/none) where no DNS forwarder sidecar
/// exists. Real Compose containers always run on project networks, never on "default".
private func makeSnapshot(nativeId: String, ip: String, labels: [String: String], network: String = "myapp_default") throws -> ContainerSnapshot {
    let proc = ProcessConfiguration(
        executable: "/bin/sh", arguments: [], environment: [],
        workingDirectory: "/", terminal: false, user: .id(uid: 0, gid: 0)
    )
    let img = ImageDescription(
        reference: "alpine:latest",
        descriptor: Descriptor(
            mediaType: "application/vnd.oci.image.index.v1+json",
            digest: "sha256:abc", size: 0
        )
    )
    var config = ContainerConfiguration(id: nativeId, image: img, process: proc)
    config.labels = labels

    // Attachment is Codable — use JSON to avoid depending on internal CIDRv4/IPv4Address inits.
    // CIDRv4 and IPv4Address are single-value string types: "192.168.x.x/24" and "192.168.x.x".
    let attachmentJSON = """
        {
            "network": "\(network)",
            "hostname": "\(nativeId)",
            "ipv4Address": "\(ip)/24",
            "ipv4Gateway": "192.168.65.1",
            "ipv6Address": null,
            "macAddress": null
        }
        """.data(using: .utf8)!
    let attachment = try JSONDecoder().decode(Attachment.self, from: attachmentJSON)

    return ContainerSnapshot(configuration: config, status: .stopped, networks: [attachment])
}

private func makeMultiNetworkSnapshot(nativeId: String, attachments: [(network: String, ip: String)], labels: [String: String]) throws -> ContainerSnapshot {
    let proc = ProcessConfiguration(
        executable: "/bin/sh", arguments: [], environment: [],
        workingDirectory: "/", terminal: false, user: .id(uid: 0, gid: 0)
    )
    let img = ImageDescription(
        reference: "alpine:latest",
        descriptor: Descriptor(
            mediaType: "application/vnd.oci.image.index.v1+json",
            digest: "sha256:abc", size: 0
        )
    )
    var config = ContainerConfiguration(id: nativeId, image: img, process: proc)
    config.labels = labels

    let decodedAttachments = try attachments.map { attachment -> ContainerResource.Attachment in
        let json = """
            {
                "network": "\(attachment.network)",
                "hostname": "\(nativeId)",
                "ipv4Address": "\(attachment.ip)/24",
                "ipv4Gateway": "192.168.65.1",
                "ipv6Address": null,
                "macAddress": null
            }
            """.data(using: .utf8)!
        return try JSONDecoder().decode(Attachment.self, from: json)
    }

    return ContainerSnapshot(configuration: config, status: .stopped, networks: decodedAttachments)
}

private struct ComposeMock: ClientContainerProtocol {
    let snapshot: ContainerSnapshot
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [snapshot] }
    func getContainer(id: String) async throws -> ContainerSnapshot? { snapshot }
    func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {}
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait {
        RESTContainerWait(statusCode: 0)
    }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) {
        ([], 0)
    }
}
