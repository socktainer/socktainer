import ContainerAPIClient
import ContainerResource
import ContainerizationError
import Foundation
import Logging

// Stores the exit code for each container's init process once it terminates.
// Both ClientContainerService.start() and the stdin-attach bootstrap path
// call process.wait() concurrently; whichever path runs will record the code
// here so ContainerWaitRoute can return the real exit status.
actor ContainerExitCodeStore {
    static let shared = ContainerExitCodeStore()

    /// An exit code and the generation of the run it ended.
    private struct Exit {
        let generation: Int
        let code: Int32
        let at = Date()
    }

    private var generations: [String: Int] = [:]
    /// The latest run's exit known; an earlier generation's until the current run ends.
    private var exits: [String: Exit] = [:]
    /// The generation of the run last launched or adopted.
    private var runs: [String: Int] = [:]
    /// The first generation of a container that reuses a deleted one's name.
    private var firstGenerations: [String: Int] = [:]
    /// Those awaiting an exit of a generation from `since` on.
    private var waiters: [String: [(since: Int, continuation: CheckedContinuation<Int32, Never>)]] = [:]

    /// Returns the current exit-code generation token for `id`.
    func currentGeneration(id: String) -> Int {
        generations[id, default: 0]
    }

    /// Records the exit of the run of `generation`. Returns whether that run is the current one;
    /// a replaced run's code only reaches those who waited for it, and a failed start (`lastCode`).
    /// `alias` gets the current run's code too.
    @discardableResult
    func set(id: String, code: Int32, generation: Int, alias: String? = nil) -> Bool {
        guard generation == currentGeneration(id: id) else {
            if generation >= firstGenerations[id, default: 0], generation > exits[id]?.generation ?? -1 {
                record(id: id, Exit(generation: generation, code: code))
            }
            return false
        }
        set(id: id, code: code)
        if let alias { set(id: alias, code: code) }
        return true
    }

    func set(id: String, code: Int32) {
        record(id: id, Exit(generation: currentGeneration(id: id), code: code))
    }

    private func record(id: String, _ exit: Exit) {
        exits[id] = exit
        // Resume anyone awaiting this container's exit code (e.g. the die-event observer),
        // delivering the authoritative recorded value rather than a timed-poll fallback.
        guard let waiting = waiters.removeValue(forKey: id) else { return }
        let left = waiting.filter { $0.since > exit.generation }
        if !left.isEmpty { waiters[id] = left }
        for waiter in waiting where waiter.since <= exit.generation { waiter.continuation.resume(returning: exit.code) }
    }

    /// The current run's code.
    func get(id: String) -> Int32? {
        get(id: id, since: currentGeneration(id: id))
    }

    /// The code of a run of generation `since` (`waitBaseline`) or later.
    func get(id: String, since: Int) -> Int32? {
        exits[id].flatMap { $0.generation >= since ? $0.code : nil }
    }

    /// The generation from which on an exit answers a wait beginning now: a run a new start
    /// replaces meanwhile still does. `next-exit` skips a code already recorded.
    func waitBaseline(id: String, nextExit: Bool) -> Int {
        currentGeneration(id: id) + (nextExit && get(id: id) != nil ? 1 : 0)
    }

    /// The last run's code, also while a start launches the next one.
    func lastCode(id: String) -> Int32? {
        get(id: id, since: runs[id] ?? 0)
    }

    /// Opens a new generation, which hides the code recorded.
    func remove(id: String) {
        generations[id, default: 0] += 1
    }

    /// Whether anyone awaits an exit of `id`.
    func isAwaited(id: String) -> Bool {
        waiters[id] != nil
    }

    /// Drops everything recorded for `id`: a new container reusing a deleted one's name gets
    /// its native id, and must not report that container's exit code.
    func forget(id: String) {
        exits.removeValue(forKey: id)
        runs.removeValue(forKey: id)
        generations[id, default: 0] += 1
        firstGenerations[id] = generations[id]
    }

    /// Records the code of a stopped container's last run in an earlier daemon, unless it was
    /// started since.
    func restore(id: String, code: Int32) {
        if generations[id] == nil { set(id: id, code: code) }
    }

    /// Opens a generation for a run about to launch and returns it. The previous code is hidden
    /// at once: a wait must not take it for the new run's.
    func beginLaunch(id: String, hexId: String) -> Int {
        remove(id: id)
        // The attach monitor also records under the hex id, so a next-exit wait by it needs a new generation too.
        remove(id: hexId)
        return currentGeneration(id: id)
    }

    /// The run of the current generation began.
    func started(id: String) {
        runs[id] = currentGeneration(id: id)
    }

    /// Whether the current run was launched or adopted and has not recorded its exit.
    func isLive(id: String) -> Bool {
        runs[id] == currentGeneration(id: id) && get(id: id) == nil
    }

    /// How a container Apple reports running relates to the run last launched or adopted.
    enum RunningRun { case tracked, exiting, untracked }

    /// `startedAt`: when Apple started the running container. Apple reports one running for a
    /// moment after its exit was recorded (`exiting`). One started later, or since a start that
    /// failed, was started outside socktainer.
    func runningRun(id: String, startedAt: Date?) -> RunningRun {
        if isLive(id: id) { return .tracked }
        guard runs[id] == currentGeneration(id: id), let startedAt, let code = get(id: id), code != Self.waitFailureSentinel, let exit = exits[id] else {
            return .untracked
        }
        return startedAt <= exit.at ? .exiting : .untracked
    }

    /// Records a failed start's exit code as moby's `containerStart` does: 127 and 126 always,
    /// a generic failure only over no earlier code or 0, else the earlier code stays. Returns the
    /// recorded code, or nil when `generation`, which the start opened, is no longer current.
    func recordFailedStart(id: String, code: Int32, generation: Int, alias: String? = nil) -> Int32? {
        var recorded = code
        // Not the wait-failure sentinel (-1): it stands for an unknown code, as 128 does.
        if code == ContainerStartRoute.unknownExitCode, let earlier = lastCode(id: id), earlier > 0 {
            recorded = earlier
        }
        return set(id: id, code: recorded, generation: generation, alias: alias) ? recorded : nil
    }

    /// Suspends until the exit code for `id` is recorded, returning the exact recorded value.
    /// If a code is already present it returns immediately. This avoids the grace-poll/`?? 0`
    /// race that `wait(condition:)` is subject to under load — the recorder calls `set(id:)`
    /// with the real code once the init process exits, which resumes the waiter deterministically.
    func waitForCode(id: String) async -> Int32 {
        if let code = get(id: id) { return code }
        return await withCheckedContinuation { continuation in
            waiters[id, default: []].append((currentGeneration(id: id), continuation))
        }
    }

    /// Sentinel recorded when the init process's exit code could not be obtained after retries.
    /// Distinguishes "wait failed" from a genuine exit code of 0.
    static let waitFailureSentinel: Int32 = -1

    /// Resolves a process's exit code with bounded retry before it is recorded.
    ///
    /// `ClientProcess.wait()` is an XPC round-trip to the Apple Container daemon; under
    /// concurrent load (many containers exiting at once) that round-trip can throw a transient
    /// connection error. The previous recorder collapsed any such throw into `?? 0`, recording
    /// a fake exit code of 0 that then surfaced in the container `die` event (issue #90:
    /// expected 7, observed 0). Retrying the wait yields the authoritative code; a process that
    /// has already exited answers the re-issued wait immediately. After `maxAttempts` failures we
    /// record `waitFailureSentinel` so observers can tell a failed wait from a real exit-0.
    static func resolveExitCode(
        maxAttempts: Int = 5,
        retryDelayNs: UInt64 = 100_000_000,
        logger: Logger? = nil,
        wait: () async throws -> Int32
    ) async -> Int32 {
        var attempt = 0
        while true {
            attempt += 1
            do {
                return try await wait()
            } catch {
                logger?.warning("exit-code wait() threw on attempt \(attempt)/\(maxAttempts): \(error)")
                if attempt >= maxAttempts { return waitFailureSentinel }
                if retryDelayNs > 0 { try? await Task.sleep(nanoseconds: retryDelayNs) }
            }
        }
    }
}

protocol ClientContainerProtocol: Sendable {
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot]
    func getContainer(id: String) async throws -> ContainerSnapshot?
    func enforceContainerRunning(container: ContainerSnapshot) throws

    func prepareForStart(container: ContainerSnapshot) async throws
    func start(id: String, detachKeys: String?) async throws
    /// Starts the container of native id `id` created as `hexId`, telling how that ended. Only
    /// the start that gets `.started` sets the run up.
    func startRun(id: String, hexId: String, reason: ContainerStartReason) async throws -> ContainerStartOutcome
    func stop(id: String, signal: String?, timeout: Int?) async throws
    func restart(id: String, signal: String?, timeout: Int?) async throws
    /// Restarts the container of native id `id` created as `hexId`, returning the new run's
    /// generation (`ContainerRestartState`).
    func restartRun(id: String, hexId: String, signal: String?, timeout: Int?) async throws -> Int
    func kill(id: String, signal: String?) async throws
    func delete(id: String) async throws
    func rename(id: String, newName: String) async throws
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64)
}

extension ClientContainerProtocol {
    /// The container of native id `nativeId` created as `hexId`, not one that took the name since.
    func getContainer(hexId: String, nativeId: String) async throws -> ContainerSnapshot? {
        guard let container = try await getContainer(id: nativeId), DockerContainerID.hexId(for: container) == hexId else { return nil }
        return container
    }
}

enum ClientContainerError: Error {
    case notFound(id: String)
    case notRunning(id: String)
    /// A launch that failed, its exit code recorded; `stopped`: a restart stopped a running
    /// container first. `codeGeneration`: the exit-code generation it opened, current until a
    /// newer start owns the container.
    case startFailed(underlying: any Error, stopped: Bool, codeGeneration: Int)
    case ambiguousId(reference: String, matches: [String])
    case unsupportedCondition(ContainerWaitCondition)
    case invalidName(String)
    case nameConflict(String)
    case renameRequiresUnstarted(id: String)
    /// Removed or renamed while its delete waited for a copy; another container may have the name.
    case removedMeanwhile(id: String)

    /// The error a failed launch wraps, or `error` itself, and its exit-code generation.
    static func unwrappingFailedStart(_ error: any Error) -> (error: any Error, codeGeneration: Int?) {
        guard case ClientContainerError.startFailed(let underlying, _, let codeGeneration) = error else { return (error, nil) }
        return (underlying, codeGeneration)
    }
}

/// Runs a lifecycle operation behind a durable intent, so a failed runtime call
/// never leaves recovery with a pending stop/remove and a successful one is
/// always marked complete. Keeping this in one place lets tests exercise the
/// exact production path without an injectable fake runtime client.
enum LifecycleIntent {
    static func run<T>(
        hexId: String,
        store: RestartPolicyOverrideStore = .shared,
        record: () async -> Void,
        operation: () async throws -> T,
        complete: () async -> Void
    ) async throws -> T {
        await record()
        do {
            let value = try await operation()
            await complete()
            return value
        } catch {
            try? await store.clearPendingAction(id: hexId)
            throw error
        }
    }
}

struct ClientContainerService: ClientContainerProtocol {
    private let containerClient = ReconnectingContainerClient(makeClient: { ContainerClient() })

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] {
        let allContainers = Self.withoutDNSSidecars(try await containerClient.withClient { try await $0.list() })
        return Self.listing(allContainers, showAll: showAll, filters: filters)
    }

    /// The `list(showAll:filters:)` result for `allContainers`, DNS sidecars already removed.
    static func listing(_ allContainers: [ContainerSnapshot], showAll: Bool, filters: [String: [String]]) -> [ContainerSnapshot] {
        let visible = withoutPluginContainers(allContainers, unlessLabelFilters: filters["label"])
        let running = showAll ? visible : visible.filter { $0.status == .running }
        return applyFilters(running, filters: filters, allContainers: allContainers)
    }

    static func withoutDNSSidecars(_ snapshots: [ContainerSnapshot]) -> [ContainerSnapshot] {
        snapshots.filter { !isDNSSidecar($0) }
    }

    /// Containers owned by an Apple Container plugin (`container k8s` cluster nodes,
    /// `container machine` VMs) are managed through that plugin, and removing one from
    /// under it breaks what it manages, so they stay out of Docker listings and prunes —
    /// much as `container ls` hides machines. A `label` filter that names the plugin
    /// label brings them back. Lookups by name or ID still find them.
    static func isPluginContainer(_ snapshot: ContainerSnapshot) -> Bool {
        snapshot.configuration.labels[ResourceLabelKeys.plugin] != nil
    }

    static func withoutPluginContainers(_ snapshots: [ContainerSnapshot], unlessLabelFilters labelFilters: [String]?) -> [ContainerSnapshot] {
        guard !namesPluginLabel(labelFilters ?? []) else { return snapshots }
        return snapshots.filter { !isPluginContainer($0) }
    }

    /// Whether any `key`, `key=value` or `key!=value` label filter has the plugin label as its key.
    static func namesPluginLabel(_ labelFilters: [String]) -> Bool {
        labelFilters.contains { filter in
            let key: Substring
            if let notEqual = filter.range(of: "!=") {
                key = filter[..<notEqual.lowerBound]
            } else {
                key = filter.prefix { $0 != "=" }
            }
            return key == ResourceLabelKeys.plugin
        }
    }

    static func isDNSSidecar(_ snapshot: ContainerSnapshot) -> Bool {
        snapshot.configuration.labels[NetworkDNSManager.roleLabel] == NetworkDNSManager.dnsRole
    }

    /// Applies parsed Docker container filters to a snapshot list.
    /// `allContainers` is the unfiltered set used by `before`/`since` for
    /// relative ordering; defaults to `containers` when not available.
    static func applyFilters(
        _ containers: [ContainerSnapshot],
        filters: [String: [String]],
        allContainers: [ContainerSnapshot] = []
    ) -> [ContainerSnapshot] {
        let referencePool = allContainers.isEmpty ? containers : allContainers
        var result = containers
        for (key, values) in filters {
            switch key {
            case "status":
                result = result.filter { values.contains($0.mobyState) }
            case "exited":
                result = result.filter { container in
                    // A container that never ran has no exit code, and Docker
                    // does not match it on `exited=0`.
                    // Which code it exited with is known to ContainerExitCodeStore only:
                    // ContainerListRoute compares it, as it does for `health`.
                    container.status == .stopped && !container.hasNeverStarted
                }
            case "label":
                result = result.filter { container in
                    let labels = container.configuration.labels.filter { !CommitImageConfig.CreateRecord.isRecordLabel($0.key) }
                    return values.allSatisfy { labelFilter in
                        guard let eqIdx = labelFilter.firstIndex(of: "=") else {
                            return LabelNormalization.filterContainsKey(labelFilter, in: labels)
                        }
                        let k = String(labelFilter.prefix(upTo: eqIdx))
                        let v = String(labelFilter.suffix(from: labelFilter.index(after: eqIdx)))
                        return LabelNormalization.filterValue(in: labels, forKey: k) == v
                    }
                }
            case "name":
                // Docker matches both the API name (with a leading slash)
                // and the familiar name, allowing anchored patterns for either.
                let matcher = DockerContainerNameMatcher(patterns: values)
                result = result.filter { matcher.matches($0.id) }
            case "id":
                result = result.filter { container in
                    values.contains { value in
                        container.id == value || DockerContainerID.hexId(for: container).hasPrefix(value)
                    }
                }
            case "ancestor":
                result = result.filter { container in values.contains { isImage($0, of: container) } }
            case "before":
                result = result.filter { container in
                    for beforeId in values {
                        if let beforeContainer = referencePool.first(where: {
                            $0.id == beforeId || $0.id.hasPrefix(beforeId)
                                || DockerContainerID.hexId(for: $0).hasPrefix(beforeId)
                        }) {
                            if let beforeTimestamp = AppleContainerTimestampResolver.containerCreationDate(beforeContainer),
                                let containerTimestamp = AppleContainerTimestampResolver.containerCreationDate(container)
                            {
                                return containerTimestamp < beforeTimestamp
                            }
                            return container.id < beforeContainer.id
                        }
                    }
                    return false
                }
            case "since":
                result = result.filter { container in
                    for sinceId in values {
                        if let sinceContainer = referencePool.first(where: {
                            $0.id == sinceId || $0.id.hasPrefix(sinceId)
                                || DockerContainerID.hexId(for: $0).hasPrefix(sinceId)
                        }) {
                            if let sinceTimestamp = AppleContainerTimestampResolver.containerCreationDate(sinceContainer),
                                let containerTimestamp = AppleContainerTimestampResolver.containerCreationDate(container)
                            {
                                return containerTimestamp > sinceTimestamp
                            }
                            return container.id > sinceContainer.id
                        }
                    }
                    return false
                }
            case "health":
                // Health filtering requires the HealthCheckManager (available in
                // ContainerListRoute). The filter is applied there after this call
                // so we skip it here to avoid a stale heuristic.
                break
            case "volume":
                // A volume name or a mount point, as moby matches it.
                result = result.filter { container in
                    container.configuration.mounts.contains { mount in
                        values.contains { $0 == mount.destination || (mount.isVolume && $0 == mount.volumeName) }
                    }
                }
            case "expose":
                result = result.filter { container in
                    let exposedPorts = container.configuration.publishedPorts.map { "\($0.containerPort)/\($0.proto.rawValue)" }
                    return values.allSatisfy { port in exposedPorts.contains { $0.contains(port) } }
                }
            case "isolation":
                result = result.filter { container in
                    let isolation = container.configuration.platform.os == "linux" ? "process" : "hyperv"
                    return values.contains(isolation)
                }
            case "is-task":
                result = result.filter { container in
                    let isTask = container.configuration.labels["com.docker.swarm.task.id"] != nil
                    return values.contains(isTask ? "true" : "false")
                }
            case "network":
                result = result.filter { container in
                    let networkNames = container.networks.map { $0.network }
                    return values.allSatisfy { networkNames.contains($0) }
                }
            case "publish":
                result = result.filter { container in
                    let publishedPorts = container.configuration.publishedPorts.map { "\($0.hostPort):\($0.containerPort)" }
                    return values.allSatisfy { portMapping in publishedPorts.contains { $0.contains(portMapping) } }
                }
            default:
                continue
            }
        }
        return result
    }

    /// Whether `wanted` names the image `container` was created from: its reference in short or
    /// long form (`alpine` is `docker.io/library/alpine:latest`), or its id, in full or by prefix.
    static func isImage(_ wanted: String, of container: ContainerSnapshot) -> Bool {
        let image = container.configuration.image
        let familiar = { (reference: String) -> String in
            for prefix in ["docker.io/library/", "docker.io/"] where reference.hasPrefix(prefix) {
                return String(reference.dropFirst(prefix.count))
            }
            return reference
        }
        let (wantedName, actualName) = (familiar(wanted), familiar(image.reference))
        if wantedName == actualName || "\(wantedName):latest" == actualName { return true }
        let id = image.digest.hasPrefix("sha256:") ? String(image.digest.dropFirst(7)) : image.digest
        // A bare hex string is only taken for an id prefix from four digits on, so that a short
        // name made of hex letters ("abc") is not mistaken for one.
        let explicit = wanted.hasPrefix("sha256:")
        let wantedId = explicit ? String(wanted.dropFirst(7)) : wanted
        return !wantedId.isEmpty && (explicit || wantedId.count >= 4) && wantedId.allSatisfy(\.isHexDigit) && id.hasPrefix(wantedId)
    }

    func getContainer(id: String) async throws -> ContainerSnapshot? {
        // A pre-start injection briefly removes the native container. Keep
        // lookups (including /start's lookup) outside that replacement window.
        try await Self.preStartInjectionAdmission.withSlot {
            try await self.getContainerWithoutPreparationWait(id: id)
        }
    }

    private func getContainerWithoutPreparationWait(id: String) async throws -> ContainerSnapshot? {
        let sanitizedId = ContainerNameUtility.sanitize(id)
        do {
            let snapshot = try await containerClient.withClient { try await $0.get(id: sanitizedId) }
            return Self.isDNSSidecar(snapshot) ? nil : snapshot
        } catch let error as ContainerizationError where error.code == .notFound {
            // The reference may be a Docker-shaped hex ID, or a truncated
            // prefix of one fed back from `docker ps` output; resolve it
            // against the derived IDs of all containers. Use the original
            // unsanitized reference: sanitize() mangles 64-char hex IDs into
            // non-hex strings (containing "-"), which breaks hex prefix matching.
            let allContainers = Self.withoutDNSSidecars(try await containerClient.withClient { try await $0.list() })
            let entries = allContainers.map { (nativeId: $0.id, hexId: DockerContainerID.hexId(for: $0)) }
            switch DockerContainerID.resolve(reference: id, entries: entries) {
            case .match(let nativeId):
                return allContainers.first { $0.id == nativeId }
            case .ambiguous(let matches):
                throw ClientContainerError.ambiguousId(reference: id, matches: matches)
            case .none:
                return nil
            }
        }
    }

    func enforceContainerRunning(container: ContainerSnapshot) throws {
        guard container.status == .running else {
            throw ClientContainerError.notRunning(id: container.id)
        }
    }

    // Apple Container's Virtualization.framework has been observed to fail to service
    // virtio-net queues promptly (guest kernel NETDEV WATCHDOG timeouts cascading into
    // DNS/connect failures, and in the worst case a guest kernel panic) when many VMs boot
    // or tear down at once — e.g. `docker compose up`/`down` firing many concurrent
    // create+start or stop calls. start/stop/restart all hold a VMLifecycleAdmission slot for
    // their full VM-transition duration; excess calls queue rather than piling onto the storm.

    func start(id: String, detachKeys: String?) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        _ = try await startRun(id: container.id, hexId: DockerContainerID.hexId(for: container), reason: .user)
    }

    func startRun(id: String, hexId: String, reason: ContainerStartReason) async throws -> ContainerStartOutcome {
        // An attach for a `/start` (`docker run`) parked before it; other starts own none.
        let attach = reason == .user ? await PendingAttachStart.shared.parkedToken(containerId: id) : nil
        return try await Self.startSerialized(
            id: id, hexId: hexId, reason: reason, attach: attach, steps: startSteps(id: id, hexId: hexId))
    }

    private func startSteps(id: String, hexId: String) -> ContainerStartSteps {
        ContainerStartSteps(
            lookup: {
                try await self.getContainer(hexId: hexId, nativeId: id)
            },
            prepare: { container in
                try await self.prepareForStart(container: container, hexId: hexId, awaitingCopyUp: false)
                try DockerEnvFile.restore(for: container.configuration.mounts)
            },
            bootstrap: { stdio in
                try await self.containerClient.withClient { try await $0.bootstrap(id: id, stdio: stdio) }
            })
    }

    /// Fails the attach parked as `token` for a start that launched nothing; none without a token.
    /// Apple never got its fds, so all of them are closed here.
    private static func failParkedAttach(containerId: String, token: UUID?, error: any Error) async {
        guard let token, let attached = await PendingAttachStart.shared.claim(containerId: containerId, parkedAs: token) else { return }
        Logger(label: "socktainer.attach").warning("failing the attach to \(containerId): \(error)")
        attached.closeAll()
        await PendingAttachStart.shared.finish(containerId: containerId, result: .failure(error))
    }

    /// Runs `body`, which starts `container`, in a VM slot. Copy-ups are waited for before
    /// taking the slot, so that a long one holds back only the containers on its volume.
    static func withStartSlot<T: Sendable>(
        _ container: ContainerSnapshot,
        gate: VolumeImageGate = .shared,
        admission: VMLifecycleAdmission = .shared,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        // Before the gate, which knows of a copy-up only once it has begun.
        await PendingCopyUps.shared.waitUntilFinished(containerId: container.id)
        return try await gate.whileStarting(container) {
            try await admission.withSlot(body)
        }
    }

    /// Rebuild a container so it carries the files copied into it before it was
    /// ever started.
    ///
    /// There is no API to add a mount to a container that already exists, so the
    /// only way to put the files where the guest will see them is to create it
    /// again with the mounts included. The name is kept, and the creation
    /// timestamp travels in a label, so the id the client holds does not change.
    static let preStartInjectionAdmission = VMLifecycleAdmission(limit: 1)

    func prepareForStart(container: ContainerSnapshot) async throws {
        try await prepareForStart(container: container, hexId: nil, awaitingCopyUp: true)
    }

    private func prepareForStart(container: ContainerSnapshot, hexId: String?, awaitingCopyUp: Bool) async throws {
        let staged = try await PreStartInjectionStore.shared.mounts(containerId: container.id)
        guard !staged.isEmpty else { return }
        try await rebuild(container: container, staged: staged, hexId: hexId, awaitingCopyUp: awaitingCopyUp)
    }

    /// A start passes false for `awaitingCopyUp`: it has waited already, and now holds the
    /// `VolumeImageGate` that the copy-up of a new container with the same name may be waiting for.
    /// Its `hexId` keeps it from recreating a container that took the name since.
    func rebuild(container: ContainerSnapshot, staged: [Filesystem], hexId: String? = nil, awaitingCopyUp: Bool = true) async throws {
        if awaitingCopyUp {
            await PendingCopyUps.shared.waitUntilFinished(containerId: container.id)
        }
        try await Self.withStoppedContainer(id: container.id, hexId: hexId) {
            try await self.getContainerWithoutPreparationWait(id: container.id)
        } _: {
            try await self.applyPreStartInjections(container: $0, staged: staged)
        }
    }

    /// Runs `body`, which recreates the container, one at a time, unless it is not stopped.
    static func withStoppedContainer(
        id: String, hexId: String?, admission: VMLifecycleAdmission = preStartInjectionAdmission,
        lookup: @escaping @Sendable () async throws -> ContainerSnapshot?,
        _ body: @escaping @Sendable (ContainerSnapshot) async throws -> Void
    ) async throws {
        try await admission.withSlot {
            // Docker can issue /start while attach is preparing the same container.
            // Refresh under the gate so a stale snapshot cannot recreate it twice.
            guard let current = try await lookup(), hexId == nil || DockerContainerID.hexId(for: current) == hexId else {
                throw ClientContainerError.notFound(id: id)
            }
            guard current.status == .stopped else { return }
            try await body(current)
        }
    }

    /// The mounts for a container rebuilt to carry `staged`, or nil when every staged file
    /// is already mounted. A staged file never replaces a mount the client asked for, but
    /// it does replace the generated `/.dockerenv` marker. Destinations are compared
    /// normalized, so a client mount at `/.dockerenv/` still counts as `/.dockerenv`.
    static func mountsWithPreStartInjections(_ mounts: [Filesystem], staged: [Filesystem]) -> [Filesystem]? {
        let mounts = DockerEnvFile.yielding(mounts, to: staged)
        let additions = uncovered(staged, by: mounts)
        guard !additions.isEmpty else { return nil }
        return mounts + additions
    }

    /// The staged files an export or commit holds with `mounts`, which may already hold
    /// the staged mounts themselves: those at or under no mount the client asked for.
    /// moby copies a file under a volume into the volume, which a commit leaves out.
    static func exportedPreStartInjections(_ mounts: [Filesystem], staged: [Filesystem]) -> [Filesystem] {
        let covering = clientMountDestinations(mounts, staged: staged)
        return staged.filter { file in
            let destination = DockerEnvFile.normalized(file.destination)
            return !covering.contains { destination == $0 || destination.hasPrefix($0 == "/" ? "/" : $0 + "/") }
        }
    }

    /// The destinations, normalized, of the mounts in `mounts` the client asked for.
    /// tmpfs mounts are left out: moby copies a file under one into the layer.
    static func clientMountDestinations(_ mounts: [Filesystem], staged: [Filesystem]) -> [String] {
        func key(_ mount: Filesystem) -> [String] { [mount.source, DockerEnvFile.normalized(mount.destination)] }
        let own = Set(staged.map(key))
        let clientMounts = DockerEnvFile.yielding(mounts, to: staged).filter { !$0.isTmpfs && !own.contains(key($0)) }
        return clientMounts.map { DockerEnvFile.normalized($0.destination) }
    }

    private static func uncovered(_ staged: [Filesystem], by mounts: [Filesystem]) -> [Filesystem] {
        let existing = Set(mounts.map { DockerEnvFile.normalized($0.destination) })
        return staged.filter { !existing.contains(DockerEnvFile.normalized($0.destination)) }
    }

    /// `container`'s configuration with its creation time in a label: without it, the time is
    /// read from the container's directory, which a rebuild replaces, and its Docker id with it.
    static func pinningCreation(_ container: ContainerSnapshot) -> ContainerConfiguration {
        var configuration = container.configuration
        let label = AppleContainerTimestampResolver.legacyCreationTimestampLabel
        if configuration.labels[label] == nil, let created = AppleContainerTimestampResolver.containerCreationDate(container) {
            configuration.labels[label] = String(created.timeIntervalSince1970)
        }
        return configuration
    }

    /// The mounts to rebuild `container` with, or nil to leave it as it is. One that ran is left
    /// alone: a rebuild would discard its rootfs. Files are staged only before the first start,
    /// so they are an earlier container's, or came while that start was under way.
    static func mountsForRebuild(of container: ContainerSnapshot, staged: [Filesystem]) -> [Filesystem]? {
        guard let mounts = mountsWithPreStartInjections(container.configuration.mounts, staged: staged) else { return nil }
        guard container.hasNeverStarted else {
            Logger(label: "socktainer.prestart").warning(
                "files copied into \(container.id) before its first start are left out: it has run since")
            return nil
        }
        return mounts
    }

    private func applyPreStartInjections(container: ContainerSnapshot, staged: [Filesystem]) async throws {
        var configuration = Self.pinningCreation(container)
        guard let mounts = Self.mountsForRebuild(of: container, staged: staged) else { return }
        configuration.mounts = mounts
        let rebuilt = configuration

        let kernel = try await ClientKernel.getDefaultKernel(for: .current)
        let options = await PreStartInjectionStore.shared.createOptions(containerId: container.id)

        try await containerClient.withClient { try await $0.delete(id: container.id, force: true) }
        do {
            try await containerClient.withClient {
                try await $0.create(configuration: rebuilt, options: options, kernel: kernel)
            }
        } catch {
            // The container is gone and could not be put back. Say so plainly:
            // a client told only that start failed would look everywhere else.
            throw ClientContainerError.notFound(id: container.id)
        }
    }

    /// Starts a container under its gate. Apple's bootstrap of a booted container and start of a
    /// running one succeed without doing anything, so the state is read before the launch. A
    /// container that runs is left alone, as in moby: not even an explicit stop in progress is
    /// forgotten. The attach parked for this start (`attach`) fails unless the run gets its stdio.
    static func startSerialized(
        id: String, hexId: String, reason: ContainerStartReason, attach: UUID?, steps: ContainerStartSteps
    ) async throws -> ContainerStartOutcome {
        do {
            return try await ContainerLifecycleGate.shared.serialized(id: id) {
                let gate = ContainerLifecycleGate.shared
                // 10s for a run that exited to be reported stopped.
                var tries = 100
                var foundStopped = false
                while true {
                    // Before the lookup: a stop that ended since shows in it.
                    let stopping = await gate.isStopping(id: id)
                    let container = try await steps.lookupForStart(id: id)
                    guard container.status.isActive else {
                        if let outcome = try await launchStopped(id: id, hexId: hexId, reason: reason, steps: steps) { return outcome }
                        foundStopped = true
                        continue
                    }
                    // What runs after it was found stopped was started outside socktainer: the gate is held.
                    let run = foundStopped ? .untracked : await ContainerExitCodeStore.shared.runningRun(id: id, startedAt: container.startedDate)
                    if run == .exiting, tries > 0 {
                        tries -= 1
                        try? await Task.sleep(nanoseconds: steps.retryDelayNs)
                        continue
                    }
                    await failParkedAttach(containerId: id, token: attach, error: StartRaceLostError(containerId: id))
                    // A stop in progress wins, as in moby. Should it fail, a run not observed yet stays so
                    // until the next start.
                    if run == .tracked || stopping { return .alreadyRunning }
                    // Still running: started outside socktainer just before the last exit was recorded, or
                    // about to end, which its new observer sees.
                    guard let attempts = await ContainerRestartState.shared.beginLaunch(id: id, reason: reason) else {
                        return .superseded
                    }
                    let adopted = await adoptRun(id: id, hexId: hexId, attempts: attempts, waitForExit: steps.waitForExit)
                    // A stop that began meanwhile.
                    if await gate.isStopping(id: id) { await ContainerRestartState.shared.markExplicitlyStopped(id: id) }
                    return .started(generation: adopted.generation)
                }
            }
        } catch {
            // A launch claimed it and reported the failure already.
            await failParkedAttach(containerId: id, token: attach, error: error)
            throw error
        }
    }

    /// Launches a container found stopped, once its last run, its copy-up and the stops in progress
    /// are done and it has a VM slot; nil if it was started outside socktainer meanwhile.
    private static func launchStopped(
        id: String, hexId: String, reason: ContainerStartReason, steps: ContainerStartSteps
    ) async throws -> ContainerStartOutcome? {
        await awaitLastExit(id: id)
        await ContainerLifecycleGate.shared.stopsFinished(id: id)
        // For its volumes, which a container keeps for good.
        let found = try await steps.lookupForStart(id: id)
        return try await withStartSlot(found, admission: steps.admission) {
            // It may have been removed, started, or its name reused, during these waits.
            let container = try await steps.lookupForStart(id: id)
            guard !container.status.isActive else { return nil }
            guard let attempts = await ContainerRestartState.shared.beginLaunch(id: id, reason: reason) else {
                return .superseded
            }
            // A stop that began while this waited for the slot, and may wait for one itself.
            if await ContainerLifecycleGate.shared.isStopping(id: id) { await ContainerRestartState.shared.markExplicitlyStopped(id: id) }
            return .started(generation: try await launch(container, hexId: hexId, attempts: attempts, steps: steps))
        }
    }

    /// Stops a running container and launches it again under its gate, returning the new run's
    /// generation (`ContainerRestartState`).
    static func restartSerialized(
        id: String, hexId: String, steps: ContainerStartSteps, stop: @escaping @Sendable (ContainerSnapshot) async throws -> Void
    ) async throws -> Int {
        try await ContainerLifecycleGate.shared.serialized(id: id) {
            // Before taking a slot: a stop in progress may be waiting for one.
            await ContainerLifecycleGate.shared.stopsFinished(id: id)
            let found = try await steps.lookupForStart(id: id)
            // Hold a single slot across stop+start: acquiring separately would let other queued
            // work run in between, leaving the container stopped longer than necessary.
            return try await withStartSlot(found, admission: steps.admission) {
                // It may have been removed, or its name reused, during these waits.
                let container = try await steps.lookupForStart(id: id)
                let wasRunning = container.status.isActive
                if wasRunning {
                    // The stopped run's observer must not act on its exit, but goes on if the stop fails.
                    await ContainerRestartState.shared.suspendRun(id: id)
                    do {
                        try await stop(container)
                    } catch {
                        await ContainerRestartState.shared.resumeRun(id: id)
                        throw error
                    }
                }
                await awaitLastExit(id: id)
                // The observer of a run that ended before left its DNS names for the restart it awaits.
                let awaitedRestart = await ContainerRestartState.shared.isPendingRestart(id: id)
                // Also forgets an explicit stop that came meanwhile, as moby does.
                await ContainerRestartState.shared.reset(id: id)
                return try await launch(container, hexId: hexId, attempts: 0, stoppedRun: wasRunning || awaitedRestart, looksUpAgain: true, steps: steps)
            }
        }
    }

    /// Takes over observing a run that no socktainer start launched, or whose exit wait failed.
    /// Call under the container's gate. `attempts`: what the run counts against the retry
    /// budget; nil keeps the recorded count. `exit` ends once the run's exit is recorded.
    private static func adoptRun(
        id: String, hexId: String, attempts: Int?, store: RestartPolicyOverrideStore = .shared,
        waitForExit: @escaping ContainerRestartRecovery.ExitWaiter
    ) async -> (generation: Int, exit: Task<Void, Never>) {
        // Either clears the intent of a start that lost to this run.
        if let attempts {
            try? await store.recordStarted(id: hexId, attempts: attempts)
        } else {
            try? await store.recordObservedRunning(id: hexId)
        }
        let codeGeneration = await ContainerExitCodeStore.shared.beginLaunch(id: id, hexId: hexId)
        await ContainerExitCodeStore.shared.started(id: id)
        let exit = ContainerRestartRecovery.observeExistingProcess(
            nativeId: id, hexId: hexId, codeGeneration: codeGeneration, logger: Logger(label: "socktainer.exitcode"),
            waitForExit: waitForExit)
        return (await ContainerRestartState.shared.newRun(id: id), exit)
    }

    /// Adopts the container's run under its gate, for recovery; nil when `lookup` no longer finds
    /// it running, or a start has launched or adopted the run, which may have exited.
    static func adoptIfRunning(
        id: String, hexId: String, store: RestartPolicyOverrideStore = .shared,
        waitForExit: @escaping ContainerRestartRecovery.ExitWaiter, lookup: @escaping @Sendable () async throws -> ContainerSnapshot?
    ) async throws -> (generation: Int, exit: Task<Void, Never>)? {
        try await ContainerLifecycleGate.shared.serialized(id: id) {
            guard let container = try await lookup(), container.status == .running,
                await ContainerExitCodeStore.shared.runningRun(id: id, startedAt: container.startedDate) == .untracked
            else { return nil }
            return await adoptRun(id: id, hexId: hexId, attempts: nil, store: store, waitForExit: waitForExit)
        }
    }

    /// Waits for the last run's exit code, which may still be on its way, 2s at most. Call under the
    /// container's gate, before `launch`: the code then reaches those awaiting it before the next
    /// run's can, and stays if the start fails.
    private static func awaitLastExit(id: String) async {
        for _ in 0..<20 {
            guard await ContainerExitCodeStore.shared.isLive(id: id) else { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Records the exit code of a launch that failed, under the container's gate: no newer start
    /// can have replaced it.
    static func recordFailedLaunch(id: String, hexId: String, error: any Error, codeGeneration: Int) async {
        let code = ContainerStartRoute.startFailureExitCode(error)
        guard
            let recorded = await ContainerExitCodeStore.shared.recordFailedStart(
                id: id, code: code, generation: codeGeneration, alias: hexId)
        else { return }
        // Survives a daemon restart, as a run's exit code does.
        try? await RestartPolicyOverrideStore.shared.recordExit(id: hexId, code: recorded)
    }

    /// Boots and starts a stopped container, returning the run's generation
    /// (`ContainerRestartState`); its caller holds the gate and a VM slot. An attach waiting to
    /// start it (`docker run`, `docker start -a`, attached `docker compose up`) gets the run's
    /// stdio and records its exit; otherwise a background waiter does. `attempts`: what the run
    /// counts against the restart policy's retry budget. `stoppedRun`: a restart stopped it, or
    /// replaces one the restart policy owes it. `looksUpAgain`: the caller has waited since it
    /// looked the container up, so it may have been removed or its name reused.
    private static func launch(
        _ container: ContainerSnapshot, hexId: String, attempts: Int, stoppedRun: Bool = false, looksUpAgain: Bool = false,
        steps: ContainerStartSteps
    ) async throws -> Int {
        let containerId = container.id
        let codeGeneration = await ContainerExitCodeStore.shared.beginLaunch(id: containerId, hexId: hexId)
        // Claimed before anything can fail, so every failure below reaches the waiting attach.
        let attached = await PendingAttachStart.shared.claim(containerId: containerId)

        var booted: (any ClientProcess)?
        var handedOver = false
        do {
            let container = looksUpAgain ? try await steps.lookupForStart(id: containerId) : container
            try await steps.prepare(container)
            try? await RestartPolicyOverrideStore.shared.recordStartIntent(id: hexId)
            // `bootstrap` closes the ends it is given before anything can fail in it; closing
            // them again could close a reused fd.
            handedOver = true
            let process = try await steps.bootstrap(attached?.stdioArray ?? [nil, nil, nil])
            booted = process
            await VolumeImageGate.shared.bootedWithoutProcess(hexId: hexId)
            try await steps.beforeStart(containerId)
            await VolumeImageGate.shared.launching(hexId: hexId)
            try await process.start()
        } catch {
            // Only what runs now counts, e.g. when Apple's reply was lost, or `container start` won.
            var runs = isBenignStartRace(error)
            if !runs { runs = await steps.runsAfterFailure(id: containerId) }
            if !runs || booted == nil, let attached {
                if handedOver { attached.closeAfterHandoff() } else { attached.closeAll() }
                await PendingAttachStart.shared.finish(containerId: containerId, result: .failure(error))
            }
            guard runs else {
                await recordFailedLaunch(id: containerId, hexId: hexId, error: error, codeGeneration: codeGeneration)
                throw ClientContainerError.startFailed(underlying: error, stopped: stoppedRun, codeGeneration: codeGeneration)
            }
        }
        guard let booted else {
            return await adoptRun(id: containerId, hexId: hexId, attempts: attempts, waitForExit: steps.waitForExit).generation
        }

        await ContainerExitCodeStore.shared.started(id: containerId)
        try? await RestartPolicyOverrideStore.shared.recordStarted(id: hexId, attempts: attempts)
        let generation = await ContainerRestartState.shared.newRun(id: containerId)

        if attached != nil {
            // The attach stream takes it from here, including recording the exit code.
            await PendingAttachStart.shared.finish(
                containerId: containerId, result: .success(.init(process: booted, codeGeneration: codeGeneration)))
            return generation
        }

        // Wait for the init process in the background so we can capture its
        // real exit code without blocking the /start response.
        let exitLogger = Logger(label: "socktainer.exitcode")
        Task.detached {
            let code = await ContainerExitCodeStore.resolveExitCode(logger: exitLogger) {
                try await booted.wait()
            }
            // A newer run of this container may have started while the wait was in
            // flight; its exit code must not be clobbered by this run's late one.
            guard await ContainerExitCodeStore.shared.set(id: containerId, code: code, generation: codeGeneration) else {
                return
            }
            try? await RestartPolicyOverrideStore.shared.recordExit(id: hexId, code: code)
        }
        return generation
    }

    func stop(id: String, signal: String?, timeout: Int?) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        try await stopping(container) {
            try await Self.withStopSlot(id: container.id) {
                try await self.stopInternal(container: container, signal: signal, timeout: timeout)
            }
        }
    }

    /// Runs `body`, a stop of `id`, in a VM slot. A restart that held the slot has forgotten the
    /// explicit stop, which now stops the run it launched.
    static func withStopSlot(
        id: String, admission: VMLifecycleAdmission = .shared, _ body: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await admission.withSlot {
            await ContainerRestartState.shared.markExplicitlyStopped(id: id)
            try await body()
        }
    }

    /// Runs `operation`, a stop or kill, with its intent recorded, for a launch to wait for.
    private func stopping(_ container: ContainerSnapshot, _ operation: @escaping @Sendable () async throws -> Void) async throws {
        let hexId = DockerContainerID.hexId(for: container)
        try await ContainerLifecycleGate.shared.stopping(id: container.id) {
            try await LifecycleIntent.run(
                hexId: hexId,
                record: {
                    // Mark before the runtime call: a stop that throws because the VM
                    // already died on its own still suppresses auto-restart for that exit.
                    try? await RestartPolicyOverrideStore.shared.recordStopIntent(id: hexId, hasStarted: container.status.isActive)
                    await ContainerRestartState.shared.markExplicitlyStopped(id: container.id)
                },
                operation: operation,
                complete: {
                    try? await RestartPolicyOverrideStore.shared.recordStopped(id: hexId)
                }
            )
        }
    }

    private func stopInternal(container: ContainerSnapshot, signal: String?, timeout: Int?) async throws {
        let signal = signal ?? "SIGTERM"
        let options = ContainerStopOptions(timeoutInSeconds: Int32(timeout ?? 5), signal: signal)
        try await containerClient.withClient { try await $0.stop(id: container.id, opts: options) }
    }

    func kill(id: String, signal: String?) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }

        guard container.status == .running else {
            throw ClientContainerError.notRunning(id: container.id)
        }

        let signal = signal ?? "SIGKILL"
        try await stopping(container) {
            try await self.containerClient.withClient { try await $0.kill(id: container.id, signal: signal) }
        }
    }

    func restart(id: String, signal: String?, timeout: Int?) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        _ = try await restartRun(id: container.id, hexId: DockerContainerID.hexId(for: container), signal: signal, timeout: timeout)
    }

    func restartRun(id: String, hexId: String, signal: String?, timeout: Int?) async throws -> Int {
        try await Self.restartSerialized(id: id, hexId: hexId, steps: startSteps(id: id, hexId: hexId)) {
            try await self.stopInternal(container: $0, signal: signal, timeout: timeout)
        }
    }

    func delete(id: String) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        let hexId = DockerContainerID.hexId(for: container)
        try await deleteInstance(container, hexId: hexId)
        // After the delete, and by the native id: the reference a client holds may
        // be a derived Docker id, and a delete that failed leaves a container that
        // still needs its uploads.
        try await PreStartInjectionStore.shared.clear(containerId: container.id, hexId: hexId)
        ExtraHostsFile.remove(labels: container.configuration.labels)
    }

    private func deleteInstance(_ container: ContainerSnapshot, hexId: String) async throws {
        try await Self.removeInstance(hexId: hexId, nativeId: container.id) {
            // Again: the delete may have waited for a copy.
            try await Self.requireStillThere(nativeId: container.id, hexId: hexId) { try await getContainer(id: container.id) }
            try await containerClient.withClient { try await $0.delete(id: container.id) }
        }
    }

    /// Throws `removedMeanwhile` unless `lookup` still finds container `hexId` under the name `nativeId`.
    static func requireStillThere(nativeId: String, hexId: String, lookup: () async throws -> ContainerSnapshot?) async throws {
        let found: ContainerSnapshot?
        do {
            found = try await lookup()
        } catch ClientContainerError.ambiguousId {
            found = nil  // the name is gone, and reads as a Docker id prefix
        }
        guard let found, found.id == nativeId, DockerContainerID.hexId(for: found) == hexId else {
            throw ClientContainerError.removedMeanwhile(id: nativeId)
        }
    }

    /// Removes a container the way `delete(id:)` and `prune(filters:)` both must: the
    /// remove intent precedes the native delete, so a daemon that dies mid-delete can't
    /// let the next startup restore an instance the user asked to remove, and a
    /// successful delete forgets the container's network-connect aliases and drops its
    /// execs. `hexId` must be computed before the native delete, which removes the
    /// timestamp it's derived from.
    static func removeInstance(
        hexId: String,
        nativeId: String,
        store: RestartPolicyOverrideStore = .shared,
        _ nativeDelete: @Sendable () async throws -> Void
    ) async throws {
        try await LifecycleIntent.run(
            hexId: hexId,
            store: store,
            record: {
                try? await store.recordRemoveIntent(id: hexId)
            },
            operation: {
                try await deleteNative(nativeId: nativeId, nativeDelete)
                await ExecManager.shared.removeAll(forContainerHexId: hexId)
            },
            complete: {
                await store.remove(id: hexId)
            }
        )
    }

    /// Runs the native delete once no copy into the container is under way, then forgets its
    /// network-connect aliases, before any later cleanup that can throw. A failed delete keeps them
    /// for the next start.
    static func deleteNative(nativeId: String, _ nativeDelete: @Sendable () async throws -> Void) async throws {
        try await ContainerLifecycleGate.files.serialized(id: nativeId, nativeDelete)
        ConnectedNetworkAliases.shared.forget(nativeId: nativeId)
    }

    /// Apple Container has no rename and identifies containers by name, so a
    /// rename rebuilds the container under the new name, the same way staged
    /// files are applied before start. Only a container that never booted can
    /// be rebuilt without losing anything: one that ran has a private rootfs
    /// the rebuild would discard. That covers Compose's recreate, which renames
    /// its freshly created replacement before starting it.
    func rename(id: String, newName: String) async throws {
        let newId = ContainerNameUtility.sanitize(newName)
        guard ManagedContainer.nameValid(newId) else {
            throw ClientContainerError.invalidName(newName)
        }
        if let container = try await getContainer(id: id) {
            await PendingCopyUps.shared.waitUntilFinished(containerId: container.id)
        }
        try await Self.preStartInjectionAdmission.withSlot {
            guard let container = try await self.getContainerWithoutPreparationWait(id: id) else {
                throw ClientContainerError.notFound(id: id)
            }
            let oldId = container.id
            guard newId != oldId else { return }
            if try await self.getContainerWithoutPreparationWait(id: newId)?.id == newId {
                throw ClientContainerError.nameConflict(newId)
            }
            let rootfs = AppleContainerTimestampResolver.appSupportURL
                .appendingPathComponent("containers").appendingPathComponent(oldId)
                .appendingPathComponent("rootfs.ext4")
            guard container.status == .stopped, container.startedDate == nil,
                !FileManager.default.fileExists(atPath: rootfs.path)
            else {
                throw ClientContainerError.renameRequiresUnstarted(id: oldId)
            }

            // Keep the Docker id: clients hold it across the rename (Compose starts by it).
            let original = Self.pinningCreation(container)
            var configuration = original
            configuration.id = newId
            configuration.labels[DockerContainerID.idSeedLabel] = original.labels[DockerContainerID.idSeedLabel] ?? oldId
            let renamed = configuration

            let kernel = try await ClientKernel.getDefaultKernel(for: .current)
            let options = await PreStartInjectionStore.shared.createOptions(containerId: oldId)
            // Staged files and create options move first, while the container is
            // untouched: a move that fails then fails the rename with nothing changed,
            // where moving them last would leave a renamed container without them,
            // and a retry with the same name has nothing left to rename.
            try await PreStartInjectionStore.shared.move(from: oldId, to: newId)
            do {
                try await self.containerClient.withClient { try await $0.delete(id: oldId, force: true) }
            } catch {
                try? await PreStartInjectionStore.shared.move(from: newId, to: oldId)
                throw error
            }
            do {
                try await self.containerClient.withClient {
                    try await $0.create(configuration: renamed, options: options, kernel: kernel)
                }
            } catch {
                // Put the original back so a failed rename does not lose the container.
                try? await PreStartInjectionStore.shared.move(from: newId, to: oldId)
                do {
                    try await self.containerClient.withClient {
                        try await $0.create(configuration: original, options: options, kernel: kernel)
                    }
                } catch {
                    throw ClientContainerError.notFound(id: oldId)
                }
                throw error
            }
        }
    }

    // Poll until the container is no longer running, then return the real exit
    // code recorded by the background waiter started in start() (or by the
    // stdin-attach bootstrap path).
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        // Poll by the native ID; the request reference may have been a hex ID
        // or a truncated prefix of one.
        let id = container.id
        let store = ContainerExitCodeStore.shared
        let baseline = await store.waitBaseline(id: id, nextExit: condition == .nextExit)

        // `docker run` issues /wait BEFORE /start, so the container is still in
        // `.created` state when we arrive here — we must NOT treat "not running"
        // as "exited". Instead poll until the init process actually finishes and
        // its real exit code is recorded by the background waiter in start().
        // The container persists for the duration of /wait (docker removes it
        // only after /wait returns), so disappearing means a race/out-of-band
        // removal and we fall back to the recorded code (or 0).
        switch condition {
        case .healthy:
            // ContainerWaitRoute intercepts condition=healthy and polls HealthCheckManager
            // directly — this branch in the service should never be reached in production.
            throw ClientContainerError.unsupportedCondition(.healthy)

        case .notRunning, .nextExit, .removed:
            // Wait until the init process exits and its code is recorded. For
            // `--rm` the container can be deleted the instant it exits (racing
            // the recorder), so also stop once it's gone, then grace-poll the
            // store below. `next-exit` skips a code an earlier run left.
            while await store.get(id: id, since: baseline) == nil {
                let current = try await containerClient.withClient { try await $0.list() }.filter { $0.id == id }.first
                if current == nil {
                    var graceTries = 0
                    while await store.get(id: id, since: baseline) == nil && graceTries < 30 {
                        try await Task.sleep(nanoseconds: 100_000_000)  // 100ms
                        graceTries += 1
                    }
                    break
                }
                try await Task.sleep(nanoseconds: 100_000_000)  // 100ms
            }

            // `removed` must block until the container is actually gone, not just
            // exited — otherwise the requested condition was never satisfied.
            if condition == .removed {
                while (try await containerClient.withClient { try await $0.list() }.filter { $0.id == id }.first) != nil {
                    try await Task.sleep(nanoseconds: 200_000_000)  // 200ms
                }
            }
        }

        let code = await store.get(id: id, since: baseline) ?? 0
        return RESTContainerWait(statusCode: Int64(code))
    }

    /// The containers `prune(filters:)` deletes from `allContainers`, DNS sidecars already removed.
    static func pruneCandidates(_ allContainers: [ContainerSnapshot], filters: [String: [String]]) -> [ContainerSnapshot] {
        var containersToDelete: [ContainerSnapshot] = withoutPluginContainers(allContainers, unlessLabelFilters: filters["label"])
            .filter { $0.status == .stopped }

        for (key, values) in filters {
            switch key {
            case "until":
                containersToDelete = containersToDelete.filter { container in
                    guard let creationDate = AppleContainerTimestampResolver.containerCreationDate(container) else {
                        // If label is not present or invalid, don't prune
                        return false
                    }

                    for timestamp in values {
                        let untilDate: Date?
                        let dateFormatter = ISO8601DateFormatter()
                        if let date = dateFormatter.date(from: timestamp) {
                            untilDate = date
                        } else if let unixTimestamp = TimeInterval(timestamp) {
                            untilDate = Date(timeIntervalSince1970: unixTimestamp)
                        } else {
                            untilDate = nil
                        }

                        if let untilDate = untilDate {
                            if creationDate < untilDate {
                                return true  // Prune if created before the 'until' timestamp
                            }
                        }
                    }
                    return false
                }
            case "label":
                containersToDelete = containersToDelete.filter { container in
                    let labels = container.configuration.labels.filter { !CommitImageConfig.CreateRecord.isRecordLabel($0.key) }
                    return values.allSatisfy { labelFilter in
                        if labelFilter.contains("!=") {
                            if let eqIdx = labelFilter.range(of: "!=") {
                                let key = String(labelFilter.prefix(upTo: eqIdx.lowerBound))
                                let suffix = String(labelFilter.suffix(from: eqIdx.upperBound))
                                guard suffix.isEmpty else {
                                    return LabelNormalization.filterValue(in: labels, forKey: key) != suffix
                                }
                                return !LabelNormalization.filterContainsKey(key, in: labels)
                            }
                            return false
                        } else if labelFilter.contains("=") {
                            if let eqIdx = labelFilter.firstIndex(of: "=") {
                                let k = String(labelFilter.prefix(upTo: eqIdx))
                                let v = String(labelFilter.suffix(from: labelFilter.index(after: eqIdx)))
                                return LabelNormalization.filterValue(in: labels, forKey: k) == v
                            }
                            return false
                        } else {
                            return LabelNormalization.filterContainsKey(labelFilter, in: labels)
                        }
                    }
                }
            default:
                continue
            }
        }
        return containersToDelete
    }

    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) {
        let allContainers = Self.withoutDNSSidecars(try await containerClient.withClient { try await $0.list() })
        let containersToDelete = Self.pruneCandidates(allContainers, filters: filters)

        // NOTE: Apple container doesn't return the size of the container, only the
        //       image descriptor size (manifest) is logged.
        //       Perhaps we should fetch the image size ourselves.
        let spaceReclaimed: Int64 = 0

        var deletedIds: [String] = []

        for container in containersToDelete {
            do {
                let hexId = DockerContainerID.hexId(for: container)
                try await deleteInstance(container, hexId: hexId)
                // Pruning reclaims a container, so it reclaims what was staged for
                // it too: those files are whatever a client uploaded, secrets
                // included.
                try await PreStartInjectionStore.shared.clear(containerId: container.id, hexId: hexId)
                ExtraHostsFile.remove(labels: container.configuration.labels)
                deletedIds.append(container.id)
            } catch {
                continue
            }
        }

        return (deletedContainers: deletedIds, spaceReclaimed: spaceReclaimed)
    }
}
