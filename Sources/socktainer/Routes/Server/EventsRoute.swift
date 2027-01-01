import ContainerAPIClient
import NIOCore
import Vapor

struct EventsRoute: RouteCollection {
    let client: ClientHealthCheckProtocol
    func boot(routes: RoutesBuilder) throws {
        try routes.registerVersionedRoute(.GET, pattern: "/events", use: EventsRoute.handler(client: client))
    }

}

extension EventsRoute {
    static func handler(client: ClientHealthCheckProtocol) -> @Sendable (Request) async throws -> Response {
        { req in

            guard let broadcaster = req.application.storage[EventBroadcasterKey.self] else {
                throw Abort(.internalServerError, reason: "EventBroadcaster not configured")
            }
            let filter = try DockerEventFilter(req.query[String.self, at: "filters"])
            let stream = await broadcaster.stream()

            let response = Response(status: .ok)
            response.headers.add(name: .contentType, value: "application/json")

            response.body = .init(asyncStream: { writer in
                // Vapor queues a streaming response's head without flushing it,
                // so nothing reaches the client until the first event. Docker
                // flushes the headers right away, and clients wait on them:
                // `docker stats` (no arguments) blocks until its events
                // subscription is established. An empty write flushes the head
                // without framing a chunk, which would end the stream.
                do {
                    try await writer.write(.buffer(req.application.allocator.buffer(capacity: 0)))
                } catch {
                    // The client is already gone. End the response now, and drop
                    // the subscription by returning, instead of holding it until
                    // the next event's write fails. Writing .end rather than
                    // rethrowing: Vapor asserts if the writer is released without it.
                    _ = try? await writer.write(.end)
                    return
                }
                // A client that left is noticed when writing the next event it asked for.
                for await event in stream where filter.includes(event) {
                    if let json = try? JSONEncoder().encode(event) {
                        var buffer = req.application.allocator.buffer(capacity: json.count + 1)
                        buffer.writeBytes(json)
                        buffer.writeString("\n")
                        do {
                            try await writer.write(.buffer(buffer))
                        } catch is IOError {
                            req.logger.debug("Client disconnected (broken pipe)")
                            break
                        } catch let error as ChannelError where error == .ioOnClosedChannel {
                            req.logger.debug("Client disconnected (closed channel)")
                            break
                        } catch {
                            req.logger.warning("\(event) raised '\(error)'")
                        }
                    }
                }
                _ = try? await writer.write(.end)
            })

            return response

        }
    }
}
