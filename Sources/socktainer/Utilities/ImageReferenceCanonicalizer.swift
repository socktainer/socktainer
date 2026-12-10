import ContainerAPIClient
import ContainerPersistence

/// Image keys are written in canonical form (`ClientImage.normalizeReference`: default registry domain,
/// `library/`, `:latest`), so a rebuild through any path replaces the same key. Apple's store is a flat key
/// map, so a short key written before this (`foo:latest`) stays a separate key; the store is not rewritten.
/// `ImageIDResolver` prefers the canonical key, so lookups pick the newer image. The old short key is still
/// listed. When it names a different image it can be removed by image ID; when both keys name the same image,
/// removal by ID is refused as for any multi-tag image, and `container image delete <short key>` removes it.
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
