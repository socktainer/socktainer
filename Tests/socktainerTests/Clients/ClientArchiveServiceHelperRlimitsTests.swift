import ContainerAPIClient
import ContainerResource
import ContainerizationOCI
import Foundation
import Testing

@testable import socktainer

/// Archive helper processes (sync, shell writes, preparation, guest commands) start
/// from the container's init process. Its user-set rlimits belong to the workload and
/// must not follow the helpers, while the container's own configuration keeps them.
@Suite("ClientArchiveService helper processes drop inherited rlimits")
struct ClientArchiveServiceHelperRlimitsTests {

    private func makeLimitedSnapshot() -> ContainerSnapshot {
        let proc = ProcessConfiguration(
            executable: "/bin/app", arguments: [], environment: [],
            workingDirectory: "/", terminal: false, user: .id(uid: 0, gid: 0),
            rlimits: [.init(limit: "RLIMIT_NOFILE", soft: 16, hard: 16)]
        )
        let img = ImageDescription(
            reference: "alpine:latest",
            descriptor: Descriptor(
                mediaType: "application/vnd.oci.image.index.v1+json",
                digest: "sha256:abc", size: 0
            )
        )
        let config = ContainerConfiguration(id: "limited", image: img, process: proc)
        return ContainerSnapshot(configuration: config, status: .running, networks: [])
    }

    @Test("helper configuration has no rlimits while the container keeps its own")
    func helperConfigurationClearsRlimits() {
        let snapshot = makeLimitedSnapshot()

        let helper = ClientArchiveService.helperProcessConfiguration(from: snapshot)

        #expect(helper.rlimits.isEmpty)
        #expect(helper.executable == "/bin/app")
        #expect(snapshot.configuration.initProcess.rlimits.map(\.limit) == ["RLIMIT_NOFILE"])
        #expect(snapshot.configuration.initProcess.rlimits.map(\.soft) == [16])
    }

    @Test("preparation launch carries no rlimits")
    func preparationLaunchClearsRlimits() {
        let snapshot = makeLimitedSnapshot()
        let service = ClientArchiveService(appSupportPath: FileManager.default.temporaryDirectory)

        let launch = service.makeGuestPreparationLaunch(
            container: snapshot, destinationPath: "/dest", entries: [], noOverwriteDirNonDir: false)

        #expect(launch.configuration.rlimits.isEmpty)
        #expect(snapshot.configuration.initProcess.rlimits.count == 1)
    }
}
