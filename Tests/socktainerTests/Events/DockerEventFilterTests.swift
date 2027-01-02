import Testing
import Vapor

@testable import socktainer

@Suite("DockerEventFilter")
struct DockerEventFilterTests {
    private static func container(_ action: String, labels: [String: String] = [:]) -> DockerEvent {
        .simpleEvent(
            id: "0123456789ab", type: "container", status: action, image: "docker.io/library/alpine:3.20", name: "web-1", labels: labels)
    }

    @Test(
        "Container events match as in moby",
        arguments: [
            (nil, true), ("", true), ("{}", true), (#"{"event":[]}"#, true),
            (#"{"event":["die"]}"#, true), (#"{"event":{"die":true}}"#, true), (#"{"event":["start","die"]}"#, true),
            (#"{"event":["di"]}"#, false), (#"{"event":["start"]}"#, false),
            (#"{"type":["container"]}"#, true), (#"{"type":["image"]}"#, false),
            (#"{"scope":["local"]}"#, true), (#"{"scope":["swarm"]}"#, false),
            (#"{"container":["web-1"]}"#, true), (#"{"container":["web"]}"#, true), (#"{"container":["0123"]}"#, true),
            (#"{"container":["db"]}"#, false), (#"{"container":["db","web-1"]}"#, true),
            (#"{"volume":["data"]}"#, false),
            (#"{"image":["alpine"]}"#, true), (#"{"image":["alpine:3.20"]}"#, true),
            (#"{"image":["docker.io/library/alpine:3.20"]}"#, true), (#"{"image":["alpine:3.19"]}"#, false),
            (#"{"image":["alp"]}"#, false),
            (#"{"type":{"container":false}}"#, false), (#"{"event":{"die":false,"start":true}}"#, false),
            (#"{"type":{"container":true,"image":false}}"#, true), (#"{"container":{"web-1":false}}"#, true),
            (#"{"label":["app"]}"#, true), (#"{"label":["app=a=b"]}"#, true), (#"{"label":["app=a"]}"#, false),
            (#"{"label":["app","tier"]}"#, false),
            (#"{"container":["web-1"],"event":["start"]}"#, false),
        ] as [(String?, Bool)])
    func containerEvents(filters: String?, included: Bool) throws {
        #expect(try DockerEventFilter(filters).includes(Self.container("die", labels: ["app": "a=b"])) == included)
    }

    @Test("An action with details matches without them, but not another action of the same prefix")
    func detailedActions() throws {
        let filter = try DockerEventFilter(#"{"event":["exec_start"]}"#)
        #expect(filter.includes(Self.container("exec_start: sh -c true")))
        #expect(!filter.includes(Self.container("exec_create: sh -c true")))
        #expect(try DockerEventFilter(#"{"event":["health_status: healthy"]}"#).includes(Self.container("health_status: healthy")))
        // What `--filter event=die` showed before: an exec's events.
        #expect(try !DockerEventFilter(#"{"event":["die"]}"#).includes(Self.container("exec_die")))
    }

    @Test("Image, network and volume events match by their actor")
    func otherTypes() throws {
        let image = DockerEvent.make(type: "image", action: "tag", actorID: "sha256:ab", attributes: ["name": "docker.io/library/alpine:3.20"])
        #expect(try DockerEventFilter(#"{"image":["alpine"]}"#).includes(image))
        #expect(try DockerEventFilter(#"{"image":["sha256:ab"]}"#).includes(image))
        #expect(try !DockerEventFilter(#"{"label":["app"]}"#).includes(image))
        let network = DockerEvent.make(type: "network", action: "create", actorID: "f00d", attributes: ["name": "front"])
        #expect(try DockerEventFilter(#"{"network":["front"]}"#).includes(network))
        #expect(try !DockerEventFilter(#"{"network":["back"]}"#).includes(network))
        let volume = DockerEvent.make(type: "volume", action: "create", actorID: "data", attributes: ["driver": "local"])
        #expect(try DockerEventFilter(#"{"volume":["data"]}"#).includes(volume))
    }

    @Test("A container is found by its long name, which is stored shortened")
    func longName() throws {
        let name = String(repeating: "n", count: 70)
        let event = DockerEvent.simpleEvent(
            id: "0123", type: "container", status: "start", name: ContainerNameUtility.sanitize(name))
        #expect(try DockerEventFilter(#"{"container":["\#(name)"]}"#).includes(event))
    }

    @Test("Malformed filters and unknown keys are refused", arguments: ["nope", #"{"event":1}"#, #"{"evnt":["die"]}"#])
    func invalid(filters: String) {
        #expect(throws: Abort.self) { try DockerEventFilter(filters) }
    }
}
