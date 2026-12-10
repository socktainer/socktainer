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
