import ContainerAPIClient
import ContainerPersistence
import ContainerResource
import ContainerizationError
import ContainerizationOCI
import Testing

@testable import socktainer

@Suite("ImageIDResolver")
struct ImageIDResolverTests {
    static let hex = "ad4f11f7c85f87c0a6d6c0fe492ad53f9cdcff6e8c88b881360c70eff701c67b"

    @Test("accepts full and short IDs, with or without sha256:")
    func acceptsIDs() {
        #expect(ImageIDResolver.candidateID("sha256:\(Self.hex)") == Self.hex)
        #expect(ImageIDResolver.candidateID(Self.hex) == Self.hex)
        #expect(ImageIDResolver.candidateID("bdf57e528e45") == "bdf57e528e45")
        #expect(ImageIDResolver.candidateID("sha256:bdf57e528e45") == "bdf57e528e45")
    }

    @Test("rejects references and malformed IDs")
    func rejectsNonIDs() {
        #expect(ImageIDResolver.candidateID("busybox:1.37") == nil)
        #expect(ImageIDResolver.candidateID("busybox") == nil)
        #expect(ImageIDResolver.candidateID("bdf57e528e4") == nil)  // 11 chars
        #expect(ImageIDResolver.candidateID("BDF57E528E45") == nil)
        #expect(ImageIDResolver.candidateID("bdf57e528e4z") == nil)
        #expect(ImageIDResolver.candidateID(Self.hex + "0") == nil)
    }

    @Test("matches a digest by full or short prefix")
    func matchesDigest() {
        let digest = "sha256:\(Self.hex)"
        #expect(ImageIDResolver.matches(Self.hex, digest: digest))
        #expect(ImageIDResolver.matches("ad4f11f7c85f", digest: digest))
        #expect(!ImageIDResolver.matches("bdf57e528e45", digest: digest))
    }

    static let arm64 = Platform(arch: "arm64", os: "linux", variant: nil)
    static let amd64 = Platform(arch: "amd64", os: "linux", variant: nil)
    static let image = ImageIDResolver.Candidate(
        digest: "sha256:aaaa1111" + String(repeating: "0", count: 56),
        configs: [(arm64, "sha256:bbbb1111" + String(repeating: "0", count: 56)), (amd64, "sha256:cccc1111" + String(repeating: "0", count: 56))]
    )

    @Test("an index digest match carries no platform")
    func indexDigestMatch() {
        #expect(ImageIDResolver.uniqueMatch("aaaa1111000000", in: [Self.image]) == .init(digest: Self.image.digest, platform: nil))
    }

    @Test("a config digest match carries that platform")
    func configDigestMatch() {
        #expect(ImageIDResolver.uniqueMatch("cccc1111000000", in: [Self.image]) == .init(digest: Self.image.digest, platform: Self.amd64))
    }

    @Test("the same image listed under several tags is not ambiguous")
    func duplicateTagsNotAmbiguous() {
        #expect(ImageIDResolver.uniqueMatch("bbbb1111000000", in: [Self.image, Self.image])?.platform == Self.arm64)
    }

    @Test("a prefix shared by distinct images is rejected")
    func ambiguousPrefixRejected() {
        let other = ImageIDResolver.Candidate(digest: "sha256:aaaa1111" + String(repeating: "f", count: 56), configs: [])
        #expect(ImageIDResolver.uniqueMatch("aaaa1111", in: [Self.image, other]) == nil)
        #expect(ImageIDResolver.uniqueMatch("aaaa11110000", in: [Self.image, other])?.digest == Self.image.digest)
        #expect(ImageIDResolver.uniqueMatch("aaaa1111ffff", in: [Self.image, other])?.digest == other.digest)
    }

    @Test("no match returns nil")
    func noMatch() {
        #expect(ImageIDResolver.uniqueMatch("dddd11110000", in: [Self.image]) == nil)
    }

    // MARK: - repo@sha256:<digest> references

    static let indexHex = String(repeating: "ab", count: 32)

    @Test("parses repo@sha256:<digest> references")
    func parsesDigestReferences() {
        let parsed = ImageIDResolver.parseDigestReference("example/tool@sha256:\(Self.indexHex)")
        #expect(parsed?.repository == "example/tool")
        #expect(parsed?.digest == "sha256:\(Self.indexHex)")
        #expect(ImageIDResolver.parseDigestReference("docker.io/library/busybox@sha256:\(Self.indexHex)")?.repository == "docker.io/library/busybox")
    }

    @Test("rejects plain references, tags and malformed digests")
    func rejectsNonDigestReferences() {
        #expect(ImageIDResolver.parseDigestReference("busybox:1.37") == nil)
        #expect(ImageIDResolver.parseDigestReference("busybox") == nil)
        #expect(ImageIDResolver.parseDigestReference("sha256:\(Self.indexHex)") == nil)
        #expect(ImageIDResolver.parseDigestReference("busybox@sha256:abc") == nil)
        #expect(ImageIDResolver.parseDigestReference("busybox@md5:\(Self.indexHex)") == nil)
        #expect(ImageIDResolver.parseDigestReference("@sha256:\(Self.indexHex)") == nil)
    }

    @Test("repository comparison ignores the docker.io and library/ defaults, tags and digests")
    func repositoryMatching() {
        #expect(ImageIDResolver.repositoryMatches("busybox", "docker.io/library/busybox:1.37"))
        #expect(ImageIDResolver.repositoryMatches("library/busybox", "busybox"))
        #expect(ImageIDResolver.repositoryMatches("example/tool", "docker.io/example/tool:arm64-v1"))
        #expect(ImageIDResolver.repositoryMatches("ghcr.io/apple/container", "ghcr.io/apple/container:latest"))
        #expect(ImageIDResolver.repositoryMatches("localhost:5000/app", "localhost:5000/app:dev"))
        #expect(!ImageIDResolver.repositoryMatches("busybox", "docker.io/library/alpine:3"))
        #expect(!ImageIDResolver.repositoryMatches("ghcr.io/apple/container", "docker.io/apple/container:latest"))
    }

    static let manifestHex = String(repeating: "12", count: 32)
    @Test("a digest equal to the index digest matches the index")
    func digestMatchesIndex() {
        let match = ImageIDResolver.digestMatch(
            "sha256:\(Self.indexHex)", indexDigest: "sha256:\(Self.indexHex)",
            manifests: [(digest: "sha256:\(Self.manifestHex)", platform: Self.arm64)])
        #expect(match == .index)
    }

    @Test("a per-platform manifest digest matches and carries that platform")
    func digestMatchesManifest() {
        // RepoDigests reports the selected platform's manifest digest, which is what clients send back.
        let match = ImageIDResolver.digestMatch(
            "sha256:\(Self.manifestHex)", indexDigest: "sha256:\(Self.indexHex)",
            manifests: [
                (digest: "sha256:" + String(repeating: "34", count: 32), platform: Self.amd64),
                (digest: "sha256:\(Self.manifestHex)", platform: Self.arm64),
            ])
        #expect(match == .manifest(Self.arm64))
    }

    @Test("an unknown digest matches nothing")
    func digestMatchesNothing() {
        let other = "sha256:" + String(repeating: "ef", count: 32)
        let match = ImageIDResolver.digestMatch(
            other, indexDigest: "sha256:\(Self.indexHex)",
            manifests: [(digest: "sha256:\(Self.manifestHex)", platform: Self.arm64)])
        #expect(match == nil)
    }

    @Test("the requested repository is qualified with the configured default registry")
    func qualifiesWithConfiguredDefaultRegistry() {
        let hub = ContainerSystemConfig()
        let ghcr = ContainerSystemConfig(registry: .init(domain: "ghcr.io"))
        #expect(ImageIDResolver.qualifiedRepository("team/app", containerSystemConfig: ghcr) == "ghcr.io/team/app")
        // A repository that already names a registry keeps it.
        #expect(ImageIDResolver.qualifiedRepository("docker.io/team/app", containerSystemConfig: ghcr) == "docker.io/team/app")
        #expect(ImageIDResolver.qualifiedRepository("team/app", containerSystemConfig: hub) == "docker.io/team/app")
    }

    @Test("with a private default registry, a digest in another registry's copy of the repository does not match")
    func privateDefaultRegistryIgnoresMirror() {
        let ghcr = ContainerSystemConfig(registry: .init(domain: "ghcr.io"))
        let requested = ImageIDResolver.qualifiedRepository("team/app", containerSystemConfig: ghcr)
        let stored = ["docker.io/team/app:latest", "ghcr.io/team/app:latest"]
        #expect(stored.filter { ImageIDResolver.repositoryMatches(requested, $0) } == ["ghcr.io/team/app:latest"])
    }

    @Test("repository comparison keeps registries apart")
    func repositoryComparisonKeepsRegistriesApart() {
        #expect(ImageIDResolver.repositoryMatches("registry.example.com/team/app", "registry.example.com/team/app:latest"))
        #expect(!ImageIDResolver.repositoryMatches("registry.example.com/team/app", "docker.io/team/app:latest"))
        #expect(!ImageIDResolver.repositoryMatches("docker.io/team/app", "registry.example.com/team/app:latest"))
        #expect(ImageIDResolver.repositoryMatches("docker.io/team/app", "team/app:latest"))
    }

    // MARK: - canonical key preference

    static let config = ContainerSystemConfig()

    private static func stored(_ reference: String, digest: String, annotated name: String) -> ClientImage {
        ClientImage(
            description: ImageDescription(
                reference: reference,
                descriptor: Descriptor(
                    mediaType: "application/vnd.oci.image.index.v1+json", digest: digest, size: 0,
                    annotations: [AnnotationKeys.containerizationImageName: name]
                )
            )
        )
    }

    @Test("a moved tag selects its new image, not the backup that inherited its name")
    func movedTag() async throws {
        let latest = "docker.io/library/foo:latest"
        let backup = Self.stored("docker.io/library/foo:bad", digest: Self.image.digest, annotated: latest)
        let current = Self.stored(latest, digest: "sha256:\(Self.indexHex)", annotated: "docker.io/library/foo:good")
        let images = [backup, current]
        for input in ["foo", "foo:latest", latest] {
            let image = try await ImageIDResolver.get(input, containerSystemConfig: Self.config) { images }
            #expect(image.reference == latest)
            #expect(image.digest == current.digest)
        }
        let saved = try await ImageIDResolver.resolve("foo:bad", containerSystemConfig: Self.config) { images }
        #expect(saved.image.digest == backup.digest)
    }

    @Test("a repository digest still selects the saved image regardless of its tag")
    func savedDigest() async throws {
        let backup = Self.stored("docker.io/library/foo:bad", digest: Self.image.digest, annotated: "docker.io/library/foo:latest")
        let resolved = try await ImageIDResolver.resolve("foo@\(Self.image.digest)", containerSystemConfig: Self.config) { [backup] }
        #expect(resolved.byID)
        #expect(resolved.image.reference == backup.reference)
    }

    @Test("a legacy library-prefixed key accepts the implicit latest tag")
    func libraryAlias() async throws {
        let legacy = Self.stored("library/foo:latest", digest: Self.image.digest, annotated: "library/foo:latest")
        let resolved = try await ImageIDResolver.resolve("library/foo", containerSystemConfig: Self.config) { [legacy] }
        #expect(resolved.image.reference == legacy.reference)
    }

    @Test("removing a moved tag does not expose the backup to a second delete")
    func removedTag() async throws {
        let latest = "docker.io/library/foo:latest"
        let backup = Self.stored("docker.io/library/foo:bad", digest: Self.image.digest, annotated: latest)
        do {
            _ = try await ImageIDResolver.resolve(latest, containerSystemConfig: Self.config) { [backup] }
            Issue.record("deleted tag still resolved")
        } catch let error as ContainerizationError {
            #expect(error.isCode(.notFound))
        }
    }

    @Test("a legacy short key resolves alone but never shadows a canonical key")
    func legacyShortKey() async throws {
        let short = "docker-mongodb:latest"
        let full = "docker.io/library/\(short)"
        let legacy = Self.stored(short, digest: Self.image.digest, annotated: short)
        let current = Self.stored(full, digest: "sha256:\(Self.indexHex)", annotated: full)
        for input in ["docker-mongodb", short, full] {
            let alone = try await ImageIDResolver.resolve(input, containerSystemConfig: Self.config) { [legacy] }
            #expect(alone.image.digest == legacy.digest)
            let both = try await ImageIDResolver.resolve(input, containerSystemConfig: Self.config) { [legacy, current] }
            #expect(both.image.digest == current.digest)
            #expect(!both.byID)
        }
    }

    @Test("deleting a name removes only its canonical key, after which a legacy short key answers to that name")
    func deleteExposesLegacyShortKey() async throws {
        let short = "foo:latest"
        let full = "docker.io/library/\(short)"
        let legacy = Self.stored(short, digest: Self.image.digest, annotated: short)
        let current = Self.stored(full, digest: "sha256:\(Self.indexHex)", annotated: full)
        let store = FakePruneStore(images: [legacy, current])

        let result = try await ClientImageService.delete(id: "foo", containerSystemConfig: Self.config, imageStore: store)

        #expect(await store.deleteCalls == [full])
        #expect(result.untagged == full)
        #expect(result.deletedDigest == current.digest)
        let alive = await store.aliveReferences
        #expect(alive == [short])
        // Known limitation, documented on ImageReferenceCanonicalizer: the name is not retired with its canonical key.
        let remaining = [legacy, current].filter { alive.contains($0.reference) }
        for input in ["foo", short, full] {
            let next = try await ImageIDResolver.resolve(input, containerSystemConfig: Self.config) { remaining }
            #expect(next.image.reference == short)
            #expect(next.image.digest == legacy.digest)
            #expect(!next.byID)
        }
    }

    @Test("pushImage matches only the exact normalized live store key")
    func pushImageMatchesExactCanonicalKey() throws {
        let short = "foo:latest"
        let full = "docker.io/library/\(short)"
        let legacy = Self.stored(short, digest: Self.image.digest, annotated: full)
        let stale = Self.stored("docker.io/library/foo:bad", digest: Self.image.digest, annotated: full)
        let canonical = Self.stored(full, digest: "sha256:\(Self.indexHex)", annotated: "docker.io/library/foo:good")

        for images in [[legacy], [stale]] {
            do {
                _ = try ClientImageService.pushImage(for: full, in: images)
                Issue.record("expected notFound for \(images.map(\.reference))")
            } catch ClientImageError.notFound(let id) {
                #expect(id == full)
            }
        }
        #expect(try ClientImageService.pushImage(for: full, in: [canonical]).digest == canonical.digest)
        #expect(try ClientImageService.pushImage(for: full, in: [legacy, canonical]).digest == canonical.digest)
    }
}
