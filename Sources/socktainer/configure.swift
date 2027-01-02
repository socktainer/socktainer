import ContainerAPIClient
import ContainerNetworkClient
import ContainerPersistence
import ContainerizationError
import Vapor

struct AppleContainerAppSupportUrlKey: StorageKey {
    typealias Value = URL
}

func configure(_ app: Application, dnsUpstreamCLI: String? = nil, dnsPortCLI: Int? = nil) async throws {

    // Docker container-create payloads (large env / config — e.g. Supabase's
    // edge-runtime + storage-api) exceed Vapor's 16 KB default collected-body
    // cap, yielding 413 "Payload Too Large". Raise it well above any real request.
    app.routes.defaultMaxBodySize = "64mb"

    // Make error responses Docker-compatible (`{"message": ...}`) so SDKs like
    // docker-py don't crash on their `response.json()['message']` lookup. Installed
    // outermost so it wraps all routing/error handling. See DockerErrorMiddleware.
    app.middleware.use(DockerErrorMiddleware(), at: .beginning)
    // Outside the error middleware, so that error replies get the headers as well.
    app.middleware.use(DockerVersionHeadersMiddleware(), at: .beginning)

    // Define app support path early since it's needed by multiple services
    let folderPath = ("\(NSHomeDirectory())/Library/Application Support/com.apple.container")
    let appleContainerAppSupportUrl = URL(fileURLWithPath: folderPath)

    let systemConfig: ContainerSystemConfig
    do {
        systemConfig = try await ConfigurationLoader.load()
    } catch let err as ContainerizationError {
        app.logger.error("System config is malformed — falling back to defaults. Fix your config.toml: \(err)")
        systemConfig = ContainerSystemConfig()
    } catch {
        app.logger.warning("Failed to load system config at startup, using defaults: \(error)")
        systemConfig = ContainerSystemConfig()
    }

    app.logger.notice(
        "\(RosettaSupport.startupMessage(hostArchitecture: Platform.current.architecture, availability: RosettaSupport.hostAvailability))")

    // Refuse to start in `apple-dns` mode: the configured DNS domain must be one
    // apple/container has registered in /etc/resolver.
    if app.dnsMode == .appleDNS {
        try app.dnsMode.validateStartup(
            domain: systemConfig.dns.domain,
            registeredDomains: HostDNSResolver().listDomains().map { $0.pqdn }
        )
    }

    // The configured domain, used to report the aliases a client sent.
    if let dnsDomain = systemConfig.dns.domain {
        app.storage[DNSDomainKey.self] = dnsDomain
    }

    let containerClient = ClientContainerService()
    // socktainer's own state, apart from Apple Container's data when --state-dir says so.
    let stateDirectory = app.stateDirectory
    try await RestartPolicyOverrideStore.shared.configure(
        storageDirectory: stateDirectory, enforcesPolicies: app.enforcesRestartPolicies)
    await PreStartInjectionStore.shared.configure(storageDirectory: stateDirectory, logger: app.logger)
    ExtraHostsFile.configure(stateDirectory: stateDirectory)
    let imageClient = ClientImageService(containerSystemConfig: systemConfig)
    let healthCheckClient = ClientHealthCheckService()
    let networkClient = ClientNetworkService()
    let volumeClient = ClientVolumeService()
    let registryClient = ClientRegistryService()
    let archiveClient = ClientArchiveService(appSupportPath: appleContainerAppSupportUrl)
    let builderClient = ClientBuilderService(containerSystemConfig: systemConfig)

    // Create and install regex routing middleware with logging
    let regexRouter = app.regexRouter(with: app.logger)
    app.setRegexRouter(regexRouter)
    regexRouter.installMiddleware(on: app)

    // /_ping
    try app.register(collection: HealthCheckPingRoute(client: healthCheckClient))

    // /info
    try app.register(collection: InfoRoute(containerClient: containerClient, imageClient: imageClient))

    // /events
    try app.register(collection: EventsRoute(client: healthCheckClient))

    // exec
    try app.register(collection: ExecRoute(client: containerClient))

    // /containers
    try app.register(collection: ContainerArchiveRoute(containerClient: containerClient, archiveClient: archiveClient))
    try app.register(collection: ContainerAttachRoute(client: containerClient))
    try app.register(collection: ContainerAttachWSRoute(client: containerClient))
    try app.register(collection: ContainerChangesRoute(client: containerClient))
    try app.register(collection: ContainerCreateRoute(client: containerClient, systemConfig: systemConfig))
    try app.register(collection: ContainerDeleteRoute(client: containerClient))
    try app.register(collection: ContainerExportRoute(containerClient: containerClient, archiveClient: archiveClient))
    try app.register(collection: ContainerInspectRoute(client: containerClient))
    try app.register(collection: ContainerKillRoute(client: containerClient))
    try app.register(collection: ContainerListRoute(client: containerClient))
    try app.register(collection: ContainerLogsRoute(client: containerClient))
    try app.register(collection: ContainerPauseRoute(client: containerClient))
    try app.register(collection: ContainerPruneRoute(client: containerClient))
    try app.register(collection: ContainerRenameRoute(client: containerClient))
    try app.register(collection: ContainerResizeRoute(client: containerClient))
    try app.register(collection: ContainerRestartRoute(client: containerClient))
    try app.register(collection: ContainerStartRoute(client: containerClient))
    try app.register(collection: ContainerStatsRoute(client: containerClient))
    try app.register(collection: ContainerStopRoute(client: containerClient))
    try app.register(collection: ContainerTopRoute(client: containerClient))
    try app.register(collection: ContainerUnpauseRoute(client: containerClient))
    try app.register(collection: ContainerUpdateRoute(client: containerClient))
    try app.register(collection: ContainerWaitRoute(client: containerClient))

    // /images
    try app.register(collection: ImageDeleteRoute(client: imageClient))
    try app.register(collection: ImageHistoryRoute(systemConfig: systemConfig))
    try app.register(collection: ImageListRoute(client: imageClient))
    try app.register(collection: ImagePruneRoute(client: imageClient))
    try app.register(collection: ImageCreateRoute(client: imageClient))
    try app.register(collection: ImagePushRoute(client: imageClient))
    try app.register(collection: ImageSearchRoute())
    try app.register(collection: ImageInspectRoute(systemConfig: systemConfig))
    try app.register(collection: ImageTagRoute(systemConfig: systemConfig))
    try app.register(collection: ImagesGetRoute(client: imageClient))
    try app.register(collection: ImagesLoadRoute(client: imageClient))

    // /volumes
    try app.register(collection: VolumeCreateRoute(client: volumeClient))
    try app.register(collection: VolumeDeleteRoute(client: volumeClient))
    try app.register(collection: VolumeInspectRoute(client: volumeClient))
    try app.register(collection: VolumeListRoute(client: volumeClient))
    try app.register(collection: VolumePruneRoute(client: volumeClient))

    // /swarm
    try app.register(collection: SwarmInitRoute())
    try app.register(collection: SwarmJoinRoute())
    try app.register(collection: SwarmLeaveRoute())
    try app.register(collection: SwarmRoute())
    try app.register(collection: SwarmUnlockKeyRoute())
    try app.register(collection: SwarmUnlockRoute())
    try app.register(collection: SwarmUpdateRoute())

    // --- network routes ---
    try app.register(collection: NetworkConnectRoute(client: containerClient))
    try app.register(collection: NetworkCreateRoute(client: networkClient))
    try app.register(collection: NetworkDisconnectRoute(client: containerClient))
    try app.register(collection: NetworkInspectRoute(client: networkClient))
    try app.register(collection: NetworkListRoute())
    try app.register(collection: NetworkPruneRoute(client: networkClient))
    try app.register(collection: NetworkDeleteRoute(client: networkClient))

    // --- build/distribution routes ---
    try app.register(collection: BuildPruneRoute(builderClient: builderClient))
    try app.register(collection: BuildRoute(client: containerClient, builderClient: builderClient, systemConfig: systemConfig))
    try app.register(collection: DistributionJsonRoute(systemConfig: systemConfig))

    // --- plugin routes ---
    try app.register(collection: PluginsCreateRoute())
    try app.register(collection: PluginsNameDisableRoute())
    try app.register(collection: PluginsNameEnableRoute())
    try app.register(collection: PluginsNameJsonRoute())
    try app.register(collection: PluginsNamePushRoute())
    try app.register(collection: PluginsNameRoute())
    try app.register(collection: PluginsNameSetRoute())
    try app.register(collection: PluginsNameUpgradeRoute())
    try app.register(collection: PluginsPrivilegesRoute())
    try app.register(collection: PluginsPullRoute())
    try app.register(collection: PluginsRoute())

    // --- swarm node routes ---
    try app.register(collection: NodesIdRoute())
    try app.register(collection: NodesIdUpdateRoute())
    try app.register(collection: NodesRoute())

    // --- swarm service routes ---
    try app.register(collection: ServicesCreateRoute())
    try app.register(collection: ServicesIdLogsRoute())
    try app.register(collection: ServicesIdRoute())
    try app.register(collection: ServicesIdUpdateRoute())
    try app.register(collection: ServicesRoute())

    // --- swarm task routes ---
    try app.register(collection: TasksIdLogsRoute())
    try app.register(collection: TasksIdRoute())
    try app.register(collection: TasksRoute())

    // --- Swarm secret routes ---
    try app.register(collection: SecretsCreateRoute())
    try app.register(collection: SecretsIdRoute())
    try app.register(collection: SecretsIdUpdateRoute())
    try app.register(collection: SecretsRoute())

    // --- swarm config routes ---
    try app.register(collection: ConfigsCreateRoute())
    try app.register(collection: ConfigsIdRoute())
    try app.register(collection: ConfigsIdUpdateRoute())
    try app.register(collection: ConfigsRoute())

    // --- session route ---
    try app.register(collection: SessionRoute())

    // --- miscellaneous ---
    try app.register(collection: AuthRoute(client: registryClient))
    try app.register(collection: CommitRoute(containerClient: containerClient, archiveClient: archiveClient, imageClient: imageClient))
    try app.register(
        collection: SystemDFRoute(
            imageClient: imageClient, containerClient: containerClient, volumeClient: volumeClient, builderClient: builderClient,
            diskUsageProvider: ContainerClientDiskUsageProvider(),
            imageLayerDiskUsageProvider: ClientImageLayerDiskUsageProvider()
        ))
    try app.register(collection: VersionRoute())

    // Initialize broadcaster
    let broadcaster = EventBroadcaster()
    app.storage[EventBroadcasterKey.self] = broadcaster
    let externalEventWatcher = ExternalEventWatcher(broadcaster: broadcaster, imageClient: imageClient, logger: app.logger)
    app.storage[AppleContainerAppSupportUrlKey.self] = appleContainerAppSupportUrl
    let healthCheckManager = HealthCheckManager(broadcaster: broadcaster)
    app.storage[HealthCheckManagerKey.self] = healthCheckManager

    // Initialize inter-container DNS infrastructure (socktainer-dns mode only).
    // `apple-dns` mode resolves through apple/container: no server is constructed
    // (no port bind, no gateway lookup) and nothing is stored under its key, so every
    // storage read below is nil there — no call site needs to gate on the mode.
    let dnsManager: NetworkDNSManager?
    if app.dnsMode == .socktainerDNS {
        // Port precedence: --dns-port > SOCKTAINER_DNS_PORT > 2054. If the preferred port
        // is taken, Socktainer auto-increments until a free port is found.
        let dnsPortResolution = DNSPort.resolve(flag: dnsPortCLI)
        let preferredDNSPort = dnsPortResolution.port
        let dnsServer = SocktainerDNSServer()
        let logger = app.logger
        if let warning = dnsPortResolution.warning {
            logger.warning("\(warning)")
        }
        // Upstream precedence: --dns-upstream > SOCKTAINER_DNS_UPSTREAM > default-network gateway.
        let upstreamResolution = DNSUpstream.resolve(cliValue: dnsUpstreamCLI, environment: ProcessInfo.processInfo.environment)
        if let warning = upstreamResolution.warning {
            logger.warning("\(warning)")
        }
        // Forward non-container names to the vmnet gateway resolver (as `default`-network
        // containers do) so host-only names — VPN split DNS, /etc/resolver — resolve too.
        // Bounded: a wedged XPC call must not keep the DNS server (and the API socket) from coming up.
        func useGatewayUpstream() async {
            let gatewayLookupFinished = await StartupHousekeeping.runBounded(timeout: .seconds(5)) {
                do {
                    dnsServer.upstreamHost = try await NetworkClient().get(id: "default").status.ipv4Gateway.description
                    logger.notice("DNS upstream: \(dnsServer.upstreamHost)")
                } catch {
                    logger.warning("Could not read default network gateway (\(error)) — DNS upstream falls back to \(dnsServer.upstreamHost)")
                }
            }
            if !gatewayLookupFinished {
                logger.warning("Default network gateway lookup timed out — DNS upstream falls back to \(dnsServer.upstreamHost)")
            }
        }
        // The default network's gateway is a host address too, but its vmnet bridge only exists while
        // containers run, so it may be missing from the interface list at startup.
        func defaultGatewayAddress() async -> String? {
            final class Box: @unchecked Sendable {
                private let lock = NSLock()
                private var _value: String?
                var value: String? {
                    get { lock.withLock { _value } }
                    set { lock.withLock { _value = newValue } }
                }
            }
            let box = Box()
            _ = await StartupHousekeeping.runBounded(timeout: .seconds(5)) {
                box.value = try? await NetworkClient().get(id: "default").status.ipv4Gateway.description
            }
            return box.value
        }
        // With an override, apply it before the server starts so no query is ever forwarded to the
        // built-in default instead. A loop is not possible meanwhile: forwardToUpstream answers SERVFAIL
        // while the upstream points at this server. The gateway (also the fallback) is looked up up
        // front so the post-start check needs no await.
        var gateway: String?
        if let upstream = upstreamResolution.upstream {
            gateway = await defaultGatewayAddress()
            dnsServer.setUpstream(host: upstream.host, port: upstream.port)
        } else {
            // Also the baseline for `auto`, used while the host reports no usable resolver.
            await useGatewayUpstream()
        }
        dnsServer.hasConfiguredUpstream = upstreamResolution.upstream != nil || upstreamResolution.followSystemResolvers
        guard let resolvedDNSPort = dnsServer.start(preferredPort: preferredDNSPort) else {
            app.logger.error("Could not bind DNS server on any port near \(preferredDNSPort) — inter-container DNS disabled")
            // Recovery calls into the runtime over XPC, which can hang forever
            // (apple/container#1884). Keep it off the startup path so a wedged
            // runtime cannot delay binding the API socket, and bound it so a hung
            // XPC call cannot hold the event watcher back either.
            Task {
                let recoveryFinished = await StartupHousekeeping.runBounded(timeout: .seconds(30)) {
                    await restoreContainerLifecycles(app, client: containerClient)
                }
                if !recoveryFinished {
                    app.logger.warning(
                        "[startup] restart recovery did not finish within 30s - starting the event watcher anyway. The container runtime may be unhealthy (see apple/container#1884)."
                    )
                }
                // The API is already up; start the watcher whether recovery finished
                // or was abandoned, otherwise native die/start events are dropped.
                Task { await externalEventWatcher.run() }
            }
            return
        }
        app.logger.notice("DNS server listening on port \(resolvedDNSPort)")
        if let upstream = upstreamResolution.upstream {
            // Read interface addresses only now, after every await, so an interface that appeared
            // during the gateway lookup is still caught.
            let selection = DNSUpstream.select(
                override: upstream, gateway: gateway, dnsPort: resolvedDNSPort, localAddresses: DNSUpstream.localIPv4Addresses())
            if case .configured = selection {
                logger.notice("DNS upstream: \(upstream.host):\(upstream.port) (configured)")
            } else {
                // Forwarding to ourselves would loop and amplify every query; switch synchronously.
                logger.error(
                    "DNS upstream \(upstream.host):\(upstream.port) points at socktainer's own DNS server — ignoring it and using the default network gateway")
            }
            switch selection {
            case .configured:
                break  // already applied before start()
            case .gatewayFallback(let fallback):
                dnsServer.setUpstream(host: fallback.host, port: fallback.port)
                logger.notice("DNS upstream: \(fallback.host)")
            case .builtInFallback(let gatewayPointsAtSelf):
                dnsServer.setUpstream(host: SocktainerDNSServer.defaultUpstreamHost, port: DNSUpstream.defaultPort)
                logger.warning(
                    "Default network gateway \(gatewayPointsAtSelf ? "also points at socktainer's own DNS server" : "could not be read") — DNS upstream falls back to \(SocktainerDNSServer.defaultUpstreamHost)"
                )
            }
        }
        if upstreamResolution.followSystemResolvers {
            // Started only for `auto`, after the server is bound; stopped on application shutdown.
            let watcher = SystemDNSResolverWatcher { resolvers in
                dnsServer.systemResolvers = resolvers
                if resolvers.isEmpty {
                    logger.warning("No usable system DNS resolver found — DNS upstream falls back to \(dnsServer.upstreamHost)")
                } else {
                    logger.notice("DNS upstream (system resolvers): \(resolvers.map { "\($0.host):\($0.port)" }.joined(separator: ", "))")
                }
            }
            watcher.start()
            app.storage[SystemDNSResolverWatcherKey.self] = watcher
            app.lifecycle.use(SystemDNSResolverWatcherLifecycle(watcher: watcher))
        }
        app.storage[SocktainerDNSServerKey.self] = dnsServer

        let manager = NetworkDNSManager(appSupportURL: appleContainerAppSupportUrl, dnsPort: resolvedDNSPort, containerSystemConfig: systemConfig)
        app.storage[NetworkDNSManagerKey.self] = manager
        dnsManager = manager
    } else {
        app.logger.notice("DNS server: not started (apple-dns mode — apple/container serves names)")
        dnsManager = nil
    }

    // Resume healthcheck loops and DNS registrations for any containers that were
    // running when Socktainer last stopped. SocktainerDNSServer is in-memory so
    // entries are lost on restart; without re-registration containers that are
    // restarted (not re-created) via docker start cannot be resolved by peers.
    let resumeClient = ContainerClient()
    if let runningContainers = try? await resumeClient.list() {
        for container in runningContainers where container.status == .running {
            // Skip DNS-sidecar containers — they are internal infrastructure.
            guard !ClientContainerService.isDNSSidecar(container)
            else { continue }

            // apple-dns mode starts no DNS server, so there is nothing to re-register.
            if let dnsServer = app.storage[SocktainerDNSServerKey.self] {
                ContainerStartRoute.registerDNSAliasesOnResume(container: container, dnsServer: dnsServer, logger: app.logger)
            }

            // Resume healthcheck loop if the container has one.
            guard let json = container.configuration.labels[HealthCheckManager.healthcheckLabel],
                let config = try? JSONDecoder().decode(HealthcheckConfig.self, from: Data(json.utf8)),
                HealthCheckManager.parseTest(config.Test) != nil  // skip NONE / disabled checks
            else { continue }
            await healthCheckManager.start(containerId: container.id, config: config)
            app.logger.info("Resumed healthcheck for \(container.id)")
        }
    }

    // Sidecar adoption and network reaping (in that order — a network whose only
    // member was its sidecar must appear empty to the reaper) are best-effort
    // housekeeping over XPC calls that hang indefinitely when the runtime is
    // wedged (apple/container#1884). Time-box them: a daemon that skips
    // housekeeping still serves clients, one that never binds its socket serves
    // nothing. Network reaping context: Apple Container's vmnet state degrades
    // as orphaned networks accumulate and eventually breaks container-to-container
    // routing (EHOSTUNREACH).
    let housekeepingLogger = app.logger
    let housekeepingFinished = await StartupHousekeeping.runBounded(timeout: .seconds(30)) {
        // No manager in apple-dns mode (sidecars never exist there) — nothing to adopt.
        if let dnsManager {
            await dnsManager.adoptOrRemoveSidecarsFromPreviousRun()
        }
        await OrphanedNetworkReaper.reap(networkClient: ClientNetworkService(), logger: housekeepingLogger)
    }
    if !housekeepingFinished {
        app.logger.warning(
            "[startup] DNS-sidecar adoption / orphaned-network reaping did not finish within 30s — continuing startup without it. The container runtime may be unhealthy (see apple/container#1884)."
        )
    }

    // Recovery calls into the runtime over XPC, which can hang forever
    // (apple/container#1884). Keep it off the startup path so a wedged runtime
    // cannot delay binding the API socket, and bound it so a hung XPC call
    // cannot hold the event watcher back either.
    Task {
        let recoveryFinished = await StartupHousekeeping.runBounded(timeout: .seconds(30)) {
            await restoreContainerLifecycles(app, client: containerClient)
        }
        if !recoveryFinished {
            app.logger.warning(
                "[startup] restart recovery did not finish within 30s - starting the event watcher anyway. The container runtime may be unhealthy (see apple/container#1884).")
        }
        // The API is already up; start the watcher whether recovery finished or
        // was abandoned, otherwise native die/start events are dropped.
        Task { await externalEventWatcher.run() }
    }
}

private func restoreContainerLifecycles(_ app: Application, client: any ClientContainerProtocol) async {
    guard let broadcaster = app.storage[EventBroadcasterKey.self] else { return }
    let report = await ContainerRestartRecovery.recover(
        client: client,
        broadcaster: broadcaster,
        dnsServer: app.storage[SocktainerDNSServerKey.self],
        healthManager: app.storage[HealthCheckManagerKey.self],
        enforcePolicies: app.enforcesRestartPolicies,
        logger: app.logger
    )
    app.lifecycle.use(RestartRecoveryShutdown(waiters: report.waitTasks))
    app.logger.notice(
        "restart-recovery: adopted \(report.adopted.count), started \(report.started.count), skipped \(report.skipped.count), failed \(report.failed.count)")
}

private struct RestartRecoveryShutdown: LifecycleHandler {
    let waiters: [Task<Void, Never>]

    func shutdown(_ application: Application) {
        for waiter in waiters { waiter.cancel() }
    }
}
