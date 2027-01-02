import Foundation
import Testing

@Suite(.enabled(if: TCK.enabled), .serialized, .timeLimit(.minutes(5)))
struct NetworksTCK {
    @Test func lifecycle() async throws {
        let name = TCK.name()
        let created = try await TCK.check(
            "NET-001", .POST, "/networks/create", json: ["Name": name, "Labels": TCK.labels], expect: 201
        ) { $0["Id"].string != nil }
        let id = created["Id"].string ?? name

        try await TCK.check("NET-002", .GET, "/networks") { $0.json.array.contains { $0["Name"].string == name } }
        try await TCK.check("NET-003", .GET, "/networks", query: ["filters": #"{"label":["tck=1"]}"#]) {
            $0.json.array.isEmpty == false && $0.json.array.allSatisfy { $0["Labels"]["tck"].string == "1" }
        }
        try await TCK.check("NET-004", .GET, "/networks/{id}", id) {
            $0["Name"].string == name && $0["Id"].string == id && $0["Driver"].string != nil && $0["IPAM"].exists
        }
        try await TCK.check("NET-005", .GET, "/networks/{id}", name) { $0["Id"].string == id }
        try await TCK.check(
            "NET-006", .POST, "/networks/create", json: ["Name": name, "Labels": TCK.labels], expect: 409,
            knownIssue: "#614 creating a network whose name is taken succeeds")

        try await TCK.withContainer(start: false) { container in
            try await TCK.check("NET-007", .POST, "/networks/{id}/connect", id, json: ["Container": container])
            try await TCK.check(
                "NET-008", .GET, "/containers/{id}/json", container,
                knownIssue: "connect is a no-op: Apple container cannot attach a network after creation"
            ) {
                $0["NetworkSettings"]["Networks"][name].exists
            }
            try await TCK.check("NET-009", .POST, "/networks/{id}/disconnect", id, json: ["Container": container])
        }

        try await TCK.check("NET-010", .DELETE, "/networks/{id}", id, expect: 204)
        try await TCK.check("NET-011", .GET, "/networks/{id}", id, expect: 404) { $0["message"].string != nil }
    }

    @Test func prune() async throws {
        let name = TCK.name()
        _ = try await TCK.request(.POST, "/networks/create", json: ["Name": name, "Labels": ["tck": "1", "tck-prune": name]])
        // Scoped to a label of its own: an unfiltered prune would remove the user's networks, and
        // one on tck=1 those of the suites running beside this one.
        try await TCK.check("NET-012", .POST, "/networks/prune", query: ["filters": TCK.filters(["label": ["tck-prune=\(name)"]])]) {
            $0["NetworksDeleted"].array.contains { $0.string == name }
        }
        _ = try await TCK.request(.DELETE, "/networks/\(name)")
    }
}

@Suite(.enabled(if: TCK.enabled), .serialized, .timeLimit(.minutes(5)))
struct VolumesTCK {
    @Test func lifecycle() async throws {
        let name = TCK.name()
        try await TCK.check("VOL-001", .POST, "/volumes/create", json: ["Name": name, "Labels": TCK.labels], expect: 201) {
            $0["Name"].string == name && $0["Mountpoint"].string != nil && $0["Driver"].string != nil
        }
        try await TCK.check("VOL-002", .GET, "/volumes") { $0["Volumes"].array.contains { $0["Name"].string == name } }
        try await TCK.check("VOL-003", .GET, "/volumes", query: ["filters": #"{"label":["tck=1"]}"#]) {
            $0["Volumes"].array.isEmpty == false && $0["Volumes"].array.allSatisfy { $0["Labels"]["tck"].string == "1" }
        }
        try await TCK.check("VOL-004", .GET, "/volumes/{name}", name) { $0["Name"].string == name && $0["Labels"]["tck"].string == "1" }

        // A container can mount it, and the volume is then in use.
        try await TCK.withContainer(config: ["HostConfig": ["Binds": ["\(name):/data"]]]) { container in
            try await TCK.check("VOL-005", .GET, "/containers/{id}/json", container) {
                $0["Mounts"].array.contains { $0["Name"].string == name && $0["Destination"].string == "/data" }
            }
            try await TCK.check("VOL-006", .DELETE, "/volumes/{name}", name, expect: 409, knownIssue: "#613 deleting a volume in use answers 500")  // in use
        }

        try await TCK.check("VOL-007", .DELETE, "/volumes/{name}", name, expect: 204)
        try await TCK.check("VOL-008", .GET, "/volumes/{name}", name, expect: 404) { $0["message"].string != nil }
    }

    @Test func prune() async throws {
        let name = TCK.name()
        _ = try await TCK.request(.POST, "/volumes/create", json: ["Name": name, "Labels": ["tck": "1", "tck-prune": name]])
        // Scoped to a label of its own: an unfiltered prune would remove the user's volumes, and
        // one on tck=1 those of the suites running beside this one.
        try await TCK.check(
            "VOL-009", .POST, "/volumes/prune", query: ["filters": TCK.filters(["label": ["tck-prune=\(name)"], "all": ["true"]])]
        ) {
            $0["VolumesDeleted"].array.contains { $0.string == name } && $0["SpaceReclaimed"].int != nil
        }
        _ = try await TCK.request(.DELETE, "/volumes/\(name)")
    }
}
