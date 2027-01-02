import Testing
import Vapor

@testable import socktainer

/// `GET /events` applies its filters (issue #622): every key given has to be satisfied, by any
/// one of its values.
struct EventFilterTests {
    private let web = DockerEvent.make(
        type: "container", action: "create", actorID: "aaaa1111bbbb",
        attributes: ["name": "web", "image": "docker.io/library/nginx:latest", "role": "front", "tier": "1"])
    private let db = DockerEvent.make(
        type: "container", action: "destroy", actorID: "cccc2222dddd", attributes: ["name": "db", "image": "quay.io/team/postgres:16", "role": "back"])
    private let network = DockerEvent.make(type: "network", action: "create", actorID: "net12345", attributes: ["name": "backend", "type": "bridge"])
    private let volume = DockerEvent.make(type: "volume", action: "create", actorID: "data", attributes: ["driver": "local"])
    private let image = DockerEvent.make(type: "image", action: "tag", actorID: "sha256:abc", attributes: ["name": "docker.io/library/nginx:latest"])

    private func passing(_ filters: [String: [String]]) -> [String] {
        let filter = EventFilter(filters)
        return [("web", web), ("db", db), ("network", network), ("volume", volume), ("image", image)].filter { filter.matches($0.1) }.map(\.0)
    }

    @Test func noFilterPassesEverything() {
        #expect(passing([:]).count == 5)
    }

    @Test func typeAndEvent() {
        #expect(passing(["type": ["container"]]) == ["web", "db"])
        #expect(passing(["type": ["network", "volume"]]) == ["network", "volume"])
        #expect(passing(["event": ["create"]]) == ["web", "network", "volume"])
        #expect(passing(["event": ["create"], "type": ["container"]]) == ["web"], "every key has to be satisfied")
    }

    @Test func eventMatchesAnActionWithADetail() {
        let exec = DockerEvent.make(type: "container", action: "exec_start: sh -c true", actorID: "aaaa1111bbbb", attributes: ["name": "web"])
        #expect(EventFilter(["event": ["exec_start"]]).matches(exec))
        #expect(!EventFilter(["event": ["exec"]]).matches(exec))
    }

    @Test func containerByNameIdOrPrefix() {
        #expect(passing(["container": ["web"]]) == ["web"])
        #expect(passing(["container": ["aaaa1111bbbb"]]) == ["web"])
        #expect(passing(["container": ["cccc"]]) == ["db"])
        #expect(passing(["container": ["web", "db"]]) == ["web", "db"])
        #expect(passing(["container": ["backend"]]).isEmpty, "a network of that name is not a container")
    }

    @Test func networkAndVolume() {
        #expect(passing(["network": ["backend"]]) == ["network"])
        #expect(passing(["network": ["net1"]]) == ["network"])
        #expect(passing(["volume": ["data"]]) == ["volume"])
        #expect(passing(["volume": ["web"]]).isEmpty)
    }

    @Test func imageInShortOrLongFormWithOrWithoutTag() {
        #expect(passing(["image": ["nginx"]]) == ["web", "image"])
        #expect(passing(["image": ["nginx:latest"]]) == ["web", "image"])
        #expect(passing(["image": ["docker.io/library/nginx:latest"]]) == ["web", "image"])
        #expect(passing(["image": ["quay.io/team/postgres"]]) == ["db"])
        #expect(passing(["image": ["nginx:1.0"]]).isEmpty)
        #expect(passing(["image": ["postgres"]]).isEmpty, "another registry's image has no short form")
    }

    @Test func labelByKeyOrKeyAndValue() {
        #expect(passing(["label": ["role"]]) == ["web", "db"])
        #expect(passing(["label": ["role=front"]]) == ["web"])
        #expect(passing(["label": ["role=front", "role=back"]]) == ["web", "db"])
        #expect(passing(["label": ["role=none"]]).isEmpty)
    }

    @Test func parameterDecoding() throws {
        #expect(try EventFilter(param: nil).filters.isEmpty)
        #expect(try EventFilter(param: #"{"container":["web"],"type":{"container":true}}"#).filters == ["container": ["web"], "type": ["container"]])
        // dockerd accepts a key it does not know.
        #expect(try EventFilter(param: #"{"tck-bogus":["x"]}"#).matches(web))
        #expect(throws: Abort.self) { try EventFilter(param: "{not json") }
    }
}
