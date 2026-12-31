import ContainerResource
import Vapor

struct ContainerRestartRoute: RouteCollection {
    let client: ClientContainerProtocol
    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.POST, pattern: "/containers/{id}/restart", use: ContainerRestartRoute.handler(client: client))
    }
}

struct ContainerRestartQuery: Content {
    let signal: String?
    let t: Int?/// Number of seconds to wait before killing the container
}

extension ContainerRestartRoute {
    static func handler(client: ClientContainerProtocol) -> @Sendable (Request) async throws -> HTTPStatus {
        { req in
            guard let id = req.parameters.get("id") else {
                throw Abort(.badRequest, reason: "Missing container ID")
            }

            let query = try req.query.decode(ContainerRestartQuery.self)
            let signal = query.signal
            let timeout = query.t

            // Failed-start handling needs the snapshot, so a failed lookup fails the restart.
            let found: ContainerSnapshot?
            do {
                found = try await client.getContainer(id: id)
            } catch ClientContainerError.notFound {
                throw Abort(.notFound, reason: "No such container: \(id)")
            } catch ClientContainerError.ambiguousId(let reference, let matches) {
                let matchList = matches.joined(separator: ", ")
                throw Abort(.badRequest, reason: "ambiguous container reference \(reference): matches \(matchList)")
            } catch {
                throw Abort(.internalServerError, reason: "Failed to restart container: \(error)")
            }

            guard let snapshot = found else {
                throw Abort(.notFound, reason: "No such container: \(id)")
            }
            // The canonical 64-char Docker id, for events too: clients correlate them by it.
            let hexId = DockerContainerID.hexId(for: snapshot)

            let generation: Int
            do {
                generation = try await client.restartRun(id: snapshot.id, hexId: hexId, signal: signal, timeout: timeout)
            } catch ClientContainerError.notFound {
                throw Abort(.notFound, reason: "No such container: \(id)")
            } catch ClientContainerError.startFailed(let error, let stopped, let codeGeneration) {
                req.logger.error("Failed to restart container \(id): \(error)")
                // Handled like a failed `/start`, as moby does.
                await ContainerStartRoute.handleFailedStart(
                    container: snapshot, codeGeneration: codeGeneration, client: client, stoppedRun: stopped, req: req)
                if case ClientContainerError.notFound = error {
                    // Removed while restarting, e.g. by a failed pre-start rebuild.
                    throw Abort(.notFound, reason: "No such container: \(id)")
                }
                throw Abort(.internalServerError, reason: ContainerStartRoute.startFailureReason(error, action: "restart"))
            } catch {
                req.logger.error("Failed to restart container \(id): \(error)")
                throw Abort(.internalServerError, reason: "Failed to restart container: \(error)")
            }

            // The restart started a new run of the container. A `die` is claimed per run and the
            // claim is never handed back, so without opening one here the restarted container's
            // exit would find the previous run's claim held and go unreported.
            let runEpoch = await DieEventOwnership.shared.beginRestartedRun(id: snapshot.id)

            let broadcaster = req.application.storage[EventBroadcasterKey.self]!
            let event = DockerEvent.simpleEvent(
                id: hexId,
                type: "container",
                status: "restart",
                image: snapshot.configuration.image.reference,
                name: snapshot.id,
                labels: LabelNormalization.restore(snapshot.configuration.labels)
            )
            await broadcaster.broadcast(event)

            // Re-arm restart-policy enforcement the same way /start does — otherwise a
            // manually-restarted container has no observer watching its next exit.
            let dnsServer = req.application.storage[SocktainerDNSServerKey.self]
            let healthManager = req.application.storage[HealthCheckManagerKey.self]
            let restartedSnapshot = await ContainerStartRoute.performPostStartSetup(
                nativeId: snapshot.id, hexId: hexId, client: client, dnsServer: dnsServer, healthManager: healthManager, logger: req.logger
            )
            let restarted = restartedSnapshot ?? snapshot
            await ContainerStartRoute.armRestartObserver(
                nativeId: restarted.id,
                eventId: hexId,
                image: restarted.configuration.image.reference,
                name: restarted.id,
                labels: LabelNormalization.restore(restarted.configuration.labels),
                ip: ContainerStartRoute.dnsAttachmentIP(in: restartedSnapshot),
                refreshCache: restartedSnapshot != nil,
                // The container may be the default instance's, whose policy is not this one's to enforce.
                restartPolicy: req.application.enforcesRestartPolicies ? RestartPolicyManager.decode(from: restarted.configuration.labels) : nil,
                generation: generation,
                runEpoch: runEpoch,
                broadcaster: broadcaster,
                dnsServer: dnsServer,
                healthManager: healthManager,
                client: client,
                logger: req.logger
            )

            return .noContent
        }
    }
}
