import Containerization
import Virtualization

/// Which container VMs get Rosetta. colima and Docker Desktop register x86_64 emulation once for their shared VM, so
/// every container can run x86_64 binaries; each Apple container is its own VM, so socktainer decides per container.
enum RosettaSupport {
    enum Availability: String, Sendable {
        case installed
        case notInstalled = "not installed"
        case notSupported = "not supported"
    }

    /// The host's Rosetta state, read from the Virtualization framework.
    static var hostAvailability: Availability {
        #if arch(arm64)
        switch VZLinuxRosettaDirectoryShare.availability {
        case .installed: return .installed
        case .notInstalled: return .notInstalled
        case .notSupported: return .notSupported
        @unknown default: return .notSupported
        }
        #else
        return .notSupported
        #endif
    }

    /// An amd64 container always gets Rosetta; Apple installs it on first use when it is missing. Any other container
    /// gets it only when Rosetta is already installed, so x86_64 binaries inside it (such as the amd64 steps of a
    /// BuildKit build) run under Rosetta instead of an emulator, without prompting to install Rosetta.
    static func enabled(hostArchitecture: String, containerArchitecture: String, availability: Availability) -> Bool {
        guard hostArchitecture == "arm64" else { return false }
        return containerArchitecture == "amd64" || availability == .installed
    }

    /// Where BuildKit (`moby/buildkit`) and Dagger's engine ship their bundled x86_64 QEMU. Both run amd64 steps
    /// under it whenever their amd64 self-check fails, and that check always fails under Rosetta: it runs in an
    /// empty chroot, where Rosetta cannot open `/proc/self/exe` (moby/buildkit#7110). With the file masked, the
    /// emulator lookup finds nothing executable and the step runs natively, which the kernel hands to Rosetta.
    static let bundledX86EmulatorPaths = ["/usr/bin/buildkit-qemu-x86_64", "/usr/local/bin/buildkit-qemu-x86_64"]

    /// The masked paths for a container: `requested` (nil means the runtime default) plus the bundled x86_64
    /// emulators when a non-amd64 container has Rosetta. The runtime bind-mounts `/dev/null` over a masked file and
    /// skips a path the image does not have, so images without the emulators are unaffected.
    static func maskedPaths(_ requested: [String]?, rosetta: Bool, containerArchitecture: String) -> [String]? {
        guard rosetta, containerArchitecture != "amd64" else { return requested }
        let base = requested ?? LinuxContainer.defaultMaskedPaths()
        return base + bundledX86EmulatorPaths.filter { !base.contains($0) }
    }

    /// The startup log line describing what `availability` means for containers.
    static func startupMessage(hostArchitecture: String, availability: Availability) -> String {
        guard hostArchitecture == "arm64" else {
            return "Rosetta: not applicable on \(hostArchitecture); containers run natively"
        }
        switch availability {
        case .installed:
            return "Rosetta: installed; every container gets Rosetta for x86_64 binaries"
        case .notInstalled:
            return "Rosetta: not installed; only amd64 containers get Rosetta (installed on first use)"
        case .notSupported:
            return "Rosetta: not supported on this host; amd64 containers cannot run"
        }
    }
}
