import Testing

@testable import socktainer

/// `POST /build/prune` filters all have to match, as with Docker. buildctl only combines the
/// comma-separated terms of one `--filter` with AND: separate `--filter` arguments are
/// alternatives, and pruned every cache record matching any one filter (issue #620).
struct BuildctlPruneFilterTests {
    private func filterArguments(_ filters: [String: [String]]) throws -> [String] {
        let request = BuilderPruneRequest(
            all: false, filters: filters, keepStorage: nil, reservedSpace: nil, maxUsedSpace: nil, minFreeSpace: nil)
        let arguments = try BuildctlUtility.pruneCommand(from: request).arguments
        return arguments.indices.filter { arguments[$0] == "--filter" }.map { arguments[$0 + 1] }
    }

    @Test func severalFiltersBecomeOneConjunction() throws {
        #expect(try filterArguments(["id": ["no-such-id"], "type": ["regular"]]) == ["id~=no-such-id,type==regular"])
    }

    @Test func oneFilterIsPassedAsIs() throws {
        #expect(try filterArguments(["type": ["regular"]]) == ["type==regular"])
    }

    @Test func noFilterMeansNoFilterArgument() throws {
        #expect(try filterArguments([:]).isEmpty)
    }

    @Test func untilIsNotAFilterTerm() throws {
        // until becomes --keep-duration; what is left still forms a single conjunction.
        #expect(try filterArguments(["until": ["24h"], "type": ["regular"], "inuse": []]) == ["inuse,type==regular"])
    }
}
