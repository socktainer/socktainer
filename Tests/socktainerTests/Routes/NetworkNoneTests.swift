import ContainerResource
import Foundation
import Testing

@testable import socktainer

@Suite("--network none")
struct NetworkNoneTests {
    private func networks(_ mode: String?, networking: String = "{}") throws -> [String] {
        let config = try JSONDecoder().decode(ContainerNetworkSettings.self, from: Data(networking.utf8))
        return ContainerCreateRoute.requestedNetworks(config, networkMode: mode).map { ([$0.name] + $0.aliases).joined(separator: " ") }
    }

    @Test("none attaches no network; a network in the endpoints wins")
    func none() throws {
        #expect(try networks("none").isEmpty)
        #expect(try networks(nil, networking: #"{"EndpointsConfig":{"none":{}}}"#).isEmpty)
        #expect(try networks("none", networking: #"{"EndpointsConfig":{"none":{},"app":{}}}"#) == ["app"])
        #expect(try networks("none", networking: #"{"EndpointsConfig":{"none":{}}}"#).isEmpty)
    }

    @Test("host and bridge map to the default network", arguments: [nil, "", "default", "bridge", "host"])
    func defaultNetwork(mode: String?) throws {
        #expect(try networks(mode) == ["default"])
    }

    @Test("a named network, and endpoints before the mode")
    func named() throws {
        #expect(try networks("web") == ["web"])
        #expect(try networks("web", networking: #"{"EndpointsConfig":{"app":{"Aliases":["db"]}}}"#) == ["app db"])
        #expect(try networks("web", networking: #"{"EndpointsConfig":{},"Networks":{"old":{}}}"#) == ["old"])
    }

    @Test("a hostname without a network gives a warning with the hostname as requested")
    func ignoredHostname() {
        #expect(ContainerCreateRoute.ignoredHostnameWarning(requested: nil, id: "web") == nil)
        #expect(ContainerCreateRoute.ignoredHostnameWarning(requested: "", id: "web") == nil)
        #expect(
            ContainerCreateRoute.ignoredHostnameWarning(requested: "foo", id: "my.app")
                == "hostname foo is ignored without a network; the container's hostname is my")
    }

    @Test("a stopped container on a network isn't taken for one without")
    func hasNoNetwork() throws {
        var snapshot = try makeContainerSnapshot(nativeId: "c", networks: [], labels: [:])
        snapshot.configuration.networks = []
        #expect(snapshot.hasNoNetwork)
        #expect(snapshot.networkMode == "none")
        snapshot.configuration.networks = [AttachmentConfiguration(network: "default", options: AttachmentOptions(hostname: "c"))]
        #expect(!snapshot.hasNoNetwork)
        #expect(snapshot.networkMode == "default")
    }
}
