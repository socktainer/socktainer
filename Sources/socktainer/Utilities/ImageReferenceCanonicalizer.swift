import ContainerAPIClient
import ContainerPersistence

/// Image keys are written in canonical form (`ClientImage.normalizeReference`: default registry domain,
/// `library/`, `:latest`), so a rebuild through any path replaces the same key. Apple's store is a flat key
/// map, so a short key written before this (`foo:latest`) stays a separate key; the store is not rewritten.
/// `ImageIDResolver` prefers the canonical key, so lookups return the image last written under it (by a build,
/// pull, load or tag), not necessarily the newest image; the old short key stays listed as its own entry.
///
/// When both keys exist, `docker rmi foo` removes only the canonical key. Subsequent lookups can fall back
/// to an older image under the short key. Existing containers may still depend on that exact key, and Apple's
/// store has no atomic rename or conditional delete to retire it safely.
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
