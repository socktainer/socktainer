import ContainerAPIClient
import ContainerPersistence
import Containerization
import Logging

/// One image key as the store holds it.
struct StoredImageReference: Equatable, Sendable {
    let reference: String
    let digest: String
}

/// Seam over the image store calls `supersede` needs, so it can be unit-tested with a fake.
protocol ImageReferenceStore: Sendable {
    /// Every key in the store with the digest it points at.
    func references() async throws -> [StoredImageReference]
    /// Add `new` as another key for the image stored under the exact key `reference`.
    func tag(_ reference: String, as new: String) async throws
    /// Remove the exact key `reference`, without garbage-collecting blobs.
    func delete(reference: String) async throws
}

/// The store behind Apple Container's API server (`ClientImage`).
struct ClientImageReferenceStore: ImageReferenceStore {
    func references() async throws -> [StoredImageReference] {
        try await ClientImage.list().map { StoredImageReference(reference: $0.reference, digest: $0.digest) }
    }

    func tag(_ reference: String, as new: String) async throws {
        // Matched on the exact key: ClientImage.get prefers an annotation match, which may be another image.
        guard let image = try await ClientImage.list().first(where: { $0.reference == reference }) else {
            throw ClientImageError.notFound(id: reference)
        }
        _ = try await image.tag(new: new)
    }

    func delete(reference: String) async throws {
        try await ClientImage.delete(reference: reference, garbageCollect: false)
    }
}

/// An on-disk `ImageStore` opened directly, as `load` and `import` do.
struct LocalImageReferenceStore: ImageReferenceStore {
    let store: ImageStore

    func references() async throws -> [StoredImageReference] {
        try await store.list().map { StoredImageReference(reference: $0.reference, digest: $0.digest) }
    }

    func tag(_ reference: String, as new: String) async throws {
        _ = try await store.tag(existing: reference, new: new)
    }

    func delete(reference: String) async throws {
        try await store.delete(reference: reference, performCleanup: false)
    }
}

/// Keeps one stored key per image reference. Apple's store is a flat key map, so `foo:latest` and
/// `docker.io/library/foo:latest` are two unrelated keys, and `ClientImage.get` prefers the one whose
/// `com.apple.containerization.image.name` annotation matches, which shadows a newer image under the
/// qualified key. Every socktainer write therefore stores the canonical form and then supersedes the
/// other spellings of it.
enum ImageReferenceCanonicalizer {
    /// `ClientImage.normalizeReference` (default registry domain, `library/`, `:latest`), except that the
    /// store's `untagged@<digest>` keys and `repo@sha256:` digest references are returned unchanged.
    static func canonical(_ reference: String, containerSystemConfig: ContainerSystemConfig) throws -> String {
        if reference.hasPrefix("untagged@") || reference.contains("@sha256:") {
            return reference
        }
        return try ClientImage.normalizeReference(reference, containerSystemConfig: containerSystemConfig)
    }

    /// The keys other than `canonical` itself that canonicalise to `canonical`.
    static func aliases(
        of canonical: String, in stored: [StoredImageReference], containerSystemConfig: ContainerSystemConfig
    ) -> [StoredImageReference] {
        stored.filter {
            $0.reference != canonical && (try? Self.canonical($0.reference, containerSystemConfig: containerSystemConfig)) == canonical
        }
    }

    /// Removes every other key that canonicalises to `canonical`, as Docker moves a tag. An alias whose
    /// digest no other key holds is first retagged `untagged@<digest>`, so the old image stays listed as a
    /// dangling `<none>` image and its layers stay referenced (an orphan-blob cleanup would otherwise
    /// reclaim layers a container may still use). Blobs are never garbage-collected here.
    ///
    /// There is no startup migration: duplicates already in a store are tolerated by `ImageIDResolver`,
    /// which prefers the canonical key, and are cleaned up the next time that reference is written.
    ///
    /// Failures are logged, not thrown: the write that called this has already succeeded.
    static func supersede(
        canonical: String, containerSystemConfig: ContainerSystemConfig, store: ImageReferenceStore, logger: Logger
    ) async {
        if canonical.hasPrefix("untagged@") || canonical.contains("@sha256:") {
            return
        }
        do {
            var remaining = try await store.references()
            for alias in aliases(of: canonical, in: remaining, containerSystemConfig: containerSystemConfig) {
                remaining.removeAll { $0.reference == alias.reference }
                if !remaining.contains(where: { $0.digest == alias.digest }) {
                    let dangling = "untagged@\(alias.digest)"
                    try await store.tag(alias.reference, as: dangling)
                    remaining.append(StoredImageReference(reference: dangling, digest: alias.digest))
                }
                try await store.delete(reference: alias.reference)
                logger.info("Superseded image reference \(alias.reference) by \(canonical)")
            }
        } catch {
            logger.warning("Could not supersede other references of \(canonical): \(error)")
        }
    }
}
