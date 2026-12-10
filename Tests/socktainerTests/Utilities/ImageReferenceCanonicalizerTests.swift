import ContainerPersistence
import ContainerResource
import ContainerizationOCI
import Foundation
import Logging
import Testing

@testable import socktainer

@Suite("ImageReferenceCanonicalizer")
struct ImageReferenceCanonicalizerTests {
    static let config = ContainerSystemConfig()
    static let digestA = "sha256:" + String(repeating: "a", count: 64)
    static let digestB = "sha256:" + String(repeating: "b", count: 64)
    static let digestC = "sha256:" + String(repeating: "c", count: 64)

    static func canonical(_ reference: String) throws -> String {
        try ImageReferenceCanonicalizer.canonical(reference, containerSystemConfig: config)
    }

    @Test("qualifies and tags names, leaves ID and digest forms alone")
    func canonicalForms() throws {
        #expect(try Self.canonical("docker-mongodb") == "docker.io/library/docker-mongodb:latest")
        #expect(try Self.canonical("docker-mongodb:latest") == "docker.io/library/docker-mongodb:latest")
        #expect(try Self.canonical("docker.io/library/x:1") == "docker.io/library/x:1")
        #expect(try Self.canonical("ghcr.io/o/x") == "ghcr.io/o/x:latest")
        #expect(try Self.canonical("localhost:5000/x:1") == "localhost:5000/x:1")
        #expect(try Self.canonical("untagged@\(Self.digestA)") == "untagged@\(Self.digestA)")
        #expect(try Self.canonical("repo@\(Self.digestA)") == "repo@\(Self.digestA)")
        #expect(try Self.canonical(Self.config.vminit.image) == Self.config.vminit.image)
    }

    @Test("aliases are the other keys that canonicalise to the same reference")
    func aliasDetection() {
        let stored = [
            StoredImageReference(reference: "docker-mongodb:latest", digest: Self.digestA),
            StoredImageReference(reference: "docker.io/library/docker-mongodb:latest", digest: Self.digestB),
            StoredImageReference(reference: "other:latest", digest: Self.digestC),
            StoredImageReference(reference: "untagged@\(Self.digestC)", digest: Self.digestC),
        ]
        let aliases = ImageReferenceCanonicalizer.aliases(
            of: "docker.io/library/docker-mongodb:latest", in: stored, containerSystemConfig: Self.config)
        #expect(aliases.map(\.reference) == ["docker-mongodb:latest"])
    }

    final class FakeStore: ImageReferenceStore, @unchecked Sendable {
        enum Call: Equatable {
            case tag(String, String)
            case delete(String)
        }
        let stored: [StoredImageReference]
        var calls: [Call] = []
        init(_ stored: [StoredImageReference]) { self.stored = stored }

        func references() async throws -> [StoredImageReference] { stored }
        func tag(_ reference: String, as new: String) async throws { calls.append(.tag(reference, new)) }
        func delete(reference: String) async throws { calls.append(.delete(reference)) }
    }

    static func supersede(_ canonical: String, in store: FakeStore) async {
        await ImageReferenceCanonicalizer.supersede(
            canonical: canonical, containerSystemConfig: config, store: store, logger: Logger(label: "test"))
    }

    @Test("an alias whose digest no other key holds is retagged dangling before it is deleted")
    func retagsBeforeDelete() async {
        let store = FakeStore([
            StoredImageReference(reference: "docker-mongodb:latest", digest: Self.digestA),
            StoredImageReference(reference: "docker.io/library/docker-mongodb:latest", digest: Self.digestB),
            StoredImageReference(reference: "other:latest", digest: Self.digestC),
        ])
        await Self.supersede("docker.io/library/docker-mongodb:latest", in: store)
        #expect(
            store.calls == [
                .tag("docker-mongodb:latest", "untagged@\(Self.digestA)"),
                .delete("docker-mongodb:latest"),
            ])
    }

    @Test("an alias sharing its digest with another key is still retagged first, so a concurrent move cannot orphan it")
    func sharedDigestStillPreserved() async {
        let store = FakeStore([
            StoredImageReference(reference: "docker-mongodb:latest", digest: Self.digestA),
            StoredImageReference(reference: "docker.io/library/docker-mongodb:latest", digest: Self.digestA),
        ])
        await Self.supersede("docker.io/library/docker-mongodb:latest", in: store)
        #expect(
            store.calls == [
                .tag("docker-mongodb:latest", "untagged@\(Self.digestA)"),
                .delete("docker-mongodb:latest"),
            ])
    }

    @Test("every alias is retagged before it is deleted")
    func twoAliasesOneDigest() async {
        let store = FakeStore([
            StoredImageReference(reference: "docker-mongodb:latest", digest: Self.digestA),
            StoredImageReference(reference: "docker-mongodb", digest: Self.digestA),
            StoredImageReference(reference: "docker.io/library/docker-mongodb:latest", digest: Self.digestB),
        ])
        await Self.supersede("docker.io/library/docker-mongodb:latest", in: store)
        #expect(
            store.calls == [
                .tag("docker-mongodb:latest", "untagged@\(Self.digestA)"),
                .delete("docker-mongodb:latest"),
                .tag("docker-mongodb", "untagged@\(Self.digestA)"),
                .delete("docker-mongodb"),
            ])
    }

    @Test("the image list hides an untagged key only while its digest is still tagged")
    func hidesRedundantUntagged() {
        let keys = [
            StoredImageReference(reference: "untagged@\(Self.digestA)", digest: Self.digestA),
            StoredImageReference(reference: "docker.io/library/docker-mongodb:latest", digest: Self.digestA),
            StoredImageReference(reference: "untagged@\(Self.digestB)", digest: Self.digestB),
        ]
        let shown = ImageListFilter.hidingRedundantUntagged(keys, reference: \.reference, digest: \.digest)
        #expect(shown.map(\.reference) == ["docker.io/library/docker-mongodb:latest", "untagged@\(Self.digestB)"])
    }

    @Test("a container recreated after its image key moved is rebound to a key with the same digest")
    func recreateRebindsToSameDigest() throws {
        let descriptor = Descriptor(mediaType: "application/vnd.oci.image.index.v1+json", digest: Self.digestA, size: 1)
        let image = ImageDescription(reference: "docker-mongodb:latest", descriptor: descriptor)
        let stored = [
            StoredImageReference(reference: "docker.io/library/docker-mongodb:latest", digest: Self.digestB),
            StoredImageReference(reference: "untagged@\(Self.digestA)", digest: Self.digestA),
        ]
        #expect(ClientContainerService.imageKeyForRecreate(image, stored: stored).reference == "untagged@\(Self.digestA)")
        let present = stored + [StoredImageReference(reference: "docker-mongodb:latest", digest: Self.digestA)]
        #expect(ClientContainerService.imageKeyForRecreate(image, stored: present).reference == "docker-mongodb:latest")
    }

    @Test("nothing to supersede for an ID form or a store without aliases")
    func noAliasesNoCalls() async {
        let store = FakeStore([
            StoredImageReference(reference: "docker.io/library/docker-mongodb:latest", digest: Self.digestB),
            StoredImageReference(reference: "other:latest", digest: Self.digestC),
        ])
        await Self.supersede("docker.io/library/docker-mongodb:latest", in: store)
        await Self.supersede("untagged@\(Self.digestC)", in: store)
        #expect(store.calls.isEmpty)
    }
}
