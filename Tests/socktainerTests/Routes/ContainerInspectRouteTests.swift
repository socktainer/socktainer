import ContainerAPIClient
import ContainerResource
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// Regression tests for issue #279: a stopped container that was correctly
/// attached to a named network reported `NetworkSettings.Networks: {}` on
/// inspect. Apple Container only tracks live attachments (`container.networks`
/// is `[]` once stopped) — this asserts the route falls back to the persisted
/// `configuration.networks` so Docker clients still see the attachment.
private struct MockContainerClient: ClientContainerProtocol {
    let containers: [ContainerSnapshot]

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { containers }
    func getContainer(id: String) async throws -> ContainerSnapshot? { containers.first { $0.id == id } }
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

private func makeSnapshot(
    id: String,
    status: RuntimeStatus,
    configuredNetworks: [AttachmentConfiguration],
    liveNetworks: [ContainerResource.Attachment],
    rlimits: [ProcessConfiguration.Rlimit] = []
) -> ContainerSnapshot {
    let processConfig = ProcessConfiguration(
        executable: "/bin/sh",
        arguments: [],
        environment: [],
        workingDirectory: "/",
        terminal: false,
        user: .id(uid: 0, gid: 0),
        rlimits: rlimits
    )
    let imageDesc = ImageDescription(
        reference: "alpine:latest",
        descriptor: Descriptor(mediaType: "application/vnd.oci.image.index.v1+json", digest: "sha256:abc", size: 0)
    )
    var config = ContainerConfiguration(id: id, image: imageDesc, process: processConfig)
    config.networks = configuredNetworks
    return ContainerSnapshot(
        configuration: config,
        status: status,
        networks: liveNetworks,
        startedDate: status == .running ? Date(timeIntervalSinceNow: -30) : nil
    )
}

@Suite("ContainerInspectRoute network settings")
struct ContainerInspectRouteNetworkSettingsTests {

    private func withRoute(
        container: ContainerSnapshot,
        test: @escaping (Application) async throws -> Void
    ) async throws {
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)

            let client = MockContainerClient(containers: [container])
            try app.register(collection: ContainerInspectRoute(client: client))
            try await test(app)
        }
    }

    @Test("A container created with --rm reports HostConfig.AutoRemove, one created without it false")
    func autoRemoveIsReported() async throws {
        let claim = try await PreStartInjectionStore.shared.claimCreateOptions(containerId: "c-rm", autoRemove: true)
        await PreStartInjectionStore.shared.confirm(claim)
        let removed = makeSnapshot(id: "c-rm", status: .running, configuredNetworks: [], liveNetworks: [])
        try await withRoute(container: removed) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c-rm/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.HostConfig.AutoRemove == true)
            }
        }
        try await PreStartInjectionStore.shared.clear(containerId: "c-rm")
        let kept = makeSnapshot(id: "c-kept", status: .running, configuredNetworks: [], liveNetworks: [])
        try await withRoute(container: kept) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c-kept/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.HostConfig.AutoRemove == false)
            }
        }
    }

    @Test("Configured rlimits round-trip as ordered HostConfig.Ulimits including -1 for unlimited")
    func ulimitsRoundTripInOrder() async throws {
        let json = #"{"Ulimits":[{"Name":"nofile","Soft":1024,"Hard":64000},{"Name":"memlock","Soft":-1,"Hard":-1},{"Name":"core","Soft":0,"Hard":-1}]}"#
        let rlimits = try ContainerCreateRoute.requestedRlimits(hostConfig: JSONDecoder().decode(HostConfig.self, from: Data(json.utf8)))
        let container = makeSnapshot(id: "c-ulimits", status: .stopped, configuredNetworks: [], liveNetworks: [], rlimits: rlimits)
        try await withRoute(container: container) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c-ulimits/json") { res async throws in
                #expect(res.status == .ok)
                let ulimits = try #require(res.content.decode(RESTContainerInspect.self).HostConfig.Ulimits)
                #expect(ulimits.map(\.Name) == ["nofile", "memlock", "core"])
                #expect(ulimits.map(\.Soft) == [1024, -1, 0])
                #expect(ulimits.map(\.Hard) == [64000, -1, -1])
            }
        }
        let unset = makeSnapshot(id: "c-no-ulimits", status: .stopped, configuredNetworks: [], liveNetworks: [])
        try await withRoute(container: unset) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c-no-ulimits/json") { res async throws in
                #expect(res.status == .ok)
                #expect(try res.content.decode(RESTContainerInspect.self).HostConfig.Ulimits == nil)
                let body = try #require(JSONSerialization.jsonObject(with: Data(buffer: res.body)) as? [String: Any])
                #expect((body["HostConfig"] as? [String: Any])?["Ulimits"] == nil)
            }
        }
    }

    @Test("A finite rlimit above Int.max clamps instead of trapping or reporting unlimited")
    func overflowRlimitClamps() async throws {
        let overflow = UInt64(Int.max) + 1
        let container = makeSnapshot(
            id: "c-ulimits-clamp", status: .stopped, configuredNetworks: [], liveNetworks: [],
            rlimits: [.init(limit: "RLIMIT_DATA", soft: overflow, hard: overflow)])
        try await withRoute(container: container) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c-ulimits-clamp/json") { res async throws in
                #expect(res.status == .ok)
                let ulimits = try #require(res.content.decode(RESTContainerInspect.self).HostConfig.Ulimits)
                #expect(ulimits.map(\.Name) == ["data"])
                #expect(ulimits.map(\.Soft) == [Int.max])
                #expect(ulimits.map(\.Hard) == [Int.max])
            }
        }
    }

    @Test("A stopped container still reports its configured network attachment")
    func stoppedContainerReportsConfiguredNetwork() async throws {
        let container = makeSnapshot(
            id: "c1",
            status: .stopped,
            configuredNetworks: [AttachmentConfiguration(network: "mynet", options: AttachmentOptions(hostname: "c1"))],
            liveNetworks: []
        )
        try await withRoute(container: container) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c1/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.NetworkSettings.Networks?.keys.contains("mynet") == true)
                #expect(inspect.Config.NetworkDisabled == false)
            }
        }
    }

    @Test("A running container reports the aliases from its configured attachment")
    func runningContainerReportsConfiguredAliases() async throws {
        // The live attachment carries no aliases; only the persisted configuration does.
        let attachment = try ContainerResource.Attachment(
            network: "mynet",
            hostname: "c1",
            ipv4Address: CIDRv4("192.168.64.5/24"),
            ipv4Gateway: IPv4Address("192.168.64.1"),
            ipv6Address: nil,
            macAddress: nil
        )
        let container = makeSnapshot(
            id: "c1",
            status: .running,
            configuredNetworks: [
                AttachmentConfiguration(network: "mynet", options: AttachmentOptions(hostname: "c1", aliases: ["api.test", "db.test"]))
            ],
            liveNetworks: [attachment]
        )
        try await withRoute(container: container) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c1/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                let endpoint = inspect.NetworkSettings.Networks?["mynet"]
                #expect(endpoint?.IPAddress == "192.168.64.5")
                #expect(endpoint?.Aliases == ["api.test", "db.test"])
            }
        }
    }

    @Test("A zone-qualified alias is reported as the client sent it")
    func zoneQualifiedAliasIsShortened() async throws {
        let attachment = try ContainerResource.Attachment(
            network: "mynet",
            hostname: "c1",
            ipv4Address: CIDRv4("192.168.64.5/24"),
            ipv4Gateway: IPv4Address("192.168.64.1"),
            ipv6Address: nil,
            macAddress: nil
        )
        let container = makeSnapshot(
            id: "c1",
            status: .running,
            configuredNetworks: [
                AttachmentConfiguration(
                    network: "mynet",
                    options: AttachmentOptions(hostname: "c1", aliases: ["api.mynet.test"])
                )
            ],
            liveNetworks: [attachment]
        )
        try await withRoute(container: container) { app in
            app.storage[DNSDomainKey.self] = "test"
            try await app.testing().test(.GET, "/v1.51/containers/c1/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.NetworkSettings.Networks?["mynet"]?.Aliases == ["api"])
            }
        }
    }

    @Test("A stopped container reports the aliases from its configured attachment")
    func stoppedContainerReportsConfiguredAliases() async throws {
        let container = makeSnapshot(
            id: "c1",
            status: .stopped,
            configuredNetworks: [
                AttachmentConfiguration(network: "mynet", options: AttachmentOptions(hostname: "c1", aliases: ["api.test"]))
            ],
            liveNetworks: []
        )
        try await withRoute(container: container) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c1/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.NetworkSettings.Networks?["mynet"]?.Aliases == ["api.test"])
            }
        }
    }

    @Test("A network without aliases reports no Aliases key at all")
    func networkWithoutAliasesReportsNoAliases() async throws {
        let attachment = try ContainerResource.Attachment(
            network: "mynet",
            hostname: "c1",
            ipv4Address: CIDRv4("192.168.64.5/24"),
            ipv4Gateway: IPv4Address("192.168.64.1"),
            ipv6Address: nil,
            macAddress: nil
        )
        let container = makeSnapshot(
            id: "c1",
            status: .running,
            configuredNetworks: [AttachmentConfiguration(network: "mynet", options: AttachmentOptions(hostname: "c1"))],
            liveNetworks: [attachment]
        )
        try await withRoute(container: container) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c1/json") { res async throws in
                let body = try #require(JSONSerialization.jsonObject(with: Data(buffer: res.body)) as? [String: Any])
                let networkSettings = try #require(body["NetworkSettings"] as? [String: Any])
                let networks = try #require(networkSettings["Networks"] as? [String: Any])
                let endpoint = try #require(networks["mynet"] as? [String: Any])
                // Aliases must be absent, never an empty list.
                #expect(endpoint["Aliases"] == nil)
            }
        }
    }

    @Test("A running container reports its live network attachment with IP info")
    func runningContainerReportsLiveNetwork() async throws {
        let attachment = try ContainerResource.Attachment(
            network: "mynet",
            hostname: "c1",
            ipv4Address: CIDRv4("192.168.64.5/24"),
            ipv4Gateway: IPv4Address("192.168.64.1"),
            ipv6Address: nil,
            macAddress: nil
        )
        let container = makeSnapshot(
            id: "c1",
            status: .running,
            configuredNetworks: [AttachmentConfiguration(network: "mynet", options: AttachmentOptions(hostname: "c1"))],
            liveNetworks: [attachment]
        )
        try await withRoute(container: container) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c1/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.NetworkSettings.Networks?["mynet"]?.IPAddress == "192.168.64.5")
                #expect(inspect.NetworkSettings.Networks?["mynet"]?.IPPrefixLen == 24)
            }
        }
    }

    @Test("An IPv4-only attachment reports no IPv6 fields")
    func ipv4OnlyAttachmentReportsNoIPv6() async throws {
        let attachment = try ContainerResource.Attachment(
            network: "mynet",
            hostname: "c1",
            ipv4Address: CIDRv4("192.168.64.5/24"),
            ipv4Gateway: IPv4Address("192.168.64.1"),
            ipv6Address: nil,
            macAddress: nil
        )
        let container = makeSnapshot(
            id: "c1",
            status: .running,
            configuredNetworks: [AttachmentConfiguration(network: "mynet", options: AttachmentOptions(hostname: "c1"))],
            liveNetworks: [attachment]
        )
        try await withRoute(container: container) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c1/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                let endpoint = inspect.NetworkSettings.Networks?["mynet"]
                #expect(endpoint?.GlobalIPv6Address == nil)
                #expect(endpoint?.GlobalIPv6PrefixLen == nil)
                #expect(endpoint?.IPv6Gateway == nil)
            }
        }
    }

    @Test("A running container with an IPv6 attachment reports GlobalIPv6Address and prefix length")
    func runningContainerReportsIPv6Attachment() async throws {
        let attachment = try ContainerResource.Attachment(
            network: "mynet",
            hostname: "c1",
            ipv4Address: CIDRv4("192.168.64.5/24"),
            ipv4Gateway: IPv4Address("192.168.64.1"),
            ipv6Address: CIDRv6("fd18:2f24:9eff:1:1c1e:56ff:fe7c:1a2b/64"),
            macAddress: nil
        )
        let container = makeSnapshot(
            id: "c1",
            status: .running,
            configuredNetworks: [AttachmentConfiguration(network: "mynet", options: AttachmentOptions(hostname: "c1"))],
            liveNetworks: [attachment]
        )
        try await withRoute(container: container) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c1/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                let endpoint = inspect.NetworkSettings.Networks?["mynet"]
                #expect(endpoint?.IPAddress == "192.168.64.5")
                #expect(endpoint?.GlobalIPv6Address == "fd18:2f24:9eff:1:1c1e:56ff:fe7c:1a2b")
                #expect(endpoint?.GlobalIPv6PrefixLen == 64)
                #expect(endpoint?.IPv6Gateway == nil)
            }
        }
    }

    @Test("Duplicate configured network names do not crash inspect")
    func duplicateConfiguredNetworkNamesDoNotCrash() async throws {
        let container = makeSnapshot(
            id: "c1",
            status: .stopped,
            configuredNetworks: [
                AttachmentConfiguration(network: "dup", options: AttachmentOptions(hostname: "c1")),
                AttachmentConfiguration(network: "dup", options: AttachmentOptions(hostname: "c1")),
            ],
            liveNetworks: []
        )
        try await withRoute(container: container) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c1/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.NetworkSettings.Networks?.keys.contains("dup") == true)
            }
        }
    }

    @Test("Duplicate live network names do not crash inspect")
    func duplicateLiveNetworkNamesDoNotCrash() async throws {
        let attachment = try ContainerResource.Attachment(
            network: "dup",
            hostname: "c1",
            ipv4Address: CIDRv4("192.168.64.5/24"),
            ipv4Gateway: IPv4Address("192.168.64.1"),
            ipv6Address: nil,
            macAddress: nil
        )
        let container = makeSnapshot(
            id: "c1",
            status: .running,
            configuredNetworks: [AttachmentConfiguration(network: "dup", options: AttachmentOptions(hostname: "c1"))],
            liveNetworks: [attachment, attachment]
        )
        try await withRoute(container: container) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c1/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.NetworkSettings.Networks?.keys.contains("dup") == true)
            }
        }
    }

    @Test("No configured networks at all is reported as network-disabled")
    func noNetworksIsDisabled() async throws {
        let container = makeSnapshot(id: "c1", status: .stopped, configuredNetworks: [], liveNetworks: [])
        try await withRoute(container: container) { app in
            try await app.testing().test(.GET, "/v1.51/containers/c1/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.NetworkSettings.Networks?.isEmpty ?? true)
                #expect(inspect.Config.NetworkDisabled == true)
            }
        }
    }
}

/// Regression tests ensuring `docker inspect` reflects the restart-policy state that
/// `RestartPolicyManager` / `ContainerRestartState` track internally — previously
/// `HostConfig.RestartPolicy` was always nil and `RestartCount` was hardcoded to 0.
@Suite("ContainerInspectRoute — restart-policy fidelity")
struct ContainerInspectRouteRestartPolicyTests {

    // MARK: - Helpers

    /// `startedDate` defaults to a past date so the `.stopped` snapshot reads as
    /// a container that ran and exited. Pass `nil` for one that was never started.
    private func makeSnapshot(
        nativeId: String,
        restartPolicyLabel: String? = nil,
        status: RuntimeStatus = .stopped,
        startedDate: Date? = Date(timeIntervalSinceNow: -30)
    ) -> ContainerSnapshot {
        let proc = ProcessConfiguration(
            executable: "/bin/sh",
            arguments: [],
            environment: [],
            workingDirectory: "/",
            terminal: false,
            user: .id(uid: 0, gid: 0)
        )
        let img = ImageDescription(
            reference: "alpine:latest",
            descriptor: Descriptor(
                mediaType: "application/vnd.oci.image.index.v1+json",
                digest: "sha256:abc",
                size: 0
            )
        )
        var containerConfig = ContainerConfiguration(id: nativeId, image: img, process: proc)
        if let restartPolicyLabel {
            containerConfig.labels = [RestartPolicyManager.label: restartPolicyLabel]
        }
        return ContainerSnapshot(configuration: containerConfig, status: status, networks: [], startedDate: startedDate)
    }

    private func encodedPolicy(name: String, maximumRetryCount: Int? = nil) -> String {
        let policy = RestartPolicy(Name: name, MaximumRetryCount: maximumRetryCount)
        return String(data: try! JSONEncoder().encode(policy), encoding: .utf8)!
    }

    // MARK: - Tests

    @Test("HostConfig.RestartPolicy round-trips the persisted label")
    func restartPolicyRoundTrips() async throws {
        let nativeId = "inspect-restart-policy-ctr"
        let snapshot = makeSnapshot(nativeId: nativeId, restartPolicyLabel: encodedPolicy(name: "on-failure", maximumRetryCount: 5))
        let mock = InspectMock(snapshot: snapshot)

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ContainerInspectRoute(client: mock))

            try await app.testing().test(.GET, "/v1.51/containers/\(nativeId)/json") { res async throws in
                #expect(res.status == .ok)
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.HostConfig.RestartPolicy?.Name == "on-failure")
                #expect(inspect.HostConfig.RestartPolicy?.MaximumRetryCount == 5)
            }
        }
    }

    @Test("HostConfig.RestartPolicy defaults to 'no' when no policy was requested")
    func restartPolicyDefaultsToNo() async throws {
        let nativeId = "inspect-no-restart-policy-ctr"
        let snapshot = makeSnapshot(nativeId: nativeId)
        let mock = InspectMock(snapshot: snapshot)

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ContainerInspectRoute(client: mock))

            try await app.testing().test(.GET, "/v1.51/containers/\(nativeId)/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.HostConfig.RestartPolicy?.Name == "no")
            }
        }
    }

    @Test("RestartCount reflects ContainerRestartState's tracked attempt count")
    func restartCountReflectsAttempts() async throws {
        let nativeId = "inspect-restart-count-ctr"
        let snapshot = makeSnapshot(nativeId: nativeId, restartPolicyLabel: encodedPolicy(name: "always"))
        let mock = InspectMock(snapshot: snapshot)

        _ = await ContainerRestartState.shared.nextAttempt(id: nativeId)
        _ = await ContainerRestartState.shared.nextAttempt(id: nativeId)

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ContainerInspectRoute(client: mock))

            try await app.testing().test(.GET, "/v1.51/containers/\(nativeId)/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.RestartCount == 2)
            }
        }

        await ContainerRestartState.shared.reset(id: nativeId)
    }

    @Test("State.Restarting and Status reflect a pending automatic restart")
    func pendingRestartReflectedInState() async throws {
        let nativeId = "inspect-pending-restart-ctr"
        let snapshot = makeSnapshot(nativeId: nativeId, restartPolicyLabel: encodedPolicy(name: "always"))
        let mock = InspectMock(snapshot: snapshot)

        let generation = await ContainerRestartState.shared.currentGeneration(id: nativeId)
        await ContainerRestartState.shared.markPendingRestart(id: nativeId, unlessStartedSince: generation)

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ContainerInspectRoute(client: mock))

            try await app.testing().test(.GET, "/v1.51/containers/\(nativeId)/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.State.Restarting == true)
                #expect(inspect.State.Status == "restarting")
                #expect(inspect.State.Dead == false, "a container pending an automatic restart must not also report Dead")
            }
        }

        await ContainerRestartState.shared.reset(id: nativeId)
    }

    @Test("State.Restarting is false and Status is unaffected when no restart is pending")
    func noPendingRestartLeavesStateUnaffected() async throws {
        let nativeId = "inspect-no-pending-restart-ctr"
        let snapshot = makeSnapshot(nativeId: nativeId)
        let mock = InspectMock(snapshot: snapshot)

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ContainerInspectRoute(client: mock))

            try await app.testing().test(.GET, "/v1.51/containers/\(nativeId)/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.State.Restarting == false)
                #expect(inspect.State.Status == "exited")
            }
        }
    }

    @Test("A container that was never started reports created, not exited")
    func neverStartedReportsCreated() async throws {
        let nativeId = "inspect-never-started-ctr"
        let snapshot = makeSnapshot(nativeId: nativeId, startedDate: nil)
        let mock = InspectMock(snapshot: snapshot)

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ContainerInspectRoute(client: mock))

            try await app.testing().test(.GET, "/v1.51/containers/\(nativeId)/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.State.Status == "created")
                #expect(inspect.State.Running == false)
                #expect(inspect.State.Dead == false, "a container that never ran is not dead")
            }
        }
    }

    @Test("A container that ran and stopped still reports exited and Dead")
    func stoppedAfterRunningReportsExited() async throws {
        let nativeId = "inspect-ran-then-stopped-ctr"
        let snapshot = makeSnapshot(nativeId: nativeId)
        let mock = InspectMock(snapshot: snapshot)

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ContainerInspectRoute(client: mock))

            try await app.testing().test(.GET, "/v1.51/containers/\(nativeId)/json") { res async throws in
                let inspect = try res.content.decode(RESTContainerInspect.self)
                #expect(inspect.State.Status == "exited")
                #expect(inspect.State.Dead == true)
            }
        }
    }

    // MARK: - StartedAt / FinishedAt (#529)

    /// Docker reports an unset timestamp as Go's zero time; Go clients (e.g. the .NET Aspire
    /// orchestrator DCP) decode these fields into `time.Time` and fail on an empty string.
    private func inspectState(_ snapshot: ContainerSnapshot) async throws -> socktainer.ContainerState {
        let mock = InspectMock(snapshot: snapshot)
        var state: socktainer.ContainerState?
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ContainerInspectRoute(client: mock))

            try await app.testing().test(.GET, "/v1.51/containers/\(snapshot.id)/json") { res async throws in
                #expect(res.status == .ok)
                state = try res.content.decode(RESTContainerInspect.self).State
            }
        }
        return try #require(state)
    }

    @Test("A never-started container reports Docker's zero time for StartedAt and FinishedAt")
    func neverStartedReportsZeroTimes() async throws {
        let state = try await inspectState(makeSnapshot(nativeId: "inspect-zero-time-created", startedDate: nil))
        #expect(state.StartedAt == "0001-01-01T00:00:00Z")
        #expect(state.FinishedAt == "0001-01-01T00:00:00Z")
    }

    @Test("A running container reports its start time and Docker's zero time for FinishedAt")
    func runningReportsZeroFinishedAt() async throws {
        let startedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let state = try await inspectState(
            makeSnapshot(nativeId: "inspect-zero-time-running", status: .running, startedDate: startedDate))
        #expect(state.StartedAt == AppleContainerTimestampResolver.iso8601Timestamp(startedDate))
        #expect(state.FinishedAt == "0001-01-01T00:00:00Z")
    }

    @Test("A stopped container reports its start time and Docker's zero time for the unknown FinishedAt")
    func stoppedReportsZeroFinishedAt() async throws {
        let startedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let state = try await inspectState(makeSnapshot(nativeId: "inspect-zero-time-stopped", startedDate: startedDate))
        #expect(state.StartedAt == AppleContainerTimestampResolver.iso8601Timestamp(startedDate))
        #expect(state.FinishedAt == "0001-01-01T00:00:00Z")
    }
}

/// Regression test: the 404 for a missing container must use Docker's exact phrasing
/// ("No such container: <id>"), not a generic message. This is load-bearing, not
/// cosmetic — the Supabase CLI's `legacyIsContainerNotFoundMessage` (and docker-py's
/// equivalent handling for images elsewhere in this codebase) pattern-matches on this
/// exact text to distinguish "doesn't exist yet, proceed to create it" from a real
/// failure. A generic "Container not found" doesn't match, so `supabase start` failed
/// at its very first preflight check against socktainer, before pulling a single image.
@Suite("ContainerInspectRoute — missing container message")
struct ContainerInspectRouteMissingContainerTests {

    @Test("A missing container 404s with Docker's exact phrasing")
    func missingContainerUsesDockerPhrasing() async throws {
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ContainerInspectRoute(client: EmptyContainerClient()))

            try await app.testing().test(.GET, "/v1.51/containers/does-not-exist/json") { res async throws in
                #expect(res.status == .notFound)
                let body = try JSONSerialization.jsonObject(with: Data(buffer: res.body)) as? [String: Any]
                #expect(body?["reason"] as? String == "No such container: does-not-exist")
            }
        }
    }
}

private struct EmptyContainerClient: ClientContainerProtocol {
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

// MARK: - Mock

/// Mock that returns `snapshot` for any `getContainer` call.
private struct InspectMock: ClientContainerProtocol {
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

@Suite("ContainerInspectRoute — HostConfig.PortBindings")
struct ContainerInspectRoutePortBindingsTests {

    private func makeSnapshot(nativeId: String, ports: [PublishPort], labels: [String: String] = [:]) -> ContainerSnapshot {
        let proc = ProcessConfiguration(
            executable: "/bin/sh",
            arguments: [],
            environment: [],
            workingDirectory: "/",
            terminal: false,
            user: .id(uid: 0, gid: 0)
        )
        let img = ImageDescription(
            reference: "alpine:latest",
            descriptor: Descriptor(
                mediaType: "application/vnd.oci.image.index.v1+json",
                digest: "sha256:abc",
                size: 0
            )
        )
        var containerConfig = ContainerConfiguration(id: nativeId, image: img, process: proc)
        containerConfig.publishedPorts = ports
        containerConfig.labels = labels
        return ContainerSnapshot(configuration: containerConfig, status: .stopped, networks: [])
    }

    private func inspect(_ snapshot: ContainerSnapshot) async throws -> RESTContainerInspect {
        var result: RESTContainerInspect?
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ContainerInspectRoute(client: InspectMock(snapshot: snapshot)))

            try await app.testing().test(.GET, "/v1.51/containers/\(snapshot.id)/json") { res async throws in
                result = try res.content.decode(RESTContainerInspect.self)
            }
        }
        return try #require(result)
    }

    private func publishPort(_ host: String, _ hostPort: UInt16, _ containerPort: UInt16) throws -> PublishPort {
        try PublishPort(hostAddress: try IPAddress(host), hostPort: hostPort, containerPort: containerPort, proto: .tcp, count: 1)
    }

    // The label name is spelled out because it is stored on existing containers.
    @Test("HostConfig.PortBindings reports the request, NetworkSettings.Ports what was bound")
    func portBindingsReportTheRequest() async throws {
        let snapshot = makeSnapshot(
            nativeId: "inspect-port-request-ctr",
            ports: [try publishPort("0.0.0.0", 61669, 82), try publishPort("127.0.0.1", 18081, 81)],
            labels: ["socktainer.port-bindings": #"{"81/tcp":[{"HostIp":"127.0.0.1","HostPort":"18081"}],"82/tcp":[{"HostIp":"","HostPort":""}]}"#]
        )
        let inspect = try await inspect(snapshot)
        let requested = try #require(inspect.HostConfig.PortBindings?["82/tcp"]?.first)
        #expect(requested.HostIp == "")
        #expect(requested.HostPort == "")
        #expect(inspect.HostConfig.PortBindings?["81/tcp"]?.first?.HostPort == "18081")
        #expect(inspect.NetworkSettings.Ports?["82/tcp"]?.first?.HostPort == "61669")
    }

    @Test("An empty request reports {}, even when -P published ports")
    func emptyRequestReportsEmpty() async throws {
        let snapshot = makeSnapshot(
            nativeId: "inspect-port-publish-all-ctr",
            ports: [try publishPort("0.0.0.0", 62163, 80)],
            labels: ["socktainer.port-bindings": "{}"]
        )
        let inspect = try await inspect(snapshot)
        #expect(inspect.HostConfig.PortBindings?.isEmpty == true)
        #expect(inspect.NetworkSettings.Ports?["80/tcp"]?.first?.HostPort == "62163")
    }

    @Test("A container created without the label reports its published ports")
    func portBindingsFallBackToPublishedPorts() async throws {
        let snapshot = makeSnapshot(nativeId: "inspect-port-fallback-ctr", ports: [try publishPort("127.0.0.1", 33000, 80)])
        let inspect = try await inspect(snapshot)
        let binding = try #require(inspect.HostConfig.PortBindings?["80/tcp"]?.first)
        #expect(binding.HostIp == "127.0.0.1")
        #expect(binding.HostPort == "33000")
    }

    @Test("HostConfig.PortBindings is nil when nothing is published")
    func portBindingsNilWhenNothingPublished() async throws {
        let inspect = try await inspect(makeSnapshot(nativeId: "inspect-no-ports-ctr", ports: []))
        #expect(inspect.HostConfig.PortBindings == nil)
    }

    @Test("One container port published on two host ports reports both bindings instead of crashing")
    func oneContainerPortOnTwoHostPorts() async throws {
        let snapshot = makeSnapshot(
            nativeId: "inspect-port-two-host-ports-ctr",
            ports: [try publishPort("0.0.0.0", 27017, 27017), try publishPort("0.0.0.0", 27018, 27017)]
        )
        let inspect = try await inspect(snapshot)
        #expect(inspect.Config.ExposedPorts?.keys.sorted() == ["27017/tcp"])
        #expect(inspect.NetworkSettings.Ports?["27017/tcp"]?.compactMap(\.HostPort).sorted() == ["27017", "27018"])
    }
}

@Suite("ContainerInspectRoute — State.ExitCode")
struct ContainerInspectRouteExitCodeTests {

    private func inspectExitCode(id: String, status: RuntimeStatus) async throws -> Int {
        let container = makeSnapshot(id: id, status: status, configuredNetworks: [], liveNetworks: [])
        var exitCode: Int?
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ContainerInspectRoute(client: MockContainerClient(containers: [container])))

            try await app.testing().test(.GET, "/v1.51/containers/\(id)/json") { res async throws in
                exitCode = try res.content.decode(RESTContainerInspect.self).State.ExitCode
            }
        }
        return try #require(exitCode)
    }

    @Test("A stopped container reports the exit code its init process recorded")
    func stoppedContainerReportsRecordedExitCode() async throws {
        let id = "inspect-exit-code-stopped"
        await ContainerExitCodeStore.shared.set(id: id, code: 5)
        let exitCode = try await inspectExitCode(id: id, status: .stopped)
        await ContainerExitCodeStore.shared.remove(id: id)

        #expect(exitCode == 5)
    }

    @Test("A stopped container with no recorded exit reports 0")
    func stoppedContainerWithoutRecordReportsZero() async throws {
        #expect(try await inspectExitCode(id: "inspect-exit-code-never-ran", status: .stopped) == 0)
    }

    @Test("A running container reports 0, even with an earlier run's code still recorded")
    func runningContainerReportsZero() async throws {
        let id = "inspect-exit-code-running"
        await ContainerExitCodeStore.shared.set(id: id, code: 5)
        let exitCode = try await inspectExitCode(id: id, status: .running)
        await ContainerExitCodeStore.shared.remove(id: id)

        #expect(exitCode == 0)
    }
}
