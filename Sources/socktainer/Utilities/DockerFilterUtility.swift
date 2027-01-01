import Foundation
import Vapor

/// Shared decoder for the Docker `filters` query parameter. Every list/prune
/// parser goes through it so they all agree on what is valid.
///
/// An absent or empty param means "no filters". A non-empty param that is not
/// a JSON object, names a key outside `allowedKeys`, or holds a value that is
/// not one of the three shapes docker clients send (array of strings, map of
/// string->bool, plain string) is a 400 `invalid filter`, matching moby's
/// `filters.FromJSON` / `Validate`. A bad value is never dropped: dropping it
/// would widen a prune or list to everything.
enum DockerFilterParser {
    static func parse(
        _ param: String?,
        allowedKeys: Set<String>,
        keepEmptyMaps: Bool = false,
        includeFalse: Bool = false,
        unknownKeyReason: (Set<String>) -> String = { "Invalid filter key(s) found: \($0.sorted())" }
    ) throws -> [String: [String]] {
        guard let param, !param.isEmpty else { return [:] }
        guard let data = param.data(using: .utf8),
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            throw Abort(.badRequest, reason: "invalid filter")
        }
        let unknown = Set(json.keys).subtracting(allowedKeys)
        guard unknown.isEmpty else {
            throw Abort(.badRequest, reason: unknownKeyReason(unknown))
        }

        var parsed: [String: [String]] = [:]
        for (key, value) in json {
            if let dict = value as? [String: Any] {
                // `as? Bool` bridges any NSNumber, so a JSON `1` would pass as
                // `true`; check the node's real CF type instead.
                guard dict.values.allSatisfy({ isJSONBool($0) }) else {
                    throw Abort(.badRequest, reason: "invalid filter")
                }
                let keys = dict.compactMap { (k, v) in (includeFalse || v as? Bool == true) ? k : nil }
                if !keys.isEmpty || keepEmptyMaps {
                    parsed[key] = keys
                }
            } else if let arr = value as? [Any] {
                guard let strings = arr as? [String] else {
                    throw Abort(.badRequest, reason: "invalid filter")
                }
                parsed[key] = strings
            } else if let str = value as? String {
                parsed[key] = [str]
            } else {
                throw Abort(.badRequest, reason: "invalid filter")
            }
        }
        return parsed
    }

    /// True only for an actual JSON boolean node. `JSONSerialization` bridges
    /// both JSON booleans and numbers to `NSNumber`, so plain `is Bool`/`as?
    /// Bool` casts also accept a JSON `1`/`0` as `true`/`false`.
    static func isJSONBool(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }
}

// utility for parsing network filters from query string
struct DockerNetworkFilterUtility {
    // parses network filters from a query string, optionally defaulting to dangling only
    // dangling networks are networks with no containers are attached to them
    static func parseNetworkFilters(filtersParam: String?, defaultDangling: Bool, logger: Logger) throws -> [String: [String]] {
        guard let filtersParam else {
            if defaultDangling {
                logger.debug("No filters provided, defaulting to prune only dangling networks.")
                return ["dangling": ["true"]]
            }
            return [:]
        }
        // The full set moby accepts for network list (docker network ls -f).
        // Must stay in sync with the knownKeys handled by ClientNetworkService.applyFilters.
        let parsed = try DockerFilterParser.parse(
            filtersParam, allowedKeys: ["dangling", "driver", "id", "label", "name", "scope", "type"])
        logger.debug("Decoded filters: \(parsed)")
        return parsed
    }
}

// utility for parsing container filters from query string
struct DockerContainerFilterUtility {
    static func parseContainerPruneFilters(filtersParam: String?, logger: Logger) throws -> [String: [String]] {
        let parsed = try DockerFilterParser.parse(filtersParam, allowedKeys: ["until", "label"])
        logger.debug("Decoded container prune filters: \(parsed)")
        return parsed
    }

    static func parseContainerFilters(filtersParam: String?, logger: Logger) throws -> [String: [String]] {
        let allowedKeys: Set<String> = [
            "status", "exited", "label", "name", "id", "ancestor", "before", "since", "health",
            "volume", "expose", "isolation", "is-task", "network", "publish",
        ]
        let parsed = try DockerFilterParser.parse(filtersParam, allowedKeys: allowedKeys)
        logger.debug("Decoded filters: \(parsed)")
        return parsed
    }
}

// utility for parsing volume filters from query string
struct DockerVolumeFilterUtility {
    static func parsePruneFilters(filtersParam: String?, logger: Logger) throws -> [String: [String]] {
        // "label!" is the key Docker CLI sends for --filter label!=key (negative match).
        let parsed = try DockerFilterParser.parse(filtersParam, allowedKeys: ["label", "label!", "all"])
        logger.debug("Decoded filters: \(parsed)")
        return parsed
    }

    static func parseVolumeFilters(filtersParam: String?, logger: Logger) throws -> [String: [String]] {
        let parsed = try DockerFilterParser.parse(filtersParam, allowedKeys: ["name", "driver", "label", "dangling"])
        logger.debug("Decoded filters: \(parsed)")
        return parsed
    }
}

struct DockerImageFilterUtility {
    /// Parses the `filters` query for POST /images/prune. Same validation as
    /// the image list: malformed JSON, a non-object, an unknown key or a bad
    /// value is a 400 instead of silently pruning every dangling image.
    static func parseImagePruneFilters(filterParam: String?, logger: Logger) throws -> [String: [String]] {
        let parsed = try DockerFilterParser.parse(
            filterParam, allowedKeys: ["dangling", "label", "until"], unknownKeyReason: Self.unknownKeyReason)
        logger.debug("Decoded image prune filters: \(parsed)")
        return parsed
    }

    /// Parses the `filters` query for GET /images/json. moby's image-ls accepts
    /// before, dangling, label, reference, since, and until, and rejects any
    /// other key with a 400 (filters.Validate). An absent or empty param means
    /// "no filter"; anything undecodable is a 400 `invalid filter`, matching
    /// real Docker's `filters.FromJSON` (verified against a live daemon:
    /// malformed JSON, `[]`, `{"reference": 1}`, `{"reference": {"alpine": "yes"}}`,
    /// and `{"reference": [1, 2]}` all 400).
    ///
    /// A present-but-empty map (`{"reference":{}}`, or all-false) keeps its key
    /// with no values: real Docker treats that as "match nothing", unlike an
    /// absent key.
    static func parseImageListFilters(filterParam: String?, logger: Logger) throws -> [String: [String]] {
        try DockerFilterParser.parse(
            filterParam,
            allowedKeys: ["before", "dangling", "label", "reference", "since", "until"],
            keepEmptyMaps: true,
            unknownKeyReason: Self.unknownKeyReason)
    }

    private static func unknownKeyReason(_ unknown: Set<String>) -> String {
        "invalid filter '\(unknown.sorted().first ?? "")'"
    }

    static func isJSONBool(_ value: Any) -> Bool { DockerFilterParser.isJSONBool(value) }
}

// utility for parsing build cache filters from query string
struct DockerBuildFilterUtility {
    static func parseBuildPruneFilters(filtersParam: String?, logger: Logger) throws -> [String: [String]] {
        let parsed = try DockerFilterParser.parse(
            filtersParam,
            allowedKeys: ["until", "id", "inuse", "parent", "type", "description", "shared", "private"])
        logger.info("Parsed build prune filters: \(parsed)")
        return parsed
    }

    // Parse Docker's "until" filter value and convert to Date
    static func parseUntilFilter(_ untilValue: String) -> Date? {
        let now = Date()

        // Check if it's a duration string (e.g., "24h", "1h30m", "10m")
        if let duration = parseDuration(untilValue) {
            return now.addingTimeInterval(-duration)
        }

        // Check if it's a Unix timestamp
        if let timestamp = TimeInterval(untilValue) {
            return Date(timeIntervalSince1970: timestamp)
        }

        // Try parsing as ISO8601 date
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: untilValue) {
            return date
        }

        // Try parsing as RFC3339
        let rfc3339Formatter = DateFormatter()
        rfc3339Formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZZZZZ"
        if let date = rfc3339Formatter.date(from: untilValue) {
            return date
        }

        return nil
    }

    // Parse Go-style duration strings (e.g., "24h", "1h30m", "10m")
    private static func parseDuration(_ duration: String) -> TimeInterval? {
        var remainingString = duration
        var totalSeconds: TimeInterval = 0

        let units: [(suffix: String, multiplier: TimeInterval)] = [
            ("d", 86400),
            ("h", 3600),
            ("m", 60),
            ("s", 1),
        ]

        for (suffix, multiplier) in units {
            if let range = remainingString.range(of: suffix) {
                let numberPart = String(remainingString[..<range.lowerBound])
                if let value = TimeInterval(numberPart) {
                    totalSeconds += value * multiplier
                    remainingString = String(remainingString[range.upperBound...])
                }
            }
        }

        return totalSeconds > 0 ? totalSeconds : nil
    }
}
