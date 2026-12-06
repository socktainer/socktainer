import Testing

@testable import socktainer

@Suite("DNSPort.resolve")
struct DNSPortTests {

    @Test("No flag nor env: 2054")
    func defaultPort() {
        let resolved = DNSPort.resolve(flag: nil, environment: [:])
        #expect(resolved.port == 2054)
        #expect(resolved.warning == nil)
    }

    @Test("SOCKTAINER_DNS_PORT sets it")
    func envSetsIt() {
        #expect(DNSPort.resolve(flag: nil, environment: ["SOCKTAINER_DNS_PORT": "2154"]).port == 2154)
    }

    @Test("--dns-port wins over SOCKTAINER_DNS_PORT")
    func flagWins() {
        #expect(DNSPort.resolve(flag: 2254, environment: ["SOCKTAINER_DNS_PORT": "2154"]).port == 2254)
    }

    @Test("An env value that is not a port is ignored with a warning", arguments: ["abc", "0", "70000"])
    func invalidEnvIgnored(value: String) {
        let resolved = DNSPort.resolve(flag: nil, environment: ["SOCKTAINER_DNS_PORT": value])
        #expect(resolved.port == 2054)
        #expect(resolved.warning?.contains("SOCKTAINER_DNS_PORT") == true)
    }

    @Test("Port bounds")
    func bounds() {
        #expect(DNSPort.isValid(1))
        #expect(DNSPort.isValid(65535))
        #expect(!DNSPort.isValid(0))
        #expect(!DNSPort.isValid(65536))
    }
}
