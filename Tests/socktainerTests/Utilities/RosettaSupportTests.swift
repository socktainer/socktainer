import Containerization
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

/// Rosetta alone does not move BuildKit (or Dagger's engine) off QEMU: their amd64 self-check runs in an empty chroot
/// where Rosetta cannot start, so they pick their bundled `buildkit-qemu-x86_64`. Masking that file makes them run amd64
/// steps natively, under Rosetta.
@Suite("RosettaSupport.maskedPaths")
struct RosettaMaskedPathsTests {
    private let emulators = RosettaSupport.bundledX86EmulatorPaths

    @Test("With Rosetta, the runtime default list gains the bundled emulators")
    func defaultListExtended() {
        let masked = RosettaSupport.maskedPaths(nil, rosetta: true, containerArchitecture: "arm64")
        #expect(masked == LinuxContainer.defaultMaskedPaths() + emulators)
    }

    @Test("An explicit empty list (privileged or systempaths=unconfined) still masks the emulators")
    func emptyListGainsEmulators() {
        #expect(RosettaSupport.maskedPaths([], rosetta: true, containerArchitecture: "arm64") == emulators)
    }

    @Test("An explicit list is kept and extended, without duplicates")
    func explicitListExtended() {
        let requested = ["/proc/kcore", "/usr/bin/buildkit-qemu-x86_64"]
        #expect(
            RosettaSupport.maskedPaths(requested, rosetta: true, containerArchitecture: "arm64")
                == requested + ["/usr/local/bin/buildkit-qemu-x86_64"])
    }

    @Test(
        "Without Rosetta, or for an amd64 container, the request is unchanged",
        arguments: [(false, "arm64"), (true, "amd64")])
    func unchanged(rosetta: Bool, architecture: String) {
        #expect(RosettaSupport.maskedPaths(nil, rosetta: rosetta, containerArchitecture: architecture) == nil)
        #expect(RosettaSupport.maskedPaths(["/x"], rosetta: rosetta, containerArchitecture: architecture) == ["/x"])
    }
}
