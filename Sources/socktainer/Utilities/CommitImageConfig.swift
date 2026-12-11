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
        /// The image's labels; the request's are on the container. nil when they did not fit.
        var ImageLabels: [String: String]?
        /// The image's STOPSIGNAL; a requested one is on the container.
        var ImageStopSignal: String?

        /// The label value, within Apple Container's label length limit: image labels are
        /// dropped first, then the whole record (commit then falls back to the source image).
        func labelValue() -> String? {
            var record = self
            for attempt in 0..<2 {
                if attempt == 1 { record.ImageLabels = nil }
                guard let json = try? JSONEncoder().encode(record) else { return nil }
                let value = String(decoding: json, as: UTF8.self)
                if (try? ResourceLabels.validateLabel(key: Self.label, value: value)) != nil { return value }
            }
            return nil
        }

        static func read(_ container: ContainerSnapshot) -> CreateRecord? {
            container.configuration.labels[label].flatMap { try? JSONDecoder().decode(CreateRecord.self, from: Data($0.utf8)) }
        }
    }

    /// Whether `fromContainer` needs the source image: no record, or one without the image's labels.
    static func needsSourceImage(_ container: ContainerSnapshot) -> Bool {
        CreateRecord.read(container)?.ImageLabels == nil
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
        config.env = process.environment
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
