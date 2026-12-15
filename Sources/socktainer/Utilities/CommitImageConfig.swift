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

    /// Whether `fromContainer` needs the source image: containers created before the record.
    static func needsSourceImage(_ container: ContainerSnapshot) -> Bool {
        CreateRecord.read(container) == nil
    }

    /// The source image's config: the fallback for what a `CreateRecord` lacks.
    struct SourceImage: Sendable {
        var entrypoint: [String]?
        var exposedPorts: [String] = []
        var volumes: [String] = []
        var labels: [String: String] = [:]
        var stopSignal: String?
    }

    /// The container's config as an image config, like moby's `container.Config`.
    static func fromContainer(_ container: ContainerSnapshot, image: SourceImage?) -> SynthesizedImageConfig {
        let process = container.configuration.initProcess
        let labels = container.configuration.labels
        let record = CreateRecord.read(container)

        var config = SynthesizedImageConfig()
        config.user = userString(process.user)
        config.env = record?.Env ?? process.environment
        // Apple Container stores the default working directory as "/"; moby leaves it unset.
        config.workingDir = ["", "/"].contains(process.workingDirectory) ? nil : process.workingDirectory
        config.stopSignal = container.configuration.stopSignal ?? record?.ImageStopSignal ?? image?.stopSignal
        config.exposedPorts = Set(
            container.configuration.publishedPorts.flatMap { port in
                (0..<max(Int(port.count), 1)).map { "\(Int(port.containerPort) + $0)/\(port.proto.rawValue)" }
            })
        config.exposedPorts.formUnion(record?.ExposedPorts ?? image?.exposedPorts ?? [])
        config.volumes = Set(record?.Volumes ?? image?.volumes ?? [])
        // The create route stores the effective healthcheck (request merged over the image's) here.
        config.healthcheck = labels[HealthCheckManager.healthcheckLabel].flatMap {
            try? JSONDecoder().decode(HealthcheckConfig.self, from: Data($0.utf8))
        }
        config.labels = (record?.ImageLabels ?? image?.labels ?? [:])
            .merging(LabelNormalization.restore(labels).filter { !isInternalLabel($0.key) }) { _, container in container }

        if let record {
            config.entrypoint = record.Entrypoint.isEmpty ? nil : record.Entrypoint
            config.cmd = record.Cmd.isEmpty ? nil : record.Cmd
        } else {
            (config.entrypoint, config.cmd) = splitCommandLine([process.executable] + process.arguments, imageEntrypoint: image?.entrypoint)
        }
        return config
    }

    /// Recovers Entrypoint/Cmd from the single command line Apple Container stores:
    /// if it starts with the image's entrypoint, that prefix is the entrypoint.
    static func splitCommandLine(_ commandLine: [String], imageEntrypoint: [String]?) -> (entrypoint: [String]?, cmd: [String]?) {
        guard let imageEntrypoint, !imageEntrypoint.isEmpty else {
            return (nil, commandLine)
        }
        // Otherwise the entrypoint was overridden at create time.
        let entrypoint = commandLine.starts(with: imageEntrypoint) ? imageEntrypoint : Array(commandLine.prefix(1))
        let cmd = Array(commandLine.dropFirst(entrypoint.count))
        return (entrypoint, cmd.isEmpty ? nil : cmd)
    }

    /// moby's `merge(userConf, imageConf)`: fields the request (`user`) leaves
    /// empty are filled from the container's config.
    static func merge(_ user: SynthesizedImageConfig, container: SynthesizedImageConfig) -> SynthesizedImageConfig {
        var merged = user
        if merged.user?.isEmpty ?? true { merged.user = container.user }
        merged.exposedPorts.formUnion(container.exposedPorts)
        let userKeys = Set(merged.env.map(envKey))
        merged.env += container.env.filter { !userKeys.contains(envKey($0)) }
        merged.labels.merge(container.labels) { userValue, _ in userValue }
        if merged.entrypoint?.isEmpty ?? true {
            if merged.cmd?.isEmpty ?? true { merged.cmd = container.cmd }
            if merged.entrypoint == nil { merged.entrypoint = container.entrypoint }
        }
        if merged.workingDir?.isEmpty ?? true { merged.workingDir = container.workingDir }
        merged.volumes.formUnion(container.volumes)
        if merged.stopSignal?.isEmpty ?? true { merged.stopSignal = container.stopSignal }
        merged.healthcheck = HealthcheckConfig.merged(request: merged.healthcheck, image: container.healthcheck)
        return merged
    }

    /// Labels socktainer sets for its own bookkeeping; a new container must not inherit them.
    /// Opt-in labels the user sets are kept.
    private static func isInternalLabel(_ key: String) -> Bool {
        guard !userOptInLabels.contains(key) else { return false }
        return ["socktainer.", "com.socktainer.", "io.github.socktainer."].contains { key.hasPrefix($0) }
    }

    private static let userOptInLabels: Set<String> = [
        ContainerCreateRoute.rewriteLoopbackLabel,
        ContainerCreateRoute.rewritePeerHostnamesLabel,
        VolumeImageCleaner.optOutLabel,
    ]

    /// Root is the default user, so it is left unset.
    private static func userString(_ user: ProcessConfiguration.User) -> String? {
        if case .id(0, 0) = user { return nil }
        return ContainerInspectRoute.getUserString(from: user)
    }

    private static func envKey(_ entry: String) -> Substring {
        entry.prefix { $0 != "=" }
    }
}
