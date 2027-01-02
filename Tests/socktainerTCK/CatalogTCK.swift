import Foundation
import Testing

/// Keeps the three lists honest without a daemon (so it runs in `make test`): the routes
/// socktainer registers, the Docker API catalog, and the checks of this TCK.
@Suite struct CatalogTCK {
    /// Registered routes the Docker API does not have. Not a licence to add more: each is a
    /// deviation worth fixing.
    static let nonStandard: Set<String> = [
        "GET /plugins/{name}",  // the API has DELETE /plugins/{name} and GET /plugins/{name}/json
        "GET /session",  // POST in the API (both: #619)
    ]
    /// Registered routes deliberately left without a check, with the reason.
    static let unchecked: [String: String] = [:]

    static func matches(_ pattern: String, in text: String) -> [[String]] {
        let regex = try! NSRegularExpression(pattern: pattern)
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (1..<match.numberOfRanges).map { String(text[Range(match.range(at: $0), in: text)!]) }
        }
    }

    static func sources(under directory: String) -> String {
        let root = TCK.repoRoot.appendingPathComponent(directory)
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return files.filter { $0.pathExtension == "swift" }.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }

    /// `METHOD /path` of every route socktainer registers, spelled like the catalog (`{id:.*}` → `{id}`).
    static let registered: Set<String> = Set(
        matches(#"\.(GET|POST|PUT|DELETE|HEAD),\s*pattern:\s*"([^"]+)""#, in: sources(under: "Sources/socktainer/Routes"))
            .map { "\($0[0]) \($0[1].replacingOccurrences(of: ":.*}", with: "}"))" })

    static let endpoints: [JSON] = {
        let data = (try? Data(contentsOf: TCK.repoRoot.appendingPathComponent("tck/docker-api.json"))) ?? Data()
        return JSON(try? JSONSerialization.jsonObject(with: data))["endpoints"].array
    }()
    static func key(_ endpoint: JSON) -> String { "\(endpoint["method"].string ?? "") \(endpoint["path"].string ?? "")" }
    static let catalog = Set(endpoints.map(key))
    /// The query parameters and filter keys the API documents for each endpoint.
    static let parameters: [String: (query: Set<String>, filters: Set<String>)] = Dictionary(
        uniqueKeysWithValues: endpoints.map { endpoint in
            let strings = { (name: String) in Set(endpoint[name].array.compactMap(\.string)) }
            let notApplicable = strings("naParams")
            return (key(endpoint), (strings("query").union(notApplicable), strings("filters").union(notApplicable)))
        })

    static let tckSources = sources(under: "Tests/socktainerTCK")
    /// `METHOD /path` of every endpoint a check names, in a `check(…)` call or a `covers:` list.
    static let checked: Set<String> = Set(
        matches(#"\.(GET|POST|PUT|DELETE|HEAD), "(/[^"\\]*)""#, in: tckSources).map { "\($0[0]) \($0[1])" }
            + matches(#""(GET|POST|PUT|DELETE|HEAD) (/[^"]*)""#, in: tckSources).map { "\($0[0]) \($0[1])" })

    @Test func catalogIsLoaded() {
        #expect(Self.catalog.count > 100 && Self.registered.count > 90)
    }

    @Test func everyRegisteredRouteIsInTheDockerAPI() {
        let unknown = Self.registered.subtracting(Self.catalog).subtracting(Self.nonStandard)
        #expect(unknown.isEmpty, "routes the Docker API does not have (typo, or regenerate with scripts/tck-catalog.sh): \(unknown.sorted())")
    }

    @Test func everyRegisteredRouteHasACheck() {
        let missing = Self.registered.subtracting(Self.checked).subtracting(Self.unchecked.keys)
        #expect(missing.isEmpty, "routes without a TCK check, add one in Tests/socktainerTCK: \(missing.sorted())")
    }

    @Test func everyCheckNamesAKnownEndpoint() {
        let unknown = Self.checked.subtracting(Self.catalog).subtracting(Self.nonStandard)
        #expect(unknown.isEmpty, "checks naming endpoints the Docker API does not have: \(unknown.sorted())")
    }

    @Test func checkIdsAreUnique() {
        // Where an id is defined: first argument of a check, or first element of a table row.
        let ids = Self.matches(#"\(\s*"([A-Z]{3}-\d{3})""#, in: Self.tckSources).map { $0[0] }
        let duplicates = Dictionary(grouping: ids, by: { $0 }).filter { $0.value.count > 1 }.keys
        #expect(duplicates.isEmpty, "check ids used more than once: \(duplicates.sorted())")
    }
}
