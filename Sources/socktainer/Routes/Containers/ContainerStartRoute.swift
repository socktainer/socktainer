import ContainerAPIClient
import ContainerResource
import ContainerizationError
import Foundation
import Logging
import Vapor

struct ContainerStartRoute: RouteCollection {
    let client: ClientContainerProtocol
    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/containers/{id}/start", use: ContainerStartRoute.handler(client: client))
    }
}

struct ContainerStartQuery: Content {
    /// Override the key sequence for detaching a container
    let detachKeys: String?
}

extension ContainerStartRoute {
    /// How many consecutive `getContainer` failures the unknown-exit observer tolerates
    /// before it stops polling (100ms apart) and leaves cleanup to the next lifecycle.
    static let unknownExitProbeFailureLimit = 50

    static func handler(client: ClientContainerProtocol) -> @Sendable (Request) async throws -> HTTPStatus {
        { req in

            guard let id = req.parameters.get("id") else {
                throw Abort(.badRequest, reason: "Missing container ID")
            }

            _ = try req.query.decode(ContainerStartQuery.self)

            let preStartSnapshot: ContainerSnapshot?
            do {
                preStartSnapshot = try await client.getContainer(id: id)
            } catch ClientContainerError.notFound {
                throw Abort(.notFound, reason: "No such container: \(id)")
            } catch ClientContainerError.ambiguousId(let reference, let matches) {
                let matchList = matches.joined(separator: ", ")
                throw Abort(.badRequest, reason: "ambiguous container reference \(reference): matches \(matchList)")
            }

            guard let container = preStartSnapshot else {
                throw Abort(.notFound, reason: "No such container: \(id)")
            }

            // The canonical 64-char Docker ID the create event returned, for the cache and all
            // lifecycle events, however /start named the container.
            let eventId = DockerContainerID.hexId(for: container)

            await ContainerStartRoute.ensureDNSSidecarBeforeStart(for: container, req: req)

            let codeGenerationBefore = await ContainerExitCodeStore.shared.currentGeneration(id: container.id)
            let generation: Int
            do {
                // A running container goes through the start too: only it can tell a run that is
                // set up from one started elsewhere, and fail an attach parked for this start.
                // By the native id, under which the attach parks.
                switch try await client.startRun(id: container.id, hexId: eventId, reason: .user) {
                case .started(let started):
                    generation = started
                case .alreadyRunning, .superseded:
                    // The start that launched the run reports it and applies its restart policy.
                    req.logger.debug("Container \(id) is already running")
                    return .noContent
                }
            } catch {
                var (error, codeGeneration) = ClientContainerError.unwrappingFailedStart(error)
                if codeGeneration == nil, error is StartStateUnknownError, container.startedDate == nil {
                    // A never-started --rm container still goes, unless it runs after all (Apple
                    // refuses then): `docker run --rm` waits for its removal.
                    codeGeneration = codeGenerationBefore
                }
                req.logger.error("Failed to start container \(id): \(error)")
                // Something is missing: the container (removed since the lookup above, or
                // lost by a failed pre-start rebuild), or something it needs, such as its
                // network or the default kernel. Checked before an AutoRemove cleanup.
                let gone = ContainerStartRoute.isNotFound(error) ? await ContainerStartRoute.lookup(container.id, client: client) == .gone : false
                if let codeGeneration {
                    await ContainerStartRoute.handleFailedStart(
                        container: container, codeGeneration: codeGeneration, client: client, req: req)
                }
                if gone { throw Abort(.notFound, reason: "No such container: \(id)") }
                throw Abort(.internalServerError, reason: ContainerStartRoute.startFailureReason(error))
            }
            req.logger.debug("Started container \(id)")
            // Joins the run an attached client (`docker run`, `docker start -a`) opened while the
            // start booted with its pipes, so both observers land on the same run and one of them
            // loses; otherwise this request opens the run.
            let runEpoch = await DieEventOwnership.shared.beginRun(id: container.id)

            let startedSnapshot = await ContainerStartRoute.performPostStartSetup(
                nativeId: container.id,
                hexId: eventId,
                client: client,
                dnsServer: req.application.storage[SocktainerDNSServerKey.self],
                healthManager: req.application.storage[HealthCheckManagerKey.self],
                logger: req.logger
            )

            let started = startedSnapshot ?? container
            let labels = LabelNormalization.restore(started.configuration.labels)
            let containerIP = ContainerStartRoute.dnsAttachmentIP(in: startedSnapshot)
            // Without one, the name may be a new container's by now.
            if startedSnapshot != nil {
                await ContainerInfoCache.shared.set(
                    hexId: eventId,
                    nativeId: started.id,
                    image: started.configuration.image.reference,
                    labels: labels,
                    ip: containerIP
                )
            }

            guard let broadcaster = req.application.storage[EventBroadcasterKey.self] else {
                return .noContent
            }

            // moby logs per-volume "mount" events while setting up the container's mounts,
            // before the "start" event (daemon/volumes_unix.go).
            await VolumeMountEvents.broadcastMounts(for: started, containerId: eventId, broadcaster: broadcaster)

            // Only for the start that launched or adopted the run, as moby does.
            let event = DockerEvent.simpleEvent(
                id: eventId,
                type: "container",
                status: "start",
                image: started.configuration.image.reference,
                name: started.id,
                labels: labels
            )
            await broadcaster.broadcast(event)

            // Observe the container process exit to fire the "die" event.
            // Runs as a detached background task — the start route returns immediately.
            await ContainerStartRoute.armRestartObserver(
                nativeId: started.id,
                eventId: eventId,
                image: started.configuration.image.reference,
                name: started.id,
                labels: labels,
                ip: containerIP,
                refreshCache: false,
                // The container may be the default instance's, whose policy is not this one's to enforce.
                restartPolicy: req.application.enforcesRestartPolicies ? RestartPolicyManager.decode(from: started.configuration.labels) : nil,
                generation: generation,
                runEpoch: runEpoch,
                broadcaster: broadcaster,
                dnsServer: req.application.storage[SocktainerDNSServerKey.self],
                healthManager: req.application.storage[HealthCheckManagerKey.self],
                client: client,
                logger: req.logger
            )

            return .noContent
        }
    }

    /// Decides whether the restart policy wants this exit restarted.
    ///
    /// `on-failure` is the only policy that reasons about *how* the process ended, so it is
    /// the only one that needs a real exit code: an unknown status (`waitFailureSentinel`)
    /// is not evidence of failure and must not be read as one. `always` and
    /// `unless-stopped` restart on an exit regardless of the code, so an unknown code does
    /// not change their outcome and they keep evaluating normally.
    static func restartDecision(
        policy: RestartPolicy, exitCode: Int32, exitCodeKnown: Bool, attempt: Int, hasBeenManuallyStopped: Bool
    ) -> Bool {
        if policy.Name == "on-failure" && !exitCodeKnown { return false }
        return RestartPolicyManager.shouldRestart(
            policy: policy, exitCode: exitCode, attempt: attempt, hasBeenManuallyStopped: hasBeenManuallyStopped)
    }

    /// Awaits the container's init process exit, fires the "die" event, and — unless it was
    /// created with `--rm` — honors `HostConfig.RestartPolicy` by restarting it and re-arming
    /// this observer for the next lifecycle. Runs as a detached background task.
    static func observeExit(
        nativeId: String,
        eventId: String,
        image: String,
        name: String,
        labels: [String: String],
        broadcaster: EventBroadcaster,
        dnsServer: SocktainerDNSServer?,
        healthManager: HealthCheckManager?,
        restartPolicy: RestartPolicy?,
        client: ClientContainerProtocol,
        logger: Logger,
        generation: Int,
        /// Run this observer watches, from `DieEventOwnership`. A `die` is claimed per run, so a
        /// restart's observer must carry the new run's epoch to be able to report its exit.
        runEpoch: Int
    ) {
        Task.detached {
            let startedAt = Date()

            // Await the authoritative exit code recorded by the start() background waiter
            // once the init process exits. Using the store's continuation-based wait (rather
            // than client.wait's timed grace-poll) means the die event always carries the
            // real code, even under load — no `?? 0` fallback race.
            let code = await ContainerExitCodeStore.shared.waitForCode(id: nativeId)

            // A redundant /start also arms a second observer on this nativeId; bail before a
            // stale one broadcasts its own "die" for an exit the current observer already owns.
            // The newer /start superseded this observer's reservation, so the claim below would
            // fail anyway — but returning here also skips its unmount and restart-policy work.
            guard await ContainerRestartState.shared.observes(id: nativeId, generation: generation) else {
                return
            }

            // The authoritative wait failed, so the exit code is unknown. The sentinel
            // standing in for it has to be non-zero to stay distinguishable from a genuine
            // exit 0, so `on-failure` must not read it as a crash and restart an instance
            // that may never have failed. The `die` event still carries the sentinel as its
            // `exitCode`: moby always includes the attribute, and Compose (and CI jobs using
            // --abort-on-container-exit / --exit-code-from) read a missing one as exit 0.
            // Exit cleanup waits for a confirmed stop (or an already-reaped `--rm` container)
            // so a still-running container keeps its mounts, cache entry, and DNS aliases.
            let exitCodeKnown = code != ContainerExitCodeStore.waitFailureSentinel

            // moby unmounts the container's volumes during exit cleanup, before logging
            // "die" (daemon/monitor.go → daemon.Cleanup → container.UnmountVolumes). The
            // snapshot is re-fetched here; a --rm container already reaped by Apple
            // Container resolves to nil and skips its unmount events.
            // `try?` would collapse a thrown probe error and a genuinely missing container
            // into the same `nil`. With a known exit code that is harmless: the container has
            // already exited and a `--rm` one is expected to be gone. On the unknown-exit path
            // a failed probe is not evidence of a stop, so it must not be read as one — doing
            // so skipped the polling loop and tore down a live run's mounts, cache entry, and
            // DNS aliases.
            var exitSnapshot: ContainerSnapshot?
            var initialProbeFailed = false
            do {
                exitSnapshot = try await client.getContainer(id: nativeId)
            } catch {
                initialProbeFailed = true
            }
            var confirmedStopped = !initialProbeFailed && (exitSnapshot == nil || exitSnapshot?.status == .stopped)

            if !exitCodeKnown {
                logger.error("restart-policy: exit status unavailable for \(nativeId); waiting for a confirmed stop, on-failure will not restart")
                // The authoritative wait can fail before the init process has actually
                // exited. Returning here would leave this run with no observer at all: the
                // attach monitor defers ownership to us via `reserveForStart`, so nothing
                // else would broadcast its unmounts, unregister its DNS aliases, or run the
                // `--rm` cleanup. Keep watching this run until a later status confirms the
                // stop, re-checking the generation each time so a newer lifecycle can take
                // over without this observer fighting it. A probe that keeps erroring is
                // not a stopped container, so an unreachable client eventually gives up
                // rather than polling forever.
                // A live container whose exit wait failed is probed every 100ms for as long
                // as the run lasts. This is a rare fallback, but each tick is an XPC
                // round-trip to the same daemon that just failed the wait, so the loop is
                // bounded by the failure limit below instead of running indefinitely.
                var consecutiveProbeFailures = 0
                while !confirmedStopped, consecutiveProbeFailures < Self.unknownExitProbeFailureLimit {
                    guard await ContainerRestartState.shared.observes(id: nativeId, generation: generation) else {
                        return
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard await ContainerRestartState.shared.observes(id: nativeId, generation: generation) else {
                        return
                    }
                    do {
                        exitSnapshot = try await client.getContainer(id: nativeId)
                        confirmedStopped = exitSnapshot == nil || exitSnapshot?.status == .stopped
                        consecutiveProbeFailures = 0
                    } catch {
                        consecutiveProbeFailures += 1
                    }
                }
                guard confirmedStopped else {
                    logger.error(
                        "restart-policy: container \(nativeId) still has an unknown exit status and could not be probed; leaving its cleanup to the next lifecycle")
                    return
                }
            }

            // The run can keep going past the failed wait while the observer polls for a
            // confirmed stop. Measure only now so `die`'s execDuration covers the whole run
            // and the backoff decision sees the real uptime instead of a near-zero value.
            let executionDuration = Date().timeIntervalSince(startedAt)

            if let exitSnapshot {
                await VolumeMountEvents.broadcastUnmounts(for: exitSnapshot, containerId: eventId, broadcaster: broadcaster)
            }

            // Take the run only now, after the generation check: the reservation belongs to
            // whichever observer is current, and a container that exited before this one armed
            // was already reported by the attach path's exit monitor — that is how
            // `docker compose up` runs a service. Claiming twice would double every exit.
            let ownsExit = await DieEventOwnership.shared.claimForStart(id: nativeId, epoch: runEpoch, generation: generation)
            if ownsExit {
                // The container exited, so `die` is reported even when the status could not be
                // observed: withholding it would leave `docker events`, `docker wait`, and
                // Compose's --abort-on-container-exit with no stop signal at all. moby always
                // includes `exitCode`, so an unobserved status publishes the -1 sentinel rather
                // than omitting the attribute — a missing code reads as a successful exit 0 to
                // Compose, while the sentinel stays distinguishable from a genuine exit 0.
                let extraAttributes = [
                    // moby's die event carries the run duration in whole seconds (daemon/monitor.go).
                    "execDuration": String(Int(executionDuration)),
                    "exitCode": String(code),
                ]
                let dieEvent = DockerEvent.simpleEvent(
                    id: eventId, type: "container", status: "die",
                    image: image, name: name, labels: labels, extraAttributes: extraAttributes
                )
                await broadcaster.broadcast(dieEvent)
            }

            // moby fires `destroy` right after `die` for `--rm` containers. Apple Container
            // reaps them itself (no DELETE arrives), so emit it here. Only the observer that
            // reported the exit does it: the other one reaches this point while the owner is
            // still inside its output-flush grace, and would publish `destroy` before the `die`
            // it belongs to — clients that treat `destroy` as terminal would miss the exit.
            // By its hex id: a container re-created under the name has its own mark.
            if ownsExit, await ContainerAutoRemoveCleanup.claimForExit(markId: eventId, nativeId: nativeId) {
                await ContainerAutoRemoveCleanup.perform(
                    hexId: eventId,
                    nativeId: nativeId,
                    fallbackImage: image,
                    fallbackLabels: labels,
                    dnsServer: dnsServer,
                    broadcaster: broadcaster
                )
                await ContainerRestartState.shared.reset(id: nativeId)
                return
            }

            let explicitlyStopped = await ContainerRestartState.shared.consumeExplicitlyStopped(id: nativeId)
            let nextAttemptNumber = await ContainerRestartState.shared.count(id: nativeId) + 1
            // The armed policy is the immutable create-time label; a docker update landing
            // while the container runs must govern THIS exit, so the override is read now.
            let effectivePolicy = await RestartPolicyOverrideStore.shared.get(id: eventId) ?? restartPolicy
            let willRestart =
                effectivePolicy.map {
                    restartDecision(
                        policy: $0, exitCode: code, exitCodeKnown: exitCodeKnown,
                        attempt: nextAttemptNumber, hasBeenManuallyStopped: explicitlyStopped)
                } ?? false

            // Staying stopped: moby tears down a container's network sandbox (and its DNS
            // resolution) on every exit, not just --rm. Mirror that here, after the generation
            // guard above so a stale, superseded observer can't unregister a live,
            // already-restarted container's alias.
            guard willRestart else {
                await unregisterDNSAfterExit(nativeId: nativeId, labels: labels, dnsServer: dnsServer)
                return
            }

            await ContainerRestartState.shared.markPendingRestart(id: nativeId)
            let backoffDelay = await ContainerRestartState.shared.nextBackoffDelayNanoseconds(
                id: nativeId, ranAtLeast10Seconds: executionDuration >= 10)
            try? await Task.sleep(nanoseconds: backoffDelay)

            guard await ContainerRestartState.shared.isCurrent(id: nativeId, generation: generation) else {
                await ContainerRestartState.shared.clearPendingRestart(id: nativeId)
                logger.info("restart-policy: aborting stale restart for \(nativeId) — a newer lifecycle has taken over")
                return
            }
            // A docker update or docker stop landing during the backoff sleep (up to
            // 60s) must cancel the restart decided under the old inputs.
            let policyAfterBackoff = await RestartPolicyOverrideStore.shared.get(id: eventId) ?? restartPolicy
            let stoppedDuringBackoff = await ContainerRestartState.shared.consumeExplicitlyStopped(id: nativeId)
            let stillWantsRestart =
                policyAfterBackoff.map {
                    restartDecision(
                        policy: $0, exitCode: code, exitCodeKnown: exitCodeKnown, attempt: nextAttemptNumber,
                        hasBeenManuallyStopped: explicitlyStopped || stoppedDuringBackoff)
                } ?? false
            guard stillWantsRestart else {
                await ContainerRestartState.shared.clearPendingRestart(id: nativeId)
                logger.info("restart-policy: aborting restart for \(nativeId) — policy or stop state changed during backoff")
                // It stays stopped after all, so its DNS goes as on any other exit (#579).
                await unregisterDNS(ifCurrent: generation, nativeId: nativeId, labels: labels, dnsServer: dnsServer)
                return
            }
            let restartedEpoch: Int
            let restartedGeneration: Int
            do {
                // Counts the attempt only if it launches: a concurrent /start or /restart
                // must not inflate RestartCount.
                var outcome: ContainerStartOutcome?
                for retriesLeft in (0..<5).reversed() where outcome == nil {
                    do {
                        outcome = try await client.startRun(id: nativeId, hexId: eventId, reason: .restartPolicy(after: generation))
                    } catch let error as StartStateUnknownError where retriesLeft > 0 {
                        // Nothing else would restart it.
                        logger.warning("restart-policy: retrying the restart of \(nativeId): \(error)")
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                }
                guard case .started(let started)? = outcome else {
                    await ContainerRestartState.shared.clearPendingRestart(id: nativeId)
                    logger.info("restart-policy: not restarting \(nativeId) — \(outcome.map { "\($0)" } ?? "")")
                    // An explicit stop leaves it stopped, without DNS as on any other exit (#579).
                    if outcome == .superseded {
                        await unregisterDNS(ifCurrent: generation, nativeId: nativeId, labels: labels, dnsServer: dnsServer)
                    }
                    return
                }
                restartedGeneration = started
                // A restart is a new run: it needs its own claim. The exit that triggered it
                // ended the previous run, whose observer keeps the claim it broadcast under, so
                // this must not join it — every restart after the first would go unreported.
                restartedEpoch = await DieEventOwnership.shared.beginRestartedRun(id: nativeId)
            } catch {
                let (error, codeGeneration) = ClientContainerError.unwrappingFailedStart(error)
                await ContainerRestartState.shared.clearPendingRestart(id: nativeId)
                logger.warning("restart-policy: failed to restart \(nativeId) (attempt \(nextAttemptNumber)): \(error)")
                // Its exit was reported above; staying stopped, it keeps no DNS aliases. A newer
                // lifecycle (a manual start) that took over keeps them, which may be why this
                // start failed (#579).
                let current = await ContainerRestartState.shared.isCurrent(id: nativeId, generation: generation)
                if let exitSnapshot, let codeGeneration {
                    await handleFailedStart(
                        container: exitSnapshot, codeGeneration: codeGeneration, client: client, stoppedRun: current,
                        logger: logger, dnsServer: dnsServer, broadcaster: broadcaster)
                } else {
                    await unregisterDNS(ifCurrent: generation, nativeId: nativeId, labels: labels, dnsServer: dnsServer)
                }
                return
            }
            await ContainerRestartState.shared.clearPendingRestart(id: nativeId)

            let restartedSnapshot = await ContainerStartRoute.performPostStartSetup(
                nativeId: nativeId, hexId: eventId, client: client, dnsServer: dnsServer, healthManager: healthManager, logger: logger
            )

            // Refresh the cache before broadcasting "start" so a listener that reacts to the
            // event by reading ContainerInfoCache always sees the restarted container's new IP.
            await ContainerStartRoute.armRestartObserver(
                nativeId: nativeId,
                eventId: eventId,
                image: image,
                name: name,
                labels: labels,
                ip: ContainerStartRoute.dnsAttachmentIP(in: restartedSnapshot),
                refreshCache: restartedSnapshot != nil,
                restartPolicy: restartPolicy,
                generation: restartedGeneration,
                runEpoch: restartedEpoch,
                broadcaster: broadcaster,
                dnsServer: dnsServer,
                healthManager: healthManager,
                client: client,
                logger: logger
            )
            if let snap = restartedSnapshot ?? exitSnapshot {
                await VolumeMountEvents.broadcastMounts(for: snap, containerId: eventId, broadcaster: broadcaster)
            }
            await broadcaster.broadcast(
                DockerEvent.simpleEvent(id: eventId, type: "container", status: "start", image: image, name: name, labels: labels)
            )
        }
    }

    /// Whether `error`, or any error it wraps (e.g. a failed bootstrap), is a not-found.
    static func isNotFound(_ error: any Error) -> Bool {
        if case ClientContainerError.notFound = error { return true }
        return ContainerizationError.hasCode(.notFound, in: error)
    }

    /// What moby does after a failed start (of `/start`, `/restart` or a restart-policy
    /// restart), whose exit code the launch recorded: remove an `AutoRemove` container. Apple
    /// Container removes one only after it ran, so `docker run --rm` would wait forever.
    ///
    /// `codeGeneration`: the exit-code generation the launch opened. `stoppedRun`: the start followed a run's end
    /// (`/restart`, restart policy), so this path drops its aliases. Returns false if a newer
    /// start took over. Holds the container's gate, so that none does meanwhile.
    @discardableResult
    static func handleFailedStart(
        container: ContainerSnapshot,
        codeGeneration: Int,
        client: ClientContainerProtocol,
        stoppedRun: Bool = false,
        logger: Logger,
        dnsServer: SocktainerDNSServer?,
        broadcaster: EventBroadcaster?
    ) async -> Bool {
        await ContainerLifecycleGate.shared.serialized(id: container.id) {
            await cleanUpFailedStart(
                container: container, codeGeneration: codeGeneration, client: client, stoppedRun: stoppedRun, logger: logger,
                dnsServer: dnsServer, broadcaster: broadcaster)
        }
    }

    private static func cleanUpFailedStart(
        container: ContainerSnapshot, codeGeneration: Int, client: ClientContainerProtocol, stoppedRun: Bool, logger: Logger,
        dnsServer: SocktainerDNSServer?, broadcaster: EventBroadcaster?
    ) async -> Bool {
        let hexId = DockerContainerID.hexId(for: container)
        let labels = LabelNormalization.restore(container.configuration.labels)
        if await ContainerExitCodeStore.shared.currentGeneration(id: container.id) != codeGeneration {
            // A newer start owns the container, its aliases and its --rm mark.
            return false
        }
        // It stays stopped, so it keeps no DNS aliases.
        if stoppedRun { await unregisterDNSAfterExit(nativeId: container.id, labels: labels, dnsServer: dnsServer) }
        // No exit observer was armed for a start that failed, so this path owns the mark. The
        // recorded option decides when there is one, so only one request removes it and emits
        // `destroy`; the cache mark goes too, so exit observers leave it alone.
        let claim = await PreStartInjectionStore.shared.claimAutoRemove(containerId: container.id, hexId: hexId)
        if claim == .taken { return true }
        // A mark an earlier creation under the name left behind is dropped, not acted on.
        let markId = claim == .nameReused ? hexId : container.id
        let marked = await ContainerInfoCache.shared.consumeAutoRemove(id: markId, nativeId: container.id) == hexId
        let recorded = claim == .claimed
        guard marked || recorded else { return true }
        do {
            // By its Docker ID: another container may have the name by now.
            try await client.delete(id: hexId)
        } catch ClientContainerError.notFound {
            // Already gone (a failed pre-start rebuild deletes it first): clean up anyway.
        } catch {
            // The native delete may have succeeded before a later cleanup step threw.
            if await Self.lookup(hexId, client: client) != .gone {
                logger.warning("Failed to remove --rm container \(container.id) after its start failed: \(error)")
                // Give the claims back: its exit observers claim it later. The mark too when an
                // observer took it while this path held the claim. The claim first, so an observer
                // taking the mark finds it free.
                if recorded { await PreStartInjectionStore.shared.releaseAutoRemoveClaim(hexId: hexId) }
                await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: container.id)
                return true
            }
        }
        // It was not running. Keeps the code the launch recorded, if any.
        _ = await ContainerExitCodeStore.shared.recordFailedStart(
            id: container.id, code: unknownExitCode, generation: codeGeneration, alias: hexId)
        await ContainerAutoRemoveCleanup.perform(
            hexId: hexId,
            nativeId: container.id,
            fallbackImage: container.configuration.image.reference,
            fallbackLabels: labels,
            dnsServer: dnsServer,
            broadcaster: broadcaster
        )
        return true
    }

    @discardableResult
    static func handleFailedStart(
        container: ContainerSnapshot, codeGeneration: Int, client: ClientContainerProtocol, stoppedRun: Bool = false, req: Request
    ) async -> Bool {
        await handleFailedStart(
            container: container, codeGeneration: codeGeneration, client: client, stoppedRun: stoppedRun, logger: req.logger,
            dnsServer: req.application.storage[SocktainerDNSServerKey.self],
            broadcaster: req.application.storage[EventBroadcasterKey.self])
    }

    /// `present` also when the lookup failed for another reason.
    enum Presence { case present, gone }

    static func lookup(_ id: String, client: ClientContainerProtocol) async -> Presence {
        do {
            return try await client.getContainer(id: id) == nil ? .gone : .present
        } catch ClientContainerError.notFound {
            return .gone
        } catch {
            return .present
        }
    }

    /// moby's `exitUnknown`.
    static let unknownExitCode: Int32 = 128

    /// moby's exit code for a container whose start failed: 127 when the executable is
    /// missing or a mount is not a directory, 126 when it may not be run, 128 otherwise. vmexec reports a missing
    /// executable as "failed to find target executable".
    static func startFailureExitCode(_ error: any Error) -> Int32 {
        let message = String(describing: error).lowercased()
        let missing = ["failed to find target executable", "executable file not found", "no such file or directory", "not a directory"]
        if missing.contains(where: message.contains) { return 127 }
        if message.contains("permission denied") { return 126 }
        return unknownExitCode
    }

    /// The start error as the daemon reports it. The docker CLI exits 127 only when the message
    /// says "executable file not found" or "no such file or directory", so add that wording.
    static func startFailureReason(_ error: any Error, action: String = "start") -> String {
        let reason = "Failed to \(action) container: \(error)"
        let lowered = reason.lowercased()
        if lowered.contains("not a directory") {
            return reason
                + ": Are you trying to mount a directory onto a file (or vice-versa)? Check if the specified host path exists and is the expected type"
        }
        guard startFailureExitCode(error) == 127,
            !["executable file not found", "no such file or directory"].contains(where: lowered.contains)
        else { return reason }
        return reason + ": executable file not found"
    }

    /// Refreshes `ContainerInfoCache` (when `refreshCache` is true) and arms `observeExit`
    /// to watch the container's next exit. Shared by `/start`, `/restart`, and the internal
    /// restart-policy restart so all three leave the same cache/observer state behind.
    static func armRestartObserver(
        nativeId: String,
        eventId: String,
        image: String,
        name: String,
        labels: [String: String],
        ip: String?,
        refreshCache: Bool,
        restartPolicy: RestartPolicy?,
        generation: Int,
        runEpoch: Int,
        broadcaster: EventBroadcaster,
        dnsServer: SocktainerDNSServer?,
        healthManager: HealthCheckManager?,
        client: ClientContainerProtocol,
        logger: Logger
    ) async {
        if refreshCache {
            await ContainerInfoCache.shared.set(hexId: eventId, nativeId: nativeId, image: image, labels: labels, ip: ip)
        }

        // Reserve the `die` event before the process can exit: the attach route's exit monitor
        // emits it for containers nothing else observes, and it must defer to this observer,
        // whose event carries execDuration and the post-start labels. A newer /start replaces
        // this reservation, keeping the obligation on the observer that stays current.
        await DieEventOwnership.shared.reserveForStart(id: nativeId, epoch: runEpoch, generation: generation)

        ContainerStartRoute.observeExit(
            nativeId: nativeId, eventId: eventId, image: image, name: name, labels: labels,
            broadcaster: broadcaster, dnsServer: dnsServer, healthManager: healthManager,
            restartPolicy: restartPolicy, client: client, logger: logger, generation: generation,
            runEpoch: runEpoch
        )
    }

    /// A running container whose network addresses aren't assigned yet. Not one that
    /// already exited or has no networks.
    static func awaitsAttachments(_ snapshot: ContainerSnapshot) -> Bool {
        snapshot.status == .running && snapshot.networks.isEmpty && !snapshot.configuration.networks.isEmpty
    }

    /// Waits briefly for the container's network IP, re-registers its DNS entries, and
    /// (re-)starts its healthcheck loop. Shared by the HTTP handler and the internal
    /// restart-policy restart, so both leave a restarted container's DNS/health state current.
    static func performPostStartSetup(
        nativeId: String,
        hexId: String,
        client: ClientContainerProtocol,
        dnsServer: SocktainerDNSServer?,
        healthManager: HealthCheckManager?,
        logger: Logger
    ) async -> ContainerSnapshot? {
        // Not one that took the name since, which is not this start's. Retry up to 5 times
        // (500 ms total): Apple Container may return the container before the vmnet IP
        // is assigned, leaving networks[] empty on the first fetch.
        var startedSnapshot = (try? await client.getContainer(hexId: hexId, nativeId: nativeId)) ?? nil
        if let snapshot = startedSnapshot, awaitsAttachments(snapshot) {
            for _ in 0..<5 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                do {
                    // Gone: a `--rm` container that already exited.
                    guard let refreshed = try await client.getContainer(hexId: hexId, nativeId: nativeId) else { break }
                    if !awaitsAttachments(refreshed) {
                        startedSnapshot = refreshed
                        break
                    }
                } catch {
                    // Retry a failed lookup.
                }
            }
        }

        if let dnsServer,
            let snapshot = startedSnapshot,
            !ClientContainerService.isDNSSidecar(snapshot)
        {
            // Register on every network that has a DNS forwarder sidecar — same reserved set
            // as sidecarNetwork. On reserved networks (default/bridge/host/none) there is no
            // forwarder so any registration would be unreachable; skip entirely if none of the
            // container's attachments qualify, rather than falling back to the first attachment.
            let cidrs = ContainerStartRoute.dnsAttachmentCIDRs(in: snapshot)
            if !cidrs.isEmpty {
                // The container name on every network; endpoint aliases and the Compose
                // service name only on the networks they were given for (#579); the
                // project-qualified "service.project" on every network.
                ContainerStartRoute.registerDNSNames(container: snapshot, dnsServer: dnsServer, logger: logger)
                let connected = ConnectedNetworkAliases.shared.all(nativeId: snapshot.id)
                if !connected.isEmpty, let primary = ContainerStartRoute.dnsAttachmentIP(in: snapshot) {
                    ConnectedNetworkAliases.shared.setOwner(nativeId: snapshot.id, ip: primary)
                }
                for name in connected {
                    dnsServer.register(hostname: name, ips: cidrs, container: snapshot.id)
                }
            }
        }

        // Kick off the healthcheck probe loop if a healthcheck label is set.
        // The label was JSON-encoded by the create route from body.Healthcheck.
        // Use snapshot.id (the native Apple Container name) as the HealthCheckManager key so
        // it matches the lookup in ContainerInspectRoute and ContainerListRoute, which read
        // health via container.id (the native name, not the hex digest).
        if let healthManager,
            let snapshot = startedSnapshot,
            let labelValue = snapshot.configuration.labels[HealthCheckManager.healthcheckLabel],
            let healthcheck = try? JSONDecoder().decode(HealthcheckConfig.self, from: Data(labelValue.utf8))
        {
            await healthManager.start(containerId: snapshot.id, config: healthcheck, container: snapshot)
        }

        return startedSnapshot
    }

    static func ensureDNSSidecarBeforeStart(for container: ContainerSnapshot, req: Request) async {
        guard container.status != .running,
            let dnsManager = req.application.storage[NetworkDNSManagerKey.self],
            let network = sidecarNetwork(
                configuredNetworks: container.configuration.networks.map { $0.network },
                roleLabel: container.configuration.labels[NetworkDNSManager.roleLabel],
                recorded: container.configuration.labels[NetworkScopedDNSNames.sidecarNetworkLabel]
            )
        else { return }
        do {
            _ = try await dnsManager.ensureDNSContainer(networkId: network)
        } catch {
            req.logger.warning("Could not ensure DNS sidecar for \(network) on start: \(error)")
        }
    }

    /// The network whose DNS sidecar to ensure before start: the one recorded at create
    /// (`NetworkScopedDNSNames.sidecarNetworkLabel`) while the container is still on it,
    /// else the first user-defined network.
    static func sidecarNetwork(configuredNetworks: [String], roleLabel: String?, recorded: String? = nil) -> String? {
        if roleLabel == NetworkDNSManager.dnsRole { return nil }
        if let recorded, !NetworkScopedDNSNames.isReserved(recorded), configuredNetworks.contains(recorded) { return recorded }
        let reserved: Set<String> = ["default", "bridge", "host", "none"]
        return configuredNetworks.first { !$0.isEmpty && !reserved.contains($0) }
    }

    /// The address that owns a container's DNS registrations — the first non-reserved
    /// network attachment, i.e. the first of `dnsAttachmentCIDRs`. Every cache/cleanup site
    /// (ContainerInfoCache.ip, ContainerDeleteRoute) must derive its IP the same way, or
    /// unregisterIfOwned's ownership check silently fails to match.
    static func dnsAttachmentIP(in snapshot: ContainerSnapshot?) -> String? {
        let reservedNetworks: Set<String> = ["default", "bridge", "host", "none"]
        return snapshot?.networks.first { !$0.network.isEmpty && !reservedNetworks.contains($0.network) }?
            .ipv4Address.address.description
    }

    /// Every non-reserved attachment as "address/prefix", in `dnsAttachmentIP` order. The
    /// prefix lets SocktainerDNSServer answer a multi-homed container's name with the
    /// address on the querying peer's own network.
    static func dnsAttachmentCIDRs(in snapshot: ContainerSnapshot?) -> [String] {
        let reservedNetworks: Set<String> = ["default", "bridge", "host", "none"]
        return (snapshot?.networks ?? [])
            .filter { !$0.network.isEmpty && !reservedNetworks.contains($0.network) }
            .map { $0.ipv4Address.description }
    }

    /// Re-registers a resumed container's DNS aliases (name, `socktainer.dns.names`,
    /// Compose service/project) — called once per still-running container when
    /// Socktainer starts, since SocktainerDNSServer's registry is in-memory and lost
    /// across daemon restarts. Uses dnsAttachmentCIDRs so a container whose first network
    /// attachment happens to be reserved (e.g. bridge) still gets re-registered on each
    /// named network, instead of being skipped entirely.
    static func registerDNSAliasesOnResume(container: ContainerSnapshot, dnsServer: SocktainerDNSServer, logger: Logger) {
        let cidrs = ContainerStartRoute.dnsAttachmentCIDRs(in: container)
        guard !cidrs.isEmpty else { return }
        registerDNSNames(container: container, dnsServer: dnsServer, logger: logger)
        logger.info("[dns] re-registered '\(container.id)' → \(cidrs.joined(separator: ", ")) on resume")
    }

    /// `unregisterDNSAfterExit`, unless a newer run than `generation` began. Holds the container's
    /// gate, so that none registers its names meanwhile.
    static func unregisterDNS(
        ifCurrent generation: Int, nativeId: String, labels: [String: String], dnsServer: SocktainerDNSServer?
    ) async {
        await ContainerLifecycleGate.shared.serialized(id: nativeId) {
            guard await ContainerRestartState.shared.isCurrent(id: nativeId, generation: generation) else { return }
            await unregisterDNSAfterExit(nativeId: nativeId, labels: labels, dnsServer: dnsServer)
        }
    }

    /// Unregisters a container's DNS names once it is staying stopped. Moby tears down a
    /// container's network sandbox, and its DNS resolution, on every exit that isn't
    /// restarted; an abandoned restart (cancelled during backoff, or a failed start) counts.
    static func unregisterDNSAfterExit(nativeId: String, labels: [String: String], dnsServer: SocktainerDNSServer?) async {
        guard let dnsServer else { return }
        let cached = await ContainerInfoCache.shared.get(id: nativeId)
        ContainerAliasCleanup.unregisterAllAliases(
            nativeId: nativeId,
            labels: cached?.labels ?? labels,
            cachedIP: cached?.ip,
            dnsServer: dnsServer
        )
    }

    /// Every non-reserved attachment as (network, "address/prefix"), in `dnsAttachmentCIDRs` order.
    static func dnsAttachments(in snapshot: ContainerSnapshot?) -> [(network: String, cidr: String)] {
        (snapshot?.networks ?? [])
            .filter { !NetworkScopedDNSNames.isReserved($0.network) }
            .map { (network: $0.network, cidr: $0.ipv4Address.description) }
    }

    /// Registers the names `NetworkScopedDNSNames.registrations` gives for `container`, all
    /// owned by its primary address so `unregisterIfOwned` removes them whichever networks
    /// each name was registered on.
    static func registerDNSNames(container: ContainerSnapshot, dnsServer: SocktainerDNSServer, logger: Logger) {
        let attachments = dnsAttachments(in: container)
        guard let owner = attachments.first?.cidr else { return }
        let registrations = NetworkScopedDNSNames.registrations(
            containerName: container.id,
            labels: container.configuration.labels,
            attachments: attachments
        )
        for registration in registrations {
            dnsServer.register(hostname: registration.hostname, ips: registration.cidrs, owner: owner, container: container.id)
            logger.info("[dns] registered '\(registration.hostname)' → \(registration.cidrs.joined(separator: ", "))")
        }
    }
}
