import Foundation
import Logging

/// Performs the full `--rm` cleanup once an exit observer's `claimForExit` grants it
/// (or, after a failed start, the persisted create options say `--rm`):
/// DNS alias unregistration, the `destroy` event, and clearing the cache entry. Shared by the
/// three paths that observe a `--rm` container's exit directly — start, attach, attach-WS —
/// since Apple Container reaps `--rm` containers itself and no DELETE ever reaches
/// `ContainerDeleteRoute`, and by `/start` removing one whose start failed.
enum ContainerAutoRemoveCleanup {
    /// Whether an exit observer cleans up after the exit: it takes the `--rm` mark by `markId`,
    /// unless a failed start holds the recorded `--rm` (`handleFailedStart`), which then does it.
    static func claimForExit(markId: String, nativeId: String) async -> Bool {
        guard let hexId = await ContainerInfoCache.shared.consumeAutoRemove(id: markId, nativeId: nativeId) else {
            return false
        }
        return await PreStartInjectionStore.shared.claimAutoRemove(containerId: nativeId, hexId: hexId) != .taken
    }

    /// The returned task removes the container's own rootfs. It waits for Apple Container to
    /// delete the record, and an attach stream must not stay open for that long.
    @discardableResult
    static func perform(
        hexId: String,
        nativeId: String,
        fallbackImage: String,
        fallbackLabels: [String: String],
        dnsServer: SocktainerDNSServer?,
        broadcaster: EventBroadcaster?,
        rootfs: ContainerRootfs = .shared,
        removeVolumes: @Sendable ([String]) async -> Void = { names in
            await ContainerAnonymousVolumes.remove(names: names, logger: Logger(label: "socktainer.autoremove"), retries: 30)
        }
    ) async -> Task<Void, Never> {
        let cached = await ContainerInfoCache.shared.get(id: hexId)
        let labels = cached?.labels ?? fallbackLabels

        await removeVolumes(ContainerAnonymousVolumes.names(labels: labels))
        ExtraHostsFile.remove(labels: labels)

        if let dnsServer {
            ContainerAliasCleanup.unregisterAllAliases(
                nativeId: nativeId,
                labels: labels,
                cachedIP: cached?.ip,
                dnsServer: dnsServer
            )
            ConnectedNetworkAliases.shared.forget(nativeId: nativeId)
        }
        if let broadcaster {
            await broadcaster.broadcast(
                ContainerAttachRoute.makeAutoRemoveEvent(
                    id: hexId,
                    image: cached?.image ?? fallbackImage,
                    name: cached?.nativeId ?? nativeId,
                    labels: labels
                ))
        }
        await ContainerInfoCache.shared.remove(id: hexId)
        await RestartPolicyOverrideStore.shared.remove(id: hexId)
        await ExecManager.shared.removeAll(forContainerHexId: hexId)
        // `--rm` containers are reaped here instead of through DELETE, so this is where their
        // die-event bookkeeping is released. It also refuses later claims: a second observer
        // still resolving the same exit would otherwise find no record and emit another `die`.
        await DieEventOwnership.shared.forget(id: cached?.nativeId ?? nativeId)
        return Task.detached(priority: .utility) { await rootfs.releaseReaped(hexId: hexId) }
    }
}
