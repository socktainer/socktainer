import ContainerResource
import Foundation

/// Image config for `docker commit`, built like moby's `daemon/commit.go`.
enum CommitImageConfig {
    /// Docker config fields Apple Container does not keep, recorded by the create route.
    struct CreateRecord: Codable, Sendable, Equatable {
        static let label = "socktainer.create-config"

        var Entrypoint: [String]
        var Cmd: [String]
        var ExposedPorts: [String]
        var Volumes: [String]
        /// The image's labels; the request's are on the container.
        var ImageLabels: [String: String]
        /// The image's STOPSIGNAL; a requested one is on the container.
        var ImageStopSignal: String?
        /// Env before the create route's opt-in rewrites; nil when none applied.
        var Env: [String]? = nil

        /// The record as labels: `label`, then `label.1`, `label.2`, ... for what does not
        /// fit within Apple Container's label length limit.
        func labels() -> [String: String] {
            guard let json = try? JSONEncoder().encode(self) else { return [:] }
            var remaining = Substring(String(decoding: json, as: UTF8.self))
            var result: [String: String] = [:]
            var index = 0
            while index == 0 || !remaining.isEmpty {
                let key = index == 0 ? Self.label : "\(Self.label).\(index)"
                let size = ResourceLabels.labelLengthMax - key.count - 1
                result[key] = String(remaining.prefix(size))
                remaining = remaining.dropFirst(size)
                index += 1
            }
            return result
        }

        /// Whether `key` is one of the labels `labels()` writes.
        static func isRecordLabel(_ key: String) -> Bool {
            key == label || (key.hasPrefix(label + ".") && Int(key.dropFirst(label.count + 1)) != nil)
        }

        /// A request label key that would be stored as a record label.
        static func reservedKey(in requestLabels: [String: String]) -> String? {
            requestLabels.keys.first { isRecordLabel(LabelNormalization.sanitizeKey($0)) }
        }

        static func read(_ container: ContainerSnapshot) -> CreateRecord? {
            let labels = container.configuration.labels
            guard var json = labels[label] else { return nil }
            var index = 1
            while let part = labels["\(label).\(index)"] {
                json += part
                index += 1
            }
            return try? JSONDecoder().decode(CreateRecord.self, from: Data(json.utf8))
        }
    }
}
