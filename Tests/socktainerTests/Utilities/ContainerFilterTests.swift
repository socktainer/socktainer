import ContainerAPIClient
import ContainerResource
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import Logging
import Testing

@testable import socktainer

@Suite("ClientContainerService.applyFilters")
struct ContainerFilterTests {

    @Test(
        "map-form filters preserve every accepted key",
        arguments: [
            "status", "exited", "label", "name", "id", "ancestor", "before", "since",
            "health", "volume", "expose", "isolation", "is-task", "network", "publish",
        ])
    func mapForm(key: String) throws {
        let filters = try DockerContainerFilterUtility.parseContainerFilters(
            filtersParam: "{\"\(key)\":{\"selected\":true,\"disabled\":false}}",
            logger: Logger(label: "test"))
        #expect(filters == [key: ["selected"]])
    }

    @Test(
        "array and string filter forms remain supported",
        arguments: [
            #"{"name":["aa"]}"#, #"{"name":"aa"}"#,
        ])
    func otherFilterForms(json: String) throws {
        let filters = try DockerContainerFilterUtility.parseContainerFilters(
            filtersParam: json, logger: Logger(label: "test"))
        #expect(filters == ["name": ["aa"]])
    }

    @Test(
        "name filter supports partial, anchored, and k3d expressions",
        arguments: [
            "aa-one", "^aa-one$", "^/aa-one$", "^/?(k3d-)?aa-one$", "one$",
        ])
    func namePatterns(pattern: String) throws {
        let containers = [
            try makeSnapshot(id: "aa-one"), try makeSnapshot(id: "aa-two"),
            try makeSnapshot(id: "xx-other"),
        ]
        let json = try JSONSerialization.data(withJSONObject: ["name": [pattern: true]])
        let filters = try DockerContainerFilterUtility.parseContainerFilters(
            filtersParam: String(decoding: json, as: UTF8.self), logger: Logger(label: "test"))
        #expect(ClientContainerService.applyFilters(containers, filters: filters).map(\.id) == ["aa-one"])
    }

    @Test("multiple name patterns are ORed and status is ANDed")
    func multipleNamePatterns() throws {
        let containers = [
            try makeSnapshot(id: "aa-one"), try makeSnapshot(id: "aa-two"),
            try makeSnapshot(id: "xx-other", status: .stopped), try makeSnapshot(id: "unrelated"),
        ]
        let result = ClientContainerService.applyFilters(
            containers, filters: ["name": ["aa", "other"], "status": ["running"]])
        #expect(result.map(\.id) == ["aa-one", "aa-two"])
    }

    @Test("invalid name patterns do not match or prevent other patterns matching")
    func invalidNamePattern() throws {
        let containers = [try makeSnapshot(id: "aa-one"), try makeSnapshot(id: "other")]
        #expect(ClientContainerService.applyFilters(containers, filters: ["name": ["["]]).isEmpty)
        #expect(ClientContainerService.applyFilters(containers, filters: ["name": ["[", "aa"]]).map(\.id) == ["aa-one"])
    }

    @Test("pathological backtracking is bounded without dropping other patterns")
    func boundedNameMatching() throws {
        let nearMatch = String(repeating: "a", count: 30) + "b"
        let containers = [try makeSnapshot(id: nearMatch), try makeSnapshot(id: "ordinary")]
        let started = ContinuousClock.now
        let result = ClientContainerService.applyFilters(containers, filters: ["name": ["^(a+)+$", "^ordinary$"]])
        #expect(result.map(\.id) == ["ordinary"])
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test("oversized patterns are ignored without dropping ordinary patterns")
    func oversizedNamePattern() {
        let matcher = DockerContainerNameMatcher(patterns: [
            String(repeating: "a", count: DockerContainerNameMatcher.maximumPatternBytes + 1), "^ordinary$",
        ])
        #expect(matcher.matches("ordinary"))
        #expect(!matcher.matches("other"))
    }

    // MARK: - status

    @Test("status=running keeps only running containers")
    func statusRunning() throws {
        let containers = [
            try makeSnapshot(id: "a", status: .running),
            try makeSnapshot(id: "b", status: .stopped),
        ]
        let result = ClientContainerService.applyFilters(containers, filters: ["status": ["running"]])
        #expect(result.map(\.id) == ["a"])
    }

    @Test("status=exited keeps only stopped containers")
    func statusExited() throws {
        let containers = [
            try makeSnapshot(id: "a", status: .running),
            try makeSnapshot(id: "b", status: .stopped),
        ]
        let result = ClientContainerService.applyFilters(containers, filters: ["status": ["exited"]])
        #expect(result.map(\.id) == ["b"])
    }

    @Test("status=created keeps a container that was never started, and not one that exited")
    func statusCreated() throws {
        let containers = [
            try makeSnapshot(id: "filter-never-started-ctr", status: .stopped, startedDate: nil),
            try makeSnapshot(id: "filter-exited-ctr", status: .stopped),
            try makeSnapshot(id: "filter-running-ctr", status: .running),
        ]
        let result = ClientContainerService.applyFilters(containers, filters: ["status": ["created"]])
        #expect(result.map(\.id) == ["filter-never-started-ctr"])
    }

    @Test("status=exited drops a container that was never started")
    func statusExitedExcludesNeverStarted() throws {
        let containers = [
            try makeSnapshot(id: "filter-never-started-ctr", status: .stopped, startedDate: nil),
            try makeSnapshot(id: "filter-exited-ctr", status: .stopped),
        ]
        let result = ClientContainerService.applyFilters(containers, filters: ["status": ["exited"]])
        #expect(result.map(\.id) == ["filter-exited-ctr"])
    }

    // MARK: - label

    @Test("label=key keeps containers that have the key")
    func labelKeyPresence() throws {
        let containers = [
            try makeSnapshot(id: "a", labels: ["env": "prod"]),
            try makeSnapshot(id: "b", labels: ["tier": "web"]),
        ]
        let result = ClientContainerService.applyFilters(containers, filters: ["label": ["env"]])
        #expect(result.map(\.id) == ["a"])
    }

    @Test("label filters do not see the hidden create record")
    func labelFilterIgnoresCreateRecord() throws {
        let containers = [try makeSnapshot(id: "a", labels: [CommitImageConfig.CreateRecord.label: "{}"])]
        let result = ClientContainerService.applyFilters(containers, filters: ["label": [CommitImageConfig.CreateRecord.label]])
        #expect(result.isEmpty)
    }

    @Test("label=key=value keeps containers where key equals value")
    func labelKeyValue() throws {
        let containers = [
            try makeSnapshot(id: "a", labels: ["env": "prod"]),
            try makeSnapshot(id: "b", labels: ["env": "dev"]),
            try makeSnapshot(id: "c", labels: [:]),
        ]
        let result = ClientContainerService.applyFilters(containers, filters: ["label": ["env=prod"]])
        #expect(result.map(\.id) == ["a"])
    }

    @Test("multiple label values in one filter key are ANDed")
    func labelMultipleValues() throws {
        let containers = [
            try makeSnapshot(id: "a", labels: ["env": "prod", "tier": "web"]),
            try makeSnapshot(id: "b", labels: ["env": "prod"]),
            try makeSnapshot(id: "c", labels: ["tier": "web"]),
        ]
        let result = ClientContainerService.applyFilters(
            containers, filters: ["label": ["env=prod", "tier=web"]])
        #expect(result.map(\.id) == ["a"])
    }

    // MARK: - id

    @Test("id filter matches exact container id")
    func idExact() throws {
        let containers = [try makeSnapshot(id: "abc"), try makeSnapshot(id: "def")]
        let result = ClientContainerService.applyFilters(containers, filters: ["id": ["abc"]])
        #expect(result.map(\.id) == ["abc"])
    }

    // MARK: - ancestor

    @Test("ancestor filter keeps containers with matching image reference")
    func ancestor() throws {
        let containers = [
            try makeSnapshot(id: "a", image: "alpine:latest"),
            try makeSnapshot(id: "b", image: "nginx:latest"),
        ]
        let result = ClientContainerService.applyFilters(
            containers, filters: ["ancestor": ["alpine:latest"]])
        #expect(result.map(\.id) == ["a"])
    }

    // MARK: - unknown key

    @Test("unknown filter key is ignored — all containers pass")
    func unknownKey() throws {
        let containers = [try makeSnapshot(id: "a"), try makeSnapshot(id: "b")]
        let result = ClientContainerService.applyFilters(
            containers, filters: ["nonexistent": ["value"]])
        #expect(result.count == 2)
    }

    // MARK: - empty filters

    @Test("empty filters dict returns all containers unchanged")
    func emptyFilters() throws {
        let containers = [try makeSnapshot(id: "a"), try makeSnapshot(id: "b")]
        let result = ClientContainerService.applyFilters(containers, filters: [:])
        #expect(result.count == 2)
    }

    // MARK: - network

    @Test("network filter keeps containers attached to the named network")
    func networkFilter() throws {
        let containers = [
            try makeSnapshot(id: "a", networkNames: ["mynet", "bridge"]),
            try makeSnapshot(id: "b", networkNames: ["other"]),
            try makeSnapshot(id: "c"),  // no networks
        ]
        let result = ClientContainerService.applyFilters(
            containers, filters: ["network": ["mynet"]])
        #expect(result.map(\.id) == ["a"])
    }

    // MARK: - exited key filter (distinct from status=exited)

    @Test("exited keeps the containers that ran and stopped; their exit code is compared by the list route")
    func exitedKeyFilter() throws {
        let containers = [
            try makeSnapshot(id: "a", status: .stopped),
            try makeSnapshot(id: "b", status: .running),
        ]
        // Whatever the code asked for: the client does not know exit codes (issue #623).
        #expect(ClientContainerService.applyFilters(containers, filters: ["exited": ["0"]]).map(\.id) == ["a"])
        #expect(ClientContainerService.applyFilters(containers, filters: ["exited": ["3"]]).map(\.id) == ["a"])
    }

    @Test("exited=<code> matches the recorded exit code, not only 0")
    func exitedCodeMatch() {
        #expect(ContainerListRoute.exitCode(3, matches: ["3"]))
        #expect(ContainerListRoute.exitCode(0, matches: ["0"]))
        #expect(ContainerListRoute.exitCode(137, matches: ["1", "137"]))
        #expect(!ContainerListRoute.exitCode(3, matches: ["0"]))
        #expect(!ContainerListRoute.exitCode(0, matches: ["3"]))
        #expect(!ContainerListRoute.exitCode(0, matches: ["zero"]))
    }

    @Test("exited=0 drops a container that was never started — it has no exit code")
    func exitedKeyExcludesNeverStarted() throws {
        let containers = [
            try makeSnapshot(id: "filter-never-started-ctr", status: .stopped, startedDate: nil),
            try makeSnapshot(id: "filter-exited-ctr", status: .stopped),
        ]
        let result = ClientContainerService.applyFilters(containers, filters: ["exited": ["0"]])
        #expect(result.map(\.id) == ["filter-exited-ctr"])
    }

    // MARK: - ancestor in short form, volume (issue #623)

    @Test("ancestor matches an image stored under its long name by its short name, and by id")
    func ancestorShortForm() throws {
        let containers = [
            try makeSnapshot(id: "a", image: "docker.io/library/myrepo:v1"),
            try makeSnapshot(id: "b", image: "docker.io/library/alpine:latest"),
            try makeSnapshot(id: "c", image: "quay.io/team/myrepo:v1"),
        ]
        let ids = { (value: String) in ClientContainerService.applyFilters(containers, filters: ["ancestor": [value]]).map(\.id) }
        #expect(ids("myrepo:v1") == ["a"])
        #expect(ids("docker.io/library/myrepo:v1") == ["a"])
        #expect(ids("alpine") == ["b"], "no tag means latest")
        #expect(ids("quay.io/team/myrepo:v1") == ["c"])
        #expect(ids("myrepo:v2").isEmpty)
        #expect(ids("tck-none").isEmpty)
        #expect(ids("sha256:abc").count == 3, "the fixtures share one image id")
        #expect(ids("abc").isEmpty, "too short to be an id prefix")
    }

    @Test("volume matches a container by the name of a volume it mounts, or by a mount point")
    func volume() throws {
        var mounting = try makeSnapshot(id: "a")
        mounting.configuration.mounts = [
            Filesystem.volume(name: "data", format: "ext4", source: "/volumes/data/volume.img", destination: "/var/data", options: []),
            Filesystem.virtiofs(source: "/host/src", destination: "/src", options: []),
        ]
        let containers = [mounting, try makeSnapshot(id: "b")]
        let ids = { (value: String) in ClientContainerService.applyFilters(containers, filters: ["volume": [value]]).map(\.id) }
        #expect(ids("data") == ["a"])
        #expect(ids("/var/data") == ["a"])
        #expect(ids("/src") == ["a"])
        #expect(ids("other").isEmpty)
        #expect(ids("/host/src").isEmpty, "a bind mount has no volume name: its source is not one")
    }

    // MARK: - id prefix match

    @Test("id filter matches truncated hex ID prefix")
    func idPrefixMatch() throws {
        let container = try makeSnapshot(id: "my-container")
        let hexId = DockerContainerID.hexId(for: container)
        let prefix = String(hexId.prefix(12))  // docker ps shows first 12 chars

        let result = ClientContainerService.applyFilters(
            [container, try makeSnapshot(id: "other")],
            filters: ["id": [prefix]])
        #expect(result.map(\.id) == ["my-container"])
    }

    // MARK: - label normalization

    @Test("label filter with mixed-case key matches normalized stored label")
    func labelNormalization() throws {
        // Labels are stored normalized (MyApp → myapp); filterValue handles the lookup.
        let containers = [
            try makeSnapshot(id: "a", labels: LabelNormalization.sanitize(["MyApp": "test"]))
        ]
        let result = ClientContainerService.applyFilters(
            containers, filters: ["label": ["myapp=test"]])
        #expect(result.map(\.id) == ["a"])
    }

    // MARK: - volume stub

    @Test("volume filter always returns empty (not implemented)")
    func volumeFilterStub() throws {
        let containers = [try makeSnapshot(id: "a"), try makeSnapshot(id: "b")]
        let result = ClientContainerService.applyFilters(
            containers, filters: ["volume": ["some-vol"]])
        #expect(result.isEmpty)
    }

    // MARK: - before / since (fallback: lexicographic id ordering when no timestamp)

    @Test("before=c keeps containers whose id comes before 'c' lexicographically")
    func beforeFilter() throws {
        // Without timestamps, before/since fall back to lexicographic id comparison.
        let containers = [
            try makeSnapshot(id: "aaa"),
            try makeSnapshot(id: "bbb"),
            try makeSnapshot(id: "ccc"),
            try makeSnapshot(id: "ddd"),
        ]
        let result = ClientContainerService.applyFilters(
            containers, filters: ["before": ["ccc"]], allContainers: containers)
        #expect(result.map(\.id) == ["aaa", "bbb"])
    }

    @Test("before= with hex ID prefix resolves correctly")
    func beforeFilterHexPrefix() throws {
        let ref = try makeSnapshot(id: "ccc")
        let hexPrefix = String(DockerContainerID.hexId(for: ref).prefix(12))
        let containers = [try makeSnapshot(id: "aaa"), ref, try makeSnapshot(id: "ddd")]
        let result = ClientContainerService.applyFilters(
            containers, filters: ["before": [hexPrefix]], allContainers: containers)
        #expect(result.map(\.id) == ["aaa"])
    }

    @Test("since=a keeps containers whose id comes after 'a' lexicographically")
    func sinceFilter() throws {
        let containers = [
            try makeSnapshot(id: "aaa"),
            try makeSnapshot(id: "bbb"),
            try makeSnapshot(id: "ccc"),
        ]
        let result = ClientContainerService.applyFilters(
            containers, filters: ["since": ["aaa"]], allContainers: containers)
        #expect(result.map(\.id) == ["bbb", "ccc"])
    }

    // MARK: - remaining filter keys (behavioural smoke tests)

    @Test("name filter keeps containers matching by native id")
    func nameFilter() throws {
        let containers = [try makeSnapshot(id: "my-ctr"), try makeSnapshot(id: "other")]
        let result = ClientContainerService.applyFilters(containers, filters: ["name": ["my-ctr"]])
        #expect(result.map(\.id) == ["my-ctr"])
    }

    @Test("is-task filter keeps containers with swarm task label")
    func isTaskFilter() throws {
        let containers = [
            try makeSnapshot(id: "a", labels: ["com.docker.swarm.task.id": "xyz"]),
            try makeSnapshot(id: "b"),
        ]
        let result = ClientContainerService.applyFilters(containers, filters: ["is-task": ["true"]])
        #expect(result.map(\.id) == ["a"])
    }

    @Test("isolation filter keeps linux containers when filter=process")
    func isolationFilter() throws {
        let containers = [try makeSnapshot(id: "a")]  // platform.os defaults to "linux"
        let result = ClientContainerService.applyFilters(
            containers, filters: ["isolation": ["process"]])
        #expect(result.map(\.id) == ["a"])
    }

    // MARK: - combined

    @Test("status and label filters are ANDed across keys")
    func combinedFilters() throws {
        let containers = [
            try makeSnapshot(id: "a", status: .running, labels: ["env": "prod"]),
            try makeSnapshot(id: "b", status: .running, labels: ["env": "dev"]),
            try makeSnapshot(id: "c", status: .stopped, labels: ["env": "prod"]),
        ]
        let result = ClientContainerService.applyFilters(
            containers, filters: ["status": ["running"], "label": ["env=prod"]])
        #expect(result.map(\.id) == ["a"])
    }
}

// MARK: - Helpers

/// `startedDate` defaults to a past date so a `.stopped` snapshot reads as a
/// container that ran and exited. Pass `nil` for one that was never started.
private func makeSnapshot(
    id: String,
    status: RuntimeStatus = .running,
    labels: [String: String] = [:],
    image: String = "alpine:latest",
    networkNames: [String] = [],
    startedDate: Date? = Date(timeIntervalSinceNow: -30)
) throws -> ContainerSnapshot {
    let proc = ProcessConfiguration(
        executable: "/bin/sh", arguments: [], environment: [],
        workingDirectory: "/", terminal: false, user: .id(uid: 0, gid: 0))
    let img = ImageDescription(
        reference: image,
        descriptor: Descriptor(
            mediaType: "application/vnd.oci.image.index.v1+json",
            digest: "sha256:abc", size: 0))
    var config = ContainerConfiguration(id: id, image: img, process: proc)
    config.labels = labels
    let attachments = try networkNames.map { try makeAttachment(network: $0) }
    return ContainerSnapshot(configuration: config, status: status, networks: attachments, startedDate: startedDate)
}

private func makeAttachment(network: String) throws -> ContainerResource.Attachment {
    ContainerResource.Attachment(
        network: network, hostname: "host",
        ipv4Address: try CIDRv4("192.168.1.2/24"),
        ipv4Gateway: try IPv4Address("192.168.1.1"),
        ipv6Address: nil, macAddress: nil)
}
