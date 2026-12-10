import Testing

@testable import socktainer

@Suite("ImageListFilter.legacyShadowRule")
struct ImageListLegacyShadowTests {
    static let digestA = "sha256:" + String(repeating: "a", count: 64)
    static let digestB = "sha256:" + String(repeating: "b", count: 64)
    static let canonicalName = "docker.io/library/foo:latest"

    /// Stand-in for `ImageReferenceCanonicalizer.canonical` covering the references used here.
    static func canonical(_ reference: String) -> String? {
        reference == "foo:latest" ? canonicalName : reference
    }

    static func rule(_ reference: String, digest: String, store: [String: String]) -> ImageListFilter.LegacyKeyView {
        ImageListFilter.legacyShadowRule(
            reference: reference, digest: digest, canonicalDigests: store, canonical: canonical)
    }

    @Test("a legacy key whose canonical key holds the same digest is hidden")
    func hidesSameDigest() {
        let store = ["foo:latest": Self.digestA, Self.canonicalName: Self.digestA]
        #expect(Self.rule("foo:latest", digest: Self.digestA, store: store) == .hide)
    }

    @Test("a legacy key whose canonical key holds another digest is listed untagged")
    func untaggedWhenTagMoved() {
        let store = ["foo:latest": Self.digestA, Self.canonicalName: Self.digestB]
        #expect(Self.rule("foo:latest", digest: Self.digestA, store: store) == .untagged)
    }

    @Test("a lone legacy key is still shown")
    func showsLoneLegacyKey() {
        #expect(Self.rule("foo:latest", digest: Self.digestA, store: ["foo:latest": Self.digestA]) == .show)
    }

    @Test("canonical, untagged@ and digest keys are always shown")
    func showsCanonicalAndSpecialForms() {
        let store = ["foo:latest": Self.digestA, Self.canonicalName: Self.digestA]
        #expect(Self.rule(Self.canonicalName, digest: Self.digestA, store: store) == .show)
        #expect(Self.rule("untagged@\(Self.digestA)", digest: Self.digestA, store: store) == .show)
        #expect(Self.rule("foo@\(Self.digestA)", digest: Self.digestA, store: store) == .show)
        let unresolvable = ImageListFilter.legacyShadowRule(
            reference: "foo:latest", digest: Self.digestA, canonicalDigests: store, canonical: { _ in nil })
        #expect(unresolvable == .show)
    }
}
