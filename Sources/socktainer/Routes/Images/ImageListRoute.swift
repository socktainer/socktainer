import ContainerAPIClient
import ContainerResource
import ContainerizationOCI
import Vapor

struct RESTImageListQuery: Vapor.Content {
    let manifests: Bool?
    let digests: Bool?
    let filters: String?
}

struct ImageListRoute: RouteCollection {
    let client: ClientImageProtocol

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.GET, pattern: "/images/json", use: ImageListRoute.handler(client: client))
    }
}

struct CustomImageDetail: Decodable {
    public let name: String
}

extension ImageListRoute {
    private static func makeOCIDescriptor(
        from descriptor: Descriptor,
        appSupportURL: URL? = nil,
        parentDigest: String? = nil
    ) -> OCIDescriptor {
        let platform = descriptor.platform.map {
            OCIDescriptor.OCIPlatform(
                architecture: $0.architecture,
                os: $0.os,
                osVersion: $0.osVersion,
                osFeatures: $0.osFeatures,
                variant: $0.variant
            )
        }

        let extras: AppleContainerImageStoreResolver.DescriptorExtras? =
            if let appSupportURL, let parentDigest {
                AppleContainerImageStoreResolver.descriptorExtras(
                    appSupportURL: appSupportURL,
                    parentDigest: parentDigest,
                    childDigest: descriptor.digest
                )
            } else {
                nil
            }

        return OCIDescriptor(
            mediaType: descriptor.mediaType,
            digest: descriptor.digest,
            size: descriptor.size,
            urls: descriptor.urls,
            annotations: descriptor.annotations,
            data: extras?.data,
            platform: platform,
            artifactType: extras?.artifactType
        )
    }

    static func handler(client: ClientImageProtocol) -> @Sendable (Request) async throws -> [RESTImageSummary] {
        { req in
            let query = try req.query.decode(RESTImageListQuery.self)
            // moby validates the filters before doing any listing work. Key/shape
            // validation already happens inside the parser; running applyFilters
            // against an empty list here additionally fail-fasts on an invalid
            // `dangling` value (e.g. `dangling=bogus`) before the real listing
            // and image-summary work below, at the cost of a second (cheap,
            // no-op-on-empty-input) filter pass once the real summaries exist.
            let filters = try DockerImageFilterUtility.parseImageListFilters(filterParam: query.filters, logger: req.logger)
            // (`before` and `since` name an image, which only the real listing can look up.)
            _ = try ImageListRoute.applyFilters([], filters: filters, resolvingReferenceImages: false)
            guard let appleContainerAppSupportUrl = req.application.storage[AppleContainerAppSupportUrlKey.self] else {
                throw Abort(.internalServerError, reason: "Apple Container application support URL is not configured")
            }
            let images = try await client.list()
            let containers = try await ContainerClient().list()
            let includeManifests = query.manifests ?? false
            let includeDigests = query.digests ?? false
            var imagesSummaries: [RESTImageSummary] = []
            var configLabelsByDigest: [String: [[String: String]]] = [:]

            for image in images {
                guard let imageIndex = try await client.indexUnlessDeleted(image, logger: req.logger) else { continue }
                let manifests = imageIndex.manifests
                var manifestSummaries: [ImageManifestSummary] = []
                var created = 0
                var size: Int64 = 0
                var labels: [String: String] = [:]
                var configLabels: [[String: String]] = []
                var foundUsableManifest = false

                for descriptor in manifests {
                    if let referenceType = descriptor.annotations?["vnd.docker.reference.type"],
                        referenceType == "attestation-manifest"
                    {
                        continue
                    }

                    guard let platform = descriptor.platform else {
                        continue
                    }

                    let available: Bool
                    let manifest: ContainerizationOCI.Manifest?
                    let config: ContainerizationOCI.Image?
                    do {
                        let resolvedConfig = try await image.config(for: platform)
                        let resolvedManifest = try await image.manifest(for: platform)
                        config = resolvedConfig
                        manifest = resolvedManifest
                        available = true
                    } catch {
                        config = nil
                        manifest = nil
                        available = false
                    }

                    let contentSize = (manifest?.config.size ?? 0) + (manifest?.layers.reduce(0) { $0 + $1.size } ?? 0)
                    let totalSize = descriptor.size + contentSize

                    if includeManifests {
                        let unpackedSize = AppleContainerSnapshotResolver.unpackedSize(
                            appSupportURL: appleContainerAppSupportUrl,
                            descriptor: descriptor
                        )
                        let platformSummary = descriptor.platform.map {
                            OCIDescriptor.OCIPlatform(
                                architecture: $0.architecture,
                                os: $0.os,
                                osVersion: $0.osVersion,
                                osFeatures: $0.osFeatures,
                                variant: $0.variant
                            )
                        }

                        manifestSummaries.append(
                            ImageManifestSummary(
                                ID: descriptor.digest,
                                Descriptor: makeOCIDescriptor(
                                    from: descriptor,
                                    appSupportURL: appleContainerAppSupportUrl,
                                    parentDigest: image.descriptor.digest
                                ),
                                Available: available,
                                Kind: "image",
                                Size: .init(Total: totalSize + unpackedSize, Content: contentSize),
                                ImageData: .init(
                                    Platform: platformSummary,
                                    Containers: [],
                                    Size: .init(Unpacked: unpackedSize)
                                ),
                                AttestationData: nil
                            )
                        )
                    }

                    if let config, available {
                        configLabels.append(config.config?.labels ?? [:])
                    }
                    if !foundUsableManifest, let config, available {
                        created = Int(AppleContainerTimestampResolver.unixTimestampSeconds(config.created))
                        size = totalSize
                        labels = config.config?.labels ?? [:]
                        foundUsableManifest = true
                    }
                }

                let repoTags = ImageListFilter.repoTags(for: image.reference)
                let repoDigests = includeDigests && !repoTags.isEmpty && image.reference.contains("@sha256:") ? [image.reference] : []
                let containersUsingImage = containers.filter { $0.configuration.image.reference == image.reference }
                let summary = RESTImageSummary(
                    Id: image.digest,
                    ParentId: "",
                    RepoTags: repoTags,
                    RepoDigests: repoDigests,
                    Created: created,
                    Size: size,
                    SharedSize: -1,
                    Labels: labels,
                    Containers: containersUsingImage.count,
                    Manifests: includeManifests ? manifestSummaries : nil,
                    Descriptor: makeOCIDescriptor(
                        from: image.descriptor,
                        appSupportURL: appleContainerAppSupportUrl
                    )
                )

                imagesSummaries.append(summary)
                configLabelsByDigest[image.digest] = configLabels
            }

            return try ImageListRoute.applyFilters(imagesSummaries, filters: filters) {
                configLabelsByDigest[$0.Id] ?? []
            }
        }
    }

    /// Applies the `dangling`, `reference` and `label` image-ls filters. Different
    /// keys AND together, matching moby. `configLabels` gives the labels of each
    /// usable platform config of an image; `label` matches if any one of them
    /// satisfies every label filter.
    static func applyFilters(
        _ summaries: [RESTImageSummary],
        filters: [String: [String]],
        resolvingReferenceImages: Bool = true,
        configLabels: (RESTImageSummary) -> [[String: String]] = { [$0.Labels] }
    ) throws -> [RESTImageSummary] {
        var result = summaries
        // A present (even empty) `dangling` key is validated, unlike `reference`
        // (where a present-but-empty filter matches nothing): real Docker 400s
        // `{"dangling":[]}` outright rather than treating it as "no filter" —
        // verified live. `!dangling.isEmpty` would treat it as absent instead.
        if let dangling = filters["dangling"] {
            // moby's filters.GetBoolOrDefault recognizes only 0/1/true/false
            // here (stricter than the MobyBool query-parameter semantics) and
            // rejects the value set if it has no recognized true/false token,
            // or has both — but does NOT reject an extra unrecognized token
            // once a real one is present: `dangling=[true,maybe]` behaves as
            // `dangling=true` on real Docker (verified live), so `maybe` here
            // is silently irrelevant, not itself invalid.
            let isTrue = dangling.contains("1") || dangling.contains("true")
            let isFalse = dangling.contains("0") || dangling.contains("false")
            guard isTrue != isFalse else {
                throw Abort(.badRequest, reason: "invalid filter 'dangling=[\(dangling.joined(separator: " "))]'")
            }
            result = result.filter { ImageListFilter.isDangling(repoTags: $0.RepoTags) == isTrue }
        }
        // A present `reference` key with zero values (an empty array, or a
        // boolean map with no true entries) is a real Docker filter that
        // matches nothing — not the same as the key being absent. `contains`
        // over an empty `patterns` array already returns false for every
        // image, which is exactly that "matches nothing" behavior.
        if let patterns = filters["reference"] {
            result = result.filter { ImageListFilter.referenceMatches(patterns: patterns, repoTags: $0.RepoTags) }
        }
        // Like moby's containerd image store: `key` requires the label, `key=value`
        // its value (split at the first `=`), and one config must match every
        // label filter; matches from different configs don't combine.
        if let labelFilters = filters["label"] {
            result = result.filter { image in
                configLabels(image).contains { labels in
                    labelFilters.allSatisfy { labelFilter in
                        guard let eqIdx = labelFilter.firstIndex(of: "=") else {
                            return labels[labelFilter] != nil
                        }
                        let key = String(labelFilter[..<eqIdx])
                        let value = String(labelFilter[labelFilter.index(after: eqIdx)...])
                        return labels[key] == value
                    }
                }
            }
        }
        // `before` and `since` compare creation times with a reference image, looked up among
        // all the images (not what the other filters left); `until` with a time. Like moby.
        for (key, keeps) in [("before", { (created: Int, reference: Int) in created < reference }), ("since", { $0 > $1 })] {
            for value in (resolvingReferenceImages ? filters[key] : nil) ?? [] {
                guard let reference = Self.image(named: value, in: summaries) else {
                    throw Abort(.notFound, reason: "No such image: \(value)")
                }
                result = result.filter { keeps($0.Created, reference.Created) }
            }
        }
        for value in filters["until"] ?? [] {
            guard let until = DockerBuildFilterUtility.parseUntilFilter(value) else {
                throw Abort(.badRequest, reason: "invalid filter 'until=\(value)'")
            }
            result = result.filter { Double($0.Created) < until.timeIntervalSince1970 }
        }
        return result
    }

    /// The image `name` designates: one of its tags, in short or long form, or its id, in full
    /// or by a prefix of four hex digits or more.
    static func image(named name: String, in summaries: [RESTImageSummary]) -> RESTImageSummary? {
        let wanted = ImageListFilter.familiarize(name)
        let byTag = summaries.first { image in
            image.RepoTags.contains { tag in
                let familiar = ImageListFilter.familiarize(tag)
                return familiar == wanted || familiar == wanted + ":latest"
            }
        }
        if let byTag { return byTag }
        let explicit = name.hasPrefix("sha256:")
        let id = explicit ? String(name.dropFirst(7)) : name
        guard !id.isEmpty, explicit || id.count >= 4, id.allSatisfy(\.isHexDigit) else { return nil }
        return summaries.first { $0.Id.replacingOccurrences(of: "sha256:", with: "").hasPrefix(id) }
    }
}
