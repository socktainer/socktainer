import Foundation
import Testing

@Suite(.enabled(if: TCK.enabled), .serialized, .timeLimit(.minutes(10)))
struct ImagesTCK {
    @Test func pullListInspect() async throws {
        try await TCK.check("IMG-001", .POST, "/images/create", query: ["fromImage": "quay.io/podman/hello", "tag": "latest"]) {
            !$0.text.contains("errorDetail")
        }
        try await TCK.check("IMG-002", .GET, "/images/json") { reply in
            reply.json.array.contains {
                $0["RepoTags"].array.contains { $0.string == "quay.io/podman/hello:latest" }
                    && $0["Id"].string?.hasPrefix("sha256:") == true && $0["Size"].int != nil && $0["Created"].int != nil
            }
        }
        try await TCK.check("IMG-003", .GET, "/images/{name}/json", "quay.io/podman/hello:latest") {
            $0["Id"].string?.hasPrefix("sha256:") == true && $0["Architecture"].string != nil && $0["Os"].string == "linux"
                && $0["RepoTags"].raw is [Any] && $0["Config"].exists && $0["RootFS"]["Type"].string == "layers"
        }
        try await TCK.check("IMG-004", .GET, "/images/{name}/history", "quay.io/podman/hello:latest") {
            $0.json.array.isEmpty == false && $0.json.array.allSatisfy { $0["CreatedBy"].string != nil && $0["Size"].int != nil }
        }
        try await TCK.check("IMG-005", .GET, "/images/{name}/json", "tck-none:none", expect: 404) { $0["message"].string != nil }
    }

    @Test func tagSaveLoadDelete() async throws {
        let repo = TCK.name()
        try await TCK.check("IMG-007", .POST, "/images/{name}/tag", TCK.image, query: ["repo": repo, "tag": "v1"], expect: 201)
        try await TCK.check("IMG-008", .GET, "/images/{name}/json", "\(repo):v1") { $0["RepoTags"].array.isEmpty == false }
        try await TCK.check(
            "IMG-006", .GET, "/images/{name}/json", "\(repo):v1", knownIssue: "#617 RepoTags are not in Docker's short form (docker.io/library/ prefix)"
        ) { $0["RepoTags"].array.contains { $0.string == "\(repo):v1" } }
        let saved = try await TCK.check("IMG-009", .GET, "/images/{name}/get", "\(repo):v1") { $0.data.count >= 512 }
        try await TCK.check("IMG-010", .GET, "/images/get", query: ["names": "\(repo):v1"]) { $0.data.count >= 512 }

        try await TCK.check("IMG-011", .DELETE, "/images/{name}", "\(repo):v1") {
            $0.json.array.contains { $0["Untagged"].string?.contains(repo) == true }
        }
        try await TCK.check("IMG-012", .GET, "/images/{name}/json", "\(repo):v1", expect: 404)

        try await TCK.check("IMG-013", .POST, "/images/load", body: saved.data, contentType: "application/x-tar") {
            $0.text.contains("Loaded image")
        }
        try await TCK.check("IMG-014", .GET, "/images/{name}/json", "\(repo):v1")
        _ = try await TCK.request(.DELETE, "/images/\(repo):v1")
    }

    @Test func search() async throws {
        try await TCK.check("IMG-015", .GET, "/images/search", query: ["term": "alpine", "limit": "3"]) {
            $0.json.array.isEmpty == false && $0.json.array.allSatisfy { $0["name"].string != nil && $0["star_count"].int != nil }
        }
    }

    @Test func pushReportsARegistryError() async throws {
        // Nothing listens on this registry: the push must fail in the stream, the Docker way,
        // after the endpoint accepted the request.
        let repo = "localhost:1/\(TCK.name())"
        _ = try await TCK.request(.POST, "/images/\(TCK.image)/tag", query: ["repo": repo, "tag": "v1"])
        try await TCK.check("IMG-016", .POST, "/images/{name}/push", repo, query: ["tag": "v1"]) { $0.text.contains("errorDetail") }
        _ = try await TCK.request(.DELETE, "/images/\(repo):v1")
    }

    @Test func commit() async throws {
        let repo = TCK.name()
        try await TCK.withContainer { id in
            try await TCK.check("IMG-017", .POST, "/commit", query: ["container": id, "repo": repo, "tag": "v1"], json: [:], expect: 201) {
                $0["Id"].string != nil
            }
            try await TCK.check("IMG-018", .GET, "/images/{name}/json", "\(repo):v1")
        }
        _ = try await TCK.request(.DELETE, "/images/\(repo):v1")
    }

    @Test func build() async throws {
        let repo = TCK.name()
        let context = try await TCK.tar(["Dockerfile": "FROM \(TCK.image)\nLABEL tck-prune=\(repo)\nRUN echo tck-built > /tck\n"])

        try await TCK.check(
            "IMG-019", .POST, "/build", query: ["t": "\(repo):v1"], body: context, contentType: "application/x-tar"
        ) { !$0.text.contains("errorDetail") }
        try await TCK.check("IMG-020", .GET, "/images/{name}/json", "\(repo):v1") { $0["Config"]["Labels"]["tck-prune"].string == repo }

        // Scoped to a label of its own: an unfiltered prune would remove the user's own images.
        try await TCK.check(
            "IMG-021", .POST, "/images/prune", query: ["filters": TCK.filters(["label": ["tck-prune=\(repo)"], "dangling": ["false"]])]
        ) { $0["SpaceReclaimed"].int != nil && $0["ImagesDeleted"].array.isEmpty == false }
        try await TCK.check("IMG-022", .GET, "/images/{name}/json", "\(repo):v1", expect: 404)
        _ = try await TCK.request(.DELETE, "/images/\(repo):v1")
    }

    @Test func buildCachePrune() async throws {
        // Scoped to an id no cache record has: the user's build cache is left alone.
        try await TCK.check("IMG-023", .POST, "/build/prune", query: ["filters": #"{"id":["tck-none"]}"#]) {
            $0["SpaceReclaimed"].int != nil
        }
    }
}
