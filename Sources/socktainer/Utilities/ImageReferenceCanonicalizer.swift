import ContainerAPIClient
import ContainerPersistence

/// Image keys are written in canonical form (`ClientImage.normalizeReference`: default registry domain,
/// `library/`, `:latest`). Apple's store is a flat key map, so `foo:latest` and `docker.io/library/foo:latest`
/// are unrelated keys; the store is never rewritten to merge them. Legacy short keys already in a store are
/// handled at read time instead: `ImageIDResolver` prefers the canonical key, and `GET /images/json` applies
/// `ImageListFilter.legacyShadowRule`.
enum ImageReferenceCanonicalizer {
    /// `ClientImage.normalizeReference` (default registry domain, `library/`, `:latest`), except that the
    /// store's `untagged@<digest>` keys and `repo@sha256:` digest references are returned unchanged.
    static func canonical(_ reference: String, containerSystemConfig: ContainerSystemConfig) throws -> String {
        if reference.hasPrefix("untagged@") || reference.contains("@sha256:") {
            return reference
        }
        return try ClientImage.normalizeReference(reference, containerSystemConfig: containerSystemConfig)
    }
}
