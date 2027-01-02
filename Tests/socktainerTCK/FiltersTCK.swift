import Foundation
import Testing

/// Every filter key of the list, events and prune endpoints, each against resources made for it:
/// a filter must keep what matches and drop what does not.
@Suite(.enabled(if: TCK.enabled), .serialized, .timeLimit(.minutes(10)))
struct FiltersTCK {
    typealias Row = (id: String, filters: [String: [String]], include: [String], exclude: [String])

    /// Runs `rows` against a list endpoint. `scope` is added to each filter so that only this
    /// test's resources are looked at, and `names` reads what identifies the listed resources.
    static func run(
        _ rows: [Row], _ pattern: String, query: [String: String] = [:], scope: [String: [String]] = [:],
        knownIssues: [String: String] = [:], names: @escaping (TCK.Reply) -> [String]
    ) async throws {
        for row in rows {
            let filters = row.filters.merging(scope) { $0 + $1 }
            try await TCK.check(
                row.id, .GET, pattern, query: query.merging(["filters": TCK.filters(filters)]) { a, _ in a }, knownIssue: knownIssues[row.id]
            ) { reply in
                let listed = names(reply)
                return row.include.allSatisfy { wanted in listed.contains { $0.hasSuffix(wanted) } }
                    && !row.exclude.contains { unwanted in listed.contains { $0.hasSuffix(unwanted) } }
            }
        }
    }

    @Test func containers() async throws {
        try await TCK.cleaningUp { trash in
            let fixture = TCK.name()
            let network = TCK.name()
            let volume = TCK.name()
            let tag = "\(TCK.name()):v1"
            let port = Int.random(in: 40000..<50000)
            _ = try await TCK.request(.POST, "/networks/create", json: ["Name": network, "Labels": TCK.labels])
            trash("/networks/\(network)")
            _ = try await TCK.request(.POST, "/volumes/create", json: ["Name": volume, "Labels": TCK.labels])
            trash("/volumes/\(volume)")
            _ = try await TCK.request(.POST, "/images/\(TCK.image)/tag", query: ["repo": String(tag.dropLast(3)), "tag": "v1"])
            trash("/images/\(tag)")

            // b: exited with code 3, older. a: running on the network, with the volume, a published port and a healthcheck.
            let b = try await TCK.create(trash, ["Cmd": ["sh", "-c", "exit 3"], "Labels": ["tck-fixture": fixture, "tck-role": "b"]])
            _ = try await TCK.request(.POST, "/containers/\(b)/start")
            _ = try await TCK.request(.POST, "/containers/\(b)/wait")
            let aName = TCK.name()
            let a = try await TCK.create(
                trash, name: aName,
                [
                    "Image": tag, "Cmd": ["sleep", "300"], "Labels": ["tck-fixture": fixture, "tck-role": "a"],
                    "ExposedPorts": ["80/tcp": [String: Any]()], "Healthcheck": ["Test": ["CMD", "true"], "Interval": 1_000_000_000],
                    "HostConfig": ["NetworkMode": network, "Binds": ["\(volume):/data"], "PortBindings": ["80/tcp": [["HostPort": "\(port)"]]]],
                ])
            _ = try await TCK.request(.POST, "/containers/\(a)/start")
            _ = try await TCK.eventually { try await TCK.request(.GET, "/containers/\(a)/json")["State"]["Health"]["Status"].string == "healthy" }

            let rows: [Row] = [
                ("FLT-001", ["status": ["running"]], [a], [b]),
                ("FLT-002", ["status": ["exited"]], [b], [a]),
                ("FLT-003", ["exited": ["3"]], [b], [a]),
                ("FLT-004", ["exited": ["0"]], [], [a, b]),
                ("FLT-005", ["name": [aName]], [a], [b]),
                ("FLT-006", ["id": [a]], [a], [b]),
                ("FLT-007", ["ancestor": [tag]], [a], []),
                ("FLT-008", ["ancestor": ["tck-none"]], [], [a, b]),
                ("FLT-009", ["network": [network]], [a], [b]),
                ("FLT-010", ["volume": [volume]], [a], [b]),
                ("FLT-011", ["health": ["healthy"]], [a], [b]),
                ("FLT-012", ["health": ["none"]], [b], [a]),
                ("FLT-013", ["publish": ["\(port)"]], [a], [b]),
                ("FLT-014", ["expose": ["80"]], [a], [b]),
                ("FLT-015", ["before": [a]], [b], [a]),
                ("FLT-016", ["since": [b]], [a], [b]),
                ("FLT-017", ["label": ["tck-role=a"]], [a], [b]),
                ("FLT-018", ["label": ["tck-role"]], [a, b], []),
            ]
            let known = [
                "FLT-003": "#623 the exited filter is not applied", "FLT-004": "#623 the exited filter is not applied",
                "FLT-007": "#623 the ancestor filter does not match a short image name", "FLT-010": "#623 the volume filter is not applied",
            ]
            try await Self.run(rows, "/containers/json", query: ["all": "true"], scope: ["label": ["tck-fixture=\(fixture)"]], knownIssues: known) {
                $0.json.array.compactMap { $0["Id"].string }
            }
        }
    }

    @Test func images() async throws {
        try await TCK.cleaningUp { trash in
            let fixture = TCK.name()
            let tag = "\(TCK.name()):v1"
            let built = "\(TCK.name()):v1"
            _ = try await TCK.request(.POST, "/images/\(TCK.image)/tag", query: ["repo": String(tag.dropLast(3)), "tag": "v1"])
            trash("/images/\(tag)")
            let context = try await TCK.tar(["Dockerfile": "FROM \(TCK.image)\nLABEL tck-fixture=\(fixture)\nRUN echo \(fixture) > /tck\n"])
            _ = try await TCK.request(.POST, "/build", query: ["t": built], body: context, contentType: "application/x-tar")
            trash("/images/\(built)")

            // `tag` names the test image, made long ago; `built` a labelled image made just now.
            let rows: [Row] = [
                ("FLT-020", ["reference": [tag]], [tag], [built]),
                ("FLT-021", ["label": ["tck-fixture=\(fixture)"]], [built], [tag]),
                ("FLT-022", ["dangling": ["false"]], [tag, built], []),
                ("FLT-023", ["dangling": ["true"]], [], [tag, built]),
                ("FLT-024", ["since": [tag]], [built], [tag]),
                ("FLT-025", ["before": [built]], [tag], [built]),
                ("FLT-026", ["until": ["1m"]], [], [built]),  // made seconds ago
            ]
            let known = Dictionary(uniqueKeysWithValues: ["FLT-024", "FLT-025", "FLT-026"].map { ($0, "#624 the since, before and until image filters are not applied") })
            try await Self.run(rows, "/images/json", knownIssues: known) { $0.json.array.flatMap { $0["RepoTags"].array.compactMap(\.string) } }
        }
    }

    @Test func networks() async throws {
        try await TCK.cleaningUp { trash in
            let fixture = TCK.name()
            let used = TCK.name()
            let unused = TCK.name()
            for network in [used, unused] {
                _ = try await TCK.request(.POST, "/networks/create", json: ["Name": network, "Labels": ["tck": "1", "tck-fixture": fixture]])
                trash("/networks/\(network)")
            }
            let container = try await TCK.create(trash, ["Cmd": ["sleep", "300"], "HostConfig": ["NetworkMode": used]])
            _ = try await TCK.request(.POST, "/containers/\(container)/start")
            let inspected = try await TCK.request(.GET, "/networks/\(used)")
            let id = inspected["Id"].string ?? used
            let driver = inspected["Driver"].string ?? "bridge"

            let rows: [Row] = [
                ("FLT-030", ["name": [used]], [used], [unused]),
                ("FLT-031", ["id": [id]], [used], [unused]),
                ("FLT-032", ["driver": [driver]], [used, unused], []),
                ("FLT-033", ["driver": ["tck-none"]], [], [used, unused]),
                ("FLT-034", ["type": ["custom"]], [used, unused], []),
                ("FLT-035", ["type": ["builtin"]], [], [used, unused]),
                ("FLT-036", ["dangling": ["true"]], [unused], [used]),
                ("FLT-037", ["dangling": ["false"]], [used], [unused]),
                ("FLT-038", ["label": ["tck-fixture"]], [used, unused], []),
            ]
            try await Self.run(rows, "/networks", scope: ["label": ["tck-fixture=\(fixture)"]]) { $0.json.array.compactMap { $0["Name"].string } }
        }
    }

    @Test func volumes() async throws {
        try await TCK.cleaningUp { trash in
            let fixture = TCK.name()
            let used = TCK.name()
            let unused = TCK.name()
            for volume in [used, unused] {
                _ = try await TCK.request(.POST, "/volumes/create", json: ["Name": volume, "Labels": ["tck": "1", "tck-fixture": fixture]])
                trash("/volumes/\(volume)")
            }
            _ = try await TCK.create(trash, ["Cmd": ["sleep", "300"], "HostConfig": ["Binds": ["\(used):/data"]]])
            let driver = try await TCK.request(.GET, "/volumes/\(used)")["Driver"].string ?? "local"

            let rows: [Row] = [
                ("FLT-040", ["name": [used]], [used], [unused]),
                ("FLT-041", ["driver": [driver]], [used, unused], []),
                ("FLT-042", ["driver": ["tck-none"]], [], [used, unused]),
                ("FLT-043", ["dangling": ["true"]], [unused], [used]),
                ("FLT-044", ["dangling": ["false"]], [used], [unused]),
                ("FLT-045", ["label": ["tck-fixture"]], [used, unused], []),
            ]
            let known = ["FLT-043": "#625 the dangling volume filter is not applied", "FLT-044": "#625 the dangling volume filter is not applied"]
            try await Self.run(rows, "/volumes", scope: ["label": ["tck-fixture=\(fixture)"]], knownIssues: known) {
                $0["Volumes"].array.compactMap { $0["Name"].string }
            }
        }
    }

    @Test func search() async throws {
        try await TCK.check("FLT-050", .GET, "/images/search", query: ["term": "alpine", "filters": TCK.filters(["is-official": ["true"]])]) {
            $0.json.array.isEmpty == false && $0.json.array.allSatisfy { $0["is_official"].bool == true }
        }
        try await TCK.check("FLT-051", .GET, "/images/search", query: ["term": "alpine", "filters": TCK.filters(["stars": ["100"]])]) {
            $0.json.array.isEmpty == false && $0.json.array.allSatisfy { ($0["star_count"].int ?? 0) >= 100 }
        }
    }

    @Test func events() async throws {
        try await TCK.cleaningUp { trash in
            let x = TCK.name()
            let y = TCK.name()
            let network = TCK.name()
            let volume = TCK.name()
            let tag = "\(TCK.name()):v1"
            _ = try await TCK.request(.POST, "/images/\(TCK.image)/tag", query: ["repo": String(tag.dropLast(3)), "tag": "v1"])
            trash("/images/\(tag)")

            // Six listeners, each with one filter, while x (from `tag`), y, a network and a volume come and go.
            func listen(_ id: String, _ filters: [String: [String]], _ verify: @escaping @Sendable (String) -> Bool) async throws -> TCK.Reply {
                try await TCK.check(
                    id, .GET, "/events", query: ["filters": TCK.filters(filters)], streamSeconds: 10,
                    knownIssue: "#622 the events filters other than type are not applied"
                ) { verify($0.text) }
            }
            async let byContainer = listen("FLT-060", ["container": [x]]) { $0.contains(x) && !$0.contains(y) }
            async let byEvent = listen("FLT-061", ["event": ["create"], "container": [x]]) {
                $0.contains(#""Action":"create""#) && !$0.contains(#""Action":"destroy""#)
            }
            async let byLabel = listen("FLT-062", ["label": ["tck-event=\(x)"]]) { $0.contains(x) && !$0.contains(y) }
            async let byImage = listen("FLT-063", ["image": [tag]]) { $0.contains(x) && !$0.contains(y) }
            async let byNetwork = listen("FLT-064", ["network": [network]]) { $0.contains(network) && !$0.contains(y) }
            async let byVolume = listen("FLT-065", ["volume": [volume]]) { $0.contains(volume) && !$0.contains(y) }

            try await Task.sleep(for: .seconds(3))
            for (name, image) in [(x, tag), (y, TCK.image)] {
                let id = try await TCK.create(trash, name: name, ["Image": image, "Cmd": ["true"], "Labels": ["tck-event": name]])
                _ = try await TCK.request(.DELETE, "/containers/\(id)")
            }
            _ = try await TCK.request(.POST, "/networks/create", json: ["Name": network, "Labels": TCK.labels])
            _ = try await TCK.request(.DELETE, "/networks/\(network)")
            _ = try await TCK.request(.POST, "/volumes/create", json: ["Name": volume, "Labels": TCK.labels])
            _ = try await TCK.request(.DELETE, "/volumes/\(volume)")
            _ = try await (byContainer, byEvent, byLabel, byImage, byNetwork, byVolume)
        }
    }

    /// `until` keeps what is newer than the cutoff: nothing made by this test may be pruned.
    @Test func pruneUntil() async throws {
        try await TCK.cleaningUp { trash in
            let scope = TCK.name()
            let built = "\(TCK.name()):v1"
            let filters = { (extra: [String: [String]]) in
                ["filters": TCK.filters(["label": ["tck-prune=\(scope)"], "until": ["1h"]].merging(extra) { a, _ in a })]
            }
            let container = try await TCK.create(trash, ["Cmd": ["true"], "Labels": ["tck-prune": scope]])
            try await TCK.check("FLT-070", .POST, "/containers/prune", query: filters([:])) { $0["ContainersDeleted"].array.isEmpty }
            try await TCK.check("FLT-071", .GET, "/containers/{id}/json", container)

            let context = try await TCK.tar(["Dockerfile": "FROM \(TCK.image)\nLABEL tck-prune=\(scope)\n"])
            _ = try await TCK.request(.POST, "/build", query: ["t": built], body: context, contentType: "application/x-tar")
            trash("/images/\(built)")
            try await TCK.check("FLT-072", .POST, "/images/prune", query: filters(["dangling": ["false"]])) { $0["ImagesDeleted"].array.isEmpty }
            try await TCK.check("FLT-073", .GET, "/images/{name}/json", built)

            _ = try await TCK.request(.POST, "/networks/create", json: ["Name": scope, "Labels": ["tck": "1", "tck-prune": scope]])
            trash("/networks/\(scope)")
            try await TCK.check("FLT-074", .POST, "/networks/prune", query: filters([:]), knownIssue: "#625 network prune refuses the until filter") {
                $0["NetworksDeleted"].array.isEmpty
            }
            try await TCK.check("FLT-075", .GET, "/networks/{id}", scope)

            // Ten years: no build cache record is that old, so the user's cache is left alone.
            try await TCK.check("FLT-076", .POST, "/build/prune", query: ["filters": TCK.filters(["until": ["87600h"]])]) {
                $0["SpaceReclaimed"].int != nil
            }
        }
    }

    /// Only the cache-prune filters that match nothing by themselves. The others (type, inuse,
    /// shared, private) select real records: an engine that combines filters with OR instead of
    /// AND, as socktainer does, prunes the user's build cache even beside an id that matches
    /// nothing. They are marked not testable in scripts/tck-catalog.sh.
    @Test func buildCachePrune() async throws {
        for (id, key) in [("FLT-091", "description"), ("FLT-092", "parent")] {
            try await TCK.check(id, .POST, "/build/prune", query: ["filters": TCK.filters([key: ["tck-none"]])]) {
                $0["SpaceReclaimed"].int == 0 && $0["CachesDeleted"].array.isEmpty
            }
        }
    }

    @Test func invalidFiltersAreRefused() async throws {
        let unknown = ["filters": TCK.filters(["tck-bogus": ["x"]])]
        try await TCK.check("FLT-080", .GET, "/containers/json", query: unknown, expect: 400) { $0["message"].string != nil }
        try await TCK.check("FLT-081", .GET, "/images/json", query: unknown, expect: 400) { $0["message"].string != nil }
        try await TCK.check("FLT-082", .GET, "/networks", query: unknown, expect: 400) { $0["message"].string != nil }
        try await TCK.check("FLT-083", .GET, "/volumes", query: unknown, expect: 400) { $0["message"].string != nil }
        try await TCK.check("FLT-085", .GET, "/containers/json", query: ["filters": "{not json"], expect: 400) { $0["message"].string != nil }
    }
}
