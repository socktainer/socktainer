import ContainerAPIClient
import ContainerResource
import ContainerizationOCI
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// Regression tests: when the authoritative exit wait fails, `ContainerExitCodeStore`
/// records `waitFailureSentinel` (-1) so callers can tell a failed wait from a real
/// exit 0. The restart observer read that sentinel as an ordinary exit code, and a
/// non-zero code means "the process failed" to `on-failure` — so a container whose
/// exit status was never observed got restarted on a crash that may not have
/// happened. An unknown exit status must not authorize a restart.
@Suite("ContainerStartRoute — unknown exit status does not restart on-failure")
struct ContainerUnknownExitCodeRestartTests {

    @Test("An on-failure container is not restarted when its exit code is unknown")
    func unknownExitCodeDoesNotRestart() async throws {
        let nativeId = "restart-unknown-exit-ctr"
        let ip = "192.168.65.90"
        let network = "myapp_default"

        let mock = UnknownExitMock(
            snapshot: try unknownExitSnapshot(nativeId: nativeId, ip: ip, network: network, restartPolicyName: "on-failure"))

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: mock))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }
        }

        // Resolve the armed observer's wait with the sentinel, exactly as a failed
        // authoritative wait does.
        await ContainerExitCodeStore.shared.set(id: nativeId, code: ContainerExitCodeStore.waitFailureSentinel)

        // Give the observer the same window the restart tests use to observe a restart.
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(
            await mock.startCallCount() == 1,
            "on-failure must not restart a container whose exit status was never observed")

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("An unknown exit status still reports die with the wait-failure sentinel")
    func unknownExitCodeStillEmitsDie() async throws {
        // Not knowing *how* a container exited is not a reason to say nothing happened: the
        // container is gone either way, and `docker events`, `docker wait`, and Compose's
        // --abort-on-container-exit all stop waiting on this event. moby always includes
        // `exitCode` on die; omitting it makes Compose read a missing code as exit 0 and lets
        // --abort-on-container-exit CI jobs pass when they should fail. Publish the -1 sentinel
        // instead, which still counts as a failure without claiming a real observed code.
        let nativeId = "restart-unknown-exit-die-ctr"
        let ip = "192.168.65.95"
        let network = "myapp_default"

        let mock = UnknownExitMock(
            snapshot: try unknownExitSnapshot(
                nativeId: nativeId, ip: ip, network: network, restartPolicyName: "no"))
        let broadcaster = EventBroadcaster()
        let collector = DieEventCollector()
        let stream = await broadcaster.stream()
        let captureTask = Task {
            for await event in stream where event.Action == "die" {
                await collector.add(event)
            }
        }

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = broadcaster
            try app.register(collection: ContainerStartRoute(client: mock))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }
        }

        await ContainerExitCodeStore.shared.set(id: nativeId, code: ContainerExitCodeStore.waitFailureSentinel)

        let reported = try await pollUntil(timeoutSeconds: 3) { await collector.events.count >= 1 }
        #expect(reported, "a container that exited must report die even when its status was never observed")

        let event = await collector.events.first
        #expect(
            event?.Actor.Attributes["exitCode"] == String(ContainerExitCodeStore.waitFailureSentinel),
            "an unobserved exit status must publish the sentinel, not be read as success")
        #expect(event?.Actor.Attributes["execDuration"] != nil, "die still carries the run duration")
        #expect(await mock.startCallCount() == 1, "the no-policy container must not be restarted")

        captureTask.cancel()
        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("An on-failure container still restarts on a real non-zero exit")
    func knownNonZeroExitCodeStillRestarts() async throws {
        // An unknown exit bails out of the observer; a real code must not.
        let nativeId = "restart-known-exit-ctr"
        let ip = "192.168.65.91"
        let network = "myapp_default"

        let mock = UnknownExitMock(
            snapshot: try unknownExitSnapshot(nativeId: nativeId, ip: ip, network: network, restartPolicyName: "on-failure"))

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: mock))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }
        }

        await ContainerExitCodeStore.shared.set(id: nativeId, code: 17)
        let restarted = try await pollUntil(timeoutSeconds: 5) { await mock.startCallCount() >= 2 }
        #expect(restarted, "a real non-zero exit must still trigger the on-failure restart")

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("An instance with its own state directory does not restart a container it started")
    func privateInstanceDoesNotRestart() async throws {
        let nativeId = "restart-private-instance-ctr"
        let mock = UnknownExitMock(
            snapshot: try unknownExitSnapshot(
                nativeId: nativeId, ip: "192.168.65.97", network: "myapp_default", restartPolicyName: "always"))

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            app.storage[StateDirectoryKey.self] = URL(fileURLWithPath: "/tmp/skt-private-state")
            try app.register(collection: ContainerStartRoute(client: mock))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }
        }

        await ContainerExitCodeStore.shared.set(id: nativeId, code: 17)
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(await mock.startCallCount() == 1)

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("A stopped container still runs DNS and --rm cleanup when its exit code is unknown")
    func unknownExitCodeCleansUpConfirmedStoppedContainer() async throws {
        let nativeId = "restart-unknown-exit-stopped-cleanup-ctr"
        let ip = "192.168.65.92"
        let network = "myapp_default"

        let snapshot = try unknownExitSnapshot(
            nativeId: nativeId, ip: ip, network: network, restartPolicyName: "on-failure", status: .stopped)
        let hexId = DockerContainerID.hexId(for: snapshot)
        let mock = UnknownExitMock(snapshot: snapshot)
        let dnsServer = SocktainerDNSServer()

        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: nativeId)

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: mock))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }
        }

        #expect(dnsServer.listEntries()[nativeId] == ip)

        await ContainerExitCodeStore.shared.set(id: nativeId, code: ContainerExitCodeStore.waitFailureSentinel)

        let cleaned = try await pollUntil(timeoutSeconds: 2) {
            dnsServer.listEntries()[nativeId] == nil
        }
        #expect(cleaned, "a confirmed-stopped container must still unregister its DNS alias when wait fails")
        #expect(await ContainerInfoCache.shared.get(id: hexId) == nil, "--rm cache entry must be cleaned up when confirmed stopped")
        #expect(await mock.startCallCount() == 1, "cleanup must not trigger a restart")

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("A container that is still running when the exit wait fails is cleaned up once it stops")
    func unknownExitCodeKeepsObservingUntilTheRunStops() async throws {
        // The sentinel can be recorded before the init process has actually exited. The
        // observer must not bail on that: it owns this run (the attach monitor deferred to
        // `reserveForStart`), so returning would leak the run's DNS alias and cache entry.
        let nativeId = "restart-unknown-exit-running-ctr"
        let ip = "192.168.65.93"
        let network = "myapp_default"

        let stoppedSnapshot = try unknownExitSnapshot(
            nativeId: nativeId, ip: ip, network: network, restartPolicyName: "on-failure", status: .stopped)
        let runningSnapshot = try unknownExitSnapshot(
            nativeId: nativeId, ip: ip, network: network, restartPolicyName: "on-failure", status: .running)
        let mock = UnknownExitMock(snapshot: stoppedSnapshot, postStartSnapshot: runningSnapshot)
        let dnsServer = SocktainerDNSServer()

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: mock))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }
        }

        #expect(dnsServer.listEntries()[nativeId] == ip)

        await ContainerExitCodeStore.shared.set(id: nativeId, code: ContainerExitCodeStore.waitFailureSentinel)
        // While the container is still running the alias must survive: the run has not ended,
        // so tearing its network identity down would break a live container.
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(
            dnsServer.listEntries()[nativeId] == ip,
            "DNS aliases must not be removed while the container they belong to is still running")

        // Once the run actually stops the same observer must complete the cleanup.
        await mock.setSnapshot(stoppedSnapshot)
        let cleaned = try await pollUntil(timeoutSeconds: 2) {
            dnsServer.listEntries()[nativeId] == nil
        }
        #expect(cleaned, "the observer must run exit cleanup once the interrupted run is confirmed stopped")
        #expect(await mock.startCallCount() == 1, "an unknown exit status must not trigger a restart")

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("A failed first probe on the unknown-exit path is not read as a stop")
    func failedInitialProbeKeepsTheLiveRun() async throws {
        // The first status probe used to swallow its error with `try?`, which made a thrown
        // error indistinguishable from "the container is gone". On the unknown-exit path that
        // set `confirmedStopped`, skipped the polling loop, and ran exit cleanup against a
        // container that was still running — unregistering its DNS aliases and dropping its
        // cache entry.
        let nativeId = "restart-unknown-exit-probe-error-ctr"
        let ip = "192.168.65.95"
        let network = "myapp_default"

        let stoppedSnapshot = try unknownExitSnapshot(
            nativeId: nativeId, ip: ip, network: network, restartPolicyName: "on-failure", status: .stopped)
        let runningSnapshot = try unknownExitSnapshot(
            nativeId: nativeId, ip: ip, network: network, restartPolicyName: "on-failure", status: .running)
        let mock = UnknownExitMock(snapshot: stoppedSnapshot, postStartSnapshot: runningSnapshot)
        let dnsServer = SocktainerDNSServer()

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: mock))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }
        }

        #expect(dnsServer.listEntries()[nativeId] == ip)

        // The request has completed, so the next probe belongs to the armed observer.
        await mock.failNextProbe()
        await ContainerExitCodeStore.shared.set(id: nativeId, code: ContainerExitCodeStore.waitFailureSentinel)

        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(
            dnsServer.listEntries()[nativeId] == ip,
            "a probe that threw must not be treated as a confirmed stop while the container is still running")
        #expect(await mock.startCallCount() == 1, "an unknown exit status must not trigger a restart")

        // Once a later probe confirms the stop, the same observer still finishes the cleanup.
        await mock.setSnapshot(stoppedSnapshot)
        let cleaned = try await pollUntil(timeoutSeconds: 2) {
            dnsServer.listEntries()[nativeId] == nil
        }
        #expect(cleaned, "the observer must run exit cleanup once the run is confirmed stopped")

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("A policy that ignores the exit code still restarts when the code is unknown", arguments: ["always", "unless-stopped"])
    func unknownExitCodeStillRestartsPolicyThatIgnoresTheCode(policyName: String) async throws {
        // `always` and `unless-stopped` restart on an exit regardless of how the process
        // ended, so an unknown code must not withhold their restart the way it withholds
        // `on-failure` — otherwise a restartable container silently stays stopped.
        let nativeId = "restart-unknown-exit-\(policyName)-ctr"
        let ip = "192.168.65.94"
        let network = "myapp_default"

        let mock = UnknownExitMock(
            snapshot: try unknownExitSnapshot(
                nativeId: nativeId, ip: ip, network: network, restartPolicyName: policyName, status: .stopped))

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: mock))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }
        }

        await ContainerExitCodeStore.shared.set(id: nativeId, code: ContainerExitCodeStore.waitFailureSentinel)
        let restarted = try await pollUntil(timeoutSeconds: 5) { await mock.startCallCount() >= 2 }
        #expect(restarted, "\(policyName) does not read the exit code, so an unknown one must not block its restart")

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("An unknown exit's die reports the full run duration, including the observation window")
    func unknownExitCodeReportsFullExecutionDuration() async throws {
        // execDuration used to be measured before the observer waited for a confirmed
        // stop, so a container that kept running after the failed wait reported a ~0s run
        // and the restart backoff never saw ten seconds of uptime. The duration must cover
        // the polling window too.
        let nativeId = "restart-unknown-exit-duration-ctr"
        let ip = "192.168.65.96"
        let network = "myapp_default"

        let stoppedSnapshot = try unknownExitSnapshot(
            nativeId: nativeId, ip: ip, network: network, restartPolicyName: "no", status: .stopped)
        let runningSnapshot = try unknownExitSnapshot(
            nativeId: nativeId, ip: ip, network: network, restartPolicyName: "no", status: .running)
        let mock = UnknownExitMock(snapshot: stoppedSnapshot, postStartSnapshot: runningSnapshot)
        let broadcaster = EventBroadcaster()
        let collector = DieEventCollector()
        let stream = await broadcaster.stream()
        let captureTask = Task {
            for await event in stream where event.Action == "die" {
                await collector.add(event)
            }
        }

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = broadcaster
            try app.register(collection: ContainerStartRoute(client: mock))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }
        }

        await ContainerExitCodeStore.shared.set(id: nativeId, code: ContainerExitCodeStore.waitFailureSentinel)
        // Keep the run alive for longer than a whole second before it stops, so an
        // execDuration measured before the observation window cannot pass this assertion.
        try await Task.sleep(nanoseconds: 1_200_000_000)
        await mock.setSnapshot(stoppedSnapshot)

        let reported = try await pollUntil(timeoutSeconds: 3) { await collector.events.count >= 1 }
        #expect(reported, "a container that exited must report die even when its status was never observed")
        let events = await collector.events
        let duration = events.first.flatMap { $0.Actor.Attributes["execDuration"] }.flatMap(Int.init)
        #expect(duration != nil, "die still carries the run duration")
        #expect((duration ?? 0) >= 1, "execDuration must cover the time the observer spent waiting for the stop")

        captureTask.cancel()
        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("An unknown exit that cannot be probed gives up without cleanup or die")
    func unknownExitCodeGivesUpAfterProbeFailureLimit() async throws {
        // An unreachable status probe must not poll forever. Once the failure limit is hit
        // the observer leaves the run to the next lifecycle: no die (the stop was never
        // confirmed), no DNS or cache teardown, and no restart.
        let nativeId = "restart-unknown-exit-probe-limit-ctr"
        let ip = "192.168.65.97"
        let network = "myapp_default"

        let stoppedSnapshot = try unknownExitSnapshot(
            nativeId: nativeId, ip: ip, network: network, restartPolicyName: "on-failure", status: .stopped)
        let runningSnapshot = try unknownExitSnapshot(
            nativeId: nativeId, ip: ip, network: network, restartPolicyName: "on-failure", status: .running)
        let mock = UnknownExitMock(snapshot: stoppedSnapshot, postStartSnapshot: runningSnapshot)
        let dnsServer = SocktainerDNSServer()
        let broadcaster = EventBroadcaster()
        let collector = DieEventCollector()
        let stream = await broadcaster.stream()
        let captureTask = Task {
            for await event in stream where event.Action == "die" {
                await collector.add(event)
            }
        }

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = broadcaster
            try app.register(collection: ContainerStartRoute(client: mock))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }
        }

        #expect(dnsServer.listEntries()[nativeId] == ip)

        // Every probe throws, so the loop drains its full budget and returns.
        let probeBudget = ContainerStartRoute.unknownExitProbeFailureLimit + 1
        await mock.failNextProbe(probeBudget)
        await ContainerExitCodeStore.shared.set(id: nativeId, code: ContainerExitCodeStore.waitFailureSentinel)

        let exhausted = try await pollUntil(timeoutSeconds: 10) {
            await mock.probeCallCount() >= probeBudget
        }
        #expect(exhausted, "the observer must stop probing once the failure limit is reached")
        #expect(
            dnsServer.listEntries()[nativeId] == ip,
            "an unconfirmed stop must not tear down the live run's DNS alias")
        #expect(await collector.events.isEmpty, "a stop that was never confirmed must not report die")
        #expect(await mock.startCallCount() == 1, "an unknown exit status must not trigger a restart")

        captureTask.cancel()
        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

}

// MARK: - Helpers

private struct UnknownExitProbeError: Error {}

private func unknownExitSnapshot(
    nativeId: String, ip: String, network: String, restartPolicyName: String, status: RuntimeStatus = .stopped
) throws -> ContainerSnapshot {
    let policy = RestartPolicy(Name: restartPolicyName, MaximumRetryCount: nil)
    let policyJSON = String(data: try JSONEncoder().encode(policy), encoding: .utf8)!
    return try makeContainerSnapshot(
        nativeId: nativeId, ip: ip, network: network,
        labels: [RestartPolicyManager.label: policyJSON], status: status
    )
}

private actor DieEventCollector {
    private(set) var events: [DockerEvent] = []
    func add(_ event: DockerEvent) { events.append(event) }
}

private actor UnknownExitMock: ClientContainerProtocol {
    private var snapshot: ContainerSnapshot
    private let postStartSnapshot: ContainerSnapshot?
    private var startCalls = 0
    private var probeCalls = 0
    private var pendingProbeFailures = 0

    init(snapshot: ContainerSnapshot, postStartSnapshot: ContainerSnapshot? = nil) {
        self.snapshot = snapshot
        self.postStartSnapshot = postStartSnapshot
    }

    func startCallCount() -> Int { startCalls }

    func probeCallCount() -> Int { probeCalls }

    func setSnapshot(_ next: ContainerSnapshot) { snapshot = next }

    /// Makes the next `count` status probes throw, as an unreachable or erroring client would.
    func failNextProbe(_ count: Int = 1) { pendingProbeFailures = count }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [snapshot] }
    func getContainer(id: String) async throws -> ContainerSnapshot? {
        probeCalls += 1
        if pendingProbeFailures > 0 {
            pendingProbeFailures -= 1
            throw UnknownExitProbeError()
        }
        return snapshot
    }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func prepareForStart(container: ContainerSnapshot) async throws {}
    func start(id: String, detachKeys: String?) async throws {
        startCalls += 1
        if let postStartSnapshot {
            snapshot = postStartSnapshot
        }
        // Mirrors ClientContainerService.launch: clear the previous run's code so
        // the newly-armed observer awaits the next exit instead of a stale one.
        await ContainerExitCodeStore.shared.remove(id: id)
    }
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {
        if snapshot.status == .running {
            await ContainerRestartState.shared.markExplicitlyStopped(id: snapshot.id)
        }
        await ContainerExitCodeStore.shared.remove(id: id)
    }
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func rename(id: String, newName: String) async throws -> (container: ContainerSnapshot, hexId: String)? { nil }
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait {
        RESTContainerWait(statusCode: 0)
    }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) {
        ([], 0)
    }
}
