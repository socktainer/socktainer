import ContainerResource
import Logging

/// Keeps a volume's image file from being rebuilt while a VM may have it attached: the VM
/// would go on writing to the old file, or over the new contents.
///
/// A container is reported as stopped until its init process has started, though its VM has the
/// volumes attached before that. So a start and a rebuild of the same image wait for each other.
/// A start by another process, such as `container start`, is not waited for, only noticed if the
/// container already runs when the rebuild begins.
actor VolumeImageGate {
    static let shared = VolumeImageGate()

    private var starting: [String: Int] = [:]
    /// Docker ids of containers whose VM is up without their process, though they are reported as stopped.
    private var booted: Set<String> = []
    private var rebuilding: Set<String> = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Runs `body`, a start of `container`, while none of its volumes is being rebuilt.
    func whileStarting<T: Sendable>(_ container: ContainerSnapshot, _ body: @Sendable () async throws -> T) async rethrows -> T {
        let images = Self.volumeImages(of: container)
        while !rebuilding.isDisjoint(with: images) { await nextChange() }
        for image in images { starting[image, default: 0] += 1 }
        defer {
            for image in images {
                let left = starting[image, default: 1] - 1
                starting[image] = left > 0 ? left : nil
            }
            wakeWaiters()
        }
        return try await body()
    }

    /// Keeps the volumes of `container` from being rebuilt, even after its start failed, until `launching`.
    func bootedWithoutProcess(_ container: ContainerSnapshot) {
        booted.insert(DockerContainerID.hexId(for: container))
    }

    /// The process of `container` is about to start, which takes the VM down if it fails.
    func launching(_ container: ContainerSnapshot) {
        booted.remove(DockerContainerID.hexId(for: container))
    }

    /// Runs `body`, which may change or replace the file at `image`, unless a container may have it attached.
    func rebuild(
        _ image: String,
        logger: Logger,
        listContainers: @Sendable () async throws -> [ContainerSnapshot],
        _ body: @Sendable () async -> Void
    ) async {
        while starting[image] != nil || rebuilding.contains(image) { await nextChange() }
        rebuilding.insert(image)
        defer {
            rebuilding.remove(image)
            wakeWaiters()
        }
        do {
            let user = try await listContainers().first {
                ($0.status != .stopped || booted.contains(DockerContainerID.hexId(for: $0))) && Self.volumeImages(of: $0).contains(image)
            }
            if let user {
                logger.warning("[volume-image] \(image) left as it is: container \(user.id) is using it")
                return
            }
        } catch {
            logger.warning("[volume-image] \(image) left as it is: could not list the containers: \(error)")
            return
        }
        await body()
    }

    private static func volumeImages(of container: ContainerSnapshot) -> Set<String> {
        Set(container.configuration.mounts.filter(\.isBlock).map(\.source))
    }

    private func nextChange() async {
        await withCheckedContinuation { waiters.append($0) }
    }

    private func wakeWaiters() {
        let waiting = waiters
        waiters = []
        for continuation in waiting { continuation.resume() }
    }
}
