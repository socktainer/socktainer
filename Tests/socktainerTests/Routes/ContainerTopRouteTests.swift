import ContainerAPIClient
import ContainerResource
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import socktainer

@Suite("ContainerTopRoute")
struct ContainerTopRouteTests {
    static let psOutput = """
        42
        UID   PID  PPID  C STIME TTY  TIME     CMD
        root    1     0  0 10:00 ?    00:00:00 sleep 300
        root    7     0  0 10:01 ?    00:00:00 sh -c while true; do sleep 1; done
        root   42     0  0 10:02 ?    00:00:00 ps -ef

        """

    actor Calls {
        var arguments: [[String]] = []
        func record(_ args: [String]) { arguments.append(args) }
    }

    private func top(
        status: RuntimeStatus = .running,
        query: String = "",
        result: Result<(exitCode: Int32, stdout: Data, stderr: String), any Error> = .success((0, Data(psOutput.utf8), "")),
        calls: Calls = Calls(),
        check: @escaping @Sendable (TestingHTTPResponse) async throws -> Void
    ) async throws {
        let snapshot = try makeContainerSnapshot(nativeId: "top-ctr", ip: "192.168.65.90", network: "default", labels: [:], status: status)
        let route = ContainerTopRoute(client: StaticSnapshotClientMock(snapshot: snapshot)) { _, args in
            await calls.record(args)
            return try result.get()
        }
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: route)
            try await app.testing().test(.GET, "/v1.51/containers/top-ctr/top\(query)") { res async throws in
                try await check(res)
            }
        }
    }

    @Test("parse splits columns, keeps the command whole and drops the ps row")
    func parse() throws {
        let top = try ContainerTopRoute.parse(Self.psOutput)
        #expect(top.Titles == ["UID", "PID", "PPID", "C", "STIME", "TTY", "TIME", "CMD"])
        #expect(top.Processes.count == 2)
        #expect(top.Processes[0].last == "sleep 300")
        #expect(top.Processes[1].last == "sh -c while true; do sleep 1; done")
    }

    @Test("thread rows follow their process, and the ps thread rows are dropped")
    func parseThreads() throws {
        let top = try ContainerTopRoute.parse("9\nPID TTY STAT TIME COMMAND\n1 ? - 0:00 sleep 300\n- - S 0:00 -\n9 ? - 0:00 ps m\n- - R 0:00 -\n")
        #expect(top.Processes.map { $0[0] } == ["1", "-"])
    }

    @Test("busybox ps output parses")
    func parseBusybox() throws {
        let top = try ContainerTopRoute.parse("9\nPID   USER     TIME  COMMAND\n    1 root      0:00 sleep 300\n    9 root      0:00 ps -ef\n")
        #expect(top.Titles == ["PID", "USER", "TIME", "COMMAND"])
        #expect(top.Processes == [["1", "root", "0:00", "sleep 300"]])
    }

    @Test("non-ASCII spaces stay inside a command")
    func parseUnicodeSpace() throws {
        let top = try ContainerTopRoute.parse("9\nPID CMD\n1 echo a\u{00A0}b\n")
        #expect(top.Processes == [["1", "echo a\u{00A0}b"]])
    }

    @Test("parse fails without a PID column or without output")
    func parseWithoutPID() {
        #expect(throws: ContainerTopRoute.PSOutputError.self) {
            try ContainerTopRoute.parse("9\nUSER COMMAND\nroot sleep")
        }
        #expect(throws: ContainerTopRoute.PSOutputError.self) {
            try ContainerTopRoute.parse("9\n")
        }
    }

    @Test("ps arguments reach ps as positional parameters, not shell text")
    func shellArguments() {
        #expect(ContainerTopRoute.shellArguments(psArgs: "aux; rm -rf /") == ["-c", ContainerTopRoute.script, "sh", "aux;", "rm", "-rf", "/"])
    }

    @Test("a running container lists its processes with ps -ef by default")
    func runningContainer() async throws {
        let calls = Calls()
        try await top(calls: calls) { res in
            #expect(res.status == .ok)
            let body = try res.content.decode(RESTContainerTop.self)
            #expect(body.Titles.contains("PID"))
            #expect(body.Processes.map { $0[1] } == ["1", "7"])
        }
        #expect(await calls.arguments == [ContainerTopRoute.shellArguments(psArgs: "-ef")])
    }

    @Test("ps_args is passed to ps")
    func psArgs() async throws {
        let calls = Calls()
        try await top(query: "?ps_args=aux", calls: calls) { res in
            #expect(res.status == .ok)
        }
        #expect(await calls.arguments.first?.suffix(1) == ["aux"])
    }

    @Test("empty or blank ps_args fall back to -ef", arguments: ["?ps_args=", "?ps_args=%20%20"])
    func blankPSArgs(query: String) async throws {
        let calls = Calls()
        try await top(query: query, calls: calls) { res in
            #expect(res.status == .ok)
        }
        #expect(await calls.arguments == [ContainerTopRoute.shellArguments(psArgs: "-ef")])
    }

    @Test("an unknown container is not found")
    func notFound() async throws {
        let route = ContainerTopRoute(client: MissingContainerClient()) { _, _ in (0, Data(), "") }
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            try app.register(collection: route)
            try await app.testing().test(.GET, "/v1.51/containers/nope/top") { res async in
                #expect(res.status == .notFound)
            }
        }
    }

    @Test("ps output without a PID column is a server error")
    func noPIDColumn() async throws {
        try await top(result: .success((0, Data("9\nUSER CMD\nroot sleep\n".utf8), ""))) { res in
            #expect(res.status == .internalServerError)
            #expect(res.body.string.contains("Couldn't find PID field"))
        }
    }

    @Test("a failing ps without stderr reports its exit status")
    func psFailsSilently() async throws {
        try await top(result: .success((2, Data("9\n".utf8), ""))) { res in
            #expect(res.status == .internalServerError)
            #expect(res.body.string.contains("ps: exit status 2"))
        }
    }

    @Test("a successful top emits a top event")
    func topEvent() async throws {
        let snapshot = try makeContainerSnapshot(nativeId: "top-ev", ip: "192.168.65.91", network: "default", labels: [:], status: .running)
        let broadcaster = EventBroadcaster()
        let route = ContainerTopRoute(client: StaticSnapshotClientMock(snapshot: snapshot)) { _, _ in (0, Data(Self.psOutput.utf8), "") }
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = broadcaster
            try app.register(collection: route)
            try await app.testing().test(.GET, "/v1.51/containers/top-ev/top") { res async in
                #expect(res.status == .ok)
            }
        }
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: snapshot), action: "top", within: 60))
    }

    @Test("a stopping container is listed")
    func stopping() async throws {
        try await top(status: .stopping) { res in
            #expect(res.status == .ok)
        }
    }

    @Test("pipe and wait failures are server errors")
    func execFailures() async throws {
        try await top(result: .failure(GuestCommand.PipeFailure())) { res in
            #expect(res.status == .internalServerError)
        }
        struct Lost: Error {}
        try await top(result: .failure(GuestCommand.WaitFailure(underlying: Lost()))) { res in
            #expect(res.status == .internalServerError)
        }
    }

    @Test("a stopped container is a conflict")
    func notRunning() async throws {
        try await top(status: .stopped) { res in
            #expect(res.status == .conflict)
        }
    }

    @Test("a failing ps is a server error carrying its stderr")
    func psFails() async throws {
        try await top(result: .success((1, Data(), "ps: unrecognized option\nusage: ps"))) { res in
            #expect(res.status == .internalServerError)
            #expect(res.body.string.contains("unrecognized option"))
            #expect(!res.body.string.contains("usage"))
        }
    }

    @Test("an image without a shell is a server error")
    func launchFails() async throws {
        try await top(result: .failure(GuestCommand.LaunchFailure(message: "no shell"))) { res in
            #expect(res.status == .internalServerError)
            #expect(res.body.string.contains("no shell"))
        }
    }
}

private struct MissingContainerClient: ClientContainerProtocol {
    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [] }
    func getContainer(id: String) async throws -> ContainerSnapshot? { nil }
    func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {}
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait { RESTContainerWait(statusCode: 0) }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) { ([], 0) }
}
