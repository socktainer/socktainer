import ContainerAPIClient
import ContainerResource
import Containerization
import Vapor

struct ContainerInspectRoute: RouteCollection {
    let client: ClientContainerProtocol
    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.GET, pattern: "/containers/{id}/json", use: ContainerInspectRoute.handler(client: client))
    }
}

extension ContainerInspectRoute {
    static func getUserString(from user: ProcessConfiguration.User) -> String? {
        switch user {
        case .raw(let userString):
            return userString.isEmpty ? nil : userString
        case .id(let uid, let gid):
            return "\(uid):\(gid)"
        }
    }

    /// Docker's `HostConfig.PortBindings` is the request, which can leave HostIp and
    /// HostPort unset, while `NetworkSettings.Ports` is what was bound. The request
    /// comes from the create route's label; a container created without it reports
    /// its published ports instead.
    static func hostConfigPortBindings(labels: [String: String], published: [String: [PortBinding]]) -> [String: [PortBinding]]? {
        if let json = labels[ContainerCreateRoute.portBindingsLabel],
            let requested = try? JSONDecoder().decode([String: [PortBinding]].self, from: Data(json.utf8))
        {
            return requested
        }
        return published.isEmpty ? nil : published
    }

    /// Apple Container only reports live network attachments while a
    /// container is running (`container.networks` is hardcoded to `[]` once
    /// stopped), whereas Docker's `NetworkSettings.Networks` reflects the
    /// container's configured attachments regardless of run state. Falling
    /// back to the persisted `configuration.networks` keeps that parity,
    /// though the IP/gateway are unknown without a live sandbox.
    private static func networkEndpoints(for container: ContainerSnapshot, dnsDomain: String?) -> [String: ContainerEndpointSettings] {
        // uniquingKeysWith rather than uniqueKeysWithValues: nothing in Attachment's array-based
        // storage guarantees distinct .network names, and a duplicate would otherwise trap.
        let aliasesByNetwork = container.configuration.endpointAliasesByNetwork(dnsDomain: dnsDomain)
        if !container.networks.isEmpty {
            return Dictionary(
                container.networks.map { attachment in
                    (attachment.network, ContainerEndpointSettings.live(attachment, aliases: aliasesByNetwork[attachment.network]))
                },
                uniquingKeysWith: { first, _ in first }
            )
        }
        return Dictionary(
            container.configuration.networks.map { attachment in
                (
                    attachment.network,
                    ContainerEndpointSettings.configured(
                        networkID: attachment.network,
                        aliases: attachment.options.aliases.map {
                            NetworkAliasDNS.unqualify($0, network: attachment.network, dnsDomain: dnsDomain)
                        }
                    )
                )
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// Maps Apple Container's `initProcess.rlimits` (e.g. `RLIMIT_NOFILE`) back to Docker's
    /// `HostConfig.Ulimits` (e.g. `nofile`), preserving order and translating `UInt64.max`
    /// back to Docker's `-1` sentinel for unlimited. Returns `nil` when none are set so the
    /// field stays omitted in inspect JSON.
    private static func hostConfigUlimits(from rlimits: [ProcessConfiguration.Rlimit]) -> [Ulimit]? {
        guard !rlimits.isEmpty else { return nil }
        return rlimits.map { rlimit in
            let name =
                rlimit.limit.hasPrefix("RLIMIT_")
                ? String(rlimit.limit.dropFirst("RLIMIT_".count)).lowercased()
                : rlimit.limit.lowercased()
            return Ulimit(
                Name: name,
                Soft: rlimit.soft == UInt64.max ? -1 : Int(clamping: rlimit.soft),
                Hard: rlimit.hard == UInt64.max ? -1 : Int(clamping: rlimit.hard)
            )
        }
    }

    static func handler(client: ClientContainerProtocol) -> @Sendable (Request) async throws -> RESTContainerInspect {
        { req in
            guard let id = req.parameters.get("id") else {
                throw Abort(.badRequest, reason: "Missing container ID")
            }

            guard let container = try await client.getContainer(id: id) else {
                // Docker phrasing ("No such container: <id>") is load-bearing, not
                // cosmetic: the Supabase CLI's `legacyIsContainerNotFoundMessage`
                // (and docker-py's ImageNotFound-style handling elsewhere in this
                // codebase) pattern-matches on this exact text to distinguish a
                // fresh-install "doesn't exist yet" from a real failure. A generic
                // "Container not found" doesn't match, so callers propagate it as a
                // hard error instead of proceeding to create the container.
                throw Abort(.notFound, reason: "No such container: \(id)")
            }

            // The execs created through this API and not exited yet, which clients
            // look up one by one with GET /exec/{id}/json.
            let execIDs = await ExecManager.shared.unexitedIds(forContainerHexId: DockerContainerID.hexId(for: container))

            // uniquingKeysWith rather than uniqueKeysWithValues: one container port published on several host ports
            // (`-p 27017:27017 -p 27018:27017`) repeats the key, and a duplicate would trap and take down the daemon.
            let exposedPorts = Dictionary(
                container.configuration.publishedPorts.map {
                    ("\($0.containerPort)/\($0.proto.rawValue)", EmptyObject())
                },
                uniquingKeysWith: { first, _ in first }
            )

            // Apple Container has no native healthcheck field; we round-trip
            // the original config via a JSON-encoded label set by the create
            // route, so Compose / Docker clients see the same Healthcheck
            // block they sent.
            let healthcheckConfig: HealthcheckConfig? =
                container.configuration.labels[HealthCheckManager.healthcheckLabel]
                .flatMap { Data($0.utf8) }
                .flatMap { try? JSONDecoder().decode(HealthcheckConfig.self, from: $0) }

            // Round-trips the label the create route persisted; defaults to "no", matching moby.
            let restartPolicy =
                await RestartPolicyManager.effectivePolicy(hexId: DockerContainerID.hexId(for: container), labels: container.configuration.labels)
                ?? RestartPolicy(Name: "no", MaximumRetryCount: nil)

            let containerConfig: ContainerConfig = ContainerConfig(
                Hostname: container.id,  // Use container ID as hostname since hostName property doesn't exist
                Domainname: container.configuration.dns?.domain,
                User: getUserString(from: container.configuration.initProcess.user),
                AttachStdin: false,  // no mechanism to derive this value
                AttachStdout: true,  // no mechanism to derive this value
                AttachStderr: true,  // no mechanism to derive this value
                ExposedPorts: exposedPorts.isEmpty ? nil : exposedPorts,
                Tty: container.configuration.initProcess.terminal,
                OpenStdin: false,  // no mechanism to derive this value
                StdinOnce: false,  // no mechanism to derive this value
                Env: container.configuration.initProcess.environment.isEmpty ? nil : container.configuration.initProcess.environment,
                Cmd: container.configuration.initProcess.arguments.isEmpty ? nil : container.configuration.initProcess.arguments,
                Healthcheck: healthcheckConfig,
                ArgsEscaped: false,  // no mechanism to derive this value
                Image: container.configuration.image.reference,
                Volumes: nil,  // Could be derived from mounts if needed
                WorkingDir: container.configuration.initProcess.workingDirectory.isEmpty ? nil : container.configuration.initProcess.workingDirectory,
                Entrypoint: [container.configuration.initProcess.executable],
                NetworkDisabled: false,  // moby's own setting, not `--network none`
                MacAddress: nil,  // no mechanism to derive this value
                OnBuild: nil,  // no mechanism to derive this value
                Labels: {
                    let restored = LabelNormalization.restore(container.configuration.labels)
                    return restored.isEmpty ? nil : restored
                }(),
                StopSignal: container.configuration.stopSignal,
                StopTimeout: nil,  // no mechanism to derive this value
                Shell: nil  // no mechanism to derive this value
            )

            let mounts = DockerEnvFile.reported(container.configuration.mounts).map { mount in
                let mountType: String
                let mountName: String?

                switch mount.type {
                case .block(_, _, _):
                    mountType = "bind"
                    mountName = nil
                case .volume(let name, _, _, _):
                    mountType = "volume"
                    mountName = name
                case .virtiofs:
                    mountType = "bind"
                    mountName = nil
                case .tmpfs:
                    mountType = "tmpfs"
                    mountName = nil
                }

                let isReadonly = mount.options.readonly
                let mode = isReadonly ? "ro" : "rw"

                return ContainerMountPoint(
                    type: mountType,
                    name: mountName,
                    source: mount.source,
                    destination: mount.destination,
                    driver: nil,  // we do not take into account any storage driver at this time
                    mode: mode,
                    rw: !isReadonly,
                    propagation: ""
                )
            }

            let publishedPorts = Dictionary(grouping: container.configuration.publishedPorts, by: { "\($0.containerPort)/\($0.proto.rawValue)" })
                .mapValues { bindings in
                    bindings.map { PortBinding(HostIp: $0.hostAddress.description, HostPort: "\($0.hostPort)") }
                }
            // `--rm`, as recorded when the container was created: Apple Container's snapshot
            // does not carry it. Docker reports false for a container created without it.
            let autoRemove = await PreStartInjectionStore.shared.createOptions(containerId: container.id).autoRemove
            let hostConfig = HostConfig(
                networkMode: container.hasNoNetwork ? NetworkClient.noNetworkName : nil,
                restartPolicy: restartPolicy,
                portBindings: Self.hostConfigPortBindings(labels: container.configuration.labels, published: publishedPorts),
                autoRemove: autoRemove,
                ulimits: Self.hostConfigUlimits(from: container.configuration.initProcess.rlimits)
            )

            // Enhanced network settings with proper port mapping
            let networkEndpoints = Self.networkEndpoints(for: container, dnsDomain: req.application.dnsDomain)
            let networkSettings = ContainerNetworkSettings(
                Bridge: nil,
                SandboxID: nil,
                Ports: publishedPorts,
                SandboxKey: nil,
                Networks: networkEndpoints,
                EndpointsConfig: networkEndpoints
            )

            let createdAt = AppleContainerTimestampResolver.containerCreationDate(container)

            // Live healthcheck status, if a probe loop is running for this
            // container. Returns nil when no healthcheck is configured or
            // the loop hasn't recorded its first result yet.
            let health = await req.application.storage[HealthCheckManagerKey.self]?.currentHealth(for: container.id)

            // True during the backoff window between a crash and its automatic restart.
            let isPendingRestart = await ContainerRestartState.shared.isPendingRestart(id: container.id)

            // Recorded when the init process exits; absent for a container that never ran
            // under this daemon, which Docker reports as 0.
            let exitCode = container.status == .stopped ? Int(await ContainerExitCodeStore.shared.lastCode(id: container.id) ?? 0) : 0

            let containerState: ContainerState = ContainerState(
                Status: isPendingRestart ? "restarting" : container.mobyState,
                Running: container.status == .running,
                Paused: false,  // Apple containers don't have a paused state like Docker
                Restarting: isPendingRestart,
                OOMKilled: false,
                Dead: container.status == .stopped && !isPendingRestart && !container.hasNeverStarted,
                Pid: 0,  // we have no mechanism to derive PID in Apple container
                ExitCode: exitCode,
                Error: "",
                // Unset timestamps use Docker's zero time, never "": Go clients fail to parse "".
                // Apple Container does not record when a container finished, so FinishedAt is
                // always reported as unset.
                StartedAt: container.startedDate.map { AppleContainerTimestampResolver.iso8601Timestamp($0) }
                    ?? AppleContainerTimestampResolver.dockerZeroTime,
                FinishedAt: AppleContainerTimestampResolver.dockerZeroTime,
                Health: health
            )

            return RESTContainerInspect(
                Id: DockerContainerID.hexId(for: container),
                Created: AppleContainerTimestampResolver.iso8601Timestamp(createdAt),
                Path: container.configuration.initProcess.executable,
                Args: container.configuration.initProcess.arguments,
                State: containerState,
                Image: container.configuration.image.reference,
                ResolvConfPath: "/etc/resolv.conf",
                HostnamePath: "/etc/hostname",
                HostsPath: "/etc/hosts",
                LogPath: nil,  // Apple containers don't have a log path
                Name: "/" + container.id,
                RestartCount: await ContainerRestartState.shared.count(id: container.id),
                Driver: "",
                Platform: "linux",
                ImageManifestDescriptor: nil,
                MountLabel: "",
                ProcessLabel: "",
                AppArmorProfile: "",
                // Left out when there is none, as before.
                ExecIDs: execIDs.isEmpty ? nil : execIDs,
                HostConfig: hostConfig,
                GraphDriver: ContainerDriverData(Name: "", Data: [:]),
                SizeRw: nil,
                SizeRootFs: nil,
                Mounts: mounts,
                Config: containerConfig,
                NetworkSettings: networkSettings
            )
        }
    }
}
