import ContainerPersistence
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

@Suite("ImagesGetRoute")
struct ImagesGetRouteTests {
    @Test("save refuses repeated platforms, as moby does")
    func rejectsRepeatedPlatform() async throws {
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: ImagesGetRoute(client: ClientImageService(containerSystemConfig: ContainerSystemConfig())))

            try await app.testing().test(.GET, "/v1.51/images/alpine/get?platform=linux/amd64&platform=linux/arm64") { res async in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("multiple platform parameters not supported"), "\(res.body.string)")
            }
        }
    }
}
