import ContainerAPIClient
import ContainerNetworkClient
import ContainerPersistence
import ContainerResource
import Containerization
import ContainerizationError
import ContainerizationExtras
import Foundation
import Logging
import SystemPackage
import Vapor

import struct ContainerizationOCI.Image

struct ContainerCreateRoute: RouteCollection {
    /// Docker Engine's message for a duplicate container name. Testcontainers only switches to reuse
    /// when the error matches `[Tt]he container name .* is already in use by .*`.
    static func nameConflictReason(name: String, existingId: String) -> String {
        "Conflict. The container name \"/\(name)\" is already in use by container \"\(existingId)\". "
            + "You have to remove (or rename) that container to be able to reuse that name."
    }

    /// Whether a create error means the requested name is taken
    /// (Apple Container: `ContainerizationError(.exists, "container already exists: <id>")`).
    /// A taken hostname or alias is also `.exists`, and keeps its own message.
    static func isNameConflict(_ error: Error) -> Bool {
        if let error = error as? ContainerizationError {
            return error.code == .exists && error.message.lowercased().contains("container already exists")
        }
        let description = String(describing: error).lowercased()
        return description.hasPrefix("exists:") && description.contains("container already exists")
    }

    let client: ClientContainerProtocol
    let systemConfig: ContainerSystemConfig

    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/containers/create", use: ContainerCreateRoute.handler(client: client, systemConfig: systemConfig))
    }

}

struct ContainerCreateQuery: Content {
    var name: String?
    var platform: String?
}
struct CreateContainerRequest: Content {
    let Image: String
    let Hostname: String?
    let Domainname: String?
    let User: String?
    let AttachStdin: Bool?
    let AttachStdout: Bool?
    let AttachStderr: Bool?
    let PortSpecs: [String]?
    let Tty: Bool?
    let OpenStdin: Bool?
    let StdinOnce: Bool?
    let Env: [String]?
    let Cmd: [String]?
    let Healthcheck: HealthcheckConfig?
    let ArgsEscaped: Bool?
    let Entrypoint: [String]?
    let Volumes: [String: EmptyObject]?
    let WorkingDir: String?
    let MacAddress: String?
    let OnBuild: [String]?
    let NetworkDisabled: Bool?
    let ExposedPorts: [String: EmptyObject]?
    let StopSignal: String?
    let StopTimeout: Int?
    let HostConfig: HostConfig?
    let Labels: [String: String]?
    let Shell: [String]?
    let NetworkingConfig: ContainerNetworkSettings?
}

extension ContainerCreateRoute {
    static func handler(client: ClientContainerProtocol, systemConfig: ContainerSystemConfig) -> @Sendable (Request) async throws -> Response {
        { req in
            let query = try req.query.decode(ContainerCreateQuery.self)

            let containerName = query.name

            // use platform "" if not provided
            let containerPlatform = (query.platform?.isEmpty == false) ? query.platform! : "linux/\(Arch.hostArchitecture().rawValue)"

            // `collect()` with no max silently caps at Vapor's 1<<14 (16 KB)
            // default — `defaultMaxBodySize` is only consulted by Vapor's
            // registered-route collection, which the RegexRouter bypasses. A
            // container-create payload (e.g. Supabase's edge-runtime / storage
            // services carry large env + config) exceeds 16 KB and would 413
            // "Payload Too Large". Honor the configured cap explicitly.
            guard let bodyData = try await req.body.collect(max: req.application.routes.defaultMaxBodySize.value).get(),
                let data = bodyData.getData(at: 0, length: bodyData.readableBytes), !data.isEmpty
            else {
                // No body (e.g. an empty POST) — return 400 rather than trapping
                // on a force-unwrap.
                throw Abort(.badRequest, reason: "Request body is required")
            }
            let body: CreateContainerRequest
            do {
                body = try JSONDecoder().decode(CreateContainerRequest.self, from: data)
            } catch {
                // Malformed JSON is bad client input, not a server fault — 400, not 500.
                throw Abort(.badRequest, reason: "Invalid JSON request body")
            }

            req.logger.info("Creating container for image: \(body.Image)")

            let requestedStopSignal = body.StopSignal.flatMap { $0.isEmpty ? nil : $0 }
            if let requestedStopSignal, !DockerSignal.isValid(requestedStopSignal) {
                throw Abort(.badRequest, reason: "invalid signal: \(requestedStopSignal)")
            }

            if let requestedShmSize = body.HostConfig?.ShmSize, requestedShmSize < 0 {
                throw Abort(.badRequest, reason: "SHM size can not be less than 0")
            }

            let normalizedCapabilities: (capAdd: [String], capDrop: [String])
            do {
                normalizedCapabilities = try Parser.capabilities(
                    capAdd: ContainerCreateRoute.requestedCapAdd(hostConfig: body.HostConfig),
                    capDrop: body.HostConfig?.CapDrop ?? [])
            } catch {
                throw Abort(.badRequest, reason: "invalid capability: \(error)")
            }

            let requestedRlimits: [ProcessConfiguration.Rlimit]
            do {
                requestedRlimits = try ContainerCreateRoute.requestedRlimits(hostConfig: body.HostConfig)
            } catch {
                throw Abort(.badRequest, reason: "invalid ulimit: \(error)")
            }

            if let cpuValidationError = ContainerCreateRoute.validateCpuLimits(hostConfig: body.HostConfig) {
                throw Abort(.badRequest, reason: cpuValidationError)
            }

            var dockerSockCandidates: [(source: String, target: String)] = []
            for bind in body.HostConfig?.Binds ?? [] {
                if let invalid = ContainerCreateRoute.noCopyBindError(bind) {
                    throw Abort(.badRequest, reason: invalid)
                }
                if let components = DockerSocketRelay.bindComponents(bind) {
                    dockerSockCandidates.append(components)
                }
            }
            for mount in body.HostConfig?.Mounts ?? [] where mount.MountType.lowercased() == "bind" {
                dockerSockCandidates.append((source: mount.Source, target: mount.Target))
            }
            let dockerSockRelay = DockerSocketRelay.detect(candidates: dockerSockCandidates)
            let hostBinds =
                dockerSockRelay == nil
                ? body.HostConfig?.Binds
                : body.HostConfig?.Binds?.filter {
                    !(DockerSocketRelay.bindComponents($0).map { DockerSocketRelay.isDockerSocketPath($0.target) } ?? false)
                }
            let hostMounts =
                dockerSockRelay == nil
                ? body.HostConfig?.Mounts
                : body.HostConfig?.Mounts?.filter {
                    !($0.MountType.lowercased() == "bind" && DockerSocketRelay.isDockerSocketPath($0.Target))
                }
            if let dockerSockRelay {
                req.logger.info("[docker-sock] relaying \(dockerSockRelay.guestPath) → socktainer's own API")
            }

            if let restartPolicyError = RestartPolicyManager.validate(hostConfig: body.HostConfig) {
                throw Abort(.badRequest, reason: restartPolicyError)
            }

            let rawId = Utility.createContainerID(name: containerName)
            let id = ContainerNameUtility.sanitize(rawId)
            guard ManagedContainer.nameValid(id) else {
                throw Abort(.badRequest, reason: "invalid container name: \(id)")
            }

            // Validate the requested platform only if provided
            var requestedPlatform = try Platform(from: containerPlatform)

            let localImage: ClientImage
            do {
                localImage = try await ImageIDResolver.get(body.Image, containerSystemConfig: systemConfig)
            } catch {
                throw ContainerCreateRoute.imageExistenceError(error, image: body.Image)
            }

            // ClientImage.fetch looks the tag up again by annotation, which can select a backup
            // after a retag. Use the resolved image directly, pulling only for missing content.
            func loadImage(for platform: Platform) async throws -> (ClientImage, ContainerizationOCI.Image) {
                do {
                    return (localImage, try await localImage.config(for: platform))
                } catch let error as ContainerizationError where error.isCode(.notFound) {
                    let pulled = try await ClientImage.pull(
                        reference: localImage.reference,
                        platform: platform,
                        scheme: RegistryScheme.scheme(forReference: localImage.reference, internalDnsDomain: systemConfig.dns.domain),
                        containerSystemConfig: systemConfig
                    )
                    return (pulled, try await pulled.config(for: platform))
                }
            }

            let img: ClientImage
            let config: ContainerizationOCI.Image
            do {
                (img, config) = try await loadImage(for: requestedPlatform)
            } catch let error where RosettaFallback.shouldRetryAsAmd64(error, requested: requestedPlatform) {
                req.logger.info("\(body.Image) has no arm64 variant — falling back to amd64 (Rosetta)")
                requestedPlatform = RosettaFallback.amd64(like: requestedPlatform)
                (img, config) = try await loadImage(for: requestedPlatform)
            }

            // Unpack a fetched image before use
            try await img.getCreateSnapshot(
                platform: requestedPlatform
            )

            let kernel = try await ClientKernel.getDefaultKernel(for: .current)

            let initImage = try await ClientImage.fetch(
                reference: systemConfig.vminit.image, platform: .current,
                scheme: RegistryScheme.scheme(forReference: systemConfig.vminit.image, internalDnsDomain: systemConfig.dns.domain),
                containerSystemConfig: systemConfig
            )

            _ = try await initImage.getCreateSnapshot(
                platform: .current)

            let imageConfig = config.config
            let rawImageConfig = try await ImageVolumeConfiguration.read(image: img, platform: requestedPlatform)
            let imageVolumes = rawImageConfig?.Volumes

            let workingDirectory = imageConfig?.workingDir ?? "/"

            let imageConfigEnvironment = imageConfig?.env ?? []
            let requestedEnvironment = body.Env ?? []
            // merge environment variables, with request taking precedence
            let mergedEnv = try Parser.allEnv(imageEnvs: imageConfigEnvironment, envFiles: [], envs: requestedEnvironment)

            // Inside a VM 127.0.0.1 is the container's own loopback, not the host. Rewrite
            // URL-form connection strings to the vmnet gateway. Opt-in via the
            // `socktainer.rewrite-loopback=true` label: Docker never rewrites env, and
            // client-facing URLs must stay intact (#416). host-mode containers are
            // excluded — they stay on "default" with loopback DNS so NPM imports fail fast.
            var finalEnv = mergedEnv
            let envNetworkKeys = body.NetworkingConfig?.EndpointsConfig.map { Array($0.keys) } ?? []
            let isHostMode = body.HostConfig?.NetworkMode == "host"
            // Compute once; both rewrite blocks share the same named-network context.
            let namedNet = ContainerCreateRoute.firstNamedNetwork(
                endpointsConfigKeys: envNetworkKeys,
                networkMode: body.HostConfig?.NetworkMode
            )
            if ContainerCreateRoute.shouldRewriteLoopback(labels: body.Labels),
                let firstNet = namedNet,
                let networkResource = try? await NetworkClient().get(id: firstNet)
            {
                let gatewayIP = networkResource.status.ipv4Gateway.description
                if !gatewayIP.isEmpty && gatewayIP != "0.0.0.0" {
                    let rewritten = ContainerCreateRoute.rewriteLoopbackToGateway(mergedEnv, gatewayIP: gatewayIP)
                    if rewritten != mergedEnv {
                        req.logger.info("[network] rewrote 127.0.0.1→\(gatewayIP) in env vars for \(firstNet)")
                        finalEnv = rewritten
                    }
                }
            }

            // Also rewrite peer container hostnames → IPs in connection strings for named-network
            // containers. This bypasses the Rust DNS sidecar for inter-container DB connections:
            // under concurrent startup load the sidecar can drop responses causing auth/realtime/
            // storage to time out on DNS. Only @hostname:port and host=hostname DSN positions are
            // rewritten; IPs are a point-in-time snapshot so DNS remains the runtime path.
            // Opt-in via the `socktainer.rewrite-peer-hostnames=true` label, like the loopback
            // rewrite: the DNS table spans every network, and URL-form values are often meant
            // for clients, not peers (#479). host-mode containers are excluded (they already
            // get loopback DNS for fast-fail).
            if !isHostMode, namedNet != nil,
                let dnsServer = req.application.storage[SocktainerDNSServerKey.self]
            {
                let hostRewrote = ContainerCreateRoute.peerRewrittenEnv(
                    finalEnv, labels: body.Labels, peers: dnsServer.listEntries())
                if hostRewrote != finalEnv {
                    req.logger.info("[network] rewrote peer hostnames→IPs in env vars")
                    finalEnv = hostRewrote
                }
            }

            let publishedPorts: [PublishPort]
            do {
                var portBindings = body.HostConfig?.PortBindings ?? [:]
                if body.HostConfig?.PublishAllPorts == true {
                    portBindings = publishAllPortBindings(
                        bindings: portBindings,
                        exposed: Array((rawImageConfig?.ExposedPorts ?? [:]).keys) + Array((body.ExposedPorts ?? [:]).keys)
                    )
                }
                publishedPorts = try convertPortBindings(from: portBindings)
            } catch {
                req.logger.error("Failed to allocate ports: \(error)")
                throw Abort(.internalServerError, reason: "Failed to allocate ports: \(error)")
            }

            // Handle Entrypoint and Cmd from request, following Docker semantics
            let (entrypoint, command) = ContainerCreateRoute.resolveEntrypointAndCmd(
                requestEntrypoint: body.Entrypoint,
                requestCmd: body.Cmd,
                imageEntrypoint: imageConfig?.entrypoint,
                imageCmd: imageConfig?.cmd
            )
            let commandLine = entrypoint + command

            // Use working directory from request if provided and not empty, otherwise from image config
            let finalWorkingDirectory = (body.WorkingDir?.isEmpty == false) ? body.WorkingDir! : workingDirectory

            let finalUser = ContainerCreateRoute.resolveUser(requestUser: body.User, imageUser: imageConfig?.user)

            // Ensure we have a valid executable
            guard let executable = commandLine.first, !executable.isEmpty else {
                req.logger.error("No executable specified for container")
                throw Abort(.badRequest, reason: "No executable specified for container. Image must specify ENTRYPOINT or CMD, or request must provide Entrypoint or Cmd.")
            }

            // For Apple Container compatibility, we ignore attach flags during creation
            // Containers are always created in detached mode and can be attached to later
            // TODO: Store attach flags (AttachStdin, AttachStdout, AttachStderr) in container metadata
            // for use when container is started via /start endpoint
            let groupAdd = ContainerCreateRoute.resolveGroupAdd(body.HostConfig?.GroupAdd)
            if !groupAdd.unresolved.isEmpty {
                req.logger.warning(
                    "HostConfig.GroupAdd: group names are not supported, ignoring \(groupAdd.unresolved.joined(separator: ", ")) — use numeric GIDs")
            }
            let processConfig = ProcessConfiguration(
                executable: executable,
                arguments: commandLine.dropFirst().map { String($0) },
                environment: finalEnv,
                workingDirectory: finalWorkingDirectory,
                terminal: body.Tty ?? false,
                user: finalUser,
                supplementalGroups: groupAdd.gids,
                rlimits: requestedRlimits,
            )

            var containerConfiguration = ContainerConfiguration(id: id, image: img.description, process: processConfig)
            containerConfiguration.platform = requestedPlatform
            containerConfiguration.stopSignal = requestedStopSignal
            containerConfiguration.shmSize = ContainerCreateRoute.shmSizeBytes(body.HostConfig?.ShmSize)
            containerConfiguration.capAdd = normalizedCapabilities.capAdd
            containerConfiguration.capDrop = normalizedCapabilities.capDrop
            containerConfiguration.readOnly = body.HostConfig?.ReadonlyRootfs ?? false
            (containerConfiguration.maskedPaths, containerConfiguration.readonlyPaths) =
                ContainerCreateRoute.requestedPathOverrides(hostConfig: body.HostConfig)
            containerConfiguration.useInit = body.HostConfig?.Init ?? false
            containerConfiguration.sysctls = body.HostConfig?.Sysctls ?? [:]

            containerConfiguration.rosetta = RosettaSupport.enabled(
                hostArchitecture: Platform.current.architecture,
                containerArchitecture: requestedPlatform.architecture,
                availability: RosettaSupport.hostAvailability
            )
            containerConfiguration.maskedPaths = RosettaSupport.maskedPaths(
                containerConfiguration.maskedPaths,
                rosetta: containerConfiguration.rosetta,
                containerArchitecture: requestedPlatform.architecture
            )
            req.logger.debug(
                "Rosetta \(containerConfiguration.rosetta ? "enabled" : "disabled") for \(id) (\(requestedPlatform.architecture)); masked paths: \(containerConfiguration.maskedPaths.map { $0.joined(separator: ",") } ?? "runtime default")"
            )

            // Apple Container requires attachment hostnames to be unique across all containers, and
            // sets the guest hostname to the part before the first dot. A requested hostname gets a
            // unique suffix, so Compose can create a replacement while the old container still exists.
            let hostname: String
            if let requested = body.Hostname, !requested.isEmpty {
                hostname = ContainerNameUtility.uniqueAttachmentHostname(requested: requested)
            } else {
                hostname = ContainerNameUtility.sanitize("\(id)-\(UUID().uuidString.lowercased())")
            }

            let dnsMode = req.application.dnsMode
            let dnsDomain = systemConfig.dns.domain
            let dropsSharedNames =
                dnsMode == .appleDNS
                && ContainerCreateRoute.dropsSharedComposeNames(labels: body.Labels ?? [:])
            // Alias warnings, returned with the create response.
            var createWarnings: [String] = []

            let attachmentOptions: (String, [String]) -> AttachmentOptions = { networkName, aliases in
                ContainerCreateRoute.attachmentOptions(
                    dnsMode: dnsMode, dnsDomain: dnsDomain, id: id, hostname: hostname,
                    requestedHostname: body.Hostname.flatMap { $0.isEmpty ? nil : $0 },
                    network: networkName, aliases: aliases,
                    labels: body.Labels ?? [:],
                    warn: { message in
                        createWarnings.append(message)
                        req.logger.warning("\(message)")
                    }
                )
            }

            // Handle networking configuration from request
            if let networkingConfig = body.NetworkingConfig,
                let endpointsConfig = networkingConfig.EndpointsConfig,
                !endpointsConfig.isEmpty
            {
                // Use networking config from request if provided
                containerConfiguration.networks = endpointsConfig.map { (networkName, settings) in
                    let options = attachmentOptions(networkName, settings.Aliases ?? [])
                    return AttachmentConfiguration(network: networkName, options: options)
                }
            } else if let networkingConfig = body.NetworkingConfig,
                let networks = networkingConfig.Networks,
                !networks.isEmpty
            {
                // Fallback to Networks field for backward compatibility
                containerConfiguration.networks = networks.map { (networkName, settings) in
                    let options = attachmentOptions(networkName, settings.Aliases ?? [])
                    return AttachmentConfiguration(network: networkName, options: options)
                }
            } else if let hostConfig = body.HostConfig,
                let networkMode = hostConfig.NetworkMode,
                !networkMode.isEmpty
            {
                // Apple Container is VM-based and does not support Linux-only network modes.
                // "host" and "none" have no equivalent; "bridge" is Docker's default bridge
                // which maps to Apple Container's "default". All three are silently remapped
                // to "default" so containers start instead of failing with "no network for id".
                let resolvedMode: String
                switch networkMode {
                case "host", "none", "bridge":
                    // Apple Container is VM-based: host/none/bridge have no equivalent.
                    // All remap to "default". host-mode containers rely on fast DNS failure
                    // (127.0.0.1 nameserver, see below) to avoid hanging on package downloads.
                    if networkMode != "bridge" {
                        req.logger.warning(
                            "network_mode '\(networkMode)' is not supported by Apple Container — remapping to 'default'"
                        )
                    }
                    resolvedMode = "default"
                default:
                    resolvedMode = networkMode
                }
                containerConfiguration.networks = [
                    AttachmentConfiguration(network: resolvedMode, options: attachmentOptions(resolvedMode, []))
                ]
            } else {
                // Fall back to default network if no networking config provided
                containerConfiguration.networks = [AttachmentConfiguration(network: "default", options: attachmentOptions("default", []))]
            }
            if dropsSharedNames,
                containerConfiguration.networks.contains(where: { !NetworkAliasDNS.isReservedNetwork($0.network) })
            {
                req.logger.warning(
                    "apple-dns mode: compose replica \(id) keeps no shared aliases — they stay with the primary replica"
                )
            }

            containerConfiguration.publishedPorts = publishedPorts

            // Handle DNS configuration from request
            let nameservers = body.HostConfig?.Dns ?? []
            let searchDomains = body.HostConfig?.DnsSearch ?? []
            let dnsOptions = body.HostConfig?.DnsOptions ?? []
            let domain = (body.Domainname?.isEmpty == false) ? body.Domainname : nil

            // Always set DNS configuration to ensure /etc/resolv.conf is created
            // Even if empty, this ensures the file exists in the container
            containerConfiguration.dns = ContainerConfiguration.DNSConfiguration(
                nameservers: nameservers,
                domain: domain,
                searchDomains: searchDomains,
                options: dnsOptions
            )
            // Collect Compose service aliases from EndpointsConfig.
            // These are stored in a label so the start route can register them
            // in the DNS server once the container has an IP.
            let dnsNames =
                (body.NetworkingConfig?.EndpointsConfig?.values)
                .map { settings in settings.compactMap(\.Aliases).flatMap { $0 }.filter { !$0.isEmpty } }
                ?? []

            let originalLabels = body.Labels ?? [:]
            guard !LabelNormalization.containsReservedKey(originalLabels) else {
                throw Abort(.badRequest, reason: "Label key '\(LabelNormalization.mappingKey)' is reserved for internal use")
            }
            if let key = CommitImageConfig.CreateRecord.reservedKey(in: originalLabels) {
                throw Abort(.badRequest, reason: "Label key '\(key)' is reserved for internal use")
            }
            var containerLabels = LabelNormalization.sanitize(originalLabels)
            if let mapping = LabelNormalization.buildMapping(originalLabels) {
                containerLabels[LabelNormalization.mappingKey] = mapping
            }

            // Persist the effective healthcheck (request merged over the image's
            // HEALTHCHECK) across create → start so the
            // start route can launch the probe loop and inspect can return it
            // in Config.Healthcheck. Apple Container has no native field for
            // this, so a JSON-encoded label is the carrier.
            if let healthcheck = HealthcheckConfig.merged(request: body.Healthcheck, image: rawImageConfig?.Healthcheck) {
                do {
                    let json = try JSONEncoder().encode(healthcheck)
                    if let jsonString = String(data: json, encoding: .utf8) {
                        containerLabels[HealthCheckManager.healthcheckLabel] = jsonString
                    }
                } catch {
                    req.logger.warning("Failed to encode healthcheck config: \(error) — healthcheck will not be persisted")
                }
            }

            // Apple Container keeps one command line and no image metadata; record what
            // `docker commit` needs to rebuild the image config.
            let createRecord = CommitImageConfig.CreateRecord(
                Entrypoint: entrypoint,
                Cmd: command,
                ExposedPorts: Set((rawImageConfig?.ExposedPorts ?? [:]).keys).union((body.ExposedPorts ?? [:]).keys).sorted(),
                Volumes: Set((imageVolumes ?? [:]).keys).union((body.Volumes ?? [:]).keys).sorted(),
                ImageLabels: imageConfig?.labels ?? [:],
                ImageStopSignal: imageConfig?.stopSignal,
                // moby commits the env as requested, not as rewritten.
                Env: finalEnv == mergedEnv ? nil : mergedEnv
            )
            containerLabels.merge(createRecord.labels()) { _, record in record }

            // Apple Container has no native restart-policy concept; persist the requested
            // policy the same way as Healthcheck so the start route's die observer can honor it.
            if let restartPolicyLabel = ContainerCreateRoute.restartPolicyLabel(for: body.HostConfig?.RestartPolicy, logger: req.logger) {
                containerLabels[RestartPolicyManager.label] = restartPolicyLabel
            }

            // Apple Container keeps only the resolved published ports; persist the request so
            // inspect can report HostConfig.PortBindings as sent, unset HostIp/HostPort included.
            if let portBindingsLabel = ContainerCreateRoute.portBindingsLabelValue(for: body.HostConfig?.PortBindings, logger: req.logger) {
                containerLabels[ContainerCreateRoute.portBindingsLabel] = portBindingsLabel
            }

            if !dnsNames.isEmpty {
                containerLabels["socktainer.dns.names"] = dnsNames.joined(separator: ",")
            }
            // The same aliases keyed by network, so start registers each only where it was given (#579).
            if let networkNames = NetworkScopedDNSNames.labelValue(endpointsConfig: body.NetworkingConfig?.EndpointsConfig) {
                containerLabels[NetworkScopedDNSNames.label] = networkNames
            }

            // Ensure a DNS forwarder container for any named (non-default) network.
            // This covers both Docker Compose (EndpointsConfig.Aliases) and plain
            // `docker run --network <name>` (HostConfig.NetworkMode) — both need
            // DNS forwarder configured as the container's nameserver so container names
            // resolve inside the VM via SocktainerDNSServer.
            // Prefer the network that carries the Compose service name, so the sidecar sits on
            // the project's own network rather than one shared with other projects (#579).
            let endpointsKeys = NetworkScopedDNSNames.sidecarCandidates(
                endpointsConfig: body.NetworkingConfig?.EndpointsConfig,
                serviceName: body.Labels?["com.docker.compose.service"]
            )
            let firstNamedNetwork = ContainerCreateRoute.firstNamedNetwork(
                endpointsConfigKeys: endpointsKeys,
                networkMode: body.HostConfig?.NetworkMode
            )
            if isHostMode {
                // host-mode containers get loopback (127.0.0.1) as their only nameserver.
                // Any external DNS lookup (e.g. Deno resolving registry.npmjs.org for an
                // `npm:` import) hits nothing on loopback and gets ECONNREFUSED in < 1 ms,
                // causing the process to fail immediately rather than hanging for minutes
                // on a SYN to an internet host that is unreachable from vmnet containers.
                let existing = containerConfiguration.dns
                containerConfiguration.dns = ContainerConfiguration.DNSConfiguration(
                    nameservers: ["127.0.0.1"],
                    domain: existing?.domain,
                    searchDomains: existing?.searchDomains ?? [],
                    options: existing?.options ?? []
                )
            } else if dnsMode == .appleDNS {
                let aliasSearchNetworks = ContainerCreateRoute.aliasSearchNetworks(containerConfiguration.networks)
                let existing = containerConfiguration.dns
                if let dnsConfiguration = ContainerCreateRoute.networkAliasDNS(
                    existing: existing, networks: aliasSearchNetworks, dnsDomain: dnsDomain
                ) {
                    containerConfiguration.dns = dnsConfiguration
                }
            } else if let sidecarNetwork = ContainerCreateRoute.dnsSidecarNetwork(
                explicitNameservers: nameservers,
                firstNamedNetwork: firstNamedNetwork,
                primaryNetwork: containerConfiguration.networks.first?.network,
                hasConfiguredUpstream: req.application.storage[SocktainerDNSServerKey.self]?.hasConfiguredUpstream ?? false
            ),
                let dnsManager = req.application.storage[NetworkDNSManagerKey.self]
            {
                // Recorded so a later start ensures this same network's sidecar.
                containerLabels[NetworkScopedDNSNames.sidecarNetworkLabel] = sidecarNetwork
                do {
                    let dnsIP = try await dnsManager.ensureDNSContainer(networkId: sidecarNetwork)
                    let existing = containerConfiguration.dns
                    containerConfiguration.dns = ContainerConfiguration.DNSConfiguration(
                        nameservers: [dnsIP],
                        domain: existing?.domain,
                        searchDomains: existing?.searchDomains ?? [],
                        options: existing?.options ?? []
                    )
                } catch {
                    req.logger.warning("Could not start DNS container for \(sidecarNetwork): \(error)")
                }
            }
            var labelsWithTimestamp = containerLabels
            // Stamp the creation time so the Docker-facing id stays the same if
            // the container is later rebuilt to carry pre-start files.
            labelsWithTimestamp[AppleContainerTimestampResolver.legacyCreationTimestampLabel] =
                String(Date().timeIntervalSince1970)
            containerConfiguration.labels = labelsWithTimestamp

            var resolvedMounts: [Filesystem] = []
            // Named volumes worth a copy-up, collected here and populated once the
            // container exists: the image's contents are only reachable from it.
            var copyUpCandidates: [CopyUpCandidate] = []

            // Docker creates missing bind-mount source directories on the host automatically.
            // Parser.mounts() validates that the source path exists and throws if not, so we
            // must create missing directories BEFORE parsing, not after. Sources are
            // classified by bindSource(for:): an existing socket is relayed by Apple Container
            // and passes through, a missing socket path is skipped rather than created.
            let bindSourceSkipped: (String) -> Void = { source in
                req.logger.warning("bind mount '\(source)' looks like a Unix socket but no socket exists there — skipped")
            }

            // Process bind mounts from HostConfig.Binds
            var filteredBinds: [String] = []
            var socketBinds: [VolumeOrFilesystem] = []
            for bind in hostBinds ?? [] {
                let source = bind.split(separator: ":", omittingEmptySubsequences: false).first.map(String.init) ?? ""
                switch ContainerCreateRoute.bindSource(for: source) {
                case .socket(let resolvedPath):
                    socketBinds.append(try ContainerCreateRoute.socketBind(bind, resolvedSource: resolvedPath))
                case .missingSocket:
                    bindSourceSkipped(source)
                case .other:
                    if source.hasPrefix("/") {
                        try? FileManager.default.createDirectory(
                            atPath: source, withIntermediateDirectories: true)
                    }
                    filteredBinds.append(bind)
                }
            }
            var volumesOrFs: [VolumeOrFilesystem] = []
            if !filteredBinds.isEmpty {
                volumesOrFs = try Parser.volumes(filteredBinds)
            }
            volumesOrFs.append(contentsOf: socketBinds)

            // Process mounts from HostConfig.Mounts
            var mountsOrFs: [VolumeOrFilesystem] = []
            if let mounts = hostMounts, !mounts.isEmpty {
                // Separate volume mounts from other mount types
                let volumeMounts = mounts.filter { $0.MountType.lowercased() == "volume" }
                let (otherMounts, socketMounts) = try ContainerCreateRoute.splitMounts(
                    mounts.filter { $0.MountType.lowercased() != "volume" }, skipped: bindSourceSkipped)
                mountsOrFs.append(contentsOf: socketMounts)

                // Handle volume mounts using the volume format (source:destination)
                // A volume mount without a source is anonymous (compose `- /data`).
                for mount in volumeMounts where mount.Source.isEmpty {
                    do {
                        mountsOrFs.append(.volume(try ContainerCreateRoute.anonymousVolume(for: mount)))
                    } catch {
                        throw Abort(.badRequest, reason: "Invalid volume declaration: \(error)")
                    }
                }
                let namedVolumeMounts = volumeMounts.filter { !$0.Source.isEmpty }
                if !namedVolumeMounts.isEmpty {
                    let volumeStrings = namedVolumeMounts.map { mount in
                        let options = ContainerCreateRoute.volumeOptions(for: mount)
                        let volumeString = "\(mount.Source):\(mount.Target)"
                        return options.isEmpty ? volumeString : volumeString + ":" + options.joined(separator: ",")
                    }
                    let volumeMountsOrFs = try Parser.volumes(volumeStrings)
                    mountsOrFs.append(contentsOf: volumeMountsOrFs)
                }

                // Handle other mount types (bind, tmpfs, etc.)
                if !otherMounts.isEmpty {
                    let mountStrings = otherMounts.map { mount in
                        var components: [String] = []

                        // Convert Docker mount type to Parser-supported type
                        let mountType = mount.MountType.lowercased() == "bind" ? "bind" : mount.MountType
                        components.append("type=\(mountType)")

                        // Add source if specified
                        if !mount.Source.isEmpty {
                            components.append("source=\(mount.Source)")
                        }

                        // Add destination/target
                        components.append("destination=\(mount.Target)")

                        // Add readonly flag if specified
                        if mount.ReadOnly == true {
                            components.append("ro")
                        }

                        return components.joined(separator: ",")
                    }
                    let otherMountsOrFs = try Parser.mounts(mountStrings)
                    mountsOrFs.append(contentsOf: otherMountsOrFs)
                }
            }
            mountsOrFs.append(contentsOf: try ContainerCreateRoute.tmpfsMounts(body.HostConfig?.Tmpfs ?? [:]))

            let declaredMounts: [VolumeOrFilesystem]
            do {
                declaredMounts = try ImageVolumeConfiguration.mounts(
                    imagePaths: imageVolumes.map { Array($0.keys) } ?? [],
                    requestPaths: body.Volumes.map { Array($0.keys) } ?? [],
                    explicit: volumesOrFs + mountsOrFs)
            } catch {
                throw Abort(.badRequest, reason: "Invalid volume declaration: \(error)")
            }
            // Before any volume is created: a refused request must leave nothing behind.
            let extraHosts = body.HostConfig?.ExtraHosts ?? []
            let invalidExtraHosts = ExtraHostsFile.invalidEntries(extraHosts)
            guard invalidExtraHosts.isEmpty else {
                throw Abort(.badRequest, reason: "invalid ExtraHosts entries: \(invalidExtraHosts.joined(separator: ", "))")
            }
            let options = ContainerCreateOptions(autoRemove: body.HostConfig?.AutoRemove ?? false)
            let container: ContainerSnapshot
            var createdAnonymousVolumes: [String] = []
            do {
                // Resolve explicit and declared volumes through the same copy-up path.
                for item in (volumesOrFs + mountsOrFs + declaredMounts) {
                    switch item {
                    case .filesystem(let fs):
                        resolvedMounts.append(fs)
                    case .volume(let parsed):
                        // Check if volume exists by listing all volumes and finding a match
                        let existingVolumes = try await ClientVolume.list()
                        let existingVolume = existingVolumes.first { $0.name == parsed.name }

                        let volume: ContainerResource.VolumeConfiguration
                        if let existing = existingVolume {
                            volume = existing
                        } else {
                            // Volume doesn't exist, create it automatically (Docker behavior)
                            // might be revisited if https://github.com/apple/container/issues/690 is closed
                            req.logger.debug("Volume '\(parsed.name)' not found, creating it automatically")
                            volume = try await ClientVolume.create(
                                name: parsed.name,
                                driver: "local",
                                driverOpts: [:],
                                // moby marks anonymous volumes with this label so that
                                // volume prune (without all=true) targets only them.
                                // Apple's own anonymous label keeps `container volume ls`
                                // displaying it as anonymous too.
                                labels: parsed.isAnonymous
                                    ? [ClientVolumeService.anonymousVolumeLabel: "", ContainerResource.VolumeConfiguration.anonymousLabel: ""] : [:]
                            )
                        }

                        if parsed.isAnonymous, existingVolume == nil {
                            createdAnonymousVolumes.append(volume.name)
                        }

                        // Strip /lost+found when PGDATA is set (any value) — that
                        // reliably signals a Postgres container, and named volumes are
                        // always mounted at their root so /lost+found is always reachable.
                        // An empty volume is rebuilt by the copy-up below, which drops
                        // /lost+found as part of it; reformatting here would be undone.
                        if VolumeImageCleaner.isPostgresDataVolume(mergedEnv: mergedEnv),
                            volume.format == "ext4",
                            VolumeImageCleaner.isEnabled(labels: volume.labels),
                            !VolumeCopyUp.isEmpty(volumeImagePath: volume.source)
                        {
                            VolumeImageCleaner.removeLostFound(imagePath: volume.source, logger: req.logger)
                        }

                        // Per-volume sync label wins; fall back to global --volume-sync (default: nosync).
                        let syncMode =
                            volume.labels[Filesystem.SyncMode.socktainerLabel]
                            .flatMap { Filesystem.SyncMode(rawString: $0) }
                            ?? req.application.storage[VolumeSyncModeKey.self]
                            ?? .nosync
                        let copyData = !parsed.options.contains(noCopyOption)
                        let volumeMount = Filesystem.volume(
                            name: parsed.name,
                            format: volume.format,
                            source: volume.source,
                            destination: parsed.destination,
                            // Not a mount option: the guest would refuse to mount the volume.
                            options: parsed.options.filter { $0 != noCopyOption },
                            sync: syncMode
                        )
                        if volume.format == "ext4" {
                            copyUpCandidates.append((source: volume.source, destination: parsed.destination, copyData: copyData))
                        }
                        resolvedMounts.append(volumeMount)
                    }
                }

                if let dockerSockRelay {
                    if let controlSocketPath = DockerSocketRelay.controlSocketPath(homeDirectory: ProcessInfo.processInfo.environment["HOME"]) {
                        resolvedMounts.append(.virtiofs(source: controlSocketPath, destination: dockerSockRelay.guestPath, options: []))
                    } else {
                        req.logger.warning("[docker-sock] relay requested for \(dockerSockRelay.guestPath) but $HOME is unavailable — mount skipped")
                    }
                }

                // Never trust a client-supplied value: it names a directory socktainer deletes.
                containerConfiguration.labels[ExtraHostsFile.label] = nil

                containerConfiguration.mounts = resolvedMounts
                // A container without the marker still works, so a failure here only warns.
                do {
                    if let marker = try DockerEnvFile.mount(existing: resolvedMounts, readOnlyRootfs: containerConfiguration.readOnly) {
                        containerConfiguration.mounts.append(marker)
                    }
                } catch {
                    req.logger.warning("could not create \(DockerEnvFile.guestPath) marker: \(error)")
                }
                // Always overwrite client-supplied metadata, including an empty list.
                containerConfiguration.labels[ContainerAnonymousVolumes.label] =
                    try ContainerAnonymousVolumes.encode(createdAnonymousVolumes)

                // Fall back to Apple Container's own `[container]` configuration when the
                // request carries no explicit limits, so `[container] cpus` / `memory` from
                // ~/.config/container/config.toml applies to containers created through the
                // Docker API too (see ContainerResourceDefaults). Without this they were
                // always sized 4 CPUs / 1 GiB.
                //
                // Only loaded when at least one limit is missing: the first load pings the
                // daemon with a 10s timeout, and a create that specifies both limits would
                // otherwise wait on a configuration read whose result it never uses.
                let requestedMemory = body.HostConfig?.Memory
                let requestedNanoCpus = body.HostConfig?.NanoCpus
                let needsConfiguredDefaults = !((requestedMemory ?? 0) > 0 && (requestedNanoCpus ?? 0) > 0)
                let configuredDefaults =
                    needsConfiguredDefaults
                    ? await ContainerResourceDefaults.shared.current(logger: req.logger)
                    : nil

                if let memoryBytes = ContainerResourceResolution.memoryInBytes(
                    requested: requestedMemory,
                    configured: configuredDefaults
                ) {
                    containerConfiguration.resources.memoryInBytes = memoryBytes
                }

                if let cpus = ContainerResourceResolution.cpus(
                    requestedNanoCpus: requestedNanoCpus,
                    configured: configuredDefaults
                ) {
                    containerConfiguration.resources.cpus = cpus
                }

                do {
                    let containerClient = ContainerClient()
                    let needsCopyUp = !copyUpCandidates.isEmpty
                    let containerId = containerConfiguration.id
                    // Registered before the container exists, so a start by name cannot slip in first.
                    if needsCopyUp { PendingCopyUps.shared.begin(containerId: containerId) }
                    defer { if needsCopyUp { PendingCopyUps.shared.finish(containerId: containerId) } }
                    // Recorded before the container exists: recording afterwards turns a
                    // creation that happened into a reported failure, and the retry then
                    // collides with the name.
                    let claim = try await PreStartInjectionStore.shared.claimCreateOptions(
                        containerId: containerConfiguration.id, autoRemove: options.autoRemove)
                    do {
                        // Generated last, inside this cleanup scope, so no earlier failure can strand it.
                        if !extraHosts.isEmpty,
                            !containerConfiguration.mounts.contains(where: { $0.destination == ExtraHostsFile.guestPath })
                        {
                            let generated = try ExtraHostsFile.create(extraHosts: extraHosts, hostname: hostname)
                            containerConfiguration.mounts.append(generated.mount)
                            containerConfiguration.labels[ExtraHostsFile.label] = generated.label
                        }
                        try await containerClient.create(configuration: containerConfiguration, options: options, kernel: kernel)
                    } catch {
                        // Withdrawn, not cleared: on a name already in use, the options and
                        // staged files under that name are the existing container's.
                        await PreStartInjectionStore.shared.withdraw(claim)
                        ExtraHostsFile.remove(labels: containerConfiguration.labels)
                        throw error
                    }
                    await PreStartInjectionStore.shared.confirm(claim)
                    // A container reusing a deleted one's name gets its native id, so drop
                    // that run's exit code before /wait or inspect can report it.
                    await ContainerExitCodeStore.shared.forget(id: containerConfiguration.id)
                    container = try await containerClient.get(id: containerConfiguration.id)
                    req.logger.debug("Container created successfully with ID: \(container.id)")
                    await ContainerCreateRoute.populateEmptyVolumes(copyUpCandidates, for: container, logger: req.logger)
                } catch {
                    req.logger.error("Failed to create container: \(error)")
                    // Docker Engine answers a duplicate name with 409 Conflict. Clients such as Testcontainers
                    // (WithReuseByName) treat 409 as "reuse the existing container"; a 500 aborts them instead.
                    if ContainerCreateRoute.isNameConflict(error) {
                        // Docker's wording, including `by container "<id>"`: Testcontainers matches
                        // `the container name .* is already in use by .*` before it switches to reuse.
                        let existingId =
                            (try? await ContainerClient().get(id: containerConfiguration.id))
                            .map { DockerContainerID.hexId(for: $0) } ?? containerConfiguration.id
                        throw Abort(
                            .conflict,
                            reason: ContainerCreateRoute.nameConflictReason(name: containerConfiguration.id, existingId: existingId))
                    }
                    throw Abort(.internalServerError, reason: "Failed to create container: \(error)")
                }

            } catch {
                // Reclaim only volumes allocated by this request. The runtime
                // refuses removal if creation succeeded and they remain in use.
                await ContainerAnonymousVolumes.remove(names: createdAnonymousVolumes, logger: req.logger)
                throw error
            }

            let hexId = DockerContainerID.hexId(for: container)
            // Record --rm intent so the post-exit `destroy` event fires (and fires exactly once):
            // Apple Container reaps the container itself, so no DELETE arrives. The flag is consumed
            // by whichever path observes the exit — foreground attach or the detached die observer.
            if options.autoRemove {
                await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: container.id)
            }
            if let broadcaster = req.application.storage[EventBroadcasterKey.self] {
                await broadcaster.broadcast(ContainerCreateRoute.makeCreateEvent(for: container))
            }
            // Docker Engine API: POST /containers/create returns 201 Created.
            var seenWarnings = Set<String>()
            let createResponse = RESTContainerCreate(
                Id: hexId,
                Warnings: createWarnings.filter { seenWarnings.insert($0).inserted }
            )
            let httpResponse = try await createResponse.encodeResponse(for: req)
            httpResponse.status = .created
            return httpResponse
        }
    }

    /// Network whose DNS forwarder sidecar becomes the container's nameserver, or `nil` to keep
    /// the nameservers from the request.
    ///
    /// Without a configured upstream (`--dns-upstream` / `SOCKTAINER_DNS_UPSTREAM`) only named
    /// networks get a sidecar, as before. With one, a container on the `default` network also gets
    /// one so it resolves outside names through the embedded server, and an explicit
    /// `HostConfig.Dns` (e.g. Compose `dns:`) is left alone.
    static func dnsSidecarNetwork(
        explicitNameservers: [String],
        firstNamedNetwork: String?,
        primaryNetwork: String?,
        hasConfiguredUpstream: Bool
    ) -> String? {
        guard hasConfiguredUpstream else { return firstNamedNetwork }
        guard explicitNameservers.isEmpty else { return nil }
        if let named = firstNamedNetwork { return named }
        return primaryNetwork == "default" ? "default" : nil
    }

    /// True for a Compose replica that must not claim the service's shared names in
    /// `apple-dns` mode: apple/container requires names to be globally unique. Marks
    /// `container-number` present but not `1`, or absent (one-offs, hook runners);
    /// both identity labels are required — `docker run` is unaffected.
    static func dropsSharedComposeNames(labels: [String: String]) -> Bool {
        guard let project = labels["com.docker.compose.project"], !project.isEmpty,
            let service = labels["com.docker.compose.service"], !service.isEmpty
        else { return false }
        return labels["com.docker.compose.container-number"] != "1"
    }

    /// Per-attachment options for one network: in `apple-dns` mode a non-reserved network
    /// gets the FQDN of the requested hostname — the container name when none was
    /// requested — plus the qualified aliases (none for a non-primary Compose replica,
    /// see `dropsSharedComposeNames`); else the plain hostname and no aliases.
    static func attachmentOptions(
        dnsMode: DNSMode,
        dnsDomain: String?,
        id: String,
        hostname: String,
        requestedHostname: String?,
        network: String,
        aliases: [String],
        labels: [String: String] = [:],
        warn: (String) -> Void = { _ in }
    ) -> AttachmentOptions {
        guard dnsMode == .appleDNS, let dnsDomain,
            !NetworkAliasDNS.isReservedNetwork(network)
        else {
            return AttachmentOptions(hostname: hostname)
        }
        guard !dropsSharedComposeNames(labels: labels) else {
            return AttachmentOptions(
                hostname: NetworkAliasDNS.qualify(id, network: network, dnsDomain: dnsDomain))
        }
        let base = ContainerNameUtility.sanitize(requestedHostname ?? id)
        let attachmentHostname = NetworkAliasDNS.qualify(base, network: network, dnsDomain: dnsDomain)
        // Container id/name stays reachable as an alias.
        let qualified = NetworkAliasDNS.qualifiedAliases(
            [id] + aliases, network: network, dnsDomain: dnsDomain, hostname: attachmentHostname,
            warn: warn
        )
        return AttachmentOptions(hostname: attachmentHostname, aliases: qualified)
    }

    /// Named (non-reserved) networks for the injected search list, sorted so the
    /// order is deterministic regardless of attachment order.
    static func aliasSearchNetworks(_ attachments: [AttachmentConfiguration]) -> [String] {
        attachments.map(\.network).filter { !NetworkAliasDNS.isReservedNetwork($0) }.sorted()
    }

    /// The resolv.conf for an `apple-dns` container on a named network: the zone search
    /// domains are added, and the nameserver is left to apple, which substitutes the vmnet
    /// gateway — the one that reaches apple's DNS through the host resolver.
    static func networkAliasDNS(
        existing: ContainerConfiguration.DNSConfiguration?,
        networks: [String],
        dnsDomain: String?
    ) -> ContainerConfiguration.DNSConfiguration? {
        guard let existing, let dnsDomain, !networks.isEmpty else { return nil }
        let userOptions = existing.options.filter { !$0.lowercased().hasPrefix("ndots:") }
        return ContainerConfiguration.DNSConfiguration(
            nameservers: [],
            domain: existing.domain,
            searchDomains: NetworkAliasDNS.searchDomains(existing.searchDomains, networks: networks, dnsDomain: dnsDomain),
            options: userOptions + [NetworkAliasDNS.ndots(from: existing.options)]
        )
    }

    /// Returns the network name that should receive a DNS forwarder sidecar, or `nil` if the
    /// container uses the default (non-named) network and no DNS setup is needed.
    ///
    /// Covers both Compose (`EndpointsConfig`) and plain `docker run --network <name>`
    /// (`HostConfig.NetworkMode`). Reserved non-routable modes — "default", "bridge",
    /// "host", "none" — are excluded because they either don't support user-defined name
    /// resolution or are handled by the host's own DNS.
    ///
    /// Extracted so the selection logic can be asserted in unit tests independently of
    /// the full handler, which drives Apple Container APIs.
    ///
    /// Pass `endpointsConfigKeys` as `Array(body.NetworkingConfig?.EndpointsConfig?.keys ?? [])`.
    static func firstNamedNetwork(endpointsConfigKeys: [String], networkMode: String?) -> String? {
        let reservedModes: Set<String> = ["default", "bridge", "host", "none"]
        if let net = endpointsConfigKeys.first(where: { !$0.isEmpty && !reservedModes.contains($0) }) { return net }
        if let mode = networkMode, !mode.isEmpty, !reservedModes.contains(mode) { return mode }
        return nil
    }

    /// Maps an error from the pre-flight image existence check to a client-facing error.
    ///
    /// A genuine not-found is reported with Docker's `No such image: <ref>` phrasing,
    /// which is load-bearing: docker-py raises `ImageNotFound` off that exact text.
    /// Any other error — most notably a transient `ContainerizationError(.interrupted,
    /// "XPC connection error: …")` (see issue #130) — is preserved unchanged so its real
    /// cause reaches the client instead of being mislabeled as a missing image.
    ///
    /// Extracted as a pure function so the mapping can be asserted in unit tests without
    /// driving Apple Container APIs.
    static func imageExistenceError(_ error: Error, image: String) -> Error {
        if let containerError = error as? ContainerizationError, containerError.code == .notFound {
            return Abort(.notFound, reason: "No such image: \(image)")
        }
        return error
    }

    /// Resolves the process user, preferring an explicit request override over the image
    /// default. The Docker CLI always sends a `User` field — an empty string means
    /// "not set", not "run as the empty-string user" — so it's treated the same as `nil`.
    static func resolveUser(requestUser: String?, imageUser: String?) -> ProcessConfiguration.User {
        if let requestUser, !requestUser.isEmpty {
            return .raw(userString: requestUser)
        }
        if let imageUser, !imageUser.isEmpty {
            return .raw(userString: imageUser)
        }
        return .id(uid: 0, gid: 0)
    }

    /// Merges the request's Entrypoint and Cmd with the image's, like moby's `merge`
    /// (daemon/commit.go) and the `[""]` reset in daemon/create.go:
    /// - the image Cmd is used only when the request has neither an Entrypoint nor a Cmd
    ///   (nil or empty), so `Entrypoint: ["sh", "-c", "..."], Cmd: []` runs no image Cmd;
    /// - the image Entrypoint is used only when the request's Entrypoint is nil;
    ///   an explicit `[]` keeps it empty;
    /// - `Entrypoint: [""]` (`docker run --entrypoint ""`) counts as set while merging,
    ///   then clears the entrypoint.
    static func resolveCommandLine(
        requestEntrypoint: [String]?,
        requestCmd: [String]?,
        imageEntrypoint: [String]?,
        imageCmd: [String]?
    ) -> [String] {
        let (entrypoint, cmd) = resolveEntrypointAndCmd(
            requestEntrypoint: requestEntrypoint, requestCmd: requestCmd, imageEntrypoint: imageEntrypoint, imageCmd: imageCmd)
        return entrypoint + cmd
    }

    /// `resolveCommandLine` before joining: the effective Entrypoint and Cmd.
    static func resolveEntrypointAndCmd(
        requestEntrypoint: [String]?,
        requestCmd: [String]?,
        imageEntrypoint: [String]?,
        imageCmd: [String]?
    ) -> (entrypoint: [String], cmd: [String]) {
        var entrypoint = requestEntrypoint ?? imageEntrypoint ?? []
        var cmd = requestCmd ?? []
        if (requestEntrypoint ?? []).isEmpty && cmd.isEmpty {
            cmd = imageCmd ?? []
        }
        if entrypoint == [""] {
            entrypoint = []
        }
        return (entrypoint, cmd)
    }

    /// Splits `HostConfig.GroupAdd` into numeric GIDs, passed to the runtime as supplementary
    /// groups, and group names, which would need the image's `/etc/group` to resolve and are
    /// reported back so the caller can warn instead of silently dropping them. Exec and
    /// healthcheck processes copy the init process configuration, so they inherit the groups.
    static func resolveGroupAdd(_ groupAdd: [String]?) -> (gids: [UInt32], unresolved: [String]) {
        var gids: [UInt32] = []
        var seen: Set<UInt32> = []
        var unresolved: [String] = []
        for entry in groupAdd ?? [] {
            let trimmed = entry.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if let gid = UInt32(trimmed) {
                if seen.insert(gid).inserted { gids.append(gid) }
            } else {
                unresolved.append(trimmed)
            }
        }
        return (gids, unresolved)
    }

    /// Mirrors moby's ShmSize handling: a positive request is used verbatim; 0 or omitted
    /// falls back to Docker's DefaultShmSize (64 MiB). Negative is rejected earlier with 400.
    static let defaultShmSize: UInt64 = 64 * 1024 * 1024

    static func shmSizeBytes(_ raw: Int?) -> UInt64 {
        guard let raw, raw > 0 else { return defaultShmSize }
        return UInt64(raw)
    }

    /// Container label that opts in to `rewriteLoopbackToGateway` on named networks.
    static let rewriteLoopbackLabel = "socktainer.rewrite-loopback"

    static func shouldRewriteLoopback(labels: [String: String]?) -> Bool {
        labels?[rewriteLoopbackLabel] == "true"
    }

    /// Container label that opts in to `rewritePeerHostnames` on named networks.
    static let rewritePeerHostnamesLabel = "socktainer.rewrite-peer-hostnames"

    static func shouldRewritePeerHostnames(labels: [String: String]?) -> Bool {
        labels?[rewritePeerHostnamesLabel] == "true"
    }

    /// `envVars` with peer hostnames rewritten when `labels` opt in, else unchanged.
    static func peerRewrittenEnv(_ envVars: [String], labels: [String: String]?, peers: [String: String]) -> [String] {
        guard shouldRewritePeerHostnames(labels: labels), !peers.isEmpty else { return envVars }
        return rewritePeerHostnames(envVars, peers: peers)
    }

    /// Rewrite `127.0.0.1:PORT` → `gatewayIP:PORT` in URL-form env vars (`@` or `://` prefix).
    /// Bind-address vars like `LISTEN=127.0.0.1:80` are left unchanged.
    static func rewriteLoopbackToGateway(_ envVars: [String], gatewayIP: String) -> [String] {
        envVars.map {
            $0.replacingOccurrences(
                of: #"(@|://)127\.0\.0\.1:(\d+)"#,
                with: "$1\(gatewayIP):$2",
                options: .regularExpression
            )
        }
    }

    /// Rewrite known container hostnames to their IPs in `@hostname:port` and `host=hostname`
    /// connection-string positions. Bypasses DNS for inter-container connections at startup.
    static func rewritePeerHostnames(_ envVars: [String], peers: [String: String]) -> [String] {
        envVars.map { env in
            var result = env
            for (rawName, ip) in peers {
                let escaped = NSRegularExpression.escapedPattern(for: rawName)
                // URL form: @hostname:port or ://hostname:port
                result = result.replacingOccurrences(
                    of: "(@|://)\(escaped):(\\d+)", with: "$1\(ip):$2", options: .regularExpression)
                // PostgreSQL key-value form: `host=hostname` followed by a DSN separator
                // (space, end-of-string, & or ?) — prevents a short name like "db" from
                // matching inside "olddb" or "database".
                result = result.replacingOccurrences(
                    of: "host=\(escaped)(?=[\\s?&]|$)",
                    with: "host=\(ip)",
                    options: .regularExpression
                )
            }
            return result
        }
    }

    typealias CopyUpCandidate = (source: String, destination: String, copyData: Bool)

    /// Docker's copy-up: an empty named volume mounted over a path the image
    /// populates takes that path's contents, ownership and permissions. Runs once
    /// the container exists, which is when the image's filesystem can be read, and
    /// always before it starts. Best-effort: a volume that cannot be prepared is
    /// left as it was rather than failing the creation.
    static func populateEmptyVolumes(
        _ candidates: [CopyUpCandidate],
        for container: ContainerSnapshot,
        appSupportPath: URL = URL(fileURLWithPath: "\(NSHomeDirectory())/Library/Application Support/com.apple.container"),
        logger: Logger,
        queue: OperationQueue = VolumeCopyUp.copyUpQueue,
        copyUp: @escaping @Sendable ([CopyUpCandidate], URL, Logger) -> Void = { copyUpBlocking($0, fromRootfs: $1, logger: $2) }
    ) async {
        let currentRootfs: @Sendable () -> URL? = {
            VolumeCopyUp.imageFilesystem(containerId: container.id, appSupportPath: appSupportPath)
        }
        guard !candidates.isEmpty, let rootfs = currentRootfs() else { return }
        await VolumeCopyUp.run(on: queue) {
            let wasDeletedOrReplaced = currentRootfs() != rootfs
            guard !wasDeletedOrReplaced else { return }
            copyUp(candidates, rootfs, logger)
        }
    }

    static func copyUpBlocking(
        _ candidates: [CopyUpCandidate],
        fromRootfs rootfs: URL,
        logger: Logger
    ) {
        for candidate in candidates where needsRebuild(candidate.source, copyData: candidate.copyData) {
            do {
                try VolumeCopyUp.populate(
                    volumeImagePath: candidate.source,
                    // Without copy-up, the volume's own empty root, to keep its ownership.
                    fromRootfs: candidate.copyData ? rootfs.path : candidate.source,
                    sourcePath: candidate.copyData ? candidate.destination : "/",
                    logger: logger
                )
            } catch {
                logger.warning("[volume-copyup] \(candidate.destination) left empty: \(error)")
            }
        }
    }

    /// Without copy-up, a rebuild only drops the empty `/lost+found` of a new volume.
    private static func needsRebuild(_ image: String, copyData: Bool) -> Bool {
        copyData
            ? VolumeCopyUp.isEmpty(volumeImagePath: image)
            : (try? VolumeImageCleaner.isFreshlyFormatted(FilePath(image))) == true
    }

    static func makeCreateEvent(for container: ContainerSnapshot) -> DockerEvent {
        DockerEvent.simpleEvent(
            id: DockerContainerID.hexId(for: container),
            type: "container",
            status: "create",
            image: container.configuration.image.reference,
            name: container.id,
            labels: LabelNormalization.restore(container.configuration.labels)
        )
    }

    /// `HostConfig.MaskedPaths` and `ReadonlyPaths` for Apple Container, which shares
    /// Docker's contract: nil keeps the runtime defaults, `[]` clears them, a list
    /// replaces them. `--security-opt systempaths=unconfined` sends both as `[]`.
    ///
    /// `Privileged` clears both, as moby does (daemon/oci_linux.go at v28.5.2), so a privileged
    /// container can write `/proc/sys` — Dagger's engine fails to start otherwise, on
    /// `/proc/sys/net/ipv4/ip_forward`. An explicit list still wins, since moby applies it afterwards.
    static func requestedPathOverrides(hostConfig: HostConfig?) -> (masked: [String]?, readonly: [String]?) {
        let unset: [String]? = hostConfig?.Privileged == true ? [] : nil
        return (hostConfig?.MaskedPaths ?? unset, hostConfig?.ReadonlyPaths ?? unset)
    }

    /// Docker's `--privileged` has no direct Apple Containerization equivalent; granting
    /// every capability (the same "ALL" grant `ClientBuilderService` already uses for its
    /// own builder container) is what actually unblocks the rbind mounts buildx's
    /// docker-container driver needs (issue #361) — `Privileged` was previously decoded
    /// but never consulted anywhere, so it was silently dropped.
    static func requestedCapAdd(hostConfig: HostConfig?) -> [String] {
        var capAdd = hostConfig?.CapAdd ?? []
        if hostConfig?.Privileged == true, !capAdd.contains(where: { $0.uppercased() == "ALL" }) {
            capAdd.append("ALL")
        }
        return capAdd
    }

    /// Maps Docker's `HostConfig.Ulimits` onto Apple Container rlimits through Apple's own `--ulimit` parser, so
    /// names, duplicates and soft/hard ordering are validated exactly as `container run --ulimit` validates them.
    /// Docker sends -1 for "unlimited", which that parser accepts. Execs start from the container's init process
    /// configuration, so they inherit these limits as they do under Docker.
    static func requestedRlimits(hostConfig: HostConfig?) throws -> [ProcessConfiguration.Rlimit] {
        try Parser.rlimits((hostConfig?.Ulimits ?? []).map { "\($0.Name)=\($0.Soft):\($0.Hard)" })
    }

    /// Mirrors moby's daemon_unix.go cpu subsystem checks (v28.5.2): NanoCpus and the CFS
    /// period/quota knobs are mutually exclusive, NanoCpus must fall within the host's core
    /// count, and CpuShares must be a positive weight. Returns the moby-verbatim error message
    /// to send as a 400, or nil if the request is valid.
    static func anonymousVolume(for mount: Mount) throws -> ParsedVolume {
        guard mount.Target.hasPrefix("/") else {
            throw ContainerizationError(.invalidArgument, message: "invalid volume destination: \(mount.Target)")
        }
        return ParsedVolume(
            name: VolumeStorage.generateAnonymousVolumeName(), destination: mount.Target,
            options: volumeOptions(for: mount), isAnonymous: true)
    }

    /// Volume option of `-v name:/path:nocopy` that turns copy-up off.
    static let noCopyOption = "nocopy"

    static func volumeOptions(for mount: Mount) -> [String] {
        // A host path as the source is bound, with nothing to copy.
        let noCopy = mount.VolumeOptions?.NoCopy == true && !mount.Source.contains("/")
        return (mount.ReadOnly == true ? ["ro"] : []) + (noCopy ? [noCopyOption] : [])
    }

    /// moby's error for `nocopy` on a `HostConfig.Binds` entry with a host path, or nil if there is none.
    static func noCopyBindError(_ bind: String) -> String? {
        let parts = bind.split(separator: ":", omittingEmptySubsequences: false)
        guard bind.hasPrefix("/"), parts.count == 3, parts[2].split(separator: ",").contains(Substring(noCopyOption)) else { return nil }
        return "invalid volume specification: '\(bind)': invalid mount config for type \"bind\": field VolumeOptions must not be specified"
    }

    enum BindSource: Equatable {
        /// An existing Unix socket, which Apple Container relays into the guest over vsock.
        /// Carries the path with symlinks resolved: a symlink as the source hangs container start.
        case socket(resolvedPath: String)
        /// Named like a socket but not one: skipped, and never auto-created as a directory.
        case missingSocket
        case other
    }

    /// Classifies a bind-mount host source by file type, falling back to the name
    /// (case-insensitively, as macOS's default APFS volume is) only when nothing exists there.
    static func bindSource(for source: String) -> BindSource {
        var status = stat()
        if source.hasPrefix("/"), stat(source, &status) == 0, (status.st_mode & S_IFMT) == S_IFSOCK,
            let resolved = realpath(source, nil)
        {
            defer { free(resolved) }
            return .socket(resolvedPath: String(cString: resolved))
        }
        let lowercased = source.lowercased()
        if (lowercased.hasSuffix(".sock") || lowercased.hasSuffix(".socket")) && !FileManager.default.fileExists(atPath: source) {
            return .missingSocket
        }
        return .other
    }

    /// Converts `HostConfig.Tmpfs`, which maps each container path to Docker's tmpfs
    /// options (`size=64m,mode=1777`), the form Compose's `tmpfs:` key sends.
    static func tmpfsMounts(_ tmpfs: [String: String]) throws -> [VolumeOrFilesystem] {
        let specs = tmpfs.keys.sorted().map { path in
            let options = tmpfs[path] ?? ""
            return options.isEmpty ? path : "\(path):\(options)"
        }
        do {
            return try Parser.tmpfsMounts(specs).map { .filesystem($0) }
        } catch {
            throw Abort(.badRequest, reason: "Invalid tmpfs mount: \(error)")
        }
    }

    /// Splits non-volume `HostConfig.Mounts` into socket binds, already converted, and the
    /// rest, for `Parser.mounts`, which rejects a bind source that isn't a directory.
    /// Creates missing bind source directories, as Docker does.
    static func splitMounts(
        _ mounts: [Mount], skipped: (String) -> Void
    ) throws -> (other: [Mount], sockets: [VolumeOrFilesystem]) {
        var other: [Mount] = []
        var sockets: [VolumeOrFilesystem] = []
        for mount in mounts {
            guard mount.MountType.lowercased() == "bind", !mount.Source.isEmpty else {
                other.append(mount)
                continue
            }
            switch bindSource(for: mount.Source) {
            case .socket(let resolvedPath):
                sockets.append(
                    try socketBindMount(source: resolvedPath, target: mount.Target, options: mount.ReadOnly == true ? ["ro"] : []))
            case .missingSocket:
                skipped(mount.Source)
            case .other:
                if mount.Source.hasPrefix("/") {
                    try? FileManager.default.createDirectory(atPath: mount.Source, withIntermediateDirectories: true)
                }
                other.append(mount)
            }
        }
        return (other, sockets)
    }

    /// Converts a `HostConfig.Binds` entry whose source is a socket. The resolved path is
    /// used as given, since rejoining it into the bind string would split a `:` in it.
    static func socketBind(_ bind: String, resolvedSource: String) throws -> VolumeOrFilesystem {
        guard case .filesystem(let parsed) = try Parser.volumes([bind]).first else {
            throw Abort(.badRequest, reason: "Invalid bind mount for socket: \(bind)")
        }
        return try socketBindMount(source: resolvedSource, target: parsed.destination, options: parsed.options)
    }

    /// Built from fields rather than a `source:target` string, which a `:` in either would break.
    static func socketBindMount(source: String, target: String, options: [String]) throws -> VolumeOrFilesystem {
        guard !target.isEmpty else {
            throw Abort(.badRequest, reason: "Invalid bind mount for socket \(source): no target")
        }
        return .filesystem(.virtiofs(source: source, destination: target, options: options))
    }

    static func validateCpuLimits(hostConfig: HostConfig?) -> String? {
        let nanoCpus = hostConfig?.NanoCpus ?? 0
        let cpuPeriod = hostConfig?.CpuPeriod ?? 0
        let cpuQuota = hostConfig?.CpuQuota ?? 0
        let cpuShares = hostConfig?.CpuShares ?? 0

        if nanoCpus > 0 && cpuPeriod > 0 {
            return "Conflicting options: Nano CPUs and CPU Period cannot both be set"
        }
        if nanoCpus > 0 && cpuQuota > 0 {
            return "Conflicting options: Nano CPUs and CPU Quota cannot both be set"
        }
        if nanoCpus != 0 {
            let hostCores = ProcessInfo.processInfo.activeProcessorCount
            if nanoCpus < 0 || nanoCpus > hostCores * 1_000_000_000 {
                return "range of CPUs is from 0.01 to \(hostCores).00, as there are only \(hostCores) CPUs available"
            }
        }
        if cpuShares < 0 {
            return "invalid CPU shares (\(cpuShares)): value must be a positive integer"
        }
        return nil
    }

    /// Docker's `--cpus` (NanoCpus, billionths of a CPU) is a fractional CFS quota; Apple's
    /// `resources.cpus` is a whole vCPU count provisioned to the container's VM. Floors rather
    /// than rounds — `--cpus` is a cap, so flooring never grants more compute than requested
    /// (a sub-1-core request like 0.5 still needs at least one whole vCPU to run at all).
    static func vCpus(fromNanoCpus nanoCpus: Int) -> Int {
        max(1, nanoCpus / 1_000_000_000)
    }

    /// Encodes a restart policy for label persistence, matching Docker semantics of not
    /// persisting the default ("no"/empty) policy. Returns nil (and logs) on encode failure.
    static func restartPolicyLabel(for policy: RestartPolicy?, logger: Logger) -> String? {
        guard let policy, policy.Name != "", policy.Name != "no" else { return nil }
        do {
            let json = try JSONEncoder().encode(policy)
            return String(data: json, encoding: .utf8)
        } catch {
            logger.warning("Failed to encode restart policy: \(error) — restart policy will not be honored")
            return nil
        }
    }

    static let portBindingsLabel = "socktainer.port-bindings"

    static func portBindingsLabelValue(for bindings: [String: [PortBinding]]?, logger: Logger) -> String? {
        // An empty request is kept too: Docker reports {} for it, even when -P published ports.
        guard let bindings else { return nil }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return String(data: try encoder.encode(bindings), encoding: .utf8)
        } catch {
            logger.warning("Failed to encode port bindings: \(error) — inspect will report the bound ports instead")
            return nil
        }
    }
}
// Function to convert PortBindings from HostConfig to PublishedPorts
/*

    // handle PortBindings from HostConfig
    // example:
    //     "PortBindings":{
    //      "5432/tcp":[
    //         {
    //            "HostIp":"",
    //            "HostPort":""
    //         }
    //      ]
    //   },

    // needs to be converted to
    "publishedPorts": [
        {
          "hostAddress": "0.0.0.0",
          "containerPort": 5432,
          "hostPort": 5432,
          "proto": "tcp"
        }
      ],
*/
func convertPortBindings(from portBindings: [String: [PortBinding]]) throws -> [PublishPort] {
    var publishedPorts: [PublishPort] = []

    for (portSpec, bindings) in portBindings {
        // Parse the port specification (e.g., "5432/tcp")
        let components = portSpec.split(separator: "/")
        guard components.count == 2,
            let containerPort = UInt16(components[0])
        else {
            continue  // Skip invalid port specifications
        }

        let protoString = String(components[1])
        guard let proto = PublishProtocol(rawValue: protoString) else {
            continue  // Skip unsupported protocols
        }

        // Process each binding for this port
        for binding in bindings {
            // Use default values if not specified
            let hostAddress = binding.HostIp?.isEmpty == false ? binding.HostIp! : "0.0.0.0"

            // If HostPort is empty/nil/"0", find an available port. Docker
            // Engine treats HostPort "0" the same as "" (auto-allocate an
            // ephemeral port); Testcontainers relies on that semantics.
            let hostPort: UInt16
            if let hostPortString = binding.HostPort,
                !hostPortString.isEmpty,
                let parsedPort = UInt16(hostPortString),
                parsedPort != 0
            {
                hostPort = parsedPort
            } else {
                hostPort = UInt16(try findAvailablePort())
            }

            let publishPort = try PublishPort(
                hostAddress: try IPAddress(hostAddress),
                hostPort: hostPort,
                containerPort: containerPort,
                proto: proto,
                count: 1
            )

            publishedPorts.append(publishPort)
        }
    }

    return publishedPorts
}

// Docker `-P` / HostConfig.PublishAllPorts: every exposed port (image + request)
// without an explicit binding gets an ephemeral host port. Bare "8080" means tcp.
func publishAllPortBindings(
    bindings: [String: [PortBinding]], exposed: [String]
) -> [String: [PortBinding]] {
    var result = bindings
    for spec in exposed {
        let key = spec.contains("/") ? spec : "\(spec)/tcp"
        if result[key]?.isEmpty ?? true {
            result[key] = [PortBinding(HostIp: nil, HostPort: nil)]
        }
    }
    return result
}

// Maps Docker HostConfig.Memory (bytes, 0 = no limit) to Apple Container memoryInBytes.
// Returns nil when the value is absent, zero, or negative so the Apple Container
// default (1 GiB) is preserved.
func resolveMemoryInBytes(_ memory: Int?) -> UInt64? {
    guard let memory, memory > 0 else { return nil }
    return UInt64(memory)
}
