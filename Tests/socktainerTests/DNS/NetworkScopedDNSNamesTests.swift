import ContainerResource
import Foundation
import Logging
import Testing

@testable import socktainer

private func endpoints(_ json: String) throws -> [String: ContainerEndpointSettings] {
    try JSONDecoder().decode([String: ContainerEndpointSettings].self, from: Data(json.utf8))
}

private func networkNamesLabel(_ byNetwork: [String: [String]]) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return String(decoding: try encoder.encode(byNetwork), as: UTF8.self)
}

// MARK: - Create-time label and sidecar choice

@Suite("NetworkScopedDNSNames — create")
struct NetworkScopedDNSNamesCreateTests {

    @Test("The label keeps each endpoint's aliases under its own network")
    func labelKeepsAliasesPerNetwork() throws {
        let config = try endpoints(
            """
            {"alias-a_default": {"Aliases": ["alias-a-test-1", "test"]},
             "shared-net": {"Aliases": ["alias-a-test-1"]},
             "empty-net": {"Aliases": []}}
            """
        )
        let value = try #require(NetworkScopedDNSNames.labelValue(endpointsConfig: config))
        let decoded = try #require(NetworkScopedDNSNames.decode(value))
        #expect(decoded == ["alias-a_default": ["alias-a-test-1", "test"], "shared-net": ["alias-a-test-1"], "empty-net": []])
    }

    @Test("No label without endpoints; networks without aliases are kept with an empty list")
    func labelForEndpointsWithoutAliases() throws {
        #expect(NetworkScopedDNSNames.labelValue(endpointsConfig: nil) == nil)
        #expect(NetworkScopedDNSNames.labelValue(endpointsConfig: [:]) == nil)
        let value = try #require(NetworkScopedDNSNames.labelValue(endpointsConfig: try endpoints(#"{"net": {}}"#)))
        #expect(NetworkScopedDNSNames.decode(value) == ["net": []])
    }

    @Test("A service whose endpoints all have empty aliases is not registered anywhere")
    func emptyAliasesStayScoped() throws {
        let config = try endpoints(#"{"proj_default": {"Aliases": []}, "shared": {"Aliases": []}}"#)
        let labels = [
            "com.docker.compose.service": "db",
            NetworkScopedDNSNames.label: try #require(NetworkScopedDNSNames.labelValue(endpointsConfig: config)),
        ]
        let names = NetworkScopedDNSNames.registrations(
            containerName: "proj-db-1", labels: labels,
            attachments: [(network: "proj_default", cidr: "192.168.252.2/24"), (network: "shared", cidr: "192.168.253.2/24")]
        ).map(\.hostname)
        #expect(!names.contains("db"), "an empty scoped label must not fall back to registering the service everywhere")
        #expect(names.contains("proj-db-1"))
    }

    @Test("Cleanup removes a scoped alias that contains a comma")
    func cleanupRemovesCommaAlias() throws {
        let labels = [
            "socktainer.dns.names": "foo,bar",
            NetworkScopedDNSNames.label: try networkNamesLabel(["net": ["foo,bar"]]),
        ]
        let container = try makeContainerSnapshot(
            nativeId: "c1", networks: [("net", "192.168.30.2")], labels: labels, status: .running)
        let server = SocktainerDNSServer()
        ContainerStartRoute.registerDNSNames(container: container, dnsServer: server, logger: Logger(label: "test"))
        #expect(server.listEntries()["foo,bar"] == "192.168.30.2")

        ContainerAliasCleanup.unregisterAllAliases(
            nativeId: "c1", labels: labels, cachedIP: "192.168.30.2", dnsServer: server)
        #expect(server.listEntries().isEmpty)
    }

    @Test("The sidecar network is the one carrying the service name, whatever the request order")
    func sidecarPrefersServiceNetwork() throws {
        // ddev_default sorts after ddev-proj_default anyway; use names where the shared one sorts first.
        let config = try endpoints(
            """
            {"aaa-shared": {"Aliases": ["proj-web-1"]},
             "proj_default": {"Aliases": ["proj-web-1", "web"]}}
            """
        )
        let candidates = NetworkScopedDNSNames.sidecarCandidates(endpointsConfig: config, serviceName: "web")
        #expect(candidates == ["proj_default", "aaa-shared"])
        #expect(ContainerCreateRoute.firstNamedNetwork(endpointsConfigKeys: candidates, networkMode: nil) == "proj_default")
    }

    @Test("Without a service name the sidecar candidates are sorted by name")
    func sidecarCandidatesSortedWithoutService() throws {
        let config = try endpoints(#"{"zeta": {}, "alpha": {}, "mid": {}}"#)
        #expect(NetworkScopedDNSNames.sidecarCandidates(endpointsConfig: config, serviceName: nil) == ["alpha", "mid", "zeta"])
    }

    @Test("Start ensures the sidecar recorded at create while the container is still on it")
    func startUsesRecordedSidecarNetwork() {
        #expect(
            ContainerStartRoute.sidecarNetwork(configuredNetworks: ["shared", "proj_default"], roleLabel: nil, recorded: "proj_default")
                == "proj_default")
        #expect(
            ContainerStartRoute.sidecarNetwork(configuredNetworks: ["shared"], roleLabel: nil, recorded: "gone") == "shared",
            "a recorded network the container left falls back to the first user-defined one")
        #expect(
            ContainerStartRoute.sidecarNetwork(configuredNetworks: ["default"], roleLabel: nil, recorded: "default") == nil,
            "reserved networks still get no ensure")
    }
}

// MARK: - Start-time registrations

@Suite("NetworkScopedDNSNames — registrations")
struct NetworkScopedDNSNamesRegistrationTests {

    private let attachments: [(network: String, cidr: String)] = [
        (network: "shared-net", cidr: "192.168.253.3/24"),
        (network: "alias-a_default", cidr: "192.168.252.3/24"),
    ]

    private func byName(_ registrations: [(hostname: String, cidrs: [String])]) -> [String: [String]] {
        Dictionary(uniqueKeysWithValues: registrations.map { ($0.hostname, $0.cidrs) })
    }

    @Test("A service name sent only for the project network is registered only there")
    func serviceNameOnlyWhereSent() throws {
        let labels = [
            "com.docker.compose.service": "test",
            "com.docker.compose.project": "alias-a",
            "socktainer.dns.names": "alias-a-test-1,test,alias-a-test-1",
            NetworkScopedDNSNames.label: try networkNamesLabel([
                "alias-a_default": ["alias-a-test-1", "test"],
                "shared-net": ["alias-a-test-1"],
            ]),
        ]
        let names = byName(
            NetworkScopedDNSNames.registrations(containerName: "alias-a-test-1", labels: labels, attachments: attachments))
        #expect(names["alias-a-test-1"] == ["192.168.253.3/24", "192.168.252.3/24"])
        #expect(names["test"] == ["192.168.252.3/24"])
        #expect(names["test.alias-a"] == ["192.168.253.3/24", "192.168.252.3/24"])
    }

    @Test("A service whose aliases all omit the service name doesn't register it")
    func serviceNameAbsentEverywhere() throws {
        let labels = [
            "com.docker.compose.service": "test",
            NetworkScopedDNSNames.label: try networkNamesLabel(["shared-net": ["alias-a-test-1"]]),
        ]
        let names = byName(
            NetworkScopedDNSNames.registrations(containerName: "alias-a-test-1", labels: labels, attachments: attachments))
        #expect(names["test"] == nil)
    }

    @Test("Containers created without the per-network label register every name on every network")
    func legacyContainersKeepOldBehaviour() {
        let labels = [
            "com.docker.compose.service": "test",
            "com.docker.compose.project": "alias-a",
            "socktainer.dns.names": "alias-a-test-1,test",
        ]
        let names = byName(
            NetworkScopedDNSNames.registrations(containerName: "alias-a-test-1", labels: labels, attachments: attachments))
        let all = ["192.168.253.3/24", "192.168.252.3/24"]
        #expect(names["alias-a-test-1"] == all)
        #expect(names["test"] == all)
        #expect(names["test.alias-a"] == all)
    }

    @Test("Aliases under an endpoint key that matches no attachment resolve on every network")
    func unmatchedEndpointKeyFallsBackToAllNetworks() throws {
        let labels = [NetworkScopedDNSNames.label: try networkNamesLabel(["3f9a0c": ["api"]])]
        let names = byName(NetworkScopedDNSNames.registrations(containerName: "c1", labels: labels, attachments: attachments))
        #expect(names["api"] == ["192.168.253.3/24", "192.168.252.3/24"])
    }
}

// MARK: - End to end through the DNS server (#579)

/// Two Compose projects share `shared-net`; each has `test` (no service-name alias on
/// `shared-net`) and `client`. B's `test` is attached to `shared-net` first, so its primary
/// address — the DNS owner — is on the shared network.
@Suite("NetworkScopedDNSNames — two projects on a shared network", .serialized)
struct NetworkScopedDNSSharedNetworkTests {

    private func project(_ name: String, subnet: Int, testFirst: String) throws -> [ContainerSnapshot] {
        let projectNet = "\(name)_default"
        let testNets: [(network: String, ip: String)] =
            testFirst == "shared"
            ? [("shared-net", "192.168.253.\(subnet)"), (projectNet, "192.168.\(subnet).2")]
            : [(projectNet, "192.168.\(subnet).2"), ("shared-net", "192.168.253.\(subnet)")]
        let test = try makeContainerSnapshot(
            nativeId: "\(name)-test-1",
            networks: testNets,
            labels: [
                "com.docker.compose.service": "test",
                "com.docker.compose.project": name,
                "socktainer.dns.names": "\(name)-test-1,test,\(name)-test-1",
                NetworkScopedDNSNames.label: try networkNamesLabel([
                    projectNet: ["\(name)-test-1", "test"],
                    "shared-net": ["\(name)-test-1"],
                ]),
            ],
            status: .running
        )
        let client = try makeContainerSnapshot(
            nativeId: "\(name)-client-1",
            networks: [(projectNet, "192.168.\(subnet).3"), ("shared-net", "192.168.253.\(subnet - 200)")],
            labels: [
                "com.docker.compose.service": "client",
                "com.docker.compose.project": name,
                NetworkScopedDNSNames.label: try networkNamesLabel([
                    projectNet: ["\(name)-client-1", "client"],
                    "shared-net": ["\(name)-client-1", "client"],
                ]),
            ],
            status: .running
        )
        return [test, client]
    }

    private func setUp() throws -> (SocktainerDNSServer, bTest: ContainerSnapshot) {
        let server = SocktainerDNSServer()
        let logger = Logger(label: "test")
        let a = try project("alias-a", subnet: 252, testFirst: "project")
        let b = try project("alias-b", subnet: 251, testFirst: "shared")
        for container in a + b {
            ContainerStartRoute.registerDNSNames(container: container, dnsServer: server, logger: logger)
        }
        return (server, b[0])
    }

    // B's client queries through the alias-b_default sidecar; any address on that subnet works.
    private let fromB: [UInt8] = [192, 168, 251, 250]

    @Test("A project's own service name resolves on its own network")
    func ownServiceResolves() throws {
        let (server, _) = try setUp()
        #expect(server.lookupAddress("test", clientIP: fromB) == [192, 168, 251, 2])
    }

    @Test("With its own test stopped, B doesn't get A's test")
    func stoppedServiceDoesNotLeak() throws {
        let (server, bTest) = try setUp()
        ContainerAliasCleanup.unregisterAllAliases(
            nativeId: bTest.id,
            labels: bTest.configuration.labels,
            cachedIP: ContainerStartRoute.dnsAttachmentIP(in: bTest),
            dnsServer: server
        )
        #expect(server.lookupAddress("test", clientIP: fromB) == nil)
        #expect(server.listEntries()["alias-b-test-1"] == nil, "every name B's test registered is removed")
        #expect(server.listEntries()["test"] == "192.168.252.2", "A's test is untouched")
    }

    @Test("Another project's container name resolves to its address on the shared network")
    func crossProjectContainerNameUsesSharedNetwork() throws {
        let (server, _) = try setUp()
        #expect(server.lookupAddress("alias-a-test-1", clientIP: fromB) == [192, 168, 253, 252])
    }

    @Test("A container on an unrelated network resolves none of the projects' names")
    func unrelatedNetworkResolvesNothing() throws {
        let (server, _) = try setUp()
        let probe = try makeContainerSnapshot(
            nativeId: "probe", networks: [("iso-net", "192.168.240.2")], labels: [:], status: .running)
        ContainerStartRoute.registerDNSNames(container: probe, dnsServer: server, logger: Logger(label: "test"))
        let fromIso: [UInt8] = [192, 168, 240, 250]
        #expect(server.lookupAddress("test", clientIP: fromIso) == nil)
        #expect(server.lookupAddress("alias-a-test-1", clientIP: fromIso) == nil)
        #expect(server.lookupAddress("probe", clientIP: fromIso) == [192, 168, 240, 2])
    }
}
