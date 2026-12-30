import ContainerAPIClient
import ContainerResource
import ContainerizationOCI
import Foundation
import Vapor

struct SystemDFResponse: Vapor.Content {
    let LayersSize: Int64?
    let Images: [RESTImageSummary]?
    let Containers: [RESTContainerSummary]?
    let Volumes: [Volume]?
    let BuildCache: [RESTBuildCache]?
}

struct SystemDFQuery: Vapor.Content {
    let type: [String]?
}

/// Narrow seam for `buildContainerSummaries`' per-container disk usage lookup — kept separate
/// from `ClientContainerProtocol` (implemented by ~20 test mocks across the suite) so this one
/// method can be stubbed in tests without touching every other container route's fixtures.
protocol ContainerDiskUsageProviding: Sendable {
    func diskUsage(id: String) async throws -> UInt64
}

struct ContainerClientDiskUsageProvider: ContainerDiskUsageProviding {
    func diskUsage(id: String) async throws -> UInt64 {
        let bundleUsage = try await ContainerClient().diskUsage(id: id)
        return bundleUsage + ContainerRootfs.shared.ownedAllocatedSize(containerId: id)
    }
}

/// Narrow seam for the total image-layer disk usage figure, kept separate from
/// `ClientImageProtocol` for the same reason as `ContainerDiskUsageProviding` above.
protocol ImageLayerDiskUsageProviding: Sendable {
    func calculateDiskUsage(activeReferences: Set<String>) async throws -> (
        totalCount: Int, activeCount: Int, totalSize: UInt64, reclaimableSize: UInt64
    )
}

struct ClientImageLayerDiskUsageProvider: ImageLayerDiskUsageProviding {
    func calculateDiskUsage(activeReferences: Set<String>) async throws -> (
        totalCount: Int, activeCount: Int, totalSize: UInt64, reclaimableSize: UInt64
    ) {
        try await ClientImage.calculateDiskUsage(activeReferences: activeReferences)
    }
}

struct SystemDFRoute: RouteCollection {
    let imageClient: ClientImageProtocol
    let containerClient: ClientContainerProtocol
    let volumeClient: ClientVolumeProtocol
    let builderClient: ClientBuilderProtocol
    let diskUsageProvider: ContainerDiskUsageProviding
    let imageLayerDiskUsageProvider: ImageLayerDiskUsageProviding

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.GET, pattern: "/system/df", use: handler)
    }

    func handler(_ req: Request) async throws -> Response {
        let query = try req.query.decode(SystemDFQuery.self)
        // moby rejects an unknown object type with a 400 instead of silently
        // returning an all-null document. Validate the raw ordered list so the
        // reported value is the first unknown in query order, as moby does.
        try Self.validateTypes(query.type ?? [])
        let requestedTypes = Set(query.type ?? [])
        let includeAll = requestedTypes.isEmpty

        async let images = imageClient.list(includeSystemImages: true)
        async let containers = containerClient.list(showAll: true, filters: [:])
        async let volumes = volumeClient.list(filters: nil, logger: req.logger)

        let (allImages, allContainers, allVolumes) = try await (images, containers, volumes)
        let usageByImageReference = Dictionary(grouping: allContainers, by: \.configuration.image.reference).mapValues(\.count)

        let imageSummaries: [RESTImageSummary]?
        if includeAll || requestedTypes.contains("image") {
            imageSummaries = try await Self.buildImageSummaries(
                images: allImages, imageClient: imageClient, usageByImageReference: usageByImageReference, logger: req.logger)
        } else {
            imageSummaries = nil
        }

        let containerSummaries: [RESTContainerSummary]?
        if includeAll || requestedTypes.contains("container") {
            containerSummaries = try await Self.buildContainerSummaries(
                containers: allContainers, diskUsageProvider: diskUsageProvider,
                dnsDomain: req.application.dnsDomain
            )
        } else {
            containerSummaries = nil
        }

        let volumeSummaries: [Volume]?
        if includeAll || requestedTypes.contains("volume") {
            volumeSummaries = try await Self.buildVolumeSummaries(volumes: allVolumes, containers: allContainers)
        } else {
            volumeSummaries = nil
        }

        let layersSize: Int64?
        if includeAll || requestedTypes.contains("image") {
            // The total doesn't depend on the active images, and Apple fails if the index of one is missing.
            let usage = try await imageLayerDiskUsageProvider.calculateDiskUsage(activeReferences: [])
            layersSize = Int64(clamping: usage.totalSize)
        } else {
            layersSize = nil
        }

        // NOTE: This type is optional at the moment
        let buildCache: [RESTBuildCache]?
        if includeAll {
            buildCache = []
        } else if requestedTypes.contains("build-cache") {
            buildCache = try await builderClient.diskUsage(logger: req.logger).map {
                RESTBuildCache(
                    ID: $0.id,
                    Parents: $0.parents,
                    kind: $0.kind,
                    Description: $0.description,
                    InUse: $0.inUse,
                    Shared: $0.shared,
                    Size: $0.size,
                    CreatedAt: $0.createdAt,
                    LastUsedAt: $0.lastUsedAt,
                    UsageCount: $0.usageCount
                )
            }
        } else {
            buildCache = nil
        }

        let response = SystemDFResponse(
            LayersSize: layersSize,
            Images: imageSummaries,
            Containers: containerSummaries,
            Volumes: volumeSummaries,
            BuildCache: buildCache
        )

        return try await response.encodeResponse(status: .ok, for: req)
    }

    /// The object types moby's GET /system/df accepts. An unknown value is a 400,
    /// matching moby's getDiskUsage type switch default.
    static let validTypes: Set<String> = ["container", "image", "volume", "build-cache"]

    /// Rejects the first unrecognized type in query order (matching moby, which
    /// reports the first bad value it iterates, not an alphabetically-sorted one
    /// — verified live: `type=zzz&type=aaa` reports `zzz`).
    static func validateTypes(_ types: [String]) throws {
        if let unknown = types.first(where: { !validTypes.contains($0) }) {
            throw Abort(.badRequest, reason: "unknown object type: \(unknown)")
        }
    }
}

extension SystemDFRoute {
    fileprivate static func buildImageSummaries(
        images: [ClientImage],
        imageClient: ClientImageProtocol,
        usageByImageReference: [String: Int],
        logger: Logger
    ) async throws -> [RESTImageSummary] {
        try await withThrowingTaskGroup(of: RESTImageSummary?.self) { group in
            for image in images {
                group.addTask {
                    guard let manifests = try await imageClient.indexUnlessDeleted(image, logger: logger)?.manifests else { return nil }
                    var created = 0
                    var totalSize: Int64 = 0
                    var labels: [String: String] = [:]
                    var foundUsableManifest = false

                    for descriptor in manifests {
                        if descriptor.annotations?["vnd.docker.reference.type"] == "attestation-manifest" {
                            continue
                        }

                        let manifestSize: Int64
                        if let platform = descriptor.platform {
                            do {
                                let config = try await image.config(for: platform)
                                let manifest = try await image.manifest(for: platform)
                                manifestSize = descriptor.size + manifest.config.size + manifest.layers.reduce(0) { $0 + $1.size }
                                totalSize += manifestSize
                                if !foundUsableManifest {
                                    created = Int(AppleContainerTimestampResolver.unixTimestampSeconds(config.created))
                                    labels = config.config?.labels ?? [:]
                                    foundUsableManifest = true
                                }
                                continue
                            } catch {
                            }
                        }

                        totalSize += descriptor.size
                    }

                    let repoTags = ImageListFilter.repoTags(for: image.reference)
                    let repoDigests = !repoTags.isEmpty && image.reference.contains("@sha256:") ? [image.reference] : []
                    let containerCount = usageByImageReference[image.reference] ?? 0

                    return RESTImageSummary(
                        Id: image.digest,
                        ParentId: "",
                        RepoTags: repoTags,
                        RepoDigests: repoDigests,
                        Created: created,
                        Size: totalSize,
                        SharedSize: 0,
                        Labels: labels,
                        Containers: containerCount,
                        Manifests: nil,
                        Descriptor: nil
                    )
                }
            }

            var summaries: [RESTImageSummary] = []
            for try await case let summary? in group {
                summaries.append(summary)
            }
            return summaries
        }
    }

    fileprivate static func buildContainerSummaries(
        containers: [ContainerSnapshot],
        diskUsageProvider: ContainerDiskUsageProviding,
        dnsDomain: String?
    ) async throws -> [RESTContainerSummary] {
        try await withThrowingTaskGroup(of: RESTContainerSummary.self) { group in
            for container in containers {
                group.addTask {
                    let size = try await diskUsageProvider.diskUsage(id: container.id)
                    return containerSummary(from: container, size: Int64(clamping: size), dnsDomain: dnsDomain)
                }
            }

            var summaries: [RESTContainerSummary] = []
            for try await summary in group {
                summaries.append(summary)
            }
            return summaries.sorted { $0.Created > $1.Created }
        }
    }

    fileprivate static func buildVolumeSummaries(
        volumes: [Volume],
        containers: [ContainerSnapshot]
    ) async throws -> [Volume] {
        var refCounts: [String: Int64] = [:]
        for container in containers {
            for mount in container.configuration.mounts {
                if mount.isVolume, let name = mount.volumeName {
                    refCounts[name, default: 0] += 1
                }
            }
        }
        let normalizedRefCounts = refCounts

        return try await withThrowingTaskGroup(of: Volume.self) { group in
            for volume in volumes {
                group.addTask {
                    let size = try await ClientVolume.volumeDiskUsage(name: volume.Name)
                    return Volume(
                        Name: volume.Name,
                        Driver: volume.Driver,
                        Mountpoint: volume.Mountpoint,
                        CreatedAt: volume.CreatedAt,
                        Status: volume.Status,
                        Labels: volume.Labels,  // already restored by ClientVolumeService.convert()
                        Scope: volume.Scope,
                        ClusterVolume: volume.ClusterVolume,
                        Options: volume.Options,
                        UsageData: VolumeUsageData(
                            Size: Int64(clamping: size),
                            RefCount: normalizedRefCounts[volume.Name] ?? 0
                        )
                    )
                }
            }

            var enrichedVolumes: [Volume] = []
            for try await volume in group {
                enrichedVolumes.append(volume)
            }
            return enrichedVolumes.sorted { $0.Name < $1.Name }
        }
    }

    fileprivate static func containerSummary(from container: ContainerSnapshot, size: Int64, dnsDomain: String?) -> RESTContainerSummary {
        let ports = container.configuration.publishedPorts.map { port in
            ContainerPort(
                IP: port.hostAddress.description,
                PrivatePort: Int(port.containerPort),
                PublicPort: Int(port.hostPort),
                type: port.proto.rawValue
            )
        }

        let networkMode = container.networks.first?.network ?? "default"
        let aliasesByNetwork = container.configuration.endpointAliasesByNetwork(dnsDomain: dnsDomain)
        let networkSettings = Dictionary(
            container.networks.map { attachment in
                (attachment.network, ContainerEndpointSettings.live(attachment, aliases: aliasesByNetwork[attachment.network]))
            },
            uniquingKeysWith: { first, _ in first }
        )

        let mounts = DockerEnvFile.reported(container.configuration.mounts).map { mount in
            let mountType: String
            let mountName: String?
            let driver: String?

            switch mount.type {
            case .block:
                mountType = "bind"
                mountName = nil
                driver = nil
            case .volume(let name, _, _, _):
                mountType = "volume"
                mountName = name
                driver = "local"
            case .virtiofs:
                mountType = "bind"
                mountName = nil
                driver = nil
            case .tmpfs:
                mountType = "tmpfs"
                mountName = nil
                driver = nil
            }

            let isReadOnly = mount.options.readonly
            return ContainerMountPoint(
                type: mountType,
                name: mountName,
                source: mount.source,
                destination: mount.destination,
                driver: driver,
                mode: isReadOnly ? "ro" : "rw",
                rw: !isReadOnly,
                propagation: ""
            )
        }

        let createdTimestamp = AppleContainerTimestampResolver.unixTimestampSeconds(
            AppleContainerTimestampResolver.containerCreationDate(container)
        )

        return RESTContainerSummary(
            Id: DockerContainerID.hexId(for: container),
            Names: ["/" + container.id],
            Image: container.configuration.image.reference,
            ImageID: container.configuration.image.digest,
            ImageManifestDescriptor: nil,
            Command: ([container.configuration.initProcess.executable] + container.configuration.initProcess.arguments).joined(separator: " "),
            Created: createdTimestamp,
            Ports: ports,
            SizeRw: size,
            SizeRootFs: size,
            Labels: LabelNormalization.restore(container.configuration.labels),
            State: container.mobyState,
            Status: container.mobyState,
            HostConfig: ContainerHostConfig(NetworkMode: networkMode, Annotations: nil),
            NetworkSettings: ContainerNetworkSummary(Networks: networkSettings.isEmpty ? nil : networkSettings),
            Mounts: mounts,
            Platform: "linux"
        )
    }
}
