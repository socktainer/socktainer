import ContainerAPIClient
import ContainerResource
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

            let query = try req.query.decode(ContainerStartQuery.self)
            let detachKeys = query.detachKeys

            let preStartSnapshot: ContainerSnapshot?
            do {
                preStartSnapshot = try await client.getContainer(id: id)
            } catch ClientContainerError.notFound {
                throw Abort(.notFound, reason: "No such container: \(id)")
            } catch ClientContainerError.ambiguousId(let reference, let matches) {
                let matchList = matches.joined(separator: ", ")
                throw Abort(.badRequest, reason: "ambiguous container reference \(reference): matches \(matchList)")
            }

            let runEpoch: Int
            do {
                guard let container = preStartSnapshot else {
                    throw Abort(.notFound, reason: "No such container: \(id)")
                }

                await ContainerRestartState.shared.reset(id: container.id)

                await ContainerStartRoute.ensureDNSSidecarBeforeStart(for: container, req: req)

                // If container is already running, return success (Docker CLI behavior)
                if container.status == .running {
                    req.logger.debug("Container \(id) is already running")
                    // Joins the run the attach route opened rather than starting a new one:
                    // `docker run` bootstraps through attach and then starts, and both observers
                    // must land on the same run for one of them to lose.
                    runEpoch = await DieEventOwnership.shared.beginRun(id: container.id)
                } else {
                    // Try to start the container
                    try await client.start(id: id, detachKeys: detachKeys)
                    // Executing now, and this request caused it: open a run so the exit is
                    // claimable.
                    runEpoch = await DieEventOwnership.shared.beginRun(id: container.id)
                    req.logger.debug("Started container \(id)")
                }

            } catch ClientContainerError.removedBeforeStart {
                throw Abort(.notFound, reason: "No such container: \(id)")
            } catch {
                // Started anyway: by another request that won the race, or despite the error
                // (`handleFailedStart` finds the container running).
                var isAlreadyRunning = isBenignStartRace(error)
                if !isAlreadyRunning, let container = preStartSnapshot {
                    isAlreadyRunning =
                        await ContainerStartRoute.handleFailedStart(container: container, error: error, client: client, req: req) == .running
                }

                guard isAlreadyRunning else {
                    req.logger.error("Failed to start container \(id): \(error)")
                    throw Abort(.internalServerError, reason: ContainerStartRoute.startFailureReason(error))
                }
                req.logger.debug("Container \(id) was already running or bootstrapped")
                // Started by whoever won the race — the attach path — so join its run.
                runEpoch = await DieEventOwnership.shared.beginRun(id: preStartSnapshot?.id ?? id)
            }

            let startedSnapshot = await ContainerStartRoute.performPostStartSetup(
                id: id,
                client: client,
                dnsServer: req.application.storage[SocktainerDNSServerKey.self],
                healthManager: req.application.storage[HealthCheckManagerKey.self],
                logger: req.logger
            )

            let metadataSnapshot = startedSnapshot ?? preStartSnapshot
            // Derive the canonical 64-char Docker ID once here so the cache and all
            // lifecycle events use the same stable id the create event returned.
            let eventId = metadataSnapshot.map { DockerContainerID.hexId(for: $0) } ?? id
            if let snap = metadataSnapshot {
                // Store under canonical hexId so later lookups by the Docker hex ID always
                // hit, regardless of whether /start was called by name or short ID.
                let containerIP = ContainerStartRoute.dnsAttachmentIP(in: startedSnapshot)
                await ContainerInfoCache.shared.set(
                    hexId: eventId,
                    nativeId: snap.id,
                    image: snap.configuration.image.reference,
                    labels: LabelNormalization.restore(snap.configuration.labels),
                    ip: containerIP
                )
            }

            guard let broadcaster = req.application.storage[EventBroadcasterKey.self] else {
                return .noContent
            }

            // moby logs per-volume "mount" events while setting up the container's mounts,
            // before the "start" event (daemon/volumes_unix.go). Same pragmatism as the
            // ungated "start" below: a redundant /start re-emits them.
            if let snap = metadataSnapshot {
                await VolumeMountEvents.broadcastMounts(for: snap, containerId: eventId, broadcaster: broadcaster)
            }

            // Emit "start" on every successful /start. We intentionally do NOT gate this on
            // "did this call transition the container to running": for a foreground `docker run`,
            // the attach route bootstraps and starts the container BEFORE /start is invoked, so
            // /start sees it already running — indistinguishable from a redundant `docker start`.
            // Gating dropped the start (and die) events for the common `docker run` case, so we
            // accept a possible extra event on the rare redundant `docker start` instead.
            let event = DockerEvent.simpleEvent(
                id: eventId,
                type: "container",
                status: "start",
                image: metadataSnapshot?.configuration.image.reference ?? "",
                name: metadataSnapshot?.id ?? id,
                labels: LabelNormalization.restore(metadataSnapshot?.configuration.labels ?? [:])
            )
            await broadcaster.broadcast(event)

            // Observe the container process exit to fire the "die" event.
            // Runs as a detached background task — the start route returns immediately.
            if let snap = metadataSnapshot {
                let restartPolicy = RestartPolicyManager.decode(from: snap.configuration.labels)
                let generation = await ContainerRestartState.shared.currentGeneration(id: snap.id)
                await ContainerStartRoute.armRestartObserver(
                    nativeId: snap.id,
                    eventId: eventId,
                    image: snap.configuration.image.reference,
                    name: snap.id,
                    labels: LabelNormalization.restore(snap.configuration.labels),
                    ip: ContainerStartRoute.dnsAttachmentIP(in: startedSnapshot),
                    refreshCache: false,
                    restartPolicy: restartPolicy,
                    generation: generation,
                    runEpoch: runEpoch,
                    broadcaster: broadcaster,
                    dnsServer: req.application.storage[SocktainerDNSServerKey.self],
                    healthManager: req.application.storage[HealthCheckManagerKey.self],
                    client: client,
                    logger: req.logger
                )
            }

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
            guard await ContainerRestartState.shared.isCurrent(id: nativeId, generation: generation) else {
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
                    guard await ContainerRestartState.shared.isCurrent(id: nativeId, generation: generation) else {
                        return
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard await ContainerRestartState.shared.isCurrent(id: nativeId, generation: generation) else {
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
                await ContainerRestartState.shared.reset(id: nativeId, unlessStartedSince: generation)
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

            await ContainerRestartState.shared.markPendingRestart(id: nativeId, unlessStartedSince: generation)
            let backoffDelay = await ContainerRestartState.shared.nextBackoffDelayNanoseconds(
                id: nativeId, ranAtLeast10Seconds: executionDuration >= 10)
            try? await Task.sleep(nanoseconds: backoffDelay)

            guard await ContainerRestartState.shared.isCurrent(id: nativeId, generation: generation) else {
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
                await ContainerRestartState.shared.clearPendingRestart(id: nativeId, unlessStartedSince: generation)
                logger.info("restart-policy: aborting restart for \(nativeId) — policy or stop state changed during backoff")
                // It stays stopped after all, so its DNS goes as on any other exit (#579).
                if await ContainerRestartState.shared.isCurrent(id: nativeId, generation: generation) {
                    await unregisterDNSAfterExit(nativeId: nativeId, labels: labels, dnsServer: dnsServer)
                }
                return
            }
            // Record the attempt only once we're actually about to restart — a concurrent
            // /start or /restart landing during the backoff sleep above must not inflate
            // RestartCount for a restart that the generation check just aborted.
            let attempt = await ContainerRestartState.shared.nextAttempt(id: nativeId)
            let restartedEpoch: Int
            do {
                try await client.start(id: nativeId, detachKeys: nil)
                // A restart is a new run: it needs its own claim. The exit that triggered it
                // ended the previous run, whose observer keeps the claim it broadcast under, so
                // this must not join it — every restart after the first would go unreported.
                restartedEpoch = await DieEventOwnership.shared.beginRestartedRun(id: nativeId)
            } catch ClientContainerError.removedBeforeStart {
                await ContainerRestartState.shared.clearPendingRestart(id: nativeId, unlessStartedSince: generation)
                logger.info("restart-policy: aborting restart for \(nativeId) — it was removed meanwhile")
                return
            } catch {
                await ContainerRestartState.shared.clearPendingRestart(id: nativeId, unlessStartedSince: generation)
                logger.warning("restart-policy: failed to restart \(nativeId) (attempt \(attempt)): \(error)")
                // Its exit was reported above; staying stopped, it keeps no DNS aliases. A newer
                // lifecycle (a manual start) that took over keeps them, which may be why this
                // start failed (#579).
                let current = await ContainerRestartState.shared.isCurrent(id: nativeId, generation: generation)
                if let exitSnapshot {
                    await handleFailedStart(
                        container: exitSnapshot, error: error, client: client, stoppedRun: current, logger: logger,
                        dnsServer: dnsServer, broadcaster: broadcaster)
                } else if current {
                    await unregisterDNSAfterExit(nativeId: nativeId, labels: labels, dnsServer: dnsServer)
                }
                return
            }
            await ContainerRestartState.shared.clearPendingRestart(id: nativeId, unlessStartedSince: generation)

            let restartedSnapshot = await ContainerStartRoute.performPostStartSetup(
                id: nativeId, client: client, dnsServer: dnsServer, healthManager: healthManager, logger: logger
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
                generation: generation,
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

    enum FailedStartOutcome {
        /// The container runs, so the start succeeded after all.
        case running
        /// Not seen running, but its stopping run or another start owns it. The start still failed.
        case leftAlone
        case handled
    }

    /// What moby does after a failed start (of `/start`, `/restart` or a restart-policy
    /// restart): record the exit code, so a waiting client returns at once, and remove an
    /// `AutoRemove` container. Apple Container removes one only after it ran, so
    /// `docker run --rm` would wait forever.
    ///
    /// `stoppedRun`: the start followed a run's end (`/restart`, restart policy), so this path
    /// drops its aliases.
    @discardableResult
    static func handleFailedStart(
        container: ContainerSnapshot,
        error: any Error,
        client: ClientContainerProtocol,
        stoppedRun: Bool = false,
        logger: Logger,
        dnsServer: SocktainerDNSServer?,
        broadcaster: EventBroadcaster?
    ) async -> FailedStartOutcome {
        let hexId = DockerContainerID.hexId(for: container)
        let labels = LabelNormalization.restore(container.configuration.labels)
        // Read first, so a concurrent start that succeeds (and opens a new generation) wins.
        let generation = await ContainerExitCodeStore.shared.currentGeneration(id: container.id)
        // An error the "already running" check missed can leave the container running, and a
        // stopping one has a run whose recorder still owns its code. A stopped run's recorder
        // no longer does (`/restart` reset it), and a start that failed after booting it began
        // none, so its stop is waited for (2s at most).
        var presence = await Self.lookup(container.id, client: client)
        let bootedWithoutRun = await ContainerExitCodeStore.shared.bootedWithoutRun(id: container.id, generation: generation)
        let noRun = stoppedRun || bootedWithoutRun
        if noRun {
            for _ in 0..<20 where presence == .stopping {
                try? await Task.sleep(nanoseconds: 100_000_000)
                presence = await Self.lookup(container.id, client: client)
            }
        }
        if presence == .running { return .running }
        if presence == .stopping && !noRun { return .leftAlone }
        let code = startFailureExitCode(error)
        if stoppedRun && code == unknownExitCode {
            // Only a generic failure keeps an earlier code, so only it waits for the stopped
            // run's, which may still be on its way (2s at most).
            for _ in 0..<20 {
                if await ContainerExitCodeStore.shared.earlierCodeSettled(id: container.id, generation: generation) { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        guard
            let recordedCode = await ContainerExitCodeStore.shared.recordFailedStart(
                id: container.id, code: code, generation: generation)
        else {
            // A newer start owns the container, its aliases and its --rm mark.
            return .leftAlone
        }
        // Survives a daemon restart, as a run's exit code does.
        try? await RestartPolicyOverrideStore.shared.recordExit(id: hexId, code: recordedCode)
        if stoppedRun, let dnsServer {
            // It stays stopped, so it keeps no DNS aliases.
            let cached = await ContainerInfoCache.shared.get(id: container.id)
            ContainerAliasCleanup.unregisterAllAliases(
                nativeId: container.id, labels: cached?.labels ?? labels, cachedIP: cached?.ip, dnsServer: dnsServer)
        }
        // No exit observer was armed for a start that failed, so this path owns the mark. The
        // recorded option decides when there is one, so only one request removes it and emits
        // `destroy`; the cache mark goes too, so exit observers leave it alone.
        let claim = await PreStartInjectionStore.shared.claimAutoRemove(containerId: container.id, hexId: hexId)
        if claim == .taken { return .handled }
        // A mark another creation under the name left behind is dropped, not acted on.
        let marked =
            await ContainerInfoCache.shared.consumeAutoRemove(id: container.id, nativeId: container.id) == hexId
        let recorded = claim == .claimed
        guard marked || recorded else { return .handled }
        do {
            try await client.delete(id: container.id)
        } catch ClientContainerError.notFound {
            // Already gone (a failed pre-start rebuild deletes it first): clean up anyway.
            try? await PreStartInjectionStore.shared.clear(containerId: container.id)
        } catch {
            // The native delete may have succeeded before a later cleanup step threw.
            if await Self.lookup(container.id, client: client) != .gone {
                logger.warning("Failed to remove --rm container \(container.id) after its start failed: \(error)")
                // Give the claims back: its exit observers claim it later. The mark too when an
                // observer took it while this path held the claim. The claim first, so an observer
                // taking the mark finds it free.
                if recorded { await PreStartInjectionStore.shared.releaseAutoRemoveClaim(hexId: hexId) }
                await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: container.id)
                return .handled
            }
        }
        await ContainerAutoRemoveCleanup.perform(
            hexId: hexId,
            nativeId: container.id,
            fallbackImage: container.configuration.image.reference,
            fallbackLabels: labels,
            dnsServer: dnsServer,
            broadcaster: broadcaster
        )
        return .handled
    }

    @discardableResult
    static func handleFailedStart(
        container: ContainerSnapshot, error: any Error, client: ClientContainerProtocol, stoppedRun: Bool = false, req: Request
    ) async -> FailedStartOutcome {
        await handleFailedStart(
            container: container, error: error, client: client, stoppedRun: stoppedRun, logger: req.logger,
            dnsServer: req.application.storage[SocktainerDNSServerKey.self],
            broadcaster: req.application.storage[EventBroadcasterKey.self])
    }

    /// `present`: stopped, or the lookup failed for another reason.
    enum Presence { case running, stopping, present, gone }

    static func lookup(_ id: String, client: ClientContainerProtocol) async -> Presence {
        do {
            guard let snapshot = try await client.getContainer(id: id) else { return .gone }
            switch snapshot.status {
            case .running: return .running
            case .stopping: return .stopping
            default: return .present
            }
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

        // A restart's internal stop step (ClientContainerService.restart) marks the container
        // explicitly-stopped; clear it here so the new observer doesn't mistake a manual
        // restart for a stop that should suppress restart-policy enforcement on the next exit.
        _ = await ContainerRestartState.shared.consumeExplicitlyStopped(id: nativeId)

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

    /// Waits briefly for the container's network IP, re-registers its DNS entries, and
    /// (re-)starts its healthcheck loop. Shared by the HTTP handler and the internal
    /// restart-policy restart, so both leave a restarted container's DNS/health state current.
    static func performPostStartSetup(
        id: String,
        client: ClientContainerProtocol,
        dnsServer: SocktainerDNSServer?,
        healthManager: HealthCheckManager?,
        logger: Logger
    ) async -> ContainerSnapshot? {
        // Resolve through getContainer: clients commonly start containers by the hex ID
        // returned from create, which the native lookup rejects. Retry up to 5 times
        // (500 ms total): Apple Container may return the container before the vmnet IP
        // is assigned, leaving networks[] empty on the first fetch.
        var startedSnapshot = (try? await client.getContainer(id: id)) ?? nil
        if startedSnapshot?.networks.isEmpty == true {
            for _ in 0..<5 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if let refreshed = try? await client.getContainer(id: id),
                    !refreshed.networks.isEmpty
                {
                    startedSnapshot = refreshed
                    break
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
        // Reuse startedSnapshot (already resolved via client.getContainer, which handles
        // hex IDs) rather than calling ContainerClient().get(id:) directly — the raw call
        // would fail when the client sends the hex digest instead of the Apple Container name.
        // Use snapshot.id (the native Apple Container name) as the HealthCheckManager key so
        // it matches the lookup in ContainerInspectRoute and ContainerListRoute, which read
        // health via container.id (the native name, not the hex digest).
        if let healthManager,
            let snapshot = startedSnapshot,
            let labelValue = snapshot.configuration.labels[HealthCheckManager.healthcheckLabel],
            let healthcheck = try? JSONDecoder().decode(HealthcheckConfig.self, from: Data(labelValue.utf8))
        {
            await healthManager.start(containerId: snapshot.id, config: healthcheck)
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
