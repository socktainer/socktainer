import Vapor

/// dockerd sets these headers on every reply, errors included. Clients read `Api-Version` and
/// `Ostype` from `/_ping` to negotiate the API version and learn the daemon's OS, and some read
/// `Api-Version` off whatever reply they have at hand.
///
/// Installed outermost, around `DockerErrorMiddleware`, so that the error replies it renders
/// carry them too. An error that is rethrown (a cancelled request) has no reply to mark.
struct DockerVersionHeadersMiddleware: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        let response = try await next.respond(to: request)
        response.headers.replaceOrAdd(name: "Api-Version", value: getDockerEngineApiMaxVersion())
        response.headers.replaceOrAdd(name: "Docker-Experimental", value: "false")
        // The containers are Linux ones, whatever the host: what dockerd in a VM says too.
        response.headers.replaceOrAdd(name: "Ostype", value: "linux")
        return response
    }
}
