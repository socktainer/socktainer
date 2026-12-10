import ContainerPersistence
import Foundation
import Testing

@testable import socktainer

@Suite("ImageReferenceCanonicalizer")
struct ImageReferenceCanonicalizerTests {
    static let config = ContainerSystemConfig()
    static let digestA = "sha256:" + String(repeating: "a", count: 64)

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
}
