import ContainerResource
import Logging

/// Restores only instances that Socktainer owns or that explicitly opted into a
/// restart policy. A native name can be reused, so every decision uses its Docker ID.
///
/// Persistence itself lives in `ClientContainerService` and `RestartPolicyOverrideStore`:
/// every start/stop/exit that flows through the client records durable evidence, so this
/// pass only reads that evidence and re-arms the in-memory machinery — it wraps no client
/// and changes no route.
enum ContainerRestartRecovery {
    typealias ExitWaiter = @Sendable (String) async throws -> Int32

    enum SkipReason: String, Sendable {
        case sidecar
        case replacedOrRemoved
        case unmanaged
        case removalPending
        case startPending
        case missingStartEvidence
        case manuallyStopped
        case policyDoesNotRestore
        case missingExitEvidence
        case retryBudgetUnknown
        case retryBudgetExhausted
        case unsupportedStatus
        /// Another start launched or adopted the run, or an explicit stop came.
        case startedElsewhere
    }

    struct Skipped: Sendable {
        let id: String
        let reason: SkipReason
    }

    struct Failure: Sendable {
        let id: String
        let reason: String
    }

    struct Report: Sendable {
        var adopted: [String] = []
        var started: [String] = []
        var skipped: [Skipped] = []
        var failed: [Failure] = []
        var waitTasks: [Task<Void, Never>] = []
    }

    static func recover(
        client: any ClientContainerProtocol,
        store: RestartPolicyOverrideStore = .shared,
        broadcaster: EventBroadcaster,
        dnsServer: SocktainerDNSServer? = nil,
        healthManager: HealthCheckManager? = nil,
        enforcePolicies: Bool = true,
        logger: Logger,
        waitForExit: @escaping ExitWaiter = { try await ContainerInitExitWaiter.wait(nativeId: $0) }
    ) async -> Report {
        var report = Report()
        let containers: [ContainerSnapshot]
        do {
            containers = try await client.list(showAll: true, filters: [:])
        } catch {
            logger.error("restart-recovery: could not list containers: \(error)")
            report.failed.append(Failure(id: "*", reason: String(describing: error)))
            return report
        }

        for listed in containers {
            let hexId = DockerContainerID.hexId(for: listed)
            // Read before the state it decides on: a start since then supersedes recovery's.
            let seenGeneration = await ContainerRestartState.shared.currentGeneration(id: listed.id)
            do {
                if ClientContainerService.isDNSSidecar(listed) {
                    report.skipped.append(Skipped(id: hexId, reason: .sidecar))
                    continue
                }
                guard var container = try await client.getContainer(id: hexId),
                    DockerContainerID.hexId(for: container) == hexId,
                    !ClientContainerService.isDNSSidecar(container)
                else {
                    report.skipped.append(Skipped(id: hexId, reason: .replacedOrRemoved))
                    continue
                }
                let record = await store.lifecycle(id: hexId)
                // Without policies, only the containers started through this instance are
                // looked after, and none is restarted (`Application.enforcesRestartPolicies`).
                let policy =
                    enforcePolicies ? await store.get(id: hexId) ?? RestartPolicyManager.decode(from: container.configuration.labels) : nil
                guard record != nil || policy != nil else {
                    report.skipped.append(Skipped(id: hexId, reason: .unmanaged))
                    continue
                }
                guard record?.pendingAction != .remove else {
                    report.skipped.append(Skipped(id: hexId, reason: .removalPending))
                    continue
                }

                // The durable attempt count is the only one that survives this
                // daemon, and inspect reports the in-memory counter. Restore it
                // for every managed instance — including stopped ones recovery
                // leaves alone — so a skipped instance keeps the RestartCount it
                // had before the restart instead of reporting a fresh zero.
                await ContainerRestartState.shared.restoreAttempts(id: container.id, count: record?.restartAttempts ?? 0)

                if container.status == .running {
                    let run = try await ClientContainerService.adoptIfRunning(
                        id: container.id, hexId: hexId, store: store, waitForExit: waitForExit,
                        lookup: { try await client.getContainer(id: hexId) })
                    if let run {
                        // A stop that was still in flight when the daemon died keeps suppressing
                        // restart-policy enforcement on this adopted run's exit.
                        let observed = await store.lifecycle(id: hexId)
                        if observed?.manuallyStopped == true || observed?.pendingAction == .stop {
                            await ContainerRestartState.shared.markExplicitlyStopped(id: container.id)
                        }
                        await armObserver(
                            container: container, policy: policy, generation: run.generation,
                            runEpoch: await DieEventOwnership.shared.beginRun(id: container.id),
                            client: client, broadcaster: broadcaster,
                            dnsServer: dnsServer, healthManager: healthManager, logger: logger
                        )
                        report.waitTasks.append(run.exit)
                        report.adopted.append(hexId)
                        logger.info("restart-recovery: adopted running container \(container.id)")
                        continue
                    }
                    // It stopped since, or a start launched or adopted its run.
                    guard let current = try await client.getContainer(id: hexId), current.status == .stopped else {
                        report.skipped.append(Skipped(id: hexId, reason: .startedElsewhere))
                        continue
                    }
                    container = current
                }

                if let reason = stoppedSkipReason(status: container.status, record: record, policy: policy) {
                    await restoreStoppedExitCode(container: container, record: record)
                    report.skipped.append(Skipped(id: hexId, reason: reason))
                    logger.debug("restart-recovery: skipped \(container.id): \(reason.rawValue)")
                    continue
                }

                // The API is already serving while recovery runs, so a docker stop
                // or rm can land after the record was read at the top of this loop.
                // Re-read immediately before starting and honour the newer intent;
                // the remaining window between this check and client.start is
                // narrowed, not eliminated (the runtime call itself is not atomic).
                let latestRecord = await store.lifecycle(id: hexId)
                if let reason = stoppedSkipReason(status: container.status, record: latestRecord, policy: policy) {
                    await restoreStoppedExitCode(container: container, record: latestRecord)
                    report.skipped.append(Skipped(id: hexId, reason: reason))
                    logger.info("restart-recovery: skipped \(container.id): \(reason.rawValue) (intent changed during recovery)")
                    continue
                }

                // First, so a failed start keeps the code.
                await restoreStoppedExitCode(container: container, record: latestRecord)
                // The Engine keeps the persisted retry count across a daemon restart: this
                // start spends one unit of an `on-failure` budget instead of resetting it.
                let attempts = policy?.Name == "on-failure" ? (latestRecord?.restartAttempts).map { $0 + 1 } ?? 0 : 0
                let outcome = try await client.startRun(
                    id: container.id, hexId: hexId, reason: .recovery(after: seenGeneration, attempts: attempts))
                guard case .started(let generation) = outcome else {
                    report.skipped.append(Skipped(id: hexId, reason: .startedElsewhere))
                    logger.info("restart-recovery: skipped \(container.id): \(outcome)")
                    continue
                }
                let runEpoch = await DieEventOwnership.shared.beginRun(id: container.id)
                let started = await ContainerStartRoute.performPostStartSetup(
                    nativeId: container.id, hexId: hexId, client: client, dnsServer: dnsServer, healthManager: healthManager, logger: logger
                )
                let snapshot = started ?? container
                await armObserver(
                    container: snapshot, policy: policy, generation: generation, runEpoch: runEpoch,
                    client: client, broadcaster: broadcaster,
                    dnsServer: dnsServer, healthManager: healthManager, logger: logger
                )
                await VolumeMountEvents.broadcastMounts(for: snapshot, containerId: hexId, broadcaster: broadcaster)
                await broadcaster.broadcast(DockerEvent.containerEvent("start", container: snapshot))
                report.started.append(hexId)
                logger.info("restart-recovery: started \(container.id)")
            } catch {
                report.failed.append(Failure(id: hexId, reason: String(describing: error)))
                logger.error("restart-recovery: failed for \(listed.id): \(error)")
            }
        }
        return report
    }

    private enum RecoveryError: Error {
        case invalidExitCode
    }

    /// Repopulates `ContainerExitCodeStore` for a stopped container that recovery leaves
    /// down, so `docker inspect` (`ContainerInspectRoute`) and `docker wait` report the
    /// persisted exit code instead of `0`. Unknown sentinel codes (`< 0`) stay absent.
    private static func restoreStoppedExitCode(container: ContainerSnapshot, record: RestartLifecycleRecord?) async {
        guard container.status == .stopped, let exitCode = record?.lastExitCode, exitCode >= 0 else { return }
        await ContainerExitCodeStore.shared.restore(id: container.id, code: exitCode)
    }

    private static func stoppedSkipReason(
        status: RuntimeStatus, record: RestartLifecycleRecord?, policy: RestartPolicy?
    ) -> SkipReason? {
        guard status == .stopped else { return .unsupportedStatus }
        if record?.pendingAction == .start { return .startPending }
        guard record?.hasStarted == true else { return .missingStartEvidence }
        switch policy?.Name {
        case "always":
            // The Engine restores `always` after a daemon restart even when the
            // instance was manually stopped before it: the restart manager is
            // recreated on startup and its cancellation is in-memory only.
            return nil
        case "unless-stopped":
            if record?.manuallyStopped == true || record?.pendingAction == .stop {
                return .manuallyStopped
            }
            return nil
        case "on-failure":
            // The Engine also restores a manually stopped `on-failure` instance
            // after a daemon restart when its durable final exit code is
            // non-zero and retry budget remains: the in-memory stop cancellation
            // does not survive the restart either. A missing exit fact, or the
            // wait-failure sentinel, means the real code is unknown — an unknown
            // code must never be read as a failure and force a start (legacy
            // records and unrecorded exits stay down).
            guard let exitCode = record?.lastExitCode, exitCode >= 0 else {
                return .missingExitEvidence
            }
            guard exitCode != 0 else { return .policyDoesNotRestore }
            let maxRetries = policy?.MaximumRetryCount ?? 0
            if maxRetries <= 0 { return nil }
            // A bounded budget that cannot be reconstructed must not be spent blind.
            guard let completedAttempts = record?.restartAttempts else { return .retryBudgetUnknown }
            guard completedAttempts + 1 <= maxRetries else { return .retryBudgetExhausted }
            return nil
        default:
            return .policyDoesNotRestore
        }
    }

    private static func armObserver(
        container: ContainerSnapshot, policy: RestartPolicy?, generation: Int, runEpoch: Int,
        client: any ClientContainerProtocol, broadcaster: EventBroadcaster,
        dnsServer: SocktainerDNSServer?, healthManager: HealthCheckManager?, logger: Logger
    ) async {
        await ContainerStartRoute.armRestartObserver(
            nativeId: container.id, eventId: DockerContainerID.hexId(for: container),
            image: container.configuration.image.reference, name: container.id,
            labels: LabelNormalization.restore(container.configuration.labels),
            ip: ContainerStartRoute.dnsAttachmentIP(in: container), refreshCache: true,
            restartPolicy: policy, generation: generation, runEpoch: runEpoch,
            broadcaster: broadcaster, dnsServer: dnsServer, healthManager: healthManager,
            client: client, logger: logger
        )
    }

    static func observeExistingProcess(
        nativeId: String, hexId: String, codeGeneration: Int,
        logger: Logger, waitForExit: @escaping ExitWaiter
    ) -> Task<Void, Never> {
        Task {
            let code: Int32
            do {
                try Task.checkCancellation()
                code = try await waitForExit(nativeId)
                try Task.checkCancellation()
                guard code >= 0 else { throw RecoveryError.invalidExitCode }
            } catch {
                if Task.isCancelled {
                    logger.debug("restart-recovery: cancelled exit wait for \(nativeId)")
                } else {
                    logger.error("restart-recovery: exit wait failed for \(nativeId): \(error)")
                }
                // Apple discards historical init exit codes after teardown. Retrying
                // by container name could observe a different run, so fail visibly.
                // Cancellation also wakes the armed observer; otherwise its checked
                // continuation would outlive the only producer that could resume it.
                await ContainerExitCodeStore.shared.set(
                    id: nativeId, code: ContainerExitCodeStore.waitFailureSentinel, generation: codeGeneration)
                return
            }
            // A newer run's record is not this run's to change.
            guard await ContainerExitCodeStore.shared.set(id: nativeId, code: code, generation: codeGeneration) else { return }
            // Commit the real final exit code durably: the recovery decision for a
            // stopped instance needs it to survive this daemon. A failed write only
            // degrades a later recovery to a conservative skip, never to a restart
            // on an invented code.
            do {
                try await RestartPolicyOverrideStore.shared.recordExit(id: hexId, code: code)
            } catch {
                logger.error("restart-recovery: could not persist the final exit code for \(hexId): \(error)")
            }
        }
    }
}
