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

    private var codes: [String: Int32] = [:]
    private var waiters: [String: [CheckedContinuation<Int32, Never>]] = [:]
    private var generations: [String: Int] = [:]
    /// The code `remove` cleared for a start, which a failed start may keep (`recordFailedStart`).
    private var cleared: [String: Int32] = [:]
    /// The generation of a start that failed after booting the container: no run records under it.
    private var bootFailedGeneration: [String: Int] = [:]
    /// The generation `remove` replaced before its run's code arrived: that code is kept in `cleared`.
    private var removedGeneration: [String: Int] = [:]

    /// Returns the current exit-code generation token for `id`.
    func currentGeneration(id: String) -> Int {
        generations[id, default: 0]
    }

    /// Records `code` only when `generation` still matches the active run for `id`.
    @discardableResult
    func set(id: String, code: Int32, generation: Int) -> Bool {
        guard generations[id, default: 0] == generation else {
            // The run a start replaced before its code arrived: a failed start may keep it.
            if removedGeneration[id] == generation {
                removedGeneration.removeValue(forKey: id)
                cleared[id] = code
            }
            return false
        }
        set(id: id, code: code)
        return true
    }

    func set(id: String, code: Int32) {
        codes[id] = code
        cleared.removeValue(forKey: id)
        removedGeneration.removeValue(forKey: id)
        // Resume anyone awaiting this container's exit code (e.g. the die-event observer),
        // delivering the authoritative recorded value rather than a timed-poll fallback.
        if let pending = waiters.removeValue(forKey: id) {
            for continuation in pending { continuation.resume(returning: code) }
        }
    }

    func get(id: String) -> Int32? {
        codes[id]
    }

    /// For `condition=next-exit`: the generation of a code already recorded when the wait
    /// begins, which belongs to an earlier run; nil when none is recorded.
    func nextExitBaseline(id: String) -> Int? {
        codes[id] == nil ? nil : generations[id, default: 0]
    }

    /// The recorded code, unless it is the one `baseline` (from `nextExitBaseline`) marks as
    /// an earlier run's and no new run has started since.
    func get(id: String, after baseline: Int?) -> Int32? {
        if let baseline, generations[id, default: 0] == baseline { return nil }
        return codes[id]
    }

    /// `keepsLateCode`: a code arriving for the replaced run is kept for a failed start; only
    /// ids a failed start records under need it.
    func remove(id: String, keepsLateCode: Bool = true) {
        if let code = codes.removeValue(forKey: id) {
            cleared[id] = code
            removedGeneration.removeValue(forKey: id)
        } else if keepsLateCode {
            // The replaced run's code is pending: an older cleared one must not stand in for it.
            cleared.removeValue(forKey: id)
            removedGeneration[id] = generations[id, default: 0]
        }
        generations[id, default: 0] += 1
    }

    /// Drops everything recorded for `id`: a new container reusing a deleted one's name gets
    /// its native id, and must not report that container's exit code.
    func forget(id: String) {
        codes.removeValue(forKey: id)
        cleared.removeValue(forKey: id)
        bootFailedGeneration.removeValue(forKey: id)
        removedGeneration.removeValue(forKey: id)
        generations[id, default: 0] += 1
    }

    /// A start succeeded: a later failed start keeps this run's code, not the one before.
    func started(id: String) {
        cleared.removeValue(forKey: id)
        removedGeneration.removeValue(forKey: id)
    }

    /// Whether a failed start read at `generation` has the earlier code known, or a newer start took over.
    func earlierCodeSettled(id: String, generation: Int) -> Bool {
        codes[id] != nil || cleared[id] != nil || generations[id, default: 0] != generation
    }

    /// A start failed after booting the container, before its run began.
    func failedAfterBoot(id: String) {
        bootFailedGeneration[id] = generations[id, default: 0]
    }

    /// Whether the failed start that read `generation` booted the container and began no run.
    func bootedWithoutRun(id: String, generation: Int) -> Bool {
        bootFailedGeneration[id] == generation
    }

    /// Records a failed start's exit code as moby's `containerStart` does: 127 and 126 always,
    /// a generic failure only over no earlier code or 0, else the earlier code stays. Opens a
    /// new generation, so a `next-exit` wait that began before the start returns, and a late
    /// waiter of an earlier run cannot overwrite it. Returns the recorded code, or nil when a
    /// newer start has opened a generation since `generation` was read.
    func recordFailedStart(id: String, code: Int32, generation: Int) -> Int32? {
        guard generations[id, default: 0] == generation else { return nil }
        var recorded = code
        // Not the wait-failure sentinel (-1): it stands for an unknown code, as 128 does.
        if code == ContainerStartRoute.unknownExitCode, let earlier = codes[id] ?? cleared[id], earlier > 0 {
            recorded = earlier
        }
        generations[id, default: 0] += 1
        set(id: id, code: recorded)
        return recorded
    }

    /// Suspends until the exit code for `id` is recorded, returning the exact recorded value.
    /// If a code is already present it returns immediately. This avoids the grace-poll/`?? 0`
    /// race that `wait(condition:)` is subject to under load — the recorder calls `set(id:)`
    /// with the real code once the init process exits, which resumes the waiter deterministically.
    func waitForCode(id: String) async -> Int32 {
        if let code = codes[id] { return code }
        return await withCheckedContinuation { continuation in
            waiters[id, default: []].append(continuation)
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
    func stop(id: String, signal: String?, timeout: Int?) async throws
    func restart(id: String, signal: String?, timeout: Int?) async throws
    func kill(id: String, signal: String?) async throws
    func delete(id: String) async throws
    func rename(id: String, newName: String) async throws
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64)
}

enum ClientContainerError: Error {
    case notFound(id: String)
    case notRunning(id: String)
    /// The container was removed, and maybe replaced under the same name, before its start
    /// or restart got its turn. Whatever holds the name now must be left alone.
    case removedBeforeStart(id: String)
    /// A restart whose start failed; `stopped`: it stopped a running container first.
    case startFailed(underlying: any Error, stopped: Bool)
    case ambiguousId(reference: String, matches: [String])
    case unsupportedCondition(ContainerWaitCondition)
    case invalidName(String)
    case nameConflict(String)
    case renameRequiresUnstarted(id: String)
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
                    guard container.status == .stopped, !container.hasNeverStarted else { return false }
                    return values.contains("0") || values.isEmpty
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
                result = result.filter { values.contains($0.configuration.image.reference) }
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
                result = result.filter { _ in false }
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

        if container.status == .running {
            return
        }

        try await Self.whenItsTurnToStart(container, lookup: { try await self.getContainer(id: $0) }) { current in
            try await self.startInternal(container: current)
        }
    }

    /// Runs `start` once the container's copy-up is done and a VM slot is free, unless it was
    /// removed meanwhile: a container created again under the same name has the same native id.
    static func whenItsTurnToStart(
        _ container: ContainerSnapshot,
        copyUps: PendingCopyUps = .shared,
        admission: VMLifecycleAdmission = .shared,
        attaches: PendingAttachStart = .shared,
        lookup: @Sendable (String) async throws -> ContainerSnapshot?,
        _ start: @Sendable (ContainerSnapshot) async throws -> Void
    ) async throws {
        let hexId = DockerContainerID.hexId(for: container)
        let attach = await attaches.parkedToken(containerId: container.id)
        try await copyUps.duringStart(containerId: container.id) {
            try await admission.withSlot {
                guard let current = try await lookup(container.id), DockerContainerID.hexId(for: current) == hexId else {
                    if let attach { await attaches.release(containerId: container.id, token: attach) }
                    throw ClientContainerError.removedBeforeStart(id: container.id)
                }
                try await start(current)
            }
        }
    }

    /// Rebuild a container so it carries the files copied into it before it was
    /// ever started.
    ///
    /// There is no API to add a mount to a container that already exists, so the
    /// only way to put the files where the guest will see them is to create it
    /// again with the mounts included. The name is kept, and the creation
    /// timestamp travels in a label, so the id the client holds does not change.
    private static let preStartInjectionAdmission = VMLifecycleAdmission(limit: 1)

    func prepareForStart(container: ContainerSnapshot) async throws {
        let staged = try await PreStartInjectionStore.shared.mounts(containerId: container.id)
        guard !staged.isEmpty else { return }
        try await rebuild(container: container, staged: staged)
    }

    func rebuild(container: ContainerSnapshot, staged: [Filesystem]) async throws {
        await PendingCopyUps.shared.waitUntilFinished(containerId: container.id)
        try await Self.preStartInjectionAdmission.withSlot {
            // Docker can issue /start while attach is preparing the same container.
            // Refresh under the gate so a stale snapshot cannot recreate it twice.
            guard let current = try await self.getContainerWithoutPreparationWait(id: container.id) else {
                throw ClientContainerError.notFound(id: container.id)
            }
            guard current.status == .stopped else { return }
            try await self.applyPreStartInjections(container: current, staged: staged)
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

    static func currentContainer(containerId: String) async throws -> ContainerSnapshot {
        let client = ReconnectingContainerClient(makeClient: { ContainerClient() })
        return try await preStartInjectionAdmission.withSlot {
            try await client.withClient { try await $0.get(id: containerId) }
        }
    }

    /// `hexId` tells the container an upload was sent to from one created since under its name.
    static func requireStillStopped(_ current: ContainerSnapshot, hexId: String) throws {
        guard DockerContainerID.hexId(for: current) == hexId else {
            throw ClientArchiveError.containerNotFound(id: current.id)
        }
        guard current.status == .stopped else {
            throw ClientArchiveError.startedDuringCopy(containerId: current.id)
        }
    }

    /// Rebuild a never-started container on the rootfs a directory upload was written
    /// into, the same way staged files are applied: Apple Container takes a rootfs
    /// override only at create. The caller holds back starts of the container.
    static func adoptOwnedRootfs(container: ContainerSnapshot, hexId: String, rootfs: Filesystem) async throws {
        let client = ReconnectingContainerClient(makeClient: { ContainerClient() })
        try await preStartInjectionAdmission.withSlot {
            let recorded = await PreStartInjectionStore.shared.createOptions(containerId: container.id)
            let kernel = try await ClientKernel.getDefaultKernel(for: .current)
            // Checked right before the delete, which goes by name and would take a replacement.
            let current = try await client.withClient { try await $0.get(id: container.id) }
            try requireStillStopped(current, hexId: hexId)
            guard current.startedDate == nil else {
                throw ClientArchiveError.startedDuringCopy(containerId: container.id)
            }
            let configuration = pinningCreation(current)
            try await client.withClient { try await $0.delete(id: container.id, force: true) }
            do {
                try await client.withClient {
                    try await $0.create(
                        configuration: configuration,
                        options: ContainerCreateOptions(autoRemove: recorded.autoRemove, rootFsOverride: rootfs),
                        kernel: kernel)
                }
            } catch {
                do {
                    try await client.withClient {
                        try await $0.create(configuration: configuration, options: recorded, kernel: kernel)
                    }
                } catch {
                    throw ClientContainerError.notFound(id: container.id)
                }
                throw error
            }
        }
    }

    /// A create can fail for the caller after Apple Container recorded the container: its reply
    /// was lost. Creating the container again would then give its rootfs a second owner.
    static func create(
        hexId: String, by nativeCreate: () async throws -> Void, lookup: () async throws -> ContainerSnapshot?
    ) async throws {
        do {
            try await nativeCreate()
        } catch {
            guard let recorded = try? await lookup(), DockerContainerID.hexId(for: recorded) == hexId else { throw error }
        }
    }

    /// Read before the native delete: the override is recorded in the bundle it removes.
    private static func rebuildOptions(containerId: String) async -> ContainerCreateOptions {
        let recorded = await PreStartInjectionStore.shared.createOptions(containerId: containerId)
        return ContainerCreateOptions(
            autoRemove: recorded.autoRemove,
            rootFsOverride: ContainerRootfs.shared.override(containerId: containerId))
    }

    /// `container`'s configuration with its creation time in a label: without it, the time is
    /// read from the container's directory, which a rebuild replaces, and its Docker id with it.
    static func pinningCreation(
        _ container: ContainerSnapshot,
        creationDate: (ContainerSnapshot) -> Date? = AppleContainerTimestampResolver.containerCreationDate
    ) -> ContainerConfiguration {
        var configuration = container.configuration
        let label = AppleContainerTimestampResolver.legacyCreationTimestampLabel
        if configuration.labels[label] == nil, let created = creationDate(container) {
            configuration.labels[label] = String(created.timeIntervalSince1970)
        }
        return configuration
    }

    private func applyPreStartInjections(container: ContainerSnapshot, staged: [Filesystem]) async throws {
        var configuration = Self.pinningCreation(container)
        guard let mounts = Self.mountsWithPreStartInjections(configuration.mounts, staged: staged) else { return }
        configuration.mounts = mounts
        let rebuilt = configuration

        let kernel = try await ClientKernel.getDefaultKernel(for: .current)
        let options = await Self.rebuildOptions(containerId: container.id)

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

    private func startInternal(container: ContainerSnapshot) async throws {
        // A client that attached before this start (`docker run`, `docker start -a`, attached
        // `docker compose up`) parked its pipes; boot with them so its stream gets the output.
        // Claimed before anything can fail, so every failure below reaches the waiting attach.
        let attached = await PendingAttachStart.shared.claim(containerId: container.id)
        let stdio = attached?.stdioArray ?? [nil, nil, nil]
        let hexContainerId = DockerContainerID.hexId(for: container)

        do {
            try await prepareForStart(container: container)
        } catch {
            if let attached {
                attached.closeAll()
                await PendingAttachStart.shared.finish(containerId: container.id, result: .failure(error))
            }
            throw error
        }

        let process: ClientProcess
        do {
            try DockerEnvFile.restore(for: container.configuration.mounts)
            try? await RestartPolicyOverrideStore.shared.recordStartIntent(id: hexContainerId)
            process = try await containerClient.withClient { try await $0.bootstrap(id: container.id, stdio: stdio) }
        } catch {
            if let attached {
                attached.closeAll()
                await PendingAttachStart.shared.finish(containerId: container.id, result: .failure(error))
            }
            // A container that is already booted was started by an earlier request.
            if isBenignStartRace(error) { return }
            throw error
        }

        let codeGeneration: Int
        do {
            // Clear any exit code recorded by a previous run of this container so
            // /wait blocks for the new init process rather than immediately
            // returning the stale code (e.g. after a restart).
            await ContainerExitCodeStore.shared.remove(id: container.id)
            // The attach monitor also records under the hex id, so a next-exit wait by it needs a new generation too.
            await ContainerExitCodeStore.shared.remove(id: hexContainerId, keepsLateCode: false)
            codeGeneration = await ContainerExitCodeStore.shared.currentGeneration(id: container.id)
            try await ExtraHostsFile.refresh(containerId: container.id)
            try await process.start()
            await ContainerExitCodeStore.shared.started(id: container.id)
            try? await RestartPolicyOverrideStore.shared.recordStarted(id: hexContainerId)
            // An automatic restart (the restart-policy observer marks the instance
            // pending before it calls start) must spend one unit of the same durable
            // budget instead of resetting it, so the retry count survives this daemon.
            if await ContainerRestartState.shared.isPendingRestart(id: container.id) {
                let attempt = await ContainerRestartState.shared.count(id: container.id)
                try? await RestartPolicyOverrideStore.shared.recordRestarted(id: hexContainerId, attempt: attempt)
            }
        } catch {
            if let attached {
                attached.closeAfterHandoff()
                await PendingAttachStart.shared.finish(containerId: container.id, result: .failure(error))
            }
            if isBenignStartRace(error) { return }
            // No run began, so no recorder reports it (`handleFailedStart`).
            await ContainerExitCodeStore.shared.failedAfterBoot(id: container.id)
            throw error
        }

        if attached != nil {
            // The attach stream takes it from here, including recording the exit code.
            await PendingAttachStart.shared.finish(
                containerId: container.id, result: .success(.init(process: process, codeGeneration: codeGeneration)))
            return
        }

        // Wait for the init process in the background so we can capture its
        // real exit code without blocking the /start response.
        let containerId = container.id
        let exitLogger = Logger(label: "socktainer.exitcode")
        Task.detached {
            let code = await ContainerExitCodeStore.resolveExitCode(logger: exitLogger) {
                try await process.wait()
            }
            // A newer run of this container may have started while the wait was in
            // flight; its exit code must not be clobbered by this run's late one.
            guard await ContainerExitCodeStore.shared.set(id: containerId, code: code, generation: codeGeneration) else {
                return
            }
            try? await RestartPolicyOverrideStore.shared.recordExit(id: hexContainerId, code: code)
        }
    }

    func stop(id: String, signal: String?, timeout: Int?) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        let hexId = DockerContainerID.hexId(for: container)

        // Mark before issuing the request: a stop that throws because the VM already died
        // on its own should still suppress restart-policy auto-restart for that exit.
        try await LifecycleIntent.run(
            hexId: hexId,
            record: {
                try? await RestartPolicyOverrideStore.shared.recordStopIntent(
                    id: hexId, hasStarted: container.status == .running || container.status == .stopping)
                // Mark before the runtime call: a stop that throws because the VM
                // already died on its own still suppresses auto-restart for that exit.
                await ContainerRestartState.shared.markExplicitlyStopped(id: container.id)
            },
            operation: {
                try await VMLifecycleAdmission.shared.withSlot {
                    try await self.stopInternal(container: container, signal: signal, timeout: timeout)
                }
            },
            complete: {
                try? await RestartPolicyOverrideStore.shared.recordStopped(id: hexId)
            }
        )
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
        let hexId = DockerContainerID.hexId(for: container)

        try await LifecycleIntent.run(
            hexId: hexId,
            record: {
                try? await RestartPolicyOverrideStore.shared.recordStopIntent(id: hexId, hasStarted: true)
                await ContainerRestartState.shared.markExplicitlyStopped(id: container.id)
            },
            operation: {
                try await containerClient.withClient { try await $0.kill(id: container.id, signal: signal) }
            },
            complete: {
                try? await RestartPolicyOverrideStore.shared.recordStopped(id: hexId)
            }
        )
    }

    func restart(id: String, signal: String?, timeout: Int?) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }

        let wasRunning = container.status == .running
        if wasRunning {
            await ContainerRestartState.shared.markExplicitlyStopped(id: container.id)
        }

        // Hold a single slot across stop+start: acquiring separately would let other queued
        // work run in between, leaving the container stopped longer than necessary.
        try await Self.whenItsTurnToStart(container, lookup: { try await self.getContainer(id: $0) }) { current in
            if wasRunning {
                try await self.stopInternal(container: current, signal: signal, timeout: timeout)
            }
            do {
                try await self.startInternal(container: current)
            } catch {
                throw ClientContainerError.startFailed(underlying: error, stopped: wasRunning)
            }
        }
    }

    func delete(id: String) async throws {
        guard let container = try await getContainer(id: id) else {
            throw ClientContainerError.notFound(id: id)
        }
        try await Self.removeInstance(hexId: DockerContainerID.hexId(for: container), nativeId: container.id) {
            try await containerClient.withClient { try await $0.delete(id: container.id) }
        }
        // After the delete, and by the native id: the reference a client holds may
        // be a derived Docker id, and a delete that failed leaves a container that
        // still needs its uploads.
        try await PreStartInjectionStore.shared.clear(containerId: container.id)
        ExtraHostsFile.remove(labels: container.configuration.labels)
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
        _ nativeDelete: () async throws -> Void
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

    /// Runs the native delete, then forgets the container's network-connect aliases,
    /// before any later cleanup that can throw. A failed delete keeps them for the next start.
    static func deleteNative(nativeId: String, _ nativeDelete: () async throws -> Void) async throws {
        try await ContainerRootfs.shared.deleting(containerId: nativeId, by: nativeDelete)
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
            guard container.status == .stopped, container.startedDate == nil,
                !ContainerRootfs.shared.hasBooted(containerId: oldId)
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
            let options = await Self.rebuildOptions(containerId: oldId)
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
                try await Self.create(hexId: DockerContainerID.hexId(for: container)) {
                    try await self.containerClient.withClient {
                        try await $0.create(configuration: renamed, options: options, kernel: kernel)
                    }
                } lookup: {
                    try await self.getContainerWithoutPreparationWait(id: newId)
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
            let store = ContainerExitCodeStore.shared
            let baseline = condition == .nextExit ? await store.nextExitBaseline(id: id) : nil
            while await store.get(id: id, after: baseline) == nil {
                let current = try await containerClient.withClient { try await $0.list() }.filter { $0.id == id }.first
                if current == nil {
                    var graceTries = 0
                    while await store.get(id: id, after: baseline) == nil && graceTries < 30 {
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

        let code = await ContainerExitCodeStore.shared.get(id: id) ?? 0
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
                try await Self.removeInstance(hexId: DockerContainerID.hexId(for: container), nativeId: container.id) {
                    try await containerClient.withClient { try await $0.delete(id: container.id) }
                }
                // Pruning reclaims a container, so it reclaims what was staged for
                // it too: those files are whatever a client uploaded, secrets
                // included.
                try await PreStartInjectionStore.shared.clear(containerId: container.id)
                ExtraHostsFile.remove(labels: container.configuration.labels)
                deletedIds.append(container.id)
            } catch {
                continue
            }
        }

        return (deletedContainers: deletedIds, spaceReclaimed: spaceReclaimed)
    }
}
