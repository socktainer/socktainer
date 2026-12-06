import ArgumentParser

// CLI options
struct CLIOptions: ParsableArguments {
    @ArgumentParser.Flag(name: .long, help: "Show version")
    var version: Bool = false

    @ArgumentParser.Flag(
        name: .long, inversion: .prefixedNo,
        help: "Check Apple Container compatibility at startup before serving (a version mismatch only warns)")
    var checkCompatibility: Bool = true

    @ArgumentParser.Flag(
        name: .long,
        help: ArgumentHelp(
            "Check Apple Container compatibility, print the versions found and exit without starting the server.",
            discussion:
                "Does not bind the socket, run the Apple Container auto-start, or touch Docker contexts. Exit status: 0 compatible, 1 incompatible version, 69 Apple Container service unreachable or its version undetectable."
        ))
    var checkCompatibilityOnly: Bool = false

    @ArgumentParser.Flag(name: .long, inversion: .prefixedNo, help: "Start Apple Container's service automatically if it isn't already running")
    var autoStart: Bool = true

    @ArgumentParser.Flag(name: .long, inversion: .prefixedNo, help: "Create or update the 'socktainer' Docker context on startup")
    var dockerContext: Bool = true

    @ArgumentParser.Option(
        name: .long,
        help:
            "Sync mode for named volumes: nosync (default, ~1.5x faster for write-heavy workloads), fsync (honors guest fsyncs for durability), full (fully synchronous writes). Override per-volume with: docker volume create -o sync=fsync <name>"
    )
    var volumeSync: String = "nosync"

    @ArgumentParser.Option(
        name: .long,
        help: ArgumentHelp(
            "Upstream DNS server for non-container names, as an IPv4 address with optional port (<ipv4[:port]>, port defaults to 53), or 'auto' to follow the host's DNS resolvers as they change. Overrides SOCKTAINER_DNS_UPSTREAM. Default: the 'default' network's vmnet gateway.",
            valueName: "ipv4[:port]|auto")
    )
    var dnsUpstream: String?

    @ArgumentParser.Option(
        name: .long,
        help: ArgumentHelp(
            "Port the inter-container DNS server is first tried on (socktainer-dns mode); the next free one is taken when it is in use. Also settable via SOCKTAINER_DNS_PORT. Default: 2054.",
            valueName: "port")
    )
    var dnsPort: Int?

    mutating func validate() throws {
        if checkCompatibilityOnly && !checkCompatibility {
            throw ArgumentParser.ValidationError(
                "--check-compatibility-only cannot be combined with --no-check-compatibility")
        }
        if let dnsPort, !DNSPort.isValid(dnsPort) {
            throw ArgumentParser.ValidationError("Invalid --dns-port \(dnsPort): must be between 1 and 65535")
        }
        if let dnsUpstream, !DNSUpstream.isAuto(dnsUpstream) {
            do {
                _ = try DNSUpstream.parse(dnsUpstream)
            } catch {
                throw ArgumentParser.ValidationError("Invalid --dns-upstream: \(error)")
            }
        }
    }

    @ArgumentParser.Option(
        name: .long,
        help:
            "DNS resolution mode: socktainer-dns (default) or apple-dns (resolve via apple/container's built-in DNS). Also settable via SOCKTAINER_DNS_MODE."
    )
    var dnsMode: String?

    @ArgumentParser.Option(
        name: .long,
        help: ArgumentHelp(
            "Absolute path of the Unix socket the Docker API is served on. Also settable via SOCKTAINER_SOCKET_PATH. Its directory must be owner-only (0700), or is created so. Default: $HOME/.socktainer/container.sock.",
            valueName: "path")
    )
    var socketPath: String?

    @ArgumentParser.Option(
        name: .long,
        help: ArgumentHelp(
            "Absolute path of the directory socktainer keeps its own state in (restart policies, files staged for containers, generated /etc/hosts files). Also settable via SOCKTAINER_STATE_DIR. Default: Apple Container's application support directory.",
            valueName: "path")
    )
    var stateDir: String?
}
