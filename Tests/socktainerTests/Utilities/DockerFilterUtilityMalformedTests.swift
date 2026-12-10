import Logging
import Testing
import Vapor

@testable import socktainer

@Suite("Malformed filters JSON is a 400")
struct DockerFilterUtilityMalformedTests {
    private let logger = Logger(label: "test")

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

    @Test("container prune rejects malformed and non-object JSON", arguments: ["{not json", "[1,2]"])
    func containerPrune(_ param: String) {
        expectBadRequest { try DockerContainerFilterUtility.parseContainerPruneFilters(filtersParam: param, logger: logger) }
    }

    @Test("network filters reject malformed and non-object JSON", arguments: ["{not json", "[1,2]"])
    func network(_ param: String) {
        expectBadRequest {
            try DockerNetworkFilterUtility.parseNetworkFilters(filtersParam: param, defaultDangling: true, logger: logger)
        }
    }

    @Test("valid input still parses")
    func valid() throws {
        let c = try DockerContainerFilterUtility.parseContainerPruneFilters(
            filtersParam: #"{"label":["a=b"]}"#, logger: logger)
        #expect(c["label"] == ["a=b"])
        let n = try DockerNetworkFilterUtility.parseNetworkFilters(
            filtersParam: #"{"driver":["bridge"]}"#, defaultDangling: false, logger: logger)
        #expect(n["driver"] == ["bridge"])
        #expect(try DockerContainerFilterUtility.parseContainerPruneFilters(filtersParam: nil, logger: logger).isEmpty)
    }
}
