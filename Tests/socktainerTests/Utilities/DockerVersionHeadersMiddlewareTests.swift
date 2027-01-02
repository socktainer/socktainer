import Testing
import Vapor
import VaporTesting

@testable import socktainer

/// Every reply carries the headers dockerd sets: `Api-Version`, `Docker-Experimental`, `Ostype`
/// (issue #629). Clients negotiate the API version from them.
struct DockerVersionHeadersMiddlewareTests {
    private func withHeaders(_ test: @escaping (Application) async throws -> Void) async throws {
        try await withApp(configure: { _ in }) { app in
            // Same order as configure(_:): the headers middleware ends up outermost.
            app.middleware.use(DockerErrorMiddleware(), at: .beginning)
            app.middleware.use(DockerVersionHeadersMiddleware(), at: .beginning)
            app.get("ok") { _ in "fine" }
            app.get("refused") { _ -> String in throw Abort(.conflict, reason: "no") }
            app.get("own") { _ -> Response in
                let response = Response(status: .ok)
                response.headers.add(name: "Api-Version", value: "0.1")
                return response
            }
            try await test(app)
        }
    }

    @Test func aReplyCarriesTheHeaders() async throws {
        try await withHeaders { app in
            try await app.testing().test(.GET, "/ok") { res async in
                #expect(res.headers.first(name: "Api-Version") == getDockerEngineApiMaxVersion())
                #expect(res.headers.first(name: "Docker-Experimental") == "false")
                #expect(res.headers.first(name: "Ostype") == "linux")
            }
        }
    }

    @Test func anErrorReplyCarriesThemToo() async throws {
        try await withHeaders { app in
            try await app.testing().test(.GET, "/refused") { res async in
                #expect(res.status == .conflict)
                #expect(res.headers.first(name: "Api-Version") == getDockerEngineApiMaxVersion())
                #expect(res.headers.first(name: "Ostype") == "linux")
            }
            try await app.testing().test(.GET, "/no-such-route") { res async in
                #expect(res.status == .notFound)
                #expect(res.headers.first(name: "Api-Version") == getDockerEngineApiMaxVersion())
            }
        }
    }

    @Test func aHeaderIsNeverSentTwice() async throws {
        try await withHeaders { app in
            try await app.testing().test(.GET, "/own") { res async in
                #expect(res.headers["Api-Version"] == [getDockerEngineApiMaxVersion()])
            }
        }
    }
}
