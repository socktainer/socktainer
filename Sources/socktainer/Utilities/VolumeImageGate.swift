import ContainerResource
import Logging

/// Keeps a volume's image file from being rebuilt while a VM may have it attached: the VM
/// would go on writing to the old file.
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
    private var waiters: [(images: Set<String>, continuation: CheckedContinuation<Void, Never>)] = []

    /// How many starts and rebuilds wait for `image`.
    func waiting(for image: String) -> Int { waiters.count { $0.images.contains(image) } }

    /// Runs `body`, a start of `container`, while none of its volumes is being rebuilt.
    func whileStarting<T: Sendable>(_ container: ContainerSnapshot, _ body: @Sendable () async throws -> T) async rethrows -> T {
        let images = Self.volumeImages(of: container)
        while !rebuilding.isDisjoint(with: images) { await nextChange(images) }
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

    /// Keeps the volumes of the container created as `hexId` from being rebuilt, even after its start failed, until `launching`.
    func bootedWithoutProcess(hexId: String) {
        booted.insert(hexId)
    }

    /// The process of the container created as `hexId` is about to start, which takes the VM down if it fails.
    func launching(hexId: String) {
        booted.remove(hexId)
    }

    /// Runs `body`, which may change or replace the file at `image`, unless a container may have it attached.
    func rebuild(
        _ image: String,
        logger: Logger,
        listContainers: @Sendable () async throws -> [ContainerSnapshot],
        _ body: @Sendable () async -> Void
    ) async {
        while starting[image] != nil || rebuilding.contains(image) { await nextChange([image]) }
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

    private func nextChange(_ images: Set<String>) async {
        await withCheckedContinuation { waiters.append((images, $0)) }
    }

    private func wakeWaiters() {
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.continuation.resume() }
    }
}
