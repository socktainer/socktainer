import Foundation
import Testing
import Vapor

/// The TCK harness: black-box checks of a Docker-compatible socket (socktainer, or a real dockerd
/// for comparison). Every check goes through `TCK.check` or `TCK.cli`, which assert *and* append
/// one JSON line to `<TCK_OUT>/<TCK_TARGET>.jsonl`, the data `tck/report.html` draws.
///
/// Environment:
/// - `SOCKTAINER_TCK`  set to run the live suites (they are skipped otherwise)
/// - `DOCKER_HOST`     `unix://` socket to test, default `$HOME/.socktainer/container.sock`
/// - `TCK_TARGET`      name of the result file, default `socktainer`
/// - `TCK_IMAGE`       image with a shell used by the checks, default `alpine:latest`
/// - `TCK_OUT`         result directory, default `<repo>/.build/tck`
/// - `TCK_PARTIAL`     set for a filtered run: it is not added to the history
enum TCK {
    static let env = ProcessInfo.processInfo.environment
    static let enabled = env["SOCKTAINER_TCK"] != nil
    static let image = env["TCK_IMAGE"] ?? "alpine:latest"
    static let target = env["TCK_TARGET"] ?? "socktainer"
    static let socket: String = {
        if let host = env["DOCKER_HOST"], host.hasPrefix("unix://") { return String(host.dropFirst(7)) }
        return NSHomeDirectory() + "/.socktainer/container.sock"
    }()
    static let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let outDir = env["TCK_OUT"].map { URL(fileURLWithPath: $0) } ?? repoRoot.appendingPathComponent(".build/tck")
    static let dockerCLI: String? = (env["PATH"] ?? "").split(separator: ":").map { "\($0)/docker" }
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    /// A unique name for a resource a test creates; the `tck-` prefix is what the sweep removes.
    static func name() -> String { "tck-" + UUID().uuidString.prefix(8).lowercased() }
    static let labels = ["tck": "1"]

    // MARK: - HTTP

    private static let http = HTTPClient(
        eventLoopGroupProvider: .singleton,
        configuration: .init(timeout: .init(connect: .seconds(5), read: .seconds(120))))

    struct Reply: Sendable {
        let status: Int
        let data: Data
        /// False for a streamed reply still open when its time was up.
        var ended = true
        /// Response headers, names in lower case.
        var headers: [String: String] = [:]
        var json: JSON { JSON((try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed))) }
        var text: String { String(decoding: data, as: UTF8.self) }
        subscript(key: String) -> JSON { json[key] }
    }

    /// One raw request, not recorded: for setup and cleanup. Checks use `check`.
    static func request(
        _ method: HTTPMethod, _ path: String, query: [String: String] = [:], json: [String: Any]? = nil,
        body: Data? = nil, contentType: String = "application/json", headers extra: [String: String] = [:]
    ) async throws -> Reply {
        var components = URLComponents()
        components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        let queryString = query.isEmpty ? "" : "?" + (components.percentEncodedQuery ?? "")
        let host = socket.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let payload = try json.map { try JSONSerialization.data(withJSONObject: $0) } ?? body
        // Without it the client sends the socket path as Host, which dockerd refuses (400).
        var headers: HTTPHeaders = ["Host": "localhost"]
        if payload != nil { headers.add(name: "Content-Type", value: contentType) }
        for (name, value) in extra { headers.replaceOrAdd(name: name, value: value) }
        let request = try HTTPClient.Request(
            url: "http+unix://\(host)\(path)\(queryString)", method: method, headers: headers,
            body: payload.map { .data($0) })
        let response = try await http.execute(request: request).get()
        return Reply(
            status: Int(response.status.code), data: response.body.map { Data($0.readableBytesView) } ?? Data(),
            headers: Dictionary(response.headers.map { ($0.name.lowercased(), $0.value) }) { first, _ in first })
    }

    /// A request whose reply is a stream that may never end (`/events`, followed logs): reads it
    /// for `seconds`, then returns what arrived. Through `curl`, which reports the status and
    /// the partial body of a reply it gave up on.
    static func stream(
        _ method: HTTPMethod, _ path: String, query: [String: String] = [:], headers: [String: String] = [:], seconds: Int
    ) async throws -> Reply {
        var components = URLComponents()
        components.path = path
        components.queryItems = query.isEmpty ? nil : query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        let result = try await run(
            "/usr/bin/curl",
            ["-s", "-X", method.rawValue, "--unix-socket", socket, "--max-time", "\(seconds)", "-w", "\n%{http_code}"]
                + headers.flatMap { ["-H", "\($0.key): \($0.value)"] } + ["http://localhost\(components.string ?? path)"])
        var lines = result.out.components(separatedBy: "\n")
        let status = Int(lines.popLast() ?? "") ?? 0
        return Reply(status: status, data: Data(lines.joined(separator: "\n").utf8), ended: result.code == 0)
    }

    /// The `filters` query value for `filters`, as the API wants it: a JSON object of string lists.
    static func filters(_ filters: [String: [String]]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: filters, options: .sortedKeys)) ?? Data(), as: UTF8.self)
    }

    // MARK: - Setup (once per run)

    struct Setup: Sendable {
        let isSocktainer: Bool
    }

    /// Runs before the first check: verifies the daemon answers, removes leftovers of a crashed
    /// run, pulls the test image, and starts the result file with the run's metadata.
    static let setup = Task<Setup, Error> {
        guard let ping = try? await request(.GET, "/_ping"), ping.status == 200 else {
            throw Failure("no Docker API answering on \(socket): start socktainer or set DOCKER_HOST")
        }
        let version = try await request(.GET, "/version").json
        let isSocktainer = version["Platform"]["Name"].string == "socktainer"
        try await sweep()
        let pull = try await request(.POST, "/images/create", query: ["fromImage": image])
        guard try await request(.GET, "/images/\(image)/json").status == 200 else {
            throw Failure("cannot pull the test image \(image): \(pull.text.suffix(300))")
        }
        let commit = try? await run("/usr/bin/git", ["-C", repoRoot.path, "rev-parse", "--short", "HEAD"])
        Recorder.shared.start(meta: [
            "meta": true, "target": target, "socktainer": isSocktainer,
            // socktainer's own version is a component: its "Version" is the Docker one it stands for.
            "version": version["Components"].array.first { $0["Name"].string == "socktainer" }?["Version"].string
                ?? version["Version"].string ?? "", "apiVersion": version["ApiVersion"].string ?? "",
            "commit": commit?.out.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            "date": ISO8601DateFormatter().string(from: Date()),
            // What this checkout of socktainer registers: the report's "implemented" figure.
            "registered": CatalogTCK.registered.sorted(),
        ])
        return Setup(isSocktainer: isSocktainer)
    }

    /// Removes every container, network and volume a previous run left behind.
    static func sweep() async throws {
        let filters = ["filters": #"{"label":["tck=1"]}"#]
        for container in try await request(.GET, "/containers/json", query: filters.merging(["all": "true"]) { a, _ in a }).json.array {
            _ = try await request(.DELETE, "/containers/\(container["Id"].string ?? "")", query: ["force": "true", "v": "true"])
        }
        for network in try await request(.GET, "/networks", query: filters).json.array {
            _ = try await request(.DELETE, "/networks/\(network["Id"].string ?? "")")
        }
        for volume in try await request(.GET, "/volumes", query: filters).json["Volumes"].array {
            _ = try await request(.DELETE, "/volumes/\(volume["Name"].string ?? "")", query: ["force": "true"])
        }
    }

    // MARK: - Checks

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// One API check: `method pattern` (its `{…}` placeholders filled from `args`, in order) must
    /// answer `expect`, and `verify`, when given, must return true for the reply
    /// (`$0["Id"].string != nil`, `$0.text.contains(…)`).
    ///
    /// - `streamSeconds`: for a reply that is an endless stream: read it that long (see `stream`).
    /// - `apiVersion`: prefixes the path with `/v<version>`, as Docker clients do.
    /// - `knownIssue`: a reference (`"#123"`) for a check known to fail: it is recorded as `xfail`
    ///   without failing the run, and flagged when it starts passing.
    /// - `socktainerOnly`: the expectation is socktainer's own behaviour (a stub status…), so the
    ///   check is skipped against another engine.
    ///
    /// Returns the reply so a test can chain on it (an id to reuse…).
    @discardableResult
    static func check(
        _ id: String, _ method: HTTPMethod, _ pattern: String, _ args: String...,
        query: [String: String] = [:], json: [String: Any]? = nil, body: Data? = nil,
        contentType: String = "application/json", headers: [String: String] = [:], apiVersion: String? = nil, streamSeconds: Int? = nil, expect: Int = 200,
        knownIssue: String? = nil, socktainerOnly: Bool = false, sourceLocation: SourceLocation = #_sourceLocation,
        verify: (Reply) throws -> Bool = { _ in true }
    ) async throws -> Reply {
        var path = (apiVersion.map { "/v\($0)" } ?? "") + pattern
        for arg in args {
            guard let placeholder = path.range(of: #"\{[^}]+\}"#, options: .regularExpression) else { break }
            path.replaceSubrange(placeholder, with: arg)
        }
        let endpoint = "\(method.rawValue) \(pattern)"
        // What the check exercises, for the report's depth figures.
        let filterKeys = JSON(query["filters"].flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }).keys.sorted()
        var record: [String: Any] = ["id": id, "endpoints": [endpoint], "expected": expect, "query": query.keys.sorted(), "filters": filterKeys]
        // A misspelt parameter would be ignored by the engine and the check would pass for nothing.
        // (A 400 check may send an unknown one on purpose.)
        if expect != 400, let known = CatalogTCK.parameters[endpoint] {
            let unknown = Set(query.keys).subtracting(known.query).union(Set(filterKeys).subtracting(known.filters))
            if !unknown.isEmpty {
                Issue.record("\(id) \(endpoint): not parameters of this endpoint in the Docker API: \(unknown.sorted())", sourceLocation: sourceLocation)
            }
        }
        let isSocktainer = try await setup.value.isSocktainer
        let knownIssue = isSocktainer ? knownIssue : nil  // a mark on socktainer's behaviour, not the reference's
        if !isSocktainer && socktainerOnly {
            Recorder.shared.append(record.merging(["outcome": "skip", "message": "socktainer only"]) { a, _ in a })
            return Reply(status: 0, data: Data())
        }

        let started = Date()
        var reply = Reply(status: 0, data: Data())
        var message: String?
        do {
            if let streamSeconds {
                reply = try await stream(method, path, query: query, headers: headers, seconds: streamSeconds)
            } else {
                reply = try await request(method, path, query: query, json: json, body: body, contentType: contentType, headers: headers)
            }
            if reply.status != expect {
                message = "expected \(expect), got \(reply.status): \(reply.text.prefix(300))"
            } else if try !verify(reply) {
                message = "unexpected body: \(reply.text.prefix(600))"
            }
        } catch {
            message = "\(error)"
        }
        record["status"] = reply.status
        // A few headers clients rely on count as part of the answer's shape.
        record["shape"] = reply.json.shape + shapeHeaders.filter { reply.headers[$0] != nil }.map { "#header:\($0)" }
        record["ms"] = Int(Date().timeIntervalSince(started) * 1000)
        finish(id: id, what: "\(method.rawValue) \(path)", record: record, message: message, knownIssue: knownIssue, sourceLocation)
        return reply
    }

    /// One Docker CLI check, for what a plain request cannot assert (hijacked streams, exit
    /// codes): `docker <args>` must exit with `expectExit` and satisfy `verify(stdout, stderr)`.
    /// `covers` names the endpoints the command exercises, as `"METHOD pattern"`, and `uses` the
    /// query parameters it is known to send to them.
    @discardableResult
    static func cli(
        _ id: String, covers: [String], uses: [String] = [], _ args: [String], stdin: Data? = nil, expectExit: Int32 = 0,
        knownIssue: String? = nil, sourceLocation: SourceLocation = #_sourceLocation,
        verify: (String, String) -> Bool = { _, _ in true }
    ) async throws -> ProcessResult {
        let knownIssue = try await setup.value.isSocktainer ? knownIssue : nil
        let started = Date()
        var result = ProcessResult(code: -1, out: "", err: "")
        var message: String?
        do {
            result = try await docker(args, stdin: stdin)
            if result.code != expectExit {
                message = "expected exit \(expectExit), got \(result.code): \(result.err.prefix(300))"
            } else if !verify(result.out, result.err) {
                message = "unexpected output: out=\(result.out.prefix(300)) err=\(result.err.prefix(300))"
            }
        } catch {
            message = "\(error)"
        }
        let record: [String: Any] = [
            "id": id, "endpoints": covers, "expected": Int(expectExit), "status": Int(result.code),
            "shape": [String](), "ms": Int(Date().timeIntervalSince(started) * 1000), "cli": "docker " + args.joined(separator: " "),
            "query": uses,
        ]
        finish(id: id, what: "docker " + args.joined(separator: " "), record: record, message: message, knownIssue: knownIssue, sourceLocation)
        return result
    }

    /// Headers that are part of one endpoint's answer. Those every reply carries (Api-Version,
    /// Ostype) have checks of their own: in the shape they would make every answer differ at once.
    static let shapeHeaders = ["x-docker-container-path-stat"]

    private static func finish(
        id: String, what: String, record: [String: Any], message: String?, knownIssue: String?, _ sourceLocation: SourceLocation
    ) {
        var record = record
        record["message"] = message
        record["knownIssue"] = knownIssue
        if let knownIssue {
            record["outcome"] = message == nil ? "xpass" : "xfail"
            // Reports "known issue was not recorded" when the check passes: time to drop the mark.
            withKnownIssue("\(id) \(what): \(knownIssue)", sourceLocation: sourceLocation) {
                if let message { Issue.record("\(id) \(what): \(message)", sourceLocation: sourceLocation) }
            }
        } else {
            record["outcome"] = message == nil ? "pass" : "fail"
            if let message { Issue.record("\(id) \(what): \(message)", sourceLocation: sourceLocation) }
        }
        Recorder.shared.append(record)
    }

    // MARK: - Processes

    struct ProcessResult: Sendable {
        let code: Int32
        let out: String
        let err: String
    }

    static func docker(_ args: [String], stdin: Data? = nil) async throws -> ProcessResult {
        guard let dockerCLI else { throw Failure("docker CLI not found in PATH") }
        return try await run(dockerCLI, args, stdin: stdin, environment: ["DOCKER_HOST": "unix://\(socket)"])
    }

    /// Runs a command to completion without blocking a thread. Its streams go through files, so
    /// no output size can deadlock it.
    static func run(
        _ executable: String, _ args: [String], stdin: Data? = nil, environment: [String: String] = [:]
    ) async throws -> ProcessResult {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("tck-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let files = ["in", "out", "err"].map { scratch.appendingPathComponent($0) }
        for file in files { try (file == files[0] ? stdin ?? Data() : Data()).write(to: file) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.environment = env.merging(environment) { _, new in new }
        process.standardInput = try FileHandle(forReadingFrom: files[0])
        process.standardOutput = try FileHandle(forWritingTo: files[1])
        process.standardError = try FileHandle(forWritingTo: files[2])
        let code: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        return ProcessResult(
            code: code, out: String(decoding: try Data(contentsOf: files[1]), as: UTF8.self),
            err: String(decoding: try Data(contentsOf: files[2]), as: UTF8.self))
    }

    // MARK: - Resources

    /// A tar of the given files (name → content): a build context, or an archive to upload.
    static func tar(_ files: [String: String]) async throws -> Data {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (file, content) in files { try Data(content.utf8).write(to: directory.appendingPathComponent(file)) }
        let archive = directory.appendingPathComponent(".context.tar")
        // No macOS metadata in the archive: dockerd cannot restore com.apple.* attributes.
        _ = try await run(
            "/usr/bin/tar", ["--no-xattrs", "-cf", archive.path, "-C", directory.path] + files.keys.sorted(),
            environment: ["COPYFILE_DISABLE": "1"])
        return try Data(contentsOf: archive)
    }

    /// Creates a container from the test image, runs `body` with its id, then removes it
    /// whatever happened.
    static func withContainer(
        cmd: [String] = ["sleep", "300"], start: Bool = true, config: [String: Any] = [:],
        _ body: (String) async throws -> Void
    ) async throws {
        _ = try await setup.value
        let spec: [String: Any] = ["Image": image, "Cmd": cmd, "Labels": labels]
        let created = try await request(
            .POST, "/containers/create", query: ["name": name()], json: spec.merging(config) { _, new in new })
        guard created.status == 201, let id = created.json["Id"].string else {
            throw Failure("cannot create a container: \(created.status) \(created.text.prefix(300))")
        }
        do {
            if start {
                let started = try await request(.POST, "/containers/\(id)/start")
                guard started.status == 204 else { throw Failure("cannot start the container: \(started.status) \(started.text.prefix(300))") }
            }
            try await body(id)
        } catch {
            _ = try? await request(.DELETE, "/containers/\(id)", query: ["force": "true", "v": "true"])
            throw error
        }
        _ = try? await request(.DELETE, "/containers/\(id)", query: ["force": "true", "v": "true"])
    }

    /// Collects what a test creates and removes it afterwards, last created first, whatever happened.
    final class Trash: @unchecked Sendable {
        private var items: [(HTTPMethod, String, [String: String])] = []
        func callAsFunction(_ path: String, query: [String: String] = [:], method: HTTPMethod = .DELETE) {
            items.append((method, path, query))
        }
        fileprivate func empty() async {
            for (method, path, query) in items.reversed() { _ = try? await TCK.request(method, path, query: query) }
        }
    }

    static func cleaningUp(_ body: (Trash) async throws -> Void) async throws {
        _ = try await setup.value
        let trash = Trash()
        do { try await body(trash) } catch {
            await trash.empty()
            throw error
        }
        await trash.empty()
    }

    /// Creates a container (not started) that `trash` will remove, and returns its id.
    static func create(_ trash: Trash, name: String = name(), _ config: [String: Any]) async throws -> String {
        var config = config
        config["Labels"] = labels.merging(config["Labels"] as? [String: String] ?? [:]) { _, new in new }
        if config["Image"] == nil { config["Image"] = image }
        let created = try await request(.POST, "/containers/create", query: ["name": name], json: config)
        guard created.status == 201, let id = created["Id"].string else {
            throw Failure("cannot create a container: \(created.status) \(created.text.prefix(300))")
        }
        trash("/containers/\(id)", query: ["force": "true", "v": "true"])
        return id
    }

    /// Runs a command in a running container and returns its exit code: how a check looks inside
    /// a container without a client.
    static func execExit(_ container: String, _ command: String) async throws -> Int? {
        let exec = try await request(.POST, "/containers/\(container)/exec", json: ["Cmd": ["sh", "-c", command]])["Id"].string ?? "tck-none"
        _ = try await request(.POST, "/exec/\(exec)/start", json: ["Detach": true])
        var code: Int?
        _ = try await eventually {
            let state = try await request(.GET, "/exec/\(exec)/json")
            code = state["ExitCode"].int
            return state["Running"].bool == false && code != nil
        }
        return code
    }

    /// Polls `condition` until it holds or `seconds` elapse; returns whether it held.
    static func eventually(seconds: Double = 20, _ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try await condition()
    }
}

// MARK: - JSON

/// A JSON value read by path, so a check can say `$0["State"]["Running"].bool == true`.
struct JSON: @unchecked Sendable {
    let raw: Any?
    init(_ raw: Any?) { self.raw = raw is NSNull ? nil : raw }

    subscript(key: String) -> JSON { JSON((raw as? [String: Any])?[key]) }
    subscript(index: Int) -> JSON {
        let items = raw as? [Any] ?? []
        return JSON(items.indices.contains(index) ? items[index] : nil)
    }
    var exists: Bool { raw != nil }
    var string: String? { raw as? String }
    var int: Int? { isBool ? nil : (raw as? NSNumber)?.intValue }
    var bool: Bool? { isBool ? (raw as? NSNumber)?.boolValue : nil }
    var array: [JSON] { (raw as? [Any] ?? []).map(JSON.init) }
    var keys: [String] { (raw as? [String: Any]).map { Array($0.keys) } ?? [] }
    private var isBool: Bool { (raw as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false }

    /// The body's structure without its values: sorted `path:type` entries. Two engines answer
    /// alike when these match, whatever the ids, names and dates of the run.
    var shape: [String] {
        var paths = Set<String>()
        func walk(_ value: Any?, _ path: String) {
            switch value {
            case let object as [String: Any]:
                if object.isEmpty { paths.insert("\(path):object") }
                for (key, child) in object { walk(child, "\(path).\(JSON.generic(key))") }
            case let list as [Any]:
                if list.isEmpty { paths.insert("\(path):array") }
                for child in list { walk(child, "\(path)[]") }
            case is String: paths.insert("\(path):string")
            case let number as NSNumber:
                paths.insert("\(path):\(CFGetTypeID(number) == CFBooleanGetTypeID() ? "bool" : "number")")
            default: paths.insert("\(path):null")
            }
        }
        if raw != nil { walk(raw, "") }
        return paths.sorted()
    }

    /// Keys that are data rather than schema (a container id, a resource named by the run)
    /// would make every shape unique: fold them.
    private static func generic(_ key: String) -> String {
        if key.range(of: "^(sha256:)?[0-9a-f]{64}$", options: .regularExpression) != nil { return "<id>" }
        return key.replacingOccurrences(of: "tck-[0-9a-f]{8}", with: "tck-*", options: .regularExpression)
    }
}

// MARK: - Recorder

/// Appends the run's records to `<target>.jsonl`, and on exit one line to `history.jsonl`.
final class Recorder: @unchecked Sendable {
    static let shared = Recorder()
    private let lock = NSLock()
    private var meta: [String: Any] = [:]
    private var outcomes: [String: [String]] = [:]
    private var file: URL { TCK.outDir.appendingPathComponent("\(TCK.target).jsonl") }

    func start(meta: [String: Any]) {
        lock.withLock {
            self.meta = meta
            try? FileManager.default.createDirectory(at: TCK.outDir, withIntermediateDirectories: true)
            try? Data().write(to: file)
        }
        append(meta)
        atexit { Recorder.shared.appendToHistory() }
    }

    func append(_ record: [String: Any]) {
        var record = record
        // A short signature of status + shape: what the history keeps to compute parity later.
        if let id = record["id"] as? String, let outcome = record["outcome"] as? String {
            let signature = "\(record["status"] ?? "")|" + ((record["shape"] as? [String]) ?? []).joined(separator: ",")
            record["sig"] = String(signature.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }, radix: 16)
            lock.withLock { outcomes[id] = [outcome, record["sig"] as? String ?? ""] }
        }
        write(record, to: file)
    }

    private func appendToHistory() {
        guard TCK.env["TCK_PARTIAL"] == nil else { return }
        let line = lock.withLock { meta.merging(["checks": outcomes]) { a, _ in a } }
        write(line.filter { $0.key != "meta" }, to: TCK.outDir.appendingPathComponent("history.jsonl"))
    }

    private func write(_ object: [String: Any], to url: URL) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        lock.withLock {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }
}
