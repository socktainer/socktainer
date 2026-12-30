import ContainerAPIClient
import ContainerResource
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

@Suite("Network connect/disconnect — aliases")
struct NetworkConnectAliasesTests {

    private static let network = "myapp_default"

    @Test("Connect to a network the container is on registers EndpointConfig.Aliases")
    func connectRegistersAliases() async throws {
        let snapshot = try makeContainerSnapshot(
            nativeId: "connect-registers", ip: "192.168.65.40", network: Self.network, labels: [:], status: .running)
        let dnsServer = SocktainerDNSServer()

        try await withNetworkRoutes(client: StaticSnapshotClientMock(snapshot: snapshot), dnsServer: dnsServer) { app in
            try await connect(app, container: "connect-registers", aliases: ["first.example", "second.example"])
        }

        let entries = dnsServer.listEntries()
        #expect(entries["first.example"] == "192.168.65.40")
        #expect(entries["second.example"] == "192.168.65.40")
    }

    @Test("Reconnect replaces the aliases an earlier connect added")
    func reconnectReplacesAliases() async throws {
        let snapshot = try makeContainerSnapshot(
            nativeId: "connect-replaces", ip: "192.168.65.41", network: Self.network, labels: [:], status: .running)
        let dnsServer = SocktainerDNSServer()

        try await withNetworkRoutes(client: StaticSnapshotClientMock(snapshot: snapshot), dnsServer: dnsServer) { app in
            try await connect(app, container: "connect-replaces", aliases: ["old.example", "kept.example"])
            try await connect(app, container: "connect-replaces", aliases: ["kept.example", "new.example"])
        }

        let entries = dnsServer.listEntries()
        #expect(entries["old.example"] == nil)
        #expect(entries["kept.example"] == "192.168.65.41")
        #expect(entries["new.example"] == "192.168.65.41")
    }

    @Test("Disconnect then connect, as clients update aliases, leaves only the new list")
    func disconnectThenConnect() async throws {
        let snapshot = try makeContainerSnapshot(
            nativeId: "disconnect-connect", ip: "192.168.65.42", network: Self.network, labels: [:], status: .running)
        let dnsServer = SocktainerDNSServer()

        try await withNetworkRoutes(client: StaticSnapshotClientMock(snapshot: snapshot), dnsServer: dnsServer) { app in
            try await connect(app, container: "disconnect-connect", aliases: ["a.example"])
            try await app.testing().test(
                .POST, "/v1.51/networks/\(Self.network)/disconnect",
                beforeRequest: { req in try req.content.encode(["Container": "disconnect-connect"], as: .json) }
            ) { res async in
                #expect(res.status == .ok)
            }
            #expect(dnsServer.listEntries()["a.example"] == nil, "disconnect must drop the connected alias")
            try await connect(app, container: "disconnect-connect", aliases: ["a.example", "b.example"])
        }

        let entries = dnsServer.listEntries()
        #expect(entries["a.example"] == "192.168.65.42")
        #expect(entries["b.example"] == "192.168.65.42")
    }

    @Test("Connect to a network the container isn't on registers nothing")
    func connectOtherNetworkIsNoOp() async throws {
        let snapshot = try makeContainerSnapshot(
            nativeId: "connect-other", ip: "192.168.65.43", network: Self.network, labels: [:], status: .running)
        let dnsServer = SocktainerDNSServer()

        try await withNetworkRoutes(client: StaticSnapshotClientMock(snapshot: snapshot), dnsServer: dnsServer) { app in
            try await connect(app, container: "connect-other", aliases: ["elsewhere.example"], network: "other_net")
        }

        #expect(dnsServer.listEntries()["elsewhere.example"] == nil)
    }

    @Test("Connect of a container made with --network none is refused")
    func connectWithoutNetwork() async throws {
        let snapshot = try makeContainerSnapshot(nativeId: "connect-none", networks: [], labels: [:], status: .running)
        try await withNetworkRoutes(client: StaticSnapshotClientMock(snapshot: snapshot), dnsServer: SocktainerDNSServer()) { app in
            for (network, status) in [(Self.network, HTTPStatus.badRequest), ("none", .ok)] {
                try await app.testing().test(
                    .POST, "/v1.51/networks/\(network)/connect",
                    beforeRequest: { req in try req.content.encode(["Container": "connect-none"], as: .json) }
                ) { res async in
                    #expect(res.status == status)
                }
            }
        }
    }

    @Test("Connect for a container that doesn't exist answers 404")
    func connectMissingContainer() async throws {
        try await withNetworkRoutes(client: MissingContainerClient(), dnsServer: SocktainerDNSServer()) { app in
            try await app.testing().test(
                .POST, "/v1.51/networks/\(Self.network)/connect",
                beforeRequest: { req in try req.content.encode(["Container": "nope"], as: .json) }
            ) { res async in
                #expect(res.status == .notFound)
            }
        }
    }

    @Test("Alias cleanup on stop or removal also drops connected aliases")
    func cleanupDropsConnectedAliases() async throws {
        let snapshot = try makeContainerSnapshot(
            nativeId: "connect-cleanup", ip: "192.168.65.44", network: Self.network, labels: [:], status: .running)
        let dnsServer = SocktainerDNSServer()
        defer { ConnectedNetworkAliases.shared.forget(nativeId: "connect-cleanup") }

        try await withNetworkRoutes(client: StaticSnapshotClientMock(snapshot: snapshot), dnsServer: dnsServer) { app in
            try await connect(app, container: "connect-cleanup", aliases: ["gone.example"])
        }
        ContainerAliasCleanup.unregisterAllAliases(
            nativeId: "connect-cleanup", labels: [:], cachedIP: "192.168.65.44", dnsServer: dnsServer)

        #expect(dnsServer.listEntries()["gone.example"] == nil)
    }

    @Test("Disconnect from one network keeps an alias another network still records")
    func aliasOnTwoNetworksSurvivesOneDisconnect() async throws {
        let snapshot = try makeContainerSnapshot(
            nativeId: "connect-two-networks",
            networks: [(network: Self.network, ip: "192.168.65.45"), (network: "other_net", ip: "192.168.66.45")],
            labels: [:], status: .running)
        let dnsServer = SocktainerDNSServer()
        defer { ConnectedNetworkAliases.shared.forget(nativeId: "connect-two-networks") }

        try await withNetworkRoutes(client: StaticSnapshotClientMock(snapshot: snapshot), dnsServer: dnsServer) { app in
            try await connect(app, container: "connect-two-networks", aliases: ["shared.example"])
            try await connect(app, container: "connect-two-networks", aliases: ["shared.example"], network: "other_net")
            try await app.testing().test(
                .POST, "/v1.51/networks/\(Self.network)/disconnect",
                beforeRequest: { req in try req.content.encode(["Container": "connect-two-networks"], as: .json) }
            ) { res async in
                #expect(res.status == .ok)
            }
        }

        #expect(dnsServer.listEntries()["shared.example"] == "192.168.65.45")
    }

    @Test("Reconnect and disconnect keep a replaced alias that is also the Compose service name")
    func configuredNameSurvivesReplaceAndDisconnect() async throws {
        let labels = ["com.docker.compose.service": "web", "com.docker.compose.project": "myapp"]
        let snapshot = try makeContainerSnapshot(
            nativeId: "connect-configured", ip: "192.168.65.46", network: Self.network, labels: labels, status: .running)
        let dnsServer = SocktainerDNSServer()
        dnsServer.register(hostname: "web", ips: ["192.168.65.46/24"])
        dnsServer.register(hostname: "web.myapp", ips: ["192.168.65.46/24"])
        defer { ConnectedNetworkAliases.shared.forget(nativeId: "connect-configured") }

        try await withNetworkRoutes(client: StaticSnapshotClientMock(snapshot: snapshot), dnsServer: dnsServer) { app in
            try await connect(app, container: "connect-configured", aliases: ["WEB", "extra.example"])
            try await connect(app, container: "connect-configured", aliases: ["extra.example"])
            #expect(dnsServer.listEntries()["web"] == "192.168.65.46", "replacing the connect aliases must keep the service name")
            try await connect(app, container: "connect-configured", aliases: ["web.myapp", "extra.example"])
            try await disconnect(app, container: "connect-configured")
        }

        let entries = dnsServer.listEntries()
        #expect(entries["web"] == "192.168.65.46")
        #expect(entries["web.myapp"] == "192.168.65.46")
        #expect(entries["extra.example"] == nil)
    }

    @Test("Disconnect after the live attachments are gone uses the owner recorded at connect")
    func disconnectWithoutLiveAttachmentUsesRecordedOwner() async throws {
        let running = try makeContainerSnapshot(
            nativeId: "connect-stopped", ip: "192.168.65.47", network: Self.network, labels: [:], status: .running)
        let stopped = try makeContainerSnapshot(nativeId: "connect-stopped", networks: [], labels: [:], status: .stopped)
        let dnsServer = SocktainerDNSServer()
        defer { ConnectedNetworkAliases.shared.forget(nativeId: "connect-stopped") }

        try await withNetworkRoutes(client: StaticSnapshotClientMock(snapshot: running), dnsServer: dnsServer) { app in
            try await connect(app, container: "connect-stopped", aliases: ["late.example"])
        }
        try await withNetworkRoutes(client: StaticSnapshotClientMock(snapshot: stopped), dnsServer: dnsServer) { app in
            try await disconnect(app, container: "connect-stopped")
        }

        #expect(dnsServer.listEntries()["late.example"] == nil)
    }

    @Test("Cleanup without a cached IP still drops connected aliases, by the owner recorded at connect")
    func cleanupWithoutCachedIPUsesRecordedOwner() async throws {
        let snapshot = try makeContainerSnapshot(
            nativeId: "connect-no-cache", ip: "192.168.65.48", network: Self.network, labels: [:], status: .running)
        let dnsServer = SocktainerDNSServer()
        dnsServer.register(hostname: "peer.example", ips: ["192.168.66.99/24"])
        defer { ConnectedNetworkAliases.shared.forget(nativeId: "connect-no-cache") }

        try await withNetworkRoutes(client: StaticSnapshotClientMock(snapshot: snapshot), dnsServer: dnsServer) { app in
            try await connect(app, container: "connect-no-cache", aliases: ["mine.example", "peer.example"])
        }
        ContainerAliasCleanup.unregisterAllAliases(
            nativeId: "connect-no-cache", labels: [:], cachedIP: nil, dnsServer: dnsServer)

        let entries = dnsServer.listEntries()
        #expect(entries["mine.example"] == nil)
        #expect(entries["peer.example"] == "192.168.66.99", "a peer's registration of the same name must stay")
    }

    @Test("Cleanup prefers the recorded owner to a cached IP a start hasn't refreshed yet")
    func cleanupPrefersRecordedOwnerToStaleCachedIP() async throws {
        let nativeId = "connect-stale-cache"
        defer { ConnectedNetworkAliases.shared.forget(nativeId: nativeId) }
        let dnsServer = SocktainerDNSServer()
        // A start recorded the new primary IP and registered the alias under it,
        // but hasn't refreshed the cached IP, which still holds the old one.
        ConnectedNetworkAliases.shared.set(nativeId: nativeId, network: Self.network, aliases: ["moved.example"])
        ConnectedNetworkAliases.shared.setOwner(nativeId: nativeId, ip: "192.168.65.51")
        dnsServer.register(hostname: "moved.example", ips: ["192.168.65.51/24"])

        ContainerAliasCleanup.unregisterAllAliases(
            nativeId: nativeId, labels: [:], cachedIP: "192.168.65.50", dnsServer: dnsServer)

        #expect(dnsServer.listEntries()["moved.example"] == nil)
    }

    @Test("Removing an instance, as delete and prune do, forgets connected aliases only after a successful delete")
    func removeInstanceForgetsOnlyAfterNativeDelete() async throws {
        let nativeId = "connect-remove-instance"
        let hexId = "0123456789abcdef"
        defer { ConnectedNetworkAliases.shared.forget(nativeId: nativeId) }
        let store = RestartPolicyOverrideStore()
        ConnectedNetworkAliases.shared.set(nativeId: nativeId, network: Self.network, aliases: ["pruned.example"])
        ConnectedNetworkAliases.shared.setOwner(nativeId: nativeId, ip: "192.168.65.52")

        await #expect(throws: DeleteFailed.self) {
            try await ClientContainerService.removeInstance(hexId: hexId, nativeId: nativeId, store: store) { throw DeleteFailed() }
        }
        #expect(ConnectedNetworkAliases.shared.all(nativeId: nativeId) == ["pruned.example"])

        try await ClientContainerService.removeInstance(hexId: hexId, nativeId: nativeId, store: store) {}
        #expect(ConnectedNetworkAliases.shared.all(nativeId: nativeId).isEmpty)
        #expect(ConnectedNetworkAliases.shared.owner(nativeId: nativeId) == nil)
    }

    @Test("A failed native delete keeps connected aliases; a successful one forgets them")
    func deleteForgetsOnlyAfterNativeDelete() async throws {
        let nativeId = "connect-delete"
        defer { ConnectedNetworkAliases.shared.forget(nativeId: nativeId) }
        ConnectedNetworkAliases.shared.set(nativeId: nativeId, network: Self.network, aliases: ["kept.example"])
        ConnectedNetworkAliases.shared.setOwner(nativeId: nativeId, ip: "192.168.65.49")

        await #expect(throws: DeleteFailed.self) {
            try await ClientContainerService.deleteNative(nativeId: nativeId) { throw DeleteFailed() }
        }
        #expect(ConnectedNetworkAliases.shared.all(nativeId: nativeId) == ["kept.example"])
        #expect(ConnectedNetworkAliases.shared.owner(nativeId: nativeId) == "192.168.65.49")

        try await ClientContainerService.deleteNative(nativeId: nativeId) {}
        #expect(ConnectedNetworkAliases.shared.all(nativeId: nativeId).isEmpty)
        #expect(ConnectedNetworkAliases.shared.owner(nativeId: nativeId) == nil)
    }

    private func disconnect(_ app: Application, container: String, network: String = NetworkConnectAliasesTests.network) async throws {
        try await app.testing().test(
            .POST, "/v1.51/networks/\(network)/disconnect",
            beforeRequest: { req in try req.content.encode(["Container": container], as: .json) }
        ) { res async in
            #expect(res.status == .ok)
        }
    }

    private func connect(_ app: Application, container: String, aliases: [String], network: String = NetworkConnectAliasesTests.network) async throws {
        let body = RESTNetworkConnect(
            Container: container,
            EndpointConfig: ContainerEndpointSettings(
                IPAMConfig: nil, Links: nil, Aliases: aliases, NetworkID: nil, EndpointID: nil, Gateway: nil,
                IPAddress: nil, IPPrefixLen: nil, IPv6Gateway: nil, GlobalIPv6Address: nil,
                GlobalIPv6PrefixLen: nil, MacAddress: nil, DriverOpts: nil)
        )
        try await app.testing().test(
            .POST, "/v1.51/networks/\(network)/connect",
            beforeRequest: { req in try req.content.encode(body, as: .json) }
        ) { res async in
            #expect(res.status == .ok)
        }
    }

    private func withNetworkRoutes(
        client: ClientContainerProtocol,
        dnsServer: SocktainerDNSServer,
        _ body: (Application) async throws -> Void
    ) async throws {
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            try app.register(collection: NetworkConnectRoute(client: client))
            try app.register(collection: NetworkDisconnectRoute(client: client))
            try await body(app)
        }
    }
}

private struct MissingContainerClient: ClientContainerProtocol {
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [] }
    func getContainer(id: String) async throws -> ContainerSnapshot? { nil }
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

private struct DeleteFailed: Error {}
