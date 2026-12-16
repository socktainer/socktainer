import Logging
import Testing
import Vapor

@testable import socktainer

// Every filters parser must reject a malformed, non-object, unknown-key or
// bad-value filter with 400 rather than dropping it: dropping widens a list or
// prune to everything. Absent or empty filters stay "no filter".
@Suite("Malformed filters are a 400 on every path")
struct DockerFilterUtilityMalformedTests {
    private let logger = Logger(label: "test")

    private static let malformed = ["{not json", "[1,2]", "[]", "\"label=a\"", "1", "null"]

    // A valid key for each path, with one bad value and with one good plus one bad
    // value. Mixed cases use the path's own key so the 400 comes from the bad value,
    // not from an unknown key.
    private static func badValues(key: String) -> [String] {
        [#"{"\#(key)":[1]}"#, #"{"\#(key)":5}"#, #"{"\#(key)":{"a=b":"yes"}}"#, #"{"\#(key)":{"a=b":1}}"#]
    }

    private static func mixed(goodKey: String, badKey: String) -> [String] {
        [#"{"\#(goodKey)":["a"],"\#(badKey)":[1]}"#, #"{"\#(goodKey)":["a"],"\#(badKey)":{"x":"yes"}}"#]
    }

    private func expectBadRequest(_ body: () throws -> Any) {
        do {
            _ = try body()
            Issue.record("expected Abort(.badRequest)")
        } catch let abort as Abort {
            #expect(abort.status == .badRequest)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    // MARK: - Container list and prune (label, until)

    @Test("container list rejects malformed, bad-value and mixed filters", arguments: malformed + badValues(key: "label") + mixed(goodKey: "name", badKey: "label"))
    func containerList(_ param: String) {
        expectBadRequest { try DockerContainerFilterUtility.parseContainerFilters(filtersParam: param, logger: logger) }
    }

    @Test("container prune rejects malformed, bad-value and mixed filters", arguments: malformed + badValues(key: "label") + mixed(goodKey: "until", badKey: "label"))
    func containerPrune(_ param: String) {
        expectBadRequest { try DockerContainerFilterUtility.parseContainerPruneFilters(filtersParam: param, logger: logger) }
    }

    // MARK: - Network list and prune (driver, label)

    @Test("network list and prune reject malformed, bad-value and mixed filters", arguments: malformed + badValues(key: "driver") + mixed(goodKey: "label", badKey: "driver"))
    func networkBad(_ param: String) {
        expectBadRequest {
            try DockerNetworkFilterUtility.parseNetworkFilters(filtersParam: param, defaultDangling: false, logger: logger)
        }
        expectBadRequest {
            try DockerNetworkFilterUtility.parseNetworkFilters(filtersParam: param, defaultDangling: true, logger: logger)
        }
    }

    // MARK: - Volume list and prune (label, label! and all for prune; label for list)

    @Test("volume list rejects malformed, bad-value and mixed filters", arguments: malformed + badValues(key: "label") + mixed(goodKey: "driver", badKey: "label"))
    func volumeList(_ param: String) {
        expectBadRequest { try DockerVolumeFilterUtility.parseVolumeFilters(filtersParam: param, logger: logger) }
    }

    @Test("volume prune rejects malformed, bad-value and mixed filters", arguments: malformed + badValues(key: "label") + mixed(goodKey: "all", badKey: "label"))
    func volumePrune(_ param: String) {
        expectBadRequest { try DockerVolumeFilterUtility.parsePruneFilters(filtersParam: param, logger: logger) }
    }

    // MARK: - Image list and prune (dangling, label, until)

    @Test("image list rejects malformed, bad-value and mixed filters", arguments: malformed + badValues(key: "reference") + mixed(goodKey: "dangling", badKey: "reference"))
    func imageList(_ param: String) {
        expectBadRequest { try DockerImageFilterUtility.parseImageListFilters(filterParam: param, logger: logger) }
    }

    @Test("image prune rejects malformed, bad-value and mixed filters", arguments: malformed + badValues(key: "label") + mixed(goodKey: "dangling", badKey: "label"))
    func imagePrune(_ param: String) {
        expectBadRequest { try DockerImageFilterUtility.parseImagePruneFilters(filterParam: param, logger: logger) }
    }

    // MARK: - Build prune (type, until)

    @Test("build prune rejects malformed, bad-value and mixed filters", arguments: malformed + badValues(key: "type") + mixed(goodKey: "until", badKey: "type"))
    func buildPrune(_ param: String) {
        expectBadRequest { try DockerBuildFilterUtility.parseBuildPruneFilters(filtersParam: param, logger: logger) }
    }

    // MARK: - Network client re-decode

    @Test("network client filter rejects a bad value instead of listing every network")
    func networkClientRejectsBadValue() {
        expectBadRequest {
            try ClientNetworkService.applyFilters([], filters: #"{"label":["a=b"],"dangling":[1]}"#, logger: logger)
        }
    }

    // MARK: - Valid shapes and absent filters

    @Test("array, map and plain-string forms all normalize to [key: [value]] on every path")
    func validShapes() throws {
        let forms: [(param: String, expected: [String])] = [
            (#"{"label":["a=b"]}"#, ["a=b"]),
            (#"{"label":{"a=b":true,"c=d":false}}"#, ["a=b"]),
            (#"{"label":"a=b"}"#, ["a=b"]),
        ]
        for (param, expected) in forms {
            #expect(try DockerContainerFilterUtility.parseContainerFilters(filtersParam: param, logger: logger)["label"] == expected)
            #expect(try DockerContainerFilterUtility.parseContainerPruneFilters(filtersParam: param, logger: logger)["label"] == expected)
            #expect(try DockerNetworkFilterUtility.parseNetworkFilters(filtersParam: param, defaultDangling: false, logger: logger)["label"] == expected)
            #expect(try DockerVolumeFilterUtility.parseVolumeFilters(filtersParam: param, logger: logger)["label"] == expected)
            #expect(try DockerVolumeFilterUtility.parsePruneFilters(filtersParam: param, logger: logger)["label"] == expected)
            #expect(try DockerImageFilterUtility.parseImagePruneFilters(filterParam: param, logger: logger)["label"] == expected)
            #expect(try DockerImageFilterUtility.parseImageListFilters(filterParam: #"{"reference":["x"]}"#, logger: logger)["reference"] == ["x"])
        }
        #expect(try DockerBuildFilterUtility.parseBuildPruneFilters(filtersParam: #"{"type":"regular"}"#, logger: logger)["type"] == ["regular"])
        #expect(try DockerBuildFilterUtility.parseBuildPruneFilters(filtersParam: #"{"type":{"regular":true}}"#, logger: logger)["type"] == ["regular"])
    }

    @Test("absent and empty filters mean no filter on every path")
    func absentIsNoFilter() throws {
        for param in [nil, "", "{}"] as [String?] {
            #expect(try DockerContainerFilterUtility.parseContainerFilters(filtersParam: param, logger: logger).isEmpty)
            #expect(try DockerContainerFilterUtility.parseContainerPruneFilters(filtersParam: param, logger: logger).isEmpty)
            #expect(try DockerNetworkFilterUtility.parseNetworkFilters(filtersParam: param, defaultDangling: false, logger: logger).isEmpty)
            #expect(try DockerVolumeFilterUtility.parseVolumeFilters(filtersParam: param, logger: logger).isEmpty)
            #expect(try DockerVolumeFilterUtility.parsePruneFilters(filtersParam: param, logger: logger).isEmpty)
            #expect(try DockerImageFilterUtility.parseImageListFilters(filterParam: param, logger: logger).isEmpty)
            #expect(try DockerImageFilterUtility.parseImagePruneFilters(filterParam: param, logger: logger).isEmpty)
            #expect(try DockerBuildFilterUtility.parseBuildPruneFilters(filtersParam: param, logger: logger).isEmpty)
        }
    }

    @Test("network prune still defaults to dangling when filters are absent")
    func networkPruneDanglingDefault() throws {
        #expect(
            try DockerNetworkFilterUtility.parseNetworkFilters(filtersParam: nil, defaultDangling: true, logger: logger)
                == ["dangling": ["true"]])
    }
}
