import Foundation
import Testing

/// The query parameters that change what an endpoint does, each shown to have its effect.
@Suite(.enabled(if: TCK.enabled), .serialized, .timeLimit(.minutes(10)))
struct ParametersTCK {
    @Test func logs() async throws {
        try await TCK.withContainer(cmd: ["sh", "-c", "for i in 1 2 3 4 5; do echo line$i; done; sleep 300"]) { id in
            _ = try await TCK.eventually {
                try await TCK.request(.GET, "/containers/\(id)/logs", query: ["stdout": "true"]).text.contains("line5")
            }
            let out = ["stdout": "true"]
            try await TCK.check("PRM-001", .GET, "/containers/{id}/logs", id, query: out.merging(["tail": "2"]) { a, _ in a }) {
                $0.text.contains("line4") && $0.text.contains("line5") && !$0.text.contains("line3")
            }
            try await TCK.check("PRM-002", .GET, "/containers/{id}/logs", id, query: out.merging(["timestamps": "true"]) { a, _ in a }) {
                $0.text.range(of: #"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\S* line1"#, options: .regularExpression) != nil
            }
            let future = "\(Int(Date().timeIntervalSince1970) + 3600)"
            try await TCK.check(
                "PRM-003", .GET, "/containers/{id}/logs", id, query: out.merging(["since": future]) { a, _ in a },
                knownIssue: "#626 logs ignore since and until"
            ) {
                !$0.text.contains("line")
            }
            try await TCK.check(
                "PRM-004", .GET, "/containers/{id}/logs", id, query: out.merging(["until": "1"]) { a, _ in a },
                knownIssue: "#626 logs ignore since and until"
            ) {
                !$0.text.contains("line")
            }
            // Followed logs replay what was written, then stay open while the container runs.
            try await TCK.check(
                "PRM-005", .GET, "/containers/{id}/logs", id, query: out.merging(["follow": "true"]) { a, _ in a }, streamSeconds: 3
            ) { $0.text.contains("line5") && !$0.ended }
        }
    }

    @Test func listAndInspect() async throws {
        try await TCK.cleaningUp { trash in
            let scope = TCK.name()
            for _ in 1...2 { _ = try await TCK.create(trash, ["Cmd": ["true"], "Labels": ["tck-scope": scope]]) }
            let id = try await TCK.create(trash, ["Cmd": ["sleep", "300"], "Labels": ["tck-scope": scope]])
            _ = try await TCK.request(.POST, "/containers/\(id)/start")
            let scoped = ["all": "true", "filters": TCK.filters(["label": ["tck-scope=\(scope)"]])]

            try await TCK.check("PRM-010", .GET, "/containers/json", query: scoped) { $0.json.array.count == 3 }
            try await TCK.check("PRM-011", .GET, "/containers/json", query: scoped.merging(["limit": "2"]) { a, _ in a }) {
                $0.json.array.count == 2
            }
            try await TCK.check(
                "PRM-012", .GET, "/containers/json", query: scoped.merging(["size": "true"]) { a, _ in a },
                knownIssue: "#630 size=true does not add SizeRootFs"
            ) {
                $0.json.array.allSatisfy { $0["SizeRootFs"].int != nil }
            }
            // Without all, only the running one.
            try await TCK.check("PRM-013", .GET, "/containers/json", query: ["filters": scoped["filters"]!]) {
                $0.json.array.count == 1 && $0.json[0]["Id"].string == id
            }
            try await TCK.check("PRM-014", .GET, "/containers/{id}/json", id, query: ["size": "true"], knownIssue: "#630 size=true does not add SizeRootFs") {
                $0["SizeRootFs"].int != nil
            }
            try await TCK.check("PRM-015", .GET, "/containers/{id}/top", id, query: ["ps_args": "-o pid,comm"]) {
                $0["Titles"].array.compactMap(\.string) == ["PID", "COMMAND"]
            }
            try await TCK.check("PRM-016", .GET, "/containers/{id}/stats", id, query: ["stream": "false", "one-shot": "true"]) {
                $0["memory_stats"].exists
            }
            // Streamed stats keep coming: at least two samples, and the stream stays open.
            try await TCK.check("PRM-017", .GET, "/containers/{id}/stats", id, streamSeconds: 5) {
                $0.text.components(separatedBy: "\n").filter { $0.contains("memory_stats") }.count >= 2 && !$0.ended
            }
        }
    }

    @Test func stopSignalsAndWaitConditions() async throws {
        try await TCK.withContainer { id in
            try await TCK.check("PRM-020", .POST, "/containers/{id}/restart", id, query: ["signal": "SIGKILL", "t": "1"], expect: 204)
            try await TCK.check("PRM-021", .POST, "/containers/{id}/stop", id, query: ["signal": "SIGKILL"], expect: 204)
            try await TCK.check("PRM-022", .GET, "/containers/{id}/json", id) { $0["State"]["ExitCode"].int == 137 }
            try await TCK.check("PRM-023", .POST, "/containers/{id}/wait", id, query: ["condition": "not-running"]) {
                $0["StatusCode"].int == 137
            }
        }
        // condition=removed answers once the container is gone.
        try await TCK.withContainer(start: false) { id in
            async let removed = TCK.check("PRM-024", .POST, "/containers/{id}/wait", id, query: ["condition": "removed"]) {
                $0["StatusCode"].int != nil
            }
            try await Task.sleep(for: .seconds(1))
            _ = try await TCK.request(.DELETE, "/containers/\(id)")
            _ = try await removed
        }
    }

    @Test func deleteRemovesAnonymousVolumes() async throws {
        try await TCK.cleaningUp { trash in
            let id = try await TCK.create(trash, ["Cmd": ["true"], "Volumes": ["/anonymous": [String: Any]()]])
            let volume = try await TCK.request(.GET, "/containers/\(id)/json")["Mounts"][0]["Name"].string ?? "tck-none"
            trash("/volumes/\(volume)")
            try await TCK.check("PRM-030", .GET, "/volumes/{name}", volume)
            try await TCK.check("PRM-031", .DELETE, "/containers/{id}", id, query: ["v": "true"], expect: 204)
            try await TCK.check("PRM-032", .GET, "/volumes/{name}", volume, expect: 404)
            try await TCK.check("PRM-033", .DELETE, "/volumes/{name}", "tck-none", query: ["force": "true"], expect: 204)  // force: no error
        }
    }

    @Test func images() async throws {
        try await TCK.cleaningUp { trash in
            let repo = TCK.name()
            try await TCK.check("PRM-040", .GET, "/images/json", query: ["all": "true", "digests": "true"]) {
                $0.json.array.isEmpty == false && $0.json.array.allSatisfy { $0["RepoDigests"].exists || $0["RepoTags"].exists }
            }
            try await TCK.check("PRM-041", .GET, "/system/df", query: ["type": "container"]) { $0["Containers"].raw is [Any] }
            try await TCK.check(
                "PRM-042", .POST, "/images/create", query: ["fromImage": "quay.io/podman/hello", "tag": "latest", "platform": "linux/arm64"]
            ) { !$0.text.contains("errorDetail") }

            // Commit with its metadata parameters.
            let container = try await TCK.create(trash, ["Cmd": ["sleep", "300"]])
            _ = try await TCK.request(.POST, "/containers/\(container)/start")
            try await TCK.check(
                "PRM-043", .POST, "/commit",
                query: ["container": container, "repo": repo, "tag": "v1", "author": "tck", "comment": "committed", "changes": "ENV TCK_COMMIT=1", "pause": "false"],
                json: [:], expect: 201)
            trash("/images/\(repo):v1", query: ["force": "true"])
            try await TCK.check("PRM-044", .GET, "/images/{name}/json", "\(repo):v1") {
                $0["Author"].string == "tck" && $0["Comment"].string == "committed"
                    && $0["Config"]["Env"].array.contains { $0.string == "TCK_COMMIT=1" }
            }

            // Import a root filesystem (an exported container) as an image.
            let rootfs = try await TCK.request(.GET, "/containers/\(container)/export")
            try await TCK.check(
                "PRM-045", .POST, "/images/create", query: ["fromSrc": "-", "repo": repo, "tag": "imported", "message": "imported", "changes": "ENV TCK_IMPORT=1"],
                body: rootfs.data, contentType: "application/x-tar"
            ) { !$0.text.contains("errorDetail") }
            trash("/images/\(repo):imported", query: ["force": "true"])
            try await TCK.check("PRM-046", .GET, "/images/{name}/json", "\(repo):imported") {
                $0["Config"]["Env"].array.contains { $0.string == "TCK_IMPORT=1" }
            }

            // noprune and force on delete; quiet on load.
            let saved = try await TCK.request(.GET, "/images/\(repo):v1/get")
            try await TCK.check("PRM-047", .DELETE, "/images/{name}", "\(repo):imported", query: ["noprune": "true"])
            try await TCK.check("PRM-048", .DELETE, "/images/{name}", "\(repo):v1", query: ["force": "true"])
            try await TCK.check("PRM-049", .POST, "/images/load", query: ["quiet": "true"], body: saved.data, contentType: "application/x-tar")
            try await TCK.check("PRM-050", .GET, "/images/{name}/json", "\(repo):v1")
            let created = try await TCK.check(
                "PRM-051", .POST, "/containers/create", query: ["name": TCK.name(), "platform": "linux/arm64"],
                json: ["Image": TCK.image, "Cmd": ["true"], "Labels": TCK.labels], expect: 201)
            trash("/containers/\(created["Id"].string ?? "tck-none")")
        }
    }

    @Test func buildOptions() async throws {
        try await TCK.cleaningUp { trash in
            let tag = "\(TCK.name()):v1"
            let dockerfile = """
                FROM \(TCK.image) AS first
                ARG TCK_ARG=unset
                ENV TCK_BUILT=$TCK_ARG
                FROM first AS second
                ENV TCK_STAGE=second
                """
            let context = try await TCK.tar(["Other.Dockerfile": dockerfile])
            try await TCK.check(
                "PRM-060", .POST, "/build",
                query: [
                    "t": tag, "dockerfile": "Other.Dockerfile", "buildargs": #"{"TCK_ARG":"passed"}"#, "labels": #"{"tck-built":"yes"}"#,
                    "target": "first", "nocache": "true", "q": "true",
                ], body: context, contentType: "application/x-tar"
            ) { !$0.text.contains("errorDetail") }
            trash("/images/\(tag)", query: ["force": "true"])
            try await TCK.check("PRM-061", .GET, "/images/{name}/json", tag) {
                let env = $0["Config"]["Env"].array.compactMap(\.string)
                return env.contains("TCK_BUILT=passed") && !env.contains("TCK_STAGE=second") && $0["Config"]["Labels"]["tck-built"].string == "yes"
            }
            // Scoped to an id no cache record has: the user's build cache is left alone.
            try await TCK.check("PRM-062", .POST, "/build/prune", query: ["all": "true", "filters": TCK.filters(["id": ["tck-none"]])]) {
                $0["SpaceReclaimed"].int != nil
            }
        }
    }

    static let arm64 = #"{"os":"linux","architecture":"arm64"}"#

    @Test func attachAndStart() async throws {
        try await TCK.cleaningUp { trash in
            let id = try await TCK.create(trash, ["Cmd": ["sh", "-c", "echo tck-early; echo tck-error >&2; sleep 300"]])
            try await TCK.check("PRM-080", .POST, "/containers/{id}/start", id, query: ["detachKeys": "ctrl-p,ctrl-q"], expect: 204)
            _ = try await TCK.eventually {
                try await TCK.request(.GET, "/containers/\(id)/logs", query: ["stdout": "true"]).text.contains("tck-early")
            }
            // logs without stream: what was written so far, then the end.
            try await TCK.check("PRM-081", .POST, "/containers/{id}/attach", id, query: ["logs": "true", "stdout": "true"], streamSeconds: 4) {
                $0.text.contains("tck-early") && $0.ended
            }
            let upgrade = [
                "Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Version": "13", "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==",
            ]
            try await TCK.check(
                "PRM-082", .GET, "/containers/{id}/attach/ws", id,
                query: ["logs": "true", "stream": "true", "stdin": "true", "stdout": "true", "stderr": "true"], headers: upgrade,
                streamSeconds: 3, expect: 101
            ) { $0.text.contains("tck-early") && $0.text.contains("tck-error") }
        }
    }

    @Test func archiveUpload() async throws {
        try await TCK.withContainer { id in
            // The archive carries this user's uid, and the engine keeps it, with copyUIDGID too
            // (observed on dockerd 29; the parameter only matters for a container with a user mapping).
            let file = try await TCK.tar(["tck-owned.txt": "tck"])
            let upload = { (query: [String: String], name: String) in
                try await TCK.check(name, .PUT, "/containers/{id}/archive", id, query: query, body: file, contentType: "application/x-tar")
            }
            _ = try await upload(["path": "/tmp"], "PRM-083")
            let kept = try await TCK.execExit(id, "test $(stat -c %u /tmp/tck-owned.txt) = \(getuid())")
            _ = try await TCK.execExit(id, "mkdir /copied")
            _ = try await upload(["path": "/copied", "copyUIDGID": "true"], "PRM-084")
            let copied = try await TCK.execExit(id, "test $(stat -c %u /copied/tck-owned.txt) = \(getuid())")
            try await TCK.check("PRM-085", .HEAD, "/containers/{id}/archive", id, query: ["path": "/copied/tck-owned.txt"]) { _ in
                kept == 0 && copied == 0
            }
            // A file must not replace a directory of the same name (dockerd refuses with a 500, not the documented 400).
            _ = try await TCK.execExit(id, "mkdir -p /guard/tck-owned.txt")
            try await TCK.check(
                "PRM-086", .PUT, "/containers/{id}/archive", id, query: ["path": "/guard", "noOverwriteDirNonDir": "true"], body: file,
                contentType: "application/x-tar", expect: 500
            ) { $0["message"].string != nil }
        }
    }

    @Test func imagePlatformsAndManifests() async throws {
        try await TCK.cleaningUp { trash in
            let repo = TCK.name()
            let tag = "\(repo):v1"
            _ = try await TCK.request(.POST, "/images/\(TCK.image)/tag", query: ["repo": repo, "tag": "v1"])
            trash("/images/\(tag)", query: ["force": "true"])
            let platform = ["platform": Self.arm64]

            try await TCK.check("PRM-090", .GET, "/images/json", query: ["shared-size": "true"], knownIssue: "#630 shared-size=true does not compute SharedSize") {
                $0.json.array.isEmpty == false && $0.json.array.allSatisfy { ($0["SharedSize"].int ?? -1) >= 0 }
            }
            try await TCK.check("PRM-091", .GET, "/images/json", query: ["manifests": "true"]) {
                $0.json.array.contains { $0["Manifests"].array.isEmpty == false }
            }
            try await TCK.check("PRM-092", .GET, "/images/{name}/json", tag, query: ["manifests": "true"]) {
                $0["Manifests"].array.isEmpty == false
            }
            try await TCK.check("PRM-093", .GET, "/images/{name}/history", tag, query: platform) { $0.json.array.isEmpty == false }
            let saved = try await TCK.check("PRM-094", .GET, "/images/{name}/get", tag, query: platform) { $0.data.count >= 512 }
            try await TCK.check("PRM-095", .GET, "/images/get", query: ["names": tag, "platform": Self.arm64]) { $0.data.count >= 512 }
            try await TCK.check("PRM-096", .POST, "/images/load", query: platform, body: saved.data, contentType: "application/x-tar") {
                $0.text.contains("Loaded image")
            }
            // Nothing listens on this registry: the push is accepted, then fails in the stream.
            let unreachable = "localhost:1/\(repo)"
            _ = try await TCK.request(.POST, "/images/\(TCK.image)/tag", query: ["repo": unreachable, "tag": "v1"])
            trash("/images/\(unreachable):v1", query: ["force": "true"])
            try await TCK.check("PRM-097", .POST, "/images/{name}/push", unreachable, query: ["tag": "v1", "platform": Self.arm64]) {
                $0.text.contains("errorDetail")
            }
        }
    }

    @Test func moreBuildOptions() async throws {
        try await TCK.cleaningUp { trash in
            let tag = "\(TCK.name()):v1"
            let build = { (id: String, query: [String: String], dockerfile: String) in
                let context = try await TCK.tar(["Dockerfile": dockerfile])
                let reply = try await TCK.check(
                    id, .POST, "/build", query: query.merging(["t": tag]) { a, _ in a }, body: context, contentType: "application/x-tar",
                    knownIssue: id == "PRM-100" ? "#631 build does not apply extrahosts" : nil
                ) { !$0.text.contains("errorDetail") }
                trash("/images/\(tag)", query: ["force": "true"])
                return reply
            }
            let plain = "FROM \(TCK.image)\n"
            _ = try await build("PRM-100", ["extrahosts": "tck.test:10.11.12.13"], plain + "RUN grep -q '10.11.12.13.*tck.test' /etc/hosts\n")
            _ = try await build("PRM-101", ["networkmode": "default", "pull": "true"], plain + "RUN echo \(tag)\n")
            _ = try await build("PRM-102", ["platform": "linux/arm64"], plain)
            try await TCK.check("PRM-103", .GET, "/images/{name}/json", tag) { $0["Architecture"].string == "arm64" }
            _ = try await build("PRM-104", ["cachefrom": #"["tck-none"]"#, "version": "1"], plain + "RUN echo cachefrom-\(tag)\n")

            // remote: the Dockerfile comes from a URL. A container serves it on a published port,
            // which the engine reaches on its own loopback.
            let port = Int.random(in: 40000..<50000)
            let server = try await TCK.create(
                trash,
                [
                    "Cmd": RunOptionsTCK.httpServer(serving: "FROM \(TCK.image)"), "ExposedPorts": ["8080/tcp": [String: Any]()],
                    "HostConfig": ["PortBindings": ["8080/tcp": [["HostPort": "\(port)"]]]],
                ])
            _ = try await TCK.request(.POST, "/containers/\(server)/start")
            _ = try await TCK.eventually(seconds: 15) {
                try await TCK.run("/usr/bin/curl", ["-s", "--max-time", "2", "http://127.0.0.1:\(port)/Dockerfile"]).out.hasPrefix("FROM")
            }
            try await TCK.check(
                "PRM-105", .POST, "/build", query: ["t": tag, "remote": "http://127.0.0.1:\(port)/Dockerfile"],
                knownIssue: "#631 build does not fetch a remote context"
            ) {
                !$0.text.contains("errorDetail")
            }
        }
    }

    /// The size limits of a cache prune, set so that they ask for nothing, and with a filter no
    /// cache record matches: the user's build cache is left alone. (One filter only: see
    /// FiltersTCK.buildCachePrune.)
    @Test func buildCachePruneLimits() async throws {
        let nothing = ["filters": TCK.filters(["description": ["tck-none"]])]
        let huge = "1000000000000000"
        for (id, parameter, value) in [
            ("PRM-110", "keep-storage", huge), ("PRM-111", "reserved-space", huge), ("PRM-112", "max-used-space", huge), ("PRM-113", "min-free-space", "0"),
        ] {
            try await TCK.check(id, .POST, "/build/prune", query: nothing.merging([parameter: value]) { a, _ in a }) {
                $0["SpaceReclaimed"].int == 0 && $0["CachesDeleted"].array.isEmpty
            }
        }
    }

    @Test func webSocketAttach() async throws {
        try await TCK.withContainer(cmd: ["sh", "-c", "while true; do echo tck-ws; sleep 1; done"]) { id in
            let upgrade = [
                "Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Version": "13", "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==",
            ]
            try await TCK.check(
                "PRM-070", .GET, "/containers/{id}/attach/ws", id, query: ["stream": "true", "stdout": "true"], headers: upgrade,
                streamSeconds: 4, expect: 101
            ) { $0.text.contains("tck-ws") }
        }
    }
}
