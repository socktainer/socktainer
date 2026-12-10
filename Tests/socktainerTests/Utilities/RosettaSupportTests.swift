import Testing

@testable import socktainer

/// Rosetta used to be enabled only for amd64 containers, so an arm64 container (for example a BuildKit builder
/// started by `docker buildx create --driver docker-container`) could not run x86_64 binaries under Rosetta, and
/// BuildKit fell back to QEMU for amd64 builds.
@Suite("RosettaSupport.enabled")
struct RosettaSupportTests {

    @Test(
        "Which containers get Rosetta",
        arguments: [
            // host, container, availability, expected
            ("arm64", "arm64", RosettaSupport.Availability.installed, true),
            ("arm64", "arm64", .notInstalled, false),
            ("arm64", "arm64", .notSupported, false),
            ("arm64", "amd64", .installed, true),
            ("arm64", "amd64", .notInstalled, true),
            ("amd64", "amd64", .installed, false),
            ("amd64", "arm64", .installed, false),
        ])
    func enabled(host: String, container: String, availability: RosettaSupport.Availability, expected: Bool) {
        #expect(
            RosettaSupport.enabled(hostArchitecture: host, containerArchitecture: container, availability: availability)
                == expected)
    }
}
