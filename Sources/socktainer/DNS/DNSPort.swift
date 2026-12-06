import Foundation

/// The port socktainer's DNS server is first tried on (`socktainer-dns` mode). When it is
/// taken, the server moves up to the next free one, so a second instance — a tool's private
/// one, say — still comes up; giving it a port of its own keeps the two apart from the start
/// and whichever starts first.
enum DNSPort {
    static let defaultPort = 2054

    /// `--dns-port` > `SOCKTAINER_DNS_PORT` env > 2054. An env value that is not a port is
    /// ignored, with the warning returned, as it always was; the flag is validated by
    /// argument parsing (see `CLIOptions.validate`).
    static func resolve(
        flag: Int?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (port: Int, warning: String?) {
        if let flag {
            return (flag, nil)
        }
        guard let env = environment["SOCKTAINER_DNS_PORT"], !env.isEmpty else {
            return (defaultPort, nil)
        }
        guard let port = Int(env), isValid(port) else {
            return (defaultPort, "Ignoring SOCKTAINER_DNS_PORT '\(env)': not a port number — using \(defaultPort)")
        }
        return (port, nil)
    }

    static func isValid(_ port: Int) -> Bool {
        (1...65535).contains(port)
    }
}
