import ContainerAPIClient
import ContainerResource
import ContainerizationOCI
import Foundation
import Logging
import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// Regression tests: an internal restart-policy-triggered restart used to call the bare
/// `client.start()` directly, skipping the DNS re-registration and `ContainerInfoCache` refresh
/// that a normal `/start` performs. A container that gets a new IP on restart would then keep
/// stale DNS entries and a stale cached IP. `observeExit` now routes its internal restart
/// through the same `ContainerStartRoute.performPostStartSetup` the HTTP handler uses.
@Suite("ContainerStartRoute — post-start setup on automatic restart")
struct ContainerRestartPolicyPostStartTests {

    @Test("An automatic restart re-registers DNS with the container's new IP")
    func automaticRestartRefreshesDNS() async throws {
        let nativeId = "restart-dns-refresh-ctr"
        let oldIP = "192.168.65.30"
        let newIP = "192.168.65.31"
        let network = "myapp_default"

        let mock = RestartMock(snapshot: try makeSnapshot(nativeId: nativeId, ip: oldIP, network: network, restartPolicyName: "always"))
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

        #expect(dnsServer.listEntries()[nativeId] == oldIP)

        // Simulate the restarted container coming up with a new IP (e.g. a fresh vmnet lease),
        // then trigger the "crash" that the always-policy observer will act on.
        await mock.setSnapshot(try makeSnapshot(nativeId: nativeId, ip: newIP, network: network, restartPolicyName: "always"))
        await ContainerExitCodeStore.shared.set(id: nativeId, code: 1)

        let refreshed = try await pollUntil(timeoutSeconds: 3) {
            dnsServer.listEntries()[nativeId] == newIP
        }
        #expect(refreshed, "DNS entry must be refreshed to the new IP after an automatic restart")
        // The restart refreshes the cache after it re-registers DNS, so wait for it separately.
        let cacheRefreshed = try await pollUntil(timeoutSeconds: 3) {
            await ContainerInfoCache.shared.get(id: nativeId)?.ip == newIP
        }
        #expect(cacheRefreshed, "ContainerInfoCache must also reflect the new IP")

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("Every restart-policy restart reports its own exit, not just the first")
    func consecutiveAutomaticRestartsEachEmitDie() async throws {
        // A `die` event is claimed per run and the claim is never handed back, so a restarted
        // container has to open a new run — otherwise the second exit finds the first run's
        // claim still held and reports nothing, leaving `docker wait` and Compose blocked.
        let nativeId = "restart-consecutive-die-ctr"
        let ip = "192.168.65.70"
        let network = "myapp_default"

        let mock = RestartMock(snapshot: try makeSnapshot(nativeId: nativeId, ip: ip, network: network, restartPolicyName: "always"))
        let broadcaster = EventBroadcaster()
        let collector = EventCollector()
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

            // First crash: the observer armed by /start reports it and the always-policy
            // restarts the container, arming a fresh observer.
            await ContainerExitCodeStore.shared.set(id: nativeId, code: 1)
            let firstDie = try await pollUntil(timeoutSeconds: 3) { await collector.events.count >= 1 }
            #expect(firstDie, "the first exit must be reported")
            let restarted = try await pollUntil(timeoutSeconds: 3) { await mock.startCallCount() >= 2 }
            #expect(restarted, "the always-policy must restart the container")

            // Second crash of the restarted container.
            await ContainerExitCodeStore.shared.remove(id: nativeId)
            await ContainerExitCodeStore.shared.set(id: nativeId, code: 2)
            let secondDie = try await pollUntil(timeoutSeconds: 6) { await collector.events.count >= 2 }
            #expect(secondDie, "the restarted container's exit must be reported too")
        }

        captureTask.cancel()
        #expect(await collector.events.compactMap { $0.Actor.Attributes["exitCode"] }.prefix(2) == ["1", "2"])

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("POST /restart reports the restarted container's own exit")
    func manualRestartEmitsDieForTheNewRun() async throws {
        // `/restart` starts a new run without going through `/start`, so it has to open its own
        // `die` claim: the previous run's claim is never handed back, and inheriting it would
        // leave `docker restart` followed by an exit completely silent.
        let nativeId = "restart-route-die-ctr"
        let ip = "192.168.65.80"
        let network = "myapp_default"

        let mock = RestartMock(snapshot: try makeSnapshot(nativeId: nativeId, ip: ip, network: network, restartPolicyName: "no"))
        let broadcaster = EventBroadcaster()
        let collector = EventCollector()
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
            try app.register(collection: ContainerRestartRoute(client: mock))

            // First run and its exit, which claims that run's die event.
            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }
            await ContainerExitCodeStore.shared.set(id: nativeId, code: 1)
            #expect(try await pollUntil(timeoutSeconds: 3) { await collector.events.count >= 1 })

            // Restart, then let the restarted container exit.
            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/restart") { res async in
                #expect(res.status == .noContent)
            }
            await ContainerExitCodeStore.shared.set(id: nativeId, code: 5)
            let secondDie = try await pollUntil(timeoutSeconds: 3) { await collector.events.count >= 2 }
            #expect(secondDie, "the restarted run's exit must be reported")
        }

        captureTask.cancel()
        #expect(await collector.events.compactMap { $0.Actor.Attributes["exitCode"] }.prefix(2) == ["1", "5"])

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("A manual /start during the backoff window supersedes the pending automatic restart")
    func manualStartDuringBackoffSupersedesPendingRestart() async throws {
        let nativeId = "restart-race-ctr"
        let ip = "192.168.65.40"
        let network = "myapp_default"

        let mock = RestartMock(snapshot: try makeSnapshot(nativeId: nativeId, ip: ip, network: network, restartPolicyName: "always"))
        let broadcaster = EventBroadcaster()
        let collector = EventCollector()
        let stream = await broadcaster.stream()
        let captureTask = Task {
            // event.id is the hex digest (DockerContainerID.hexId), not the raw native id — this
            // test only involves one container, so filtering on Action alone is unambiguous.
            for await event in stream where event.Action == "start" {
                await collector.add(event)
            }
        }

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = broadcaster
            try app.register(collection: ContainerStartRoute(client: mock))

            // Initial start — arms the first observeExit (generation 1).
            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }

            // Widen the real backoff the observer will sleep for from the base 100ms to 800ms
            // (same doubling ContainerRestartState.nextBackoffDelayNanoseconds uses on a real
            // crash loop) — 100ms left too little margin between confirming the backoff window
            // and issuing the manual /start below, so a loaded CI runner could occasionally let
            // the observer win the race legitimately, flaking this assertion.
            for _ in 0..<3 {
                _ = await ContainerRestartState.shared.nextBackoffDelayNanoseconds(id: nativeId, ranAtLeast10Seconds: false)
            }

            // Crash: the observer decides to restart and enters its backoff sleep.
            await ContainerExitCodeStore.shared.set(id: nativeId, code: 1)
            let enteredBackoff = try await pollUntil(timeoutSeconds: 2) {
                await ContainerRestartState.shared.isPendingRestart(id: nativeId)
            }
            #expect(enteredBackoff, "observer must enter its backoff window before the race can be exercised")

            // RestartCount must not be bumped merely for deciding to restart — only once the
            // generation check right before client.start() confirms the restart will proceed.
            #expect(await ContainerRestartState.shared.count(id: nativeId) == 0, "attempt must not be recorded while still in the backoff window")

            // The user starts the container manually while the old observer is still sleeping —
            // this must supersede it (new generation) rather than race it.
            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }
        }

        // Give the stale observer time to wake from its (800ms, widened above) backoff sleep and
        // hit the generation check — it must abort instead of calling client.start() a third time.
        try await Task.sleep(nanoseconds: 3_000_000_000)
        captureTask.cancel()

        #expect(await mock.startCallCount() == 2, "the stale observer must not have called client.start() again")
        #expect(await collector.events.count == 2, "the stale observer must not have broadcast a spurious extra 'start' event")

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("A redundant /start on an already-running container does not duplicate the next die event")
    func redundantStartOnRunningContainerDoesNotDuplicateDieEvent() async throws {
        let nativeId = "restart-redundant-start-ctr"
        let ip = "192.168.65.50"
        let network = "myapp_default"

        let stoppedSnapshot = try makeSnapshot(nativeId: nativeId, ip: ip, network: network, restartPolicyName: "no")
        let mock = RestartMock(snapshot: stoppedSnapshot)
        let broadcaster = EventBroadcaster()
        let collector = EventCollector()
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
            #expect(await mock.startCallCount() == 1)

            // Redundant /start on the now-running container: goes through the client's start,
            // which in this mock starts again and so arms a second observer on the same nativeId.
            let runningSnapshot = try makeSnapshot(nativeId: nativeId, ip: ip, network: network, restartPolicyName: "no", status: .running)
            await mock.setSnapshot(runningSnapshot)
            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/start") { res async in
                #expect(res.status == .noContent)
            }
            #expect(await mock.startCallCount() == 2, "only the start, under its gate, can tell whose run it is")
        }

        await ContainerExitCodeStore.shared.set(id: nativeId, code: 0)

        let sawDie = try await pollUntil(timeoutSeconds: 2) { await collector.events.count >= 1 }
        #expect(sawDie, "the current-generation observer must still broadcast its die event")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        captureTask.cancel()

        #expect(await collector.events.count == 1, "the stale observer must not have broadcast a duplicate 'die' event")

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("A clean exit that on-failure declines to restart does not inflate RestartCount")
    func decliningToRestartDoesNotIncrementRestartCount() async throws {
        let nativeId = "restart-no-inflate-ctr"
        let ip = "192.168.65.60"
        let network = "myapp_default"

        let mock = RestartMock(snapshot: try makeSnapshot(nativeId: nativeId, ip: ip, network: network, restartPolicyName: "on-failure"))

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

        // on-failure never restarts on a clean exit — RestartCount must stay 0.
        await ContainerExitCodeStore.shared.set(id: nativeId, code: 0)
        try await Task.sleep(nanoseconds: 300_000_000)

        #expect(await ContainerRestartState.shared.count(id: nativeId) == 0)

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("A manual /restart on an unless-stopped container still auto-restarts after a later crash")
    func manualRestartPreservesUnlessStoppedPolicy() async throws {
        let nativeId = "restart-unless-stopped-ctr"
        let ip = "192.168.65.70"
        let network = "myapp_default"

        let mock = RestartMock(snapshot: try makeSnapshot(nativeId: nativeId, ip: ip, network: network, restartPolicyName: "unless-stopped", status: .running))

        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerRestartRoute(client: mock))

            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/restart") { res async in
                #expect(res.status == .noContent)
            }
        }

        // client.restart()'s internal stop step marks the container explicitly-stopped; the
        // manual-restart flow must clear that before this crash, or unless-stopped would
        // wrongly treat it as a user-initiated stop and never restart.
        await ContainerExitCodeStore.shared.set(id: nativeId, code: 1)

        let restarted = try await pollUntil(timeoutSeconds: 2) { await mock.startCallCount() >= 1 }
        #expect(restarted, "unless-stopped must still restart after a crash following a manual /restart")

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("A manual stop keeps an always container down, like moby's restart-manager cancel")
    func manualStopSuppressesAlwaysPolicy() async throws {
        let nativeId = "restart-always-stop-ctr"
        let ip = "192.168.65.80"
        let network = "myapp_default"

        let mock = RestartMock(snapshot: try makeSnapshot(nativeId: nativeId, ip: ip, network: network, restartPolicyName: "always"))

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

        // /stop marks the container explicitly-stopped before the exit lands.
        await ContainerRestartState.shared.markExplicitlyStopped(id: nativeId)
        await ContainerExitCodeStore.shared.set(id: nativeId, code: 0)
        try await Task.sleep(nanoseconds: 300_000_000)

        #expect(await mock.startCallCount() == 1, "the observer must not restart a manually stopped always container")
        #expect(await ContainerRestartState.shared.count(id: nativeId) == 0)

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    // MARK: - DNS when a restart is abandoned (#579)

    /// Starts `nativeId` through the HTTP route with an always policy and DNS registered.
    private func startWithDNS(
        _ mock: RestartMock, nativeId: String, dnsServer: SocktainerDNSServer, action: String = "start"
    ) async throws {
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[SocktainerDNSServerKey.self] = dnsServer
            app.storage[EventBroadcasterKey.self] = EventBroadcaster()
            try app.register(collection: ContainerStartRoute(client: mock))
            try app.register(collection: ContainerRestartRoute(client: mock))
            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/\(action)") { res async in
                #expect(res.status == .noContent)
            }
        }
    }

    @Test("A restart whose start fails unregisters the container's DNS names")
    func failedRestartUnregistersDNS() async throws {
        let nativeId = "restart-fails-dns-ctr"
        let mock = RestartMock(
            snapshot: try makeSnapshot(nativeId: nativeId, ip: "192.168.65.90", network: "myapp_default", restartPolicyName: "always"))
        let dnsServer = SocktainerDNSServer()
        try await startWithDNS(mock, nativeId: nativeId, dnsServer: dnsServer)
        #expect(dnsServer.listEntries()[nativeId] == "192.168.65.90")

        await mock.setFailStarts(true)
        await ContainerExitCodeStore.shared.set(id: nativeId, code: 1)

        let cleaned = try await pollUntil(timeoutSeconds: 5) { dnsServer.listEntries()[nativeId] == nil }
        #expect(cleaned, "a container left down by a failed restart must not keep resolving")
        #expect(await mock.startCallCount() == 2, "the restart was attempted")

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("A container that took the name of the one started or restarted is not set up in its place", arguments: ["start", "restart"])
    func replacedAfterStart(action: String) async throws {
        let nativeId = "replaced-after-\(action)-ctr"
        var container = try makeSnapshot(nativeId: nativeId, ip: "192.168.65.101", network: "myapp_default", restartPolicyName: "no")
        container.configuration.labels[DockerContainerID.idSeedLabel] = "first"
        var replacement = container
        replacement.configuration.labels[DockerContainerID.idSeedLabel] = "second"
        let mock = RestartMock(snapshot: container)
        await mock.replaceOnceStarted(by: replacement)
        let dnsServer = SocktainerDNSServer()
        try await startWithDNS(mock, nativeId: nativeId, dnsServer: dnsServer, action: action)
        #expect(dnsServer.listEntries()[nativeId] == nil)
        #expect(await ContainerInfoCache.shared.get(id: nativeId) == nil)
        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.set(id: nativeId, code: ContainerExitCodeStore.waitFailureSentinel)
    }

    @Test("A restart whose container lookup fails afterwards still observes the run")
    func restartArmsWithoutLookup() async throws {
        let nativeId = "restart-arms-without-lookup-ctr"
        let snapshot = try makeSnapshot(nativeId: nativeId, ip: "192.168.65.97", network: "myapp_default", restartPolicyName: "no")
        let restarted = OneShot()
        let mock = StaticSnapshotClientMock(
            snapshot: snapshot, onGet: { if await restarted.fired { throw MockStartFailure() } else { await restarted.fire() } })
        let broadcaster = EventBroadcaster()
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = broadcaster
            try app.register(collection: ContainerRestartRoute(client: mock))
            try await app.testing().test(.POST, "/v1.51/containers/\(nativeId)/restart") { res async in
                #expect(res.status == .noContent)
            }
        }
        await ContainerExitCodeStore.shared.set(id: nativeId, code: 1)
        let hexId = DockerContainerID.hexId(for: snapshot)
        #expect(try await pollUntil(timeoutSeconds: 20) { await broadcaster.emittedRecently(id: hexId, action: "die", within: 60) })
        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("A restart-policy restart that cannot tell the container's state is retried")
    func unknownStateRestartRetries() async throws {
        let nativeId = "restart-unknown-state-retry-ctr"
        let mock = RestartMock(
            snapshot: try makeSnapshot(nativeId: nativeId, ip: "192.168.65.98", network: "myapp_default", restartPolicyName: "always"))
        try await startWithDNS(mock, nativeId: nativeId, dnsServer: SocktainerDNSServer())
        await mock.failNextStart(StartStateUnknownError(underlying: MockStartFailure()))
        await ContainerExitCodeStore.shared.set(id: nativeId, code: 1)
        #expect(try await pollUntil(timeoutSeconds: 20) { await mock.startCallCount() >= 3 })
        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("A stop between a launch and arming its observer keeps suppressing the restart policy")
    func stopBeforeArmingSuppressesRestart() async throws {
        let nativeId = "restart-stop-before-arm-ctr"
        let snapshot = try makeSnapshot(nativeId: nativeId, ip: "192.168.65.96", network: "myapp_default", restartPolicyName: "always")
        let mock = RestartMock(snapshot: snapshot)
        guard case .started(let generation) = try await mock.startRun(id: nativeId, hexId: nativeId, reason: .user) else {
            Issue.record("not started")
            return
        }
        // `docker stop`, before the start's request got to arm the observer.
        await ContainerRestartState.shared.markExplicitlyStopped(id: nativeId)
        let broadcaster = EventBroadcaster()
        await ContainerStartRoute.armRestartObserver(
            nativeId: nativeId, eventId: nativeId, image: "", name: nativeId, labels: [:], ip: nil, refreshCache: false,
            restartPolicy: RestartPolicy(Name: "always", MaximumRetryCount: nil), generation: generation,
            runEpoch: await DieEventOwnership.shared.beginRun(id: nativeId), broadcaster: broadcaster, dnsServer: nil,
            healthManager: nil, client: mock, logger: Logger(label: "test"))
        await ContainerExitCodeStore.shared.set(id: nativeId, code: 1)
        #expect(try await pollUntil(timeoutSeconds: 20) { await broadcaster.emittedRecently(id: nativeId, action: "die", within: 60) })
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(await mock.startCallCount() == 1)
        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("A restart cancelled during backoff unregisters the container's DNS names")
    func restartCancelledDuringBackoffUnregistersDNS() async throws {
        let nativeId = "restart-cancelled-dns-ctr"
        let mock = RestartMock(
            snapshot: try makeSnapshot(nativeId: nativeId, ip: "192.168.65.91", network: "myapp_default", restartPolicyName: "always"))
        let dnsServer = SocktainerDNSServer()
        try await startWithDNS(mock, nativeId: nativeId, dnsServer: dnsServer)
        #expect(dnsServer.listEntries()[nativeId] == "192.168.65.91")

        // Widen the backoff the observer will sleep for from the base 100ms to 1.6s (the
        // crash-loop doubling), so the stop below lands inside it even on a loaded runner.
        for _ in 0..<4 {
            _ = await ContainerRestartState.shared.nextBackoffDelayNanoseconds(id: nativeId, ranAtLeast10Seconds: false)
        }
        await ContainerExitCodeStore.shared.set(id: nativeId, code: 1)
        // The observer marks the restart pending just before its backoff sleep; a stop then
        // cancels it when the sleep ends.
        let pending = try await pollUntil(timeoutSeconds: 3) { await ContainerRestartState.shared.isPendingRestart(id: nativeId) }
        try #require(pending)
        await ContainerRestartState.shared.markExplicitlyStopped(id: nativeId)

        let cleaned = try await pollUntil(timeoutSeconds: 5) { dnsServer.listEntries()[nativeId] == nil }
        #expect(cleaned, "a container whose restart was cancelled must not keep resolving")
        #expect(await mock.startCallCount() == 1, "the cancelled restart must not start the container")

        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("An automatic restart with a new IP replaces network-connect aliases' old address")
    func automaticRestartReplacesConnectedAliasAddress() async throws {
        let nativeId = "restart-connected-alias-ctr"
        let network = "myapp_default"
        let mock = RestartMock(
            snapshot: try makeSnapshot(nativeId: nativeId, ip: "192.168.65.92", network: network, restartPolicyName: "always"))
        _ = ConnectedNetworkAliases.shared.set(nativeId: nativeId, network: network, aliases: ["connected-api"])
        let dnsServer = SocktainerDNSServer()
        try await startWithDNS(mock, nativeId: nativeId, dnsServer: dnsServer)
        #expect(dnsServer.listEntries()["connected-api"] == "192.168.65.92")

        await mock.setSnapshot(try makeSnapshot(nativeId: nativeId, ip: "192.168.65.93", network: network, restartPolicyName: "always"))
        await ContainerExitCodeStore.shared.set(id: nativeId, code: 1)
        // The connected aliases are replayed after the container name, so wait for the alias itself.
        let refreshed = try await pollUntil(timeoutSeconds: 5) { dnsServer.listEntries()["connected-api"] == "192.168.65.93" }
        try #require(refreshed, "the connected alias must be re-registered with the new address")

        // Removing the restarted run's address must leave nothing: the old address was replaced.
        dnsServer.unregisterIfOwned(hostname: "connected-api", expectedIP: "192.168.65.93")
        #expect(dnsServer.listEntries()["connected-api"] == nil, "the pre-restart address must not linger")

        ConnectedNetworkAliases.shared.forget(nativeId: nativeId)
        await ContainerRestartState.shared.reset(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }
}

private actor EventCollector {
    private(set) var events: [DockerEvent] = []
    func add(_ event: DockerEvent) { events.append(event) }
}

// MARK: - Helpers

private func makeSnapshot(nativeId: String, ip: String, network: String, restartPolicyName: String, status: RuntimeStatus = .stopped) throws -> ContainerSnapshot {
    let policy = RestartPolicy(Name: restartPolicyName, MaximumRetryCount: nil)
    let policyJSON = String(data: try JSONEncoder().encode(policy), encoding: .utf8)!
    return try makeContainerSnapshot(
        nativeId: nativeId, ip: ip, network: network,
        labels: [RestartPolicyManager.label: policyJSON], status: status
    )
}

private struct MockStartFailure: Error {}

private actor OneShot {
    private(set) var fired = false
    func fire() { fired = true }
}

private actor RestartMock: ClientContainerProtocol {
    private var snapshot: ContainerSnapshot
    private var startCalls = 0
    private var failStarts = false
    private var nextStartError: StartStateUnknownError?

    init(snapshot: ContainerSnapshot) {
        self.snapshot = snapshot
    }

    func setSnapshot(_ snapshot: ContainerSnapshot) {
        self.snapshot = snapshot
    }

    func startCallCount() -> Int { startCalls }

    private var replacement: ContainerSnapshot?
    func replaceOnceStarted(by replacement: ContainerSnapshot) { self.replacement = replacement }

    func failNextStart(_ error: StartStateUnknownError) { nextStartError = error }

    func startRun(id: String, hexId: String, reason: ContainerStartReason) async throws -> ContainerStartOutcome {
        if let error = nextStartError {
            nextStartError = nil
            startCalls += 1
            throw error
        }
        return try await launchingStart(id: id, hexId: hexId, reason: reason)
    }

    func setFailStarts(_ fail: Bool) { failStarts = fail }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [snapshot] }
    func getContainer(id: String) async throws -> ContainerSnapshot? { snapshot }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {
        startCalls += 1
        if failStarts { throw MockStartFailure() }
        if let replacement { snapshot = replacement }
        // Mirrors ClientContainerService.launch, which clears any exit code recorded by
        // the previous run so the newly-armed observer awaits the *next* exit, not a stale one.
        await ContainerExitCodeStore.shared.remove(id: id)
    }
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {
        // Mirrors ClientContainerService.restart(), which marks a running container
        // explicitly-stopped as part of its internal stop-then-start sequence.
        if snapshot.status == .running {
            await ContainerRestartState.shared.markExplicitlyStopped(id: snapshot.id)
        }
        if let replacement { snapshot = replacement }
        await ContainerExitCodeStore.shared.remove(id: id)
    }
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait {
        RESTContainerWait(statusCode: 0)
    }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) {
        ([], 0)
    }
}
