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

    private static func snapshot(_ status: RuntimeStatus = .running) throws -> ContainerSnapshot {
        try makeContainerSnapshot(nativeId: "top-ctr", ip: "192.168.65.90", network: "default", labels: [:], status: status)
    }

    private struct ExecError: Error, LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private func top(
        status: RuntimeStatus = .running,
        client: ClientContainerProtocol? = nil,
        broadcaster: EventBroadcaster? = nil,
        reference: String = "top-ctr",
        query: String = "",
        result: Result<GuestCommand.Output, any Error> = .success((0, Data(psOutput.utf8), "")),
        calls: Calls = Calls(),
        check: @escaping @Sendable (TestingHTTPResponse) async throws -> Void
    ) async throws {
        let snapshot = try Self.snapshot(status)
        let route = ContainerTopRoute(client: client ?? StaticSnapshotClientMock(snapshot: snapshot)) { _, args in
            await calls.record(args)
            return try result.get()
        }
        try await withApp(configure: { _ in }) { app in
            let regexRouter = app.regexRouter(with: app.logger)
            app.setRegexRouter(regexRouter)
            regexRouter.installMiddleware(on: app)
            app.storage[EventBroadcasterKey.self] = broadcaster
            try app.register(collection: route)
            try await app.testing().test(.GET, "/v1.51/containers/\(reference)/top\(query)") { res async throws in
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

    @Test("a thread row is dropped unless the process row above it was kept, as in moby")
    func parseOrphanThreads() throws {
        let top = try ContainerTopRoute.parse("9\nPID TTY STAT TIME COMMAND\n- - S 0:00 -\n1 ? - 0:00 sleep 300\n")
        #expect(top.Processes.map { $0[0] } == ["1"])
        // A short row has no PID: it is kept, its thread rows are not.
        let short = try ContainerTopRoute.parse("9\nCMD TTY PID\nx ?\n- - -\n")
        #expect(short.Processes == [["x", "?"]])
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
        #expect(throws: Abort.self) {
            try ContainerTopRoute.parse("9\nUSER COMMAND\nroot sleep")
        }
        #expect(throws: Abort.self) {
            try ContainerTopRoute.parse("9\n")
        }
    }

    @Test("ps_args is split into ps arguments, not shell text")
    func psArguments() throws {
        #expect(try ContainerTopRoute.psArguments("aux; rm -rf /") == ["aux;", "rm", "-rf", "/"])
        #expect(try ContainerTopRoute.psArguments("-o pid=PID,args") == ["-o", "pid=PID,args"])
        // Go's `\s` is ASCII only.
        #expect(try ContainerTopRoute.psArguments("-o\u{00A0}user=PID") == ["-o\u{00A0}user=PID"])
    }

    @Test("ps_args renaming another column to PID is refused, as in moby")
    func psArgsRenamePID() async throws {
        let calls = Calls()
        try await top(query: "?ps_args=-o%20user=PID,pid,args", calls: calls) { res in
            #expect(res.status == .internalServerError)
            #expect(res.body.string.contains("specifying \\\"user=PID,pid,args\\\" is not allowed"))
        }
        #expect(await calls.arguments.isEmpty)
    }

    @Test("a non-numeric PID is an error, as in moby")
    func parseBadPID() {
        #expect(throws: Abort.self) {
            try ContainerTopRoute.parse("9\nPID CMD\nabc sleep\n")
        }
    }

    @Test("a combining mark does not join two fields")
    func parseCombiningMark() throws {
        let top = try ContainerTopRoute.parse("9\nPID CMD\n1 \u{301}x\n")
        #expect(top.Processes == [["1", "\u{301}x"]])
    }

    @Test("CRLF ends a row")
    func parseCRLF() throws {
        let top = try ContainerTopRoute.parse("9\r\nPID CMD\r\n1 foo\r\n2 bar\r\n")
        #expect(top.Processes == [["1", "foo"], ["2", "bar"]])
    }

    /// Runs the script with `/bin/sh` against a fake `/proc` and a `PATH` of `tools`.
    private func runFallback(
        tools: [String], fakePS: String? = nil
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("top-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let proc = dir.appendingPathComponent("proc")
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for tool in tools {
            try FileManager.default.createSymbolicLink(atPath: bin.appendingPathComponent(tool).path, withDestinationPath: "/usr/bin/\(tool)")
        }
        if let fakePS {
            let ps = bin.appendingPathComponent("ps")
            try Data("#!/bin/sh\n\(fakePS)\n".utf8).write(to: ps)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ps.path)
        }
        let files: [String: String] = [
            "1/stat": "1 (sh) S 0 1 1 0\n",
            "1/cmdline": "sh\0-c\0sleep 300\nwait\r",
            "2/stat": "2 (k\n x) S 1 0 0 0\n",
            "2/cmdline": "",
            "3/stat": "3 (z) S 1 0 0 0\n",
            "3/cmdline": "\0\0",
        ]
        for (path, content) in files {
            let url = proc.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url)
        }
        let out = dir.appendingPathComponent("out")
        let err = dir.appendingPathComponent("err")
        FileManager.default.createFile(atPath: out.path, contents: nil)
        FileManager.default.createFile(atPath: err.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: out)
        let errHandle = try FileHandle(forWritingTo: err)
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = [
            "-c",
            ContainerTopRoute.script.replacingOccurrences(of: "/proc", with: proc.path), "sh",
        ]
        shell.environment = ["PATH": bin.path]
        shell.standardOutput = outHandle
        shell.standardError = errHandle
        try shell.run()
        shell.waitUntilExit()
        try outHandle.close()
        try errHandle.close()
        return (shell.terminationStatus, try String(contentsOf: out, encoding: .utf8), try String(contentsOf: err, encoding: .utf8))
    }

    @Test("the /proc fallback keeps each process on one line")
    func procFallback() throws {
        let result = try runFallback(tools: ["tr"])
        #expect(result.status == 0)
        let top = try ContainerTopRoute.parse(result.stdout)
        #expect(top.Titles == ["PID", "PPID", "CMD"])
        #expect(top.Processes == [["1", "0", "sh -c sleep 300 wait"], ["2", "1", "[k x]"], ["3", "1", "[z]"]])
    }

    @Test("ps runs as the container's user, not root, and without its rlimits")
    func containerUser() throws {
        var snapshot = try Self.snapshot()
        snapshot.configuration.initProcess.user = .id(uid: 1000, gid: 1000)
        snapshot.configuration.initProcess.rlimits = [.init(limit: "RLIMIT_NPROC", soft: 1, hard: 1)]
        let top = GuestCommand.processConfiguration(
            container: snapshot, script: ContainerTopRoute.script, environment: ContainerTopRoute.environment, asContainerUser: true)
        #expect(top.user == .id(uid: 1000, gid: 1000))
        #expect(top.rlimits.isEmpty)
        #expect(top.environment == ContainerTopRoute.environment)
        #expect(GuestCommand.processConfiguration(container: snapshot, script: "").user == .id(uid: 0, gid: 0))
    }

    @Test("the /proc fallback fails without tr instead of listing nothing")
    func procFallbackWithoutTr() throws {
        let result = try runFallback(tools: [])
        #expect(result.status != 0)
        #expect(result.stderr.contains("tr"))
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
        #expect(await calls.arguments == [["-ef"]])
    }

    @Test("ps_args is passed to ps")
    func psArgs() async throws {
        let calls = Calls()
        try await top(query: "?ps_args=aux", calls: calls) { res in
            #expect(res.status == .ok)
        }
        #expect(await calls.arguments == [["aux"]])
    }

    @Test("empty or blank ps_args fall back to -ef", arguments: ["?ps_args=", "?ps_args=%20%20"])
    func blankPSArgs(query: String) async throws {
        let calls = Calls()
        try await top(query: query, calls: calls) { res in
            #expect(res.status == .ok)
        }
        #expect(await calls.arguments == [["-ef"]])
    }

    @Test("an unknown container is not found")
    func notFound() async throws {
        try await top(client: SequenceClient()) { res in
            #expect(res.status == .notFound)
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
        let broadcaster = EventBroadcaster()
        try await top(broadcaster: broadcaster) { res in
            #expect(res.status == .ok)
        }
        let snapshot = try Self.snapshot()
        #expect(await broadcaster.emittedRecently(id: DockerContainerID.hexId(for: snapshot), action: "top", within: 60))
    }

    @Test("an exec that fails on a stopping container is a conflict")
    func stoppingLaunchFails() async throws {
        try await top(status: .stopping, result: .failure(GuestCommand.Failure.launch(ExecError("gone")))) { res in
            #expect(res.status == .conflict)
        }
    }

    @Test("an exec that fails after the container stopped is a conflict")
    func stoppedAfterLookup() async throws {
        let snapshot = try Self.snapshot()
        try await top(client: SequenceClient([snapshot]), result: .failure(GuestCommand.Failure.launch(ExecError("gone")))) { res in
            #expect(res.status == .conflict)
        }
    }

    @Test("a ps that fails because the container stopped is a conflict")
    func stoppedDuringPS() async throws {
        let snapshot = try Self.snapshot()
        try await top(client: SequenceClient([snapshot]), result: .success((137, Data(), ""))) { res in
            #expect(res.status == .conflict)
        }
    }

    @Test("a top that fails because a stop began is a conflict")
    func stopBeganDuringPS() async throws {
        let results: [Result<GuestCommand.Output, any Error>] = [
            .failure(GuestCommand.Failure.launch(ExecError("refused"))),
            .success((143, Data(), "")),
        ]
        for result in results {
            let client = SequenceClient([try Self.snapshot(), try Self.snapshot(.stopping)])
            try await top(client: client, result: result) { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("the stop race is checked on the container's ID, not the reference")
    func stopRaceUsesID() async throws {
        let snapshot = try Self.snapshot()
        let client = SequenceClient([snapshot, try Self.snapshot(.stopping)])
        try await top(client: client, reference: "top-c", result: .success((143, Data(), ""))) { res in
            #expect(res.status == .conflict)
        }
        #expect(await client.ids == ["top-c", snapshot.id])
    }

    @Test("a failed stop-race lookup keeps the original error")
    func stopRaceLookupFails() async throws {
        struct Lookup: Error {}
        let client = SequenceClient(lookups: [.success(try Self.snapshot()), .failure(Lookup())])
        try await top(client: client, result: .success((1, Data(), "ps: bad option"))) { res in
            #expect(res.status == .internalServerError)
            #expect(res.body.string.contains("ps: ps: bad option"))
        }
    }

    @Test("a stop-race lookup that does not answer keeps the original error in time", .timeLimit(.minutes(1)))
    func stopRaceLookupHangs() async throws {
        let client = SequenceClient([try Self.snapshot()], thenHang: true)
        let start = ContinuousClock.now
        try await top(client: client, result: .failure(GuestCommand.Failure.timedOut(ContainerTopRoute.timeout))) { res in
            #expect(res.status == .internalServerError)
            #expect(res.body.string.contains("did not finish within"))
        }
        #expect(ContinuousClock.now - start < ContainerTopRoute.stopRaceTimeout + .seconds(10))
    }

    @Test("only the first line of a CRLF stderr is reported")
    func psFailsCRLF() async throws {
        try await top(result: .success((1, Data(), "ps: bad option\r\nusage: ps"))) { res in
            #expect(res.status == .internalServerError)
            #expect(!res.body.string.contains("usage"))
        }
    }

    @Test("a ps error on a stopping container is reported, not a conflict")
    func stoppingPSFails() async throws {
        try await top(status: .stopping, result: .success((1, Data(), "error: unknown format"))) { res in
            #expect(res.status == .internalServerError)
            #expect(res.body.string.contains("unknown format"))
        }
    }

    @Test("a stopping container is listed")
    func stopping() async throws {
        try await top(status: .stopping) { res in
            #expect(res.status == .ok)
        }
    }

    @Test("pipe and wait failures are server errors")
    func execFailures() async throws {
        try await top(result: .failure(GuestCommand.Failure.pipes)) { res in
            #expect(res.status == .internalServerError)
        }
        struct Lost: Error {}
        try await top(result: .failure(GuestCommand.Failure.wait(Lost()))) { res in
            #expect(res.status == .internalServerError)
        }
    }

    @Test("too much output and a timeout are server errors")
    func cappedFailures() async throws {
        try await top(result: .failure(GuestCommand.Failure.outputTooLarge(ContainerTopRoute.outputLimit))) { res in
            #expect(res.status == .internalServerError)
            #expect(res.body.string.contains("output exceeded 16777216 bytes"))
        }
        try await top(result: .failure(GuestCommand.Failure.timedOut(ContainerTopRoute.timeout))) { res in
            #expect(res.status == .internalServerError)
            #expect(res.body.string.contains("did not finish within"))
        }
    }

    @Test("a timeout because a stop began is a conflict")
    func stopBeganDuringTimeout() async throws {
        let client = SequenceClient([try Self.snapshot(), try Self.snapshot(.stopping)])
        try await top(client: client, result: .failure(GuestCommand.Failure.timedOut(ContainerTopRoute.timeout))) { res in
            #expect(res.status == .conflict)
        }
    }

    @Test("output up to the limit is kept, more is refused")
    func outputLimit() throws {
        #expect(try GuestCommand.checkLimit(Data(count: 4), 4).count == 4)
        #expect(throws: GuestCommand.Failure.self) {
            try GuestCommand.checkLimit(Data(count: 5), 4)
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
            #expect(res.body.string.contains("ps: ps: unrecognized option"))
            #expect(!res.body.string.contains("usage"))
        }
    }

    @Test("an image without a shell is a server error")
    func launchFails() async throws {
        try await top(result: .failure(GuestCommand.Failure.launch(ExecError("no shell")))) { res in
            #expect(res.status == .internalServerError)
            #expect(res.body.string.contains("no shell"))
            #expect(res.body.string.contains(#"top needs \/bin\/sh"#))
        }
    }
}

/// Returns `lookups` from `getContainer` in turn, then `nil` (or does not answer, with
/// `thenHang`), and records the IDs asked for.
private actor SequenceClient: ClientContainerProtocol {
    private var lookups: [Result<ContainerSnapshot?, any Error>]
    private let thenHang: Bool
    private(set) var ids: [String] = []
    init(_ snapshots: [ContainerSnapshot?] = [], thenHang: Bool = false) {
        lookups = snapshots.map { .success($0) }
        self.thenHang = thenHang
    }
    init(lookups: [Result<ContainerSnapshot?, any Error>]) {
        self.lookups = lookups
        thenHang = false
    }

    func list(showAll: Bool, filters: [String: [String]]) async throws -> [ContainerSnapshot] { [] }
    func getContainer(id: String) async throws -> ContainerSnapshot? {
        ids.append(id)
        if lookups.isEmpty && thenHang { try await Task.sleep(for: .seconds(3600)) }
        return try lookups.isEmpty ? nil : lookups.removeFirst().get()
    }
    nonisolated func enforceContainerRunning(container: ContainerSnapshot) throws {}
    func start(id: String, detachKeys: String?) async throws {}
    func stop(id: String, signal: String?, timeout: Int?) async throws {}
    func restart(id: String, signal: String?, timeout: Int?) async throws {}
    func kill(id: String, signal: String?) async throws {}
    func delete(id: String) async throws {}
    func wait(id: String, condition: ContainerWaitCondition) async throws -> RESTContainerWait { RESTContainerWait(statusCode: 0) }
    func prune(filters: [String: [String]]) async throws -> (deletedContainers: [String], spaceReclaimed: Int64) { ([], 0) }
}
