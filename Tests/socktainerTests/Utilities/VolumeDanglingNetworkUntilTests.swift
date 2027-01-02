import ContainerResource
import Foundation
import Logging
import Testing
import Vapor

@testable import socktainer

/// The `dangling` filter of the volume list and the `until` filter of a network prune (issue #625).
struct VolumeDanglingNetworkUntilTests {
    private func volume(_ name: String) -> Volume {
        Volume(
            Name: name, Driver: "local", Mountpoint: "/volumes/\(name)", CreatedAt: nil, Status: nil, Labels: [:], Scope: "local", ClusterVolume: nil, Options: [:], UsageData: nil)
    }
    private var volumes: [Volume] { [volume("used"), volume("unused")] }

    // MARK: - volumes: dangling

    @Test func danglingTrueKeepsTheVolumesNoContainerMounts() {
        let kept = ClientVolumeService.applyFilters(volumes, parsedFilters: ["dangling": ["true"]], volumesInUse: ["used"])
        #expect(kept.map(\.Name) == ["unused"])
        #expect(ClientVolumeService.applyFilters(volumes, parsedFilters: ["dangling": ["1"]], volumesInUse: ["used"]).map(\.Name) == ["unused"])
    }

    @Test func danglingFalseKeepsTheVolumesAContainerMounts() {
        let kept = ClientVolumeService.applyFilters(volumes, parsedFilters: ["dangling": ["false"]], volumesInUse: ["used"])
        #expect(kept.map(\.Name) == ["used"])
    }

    @Test func danglingCombinesWithTheOtherFilters() {
        let kept = ClientVolumeService.applyFilters(volumes, parsedFilters: ["dangling": ["true"], "name": ["used"]], volumesInUse: ["used"])
        #expect(kept.map(\.Name) == ["unused"], "name matches by substring, dangling then drops the one in use")
    }

    @Test func mountedVolumesAreReadFromTheContainers() throws {
        var mounting = try makeContainerSnapshot(nativeId: "web", networks: [], labels: [:])
        mounting.configuration.mounts = [
            Filesystem.volume(name: "used", format: "ext4", source: "/volumes/used/volume.img", destination: "/data", options: []),
            Filesystem.virtiofs(source: "/host", destination: "/host", options: []),
        ]
        let idle = try makeContainerSnapshot(nativeId: "idle", networks: [], labels: [:])
        #expect(ClientVolumeService.volumesMounted(by: [mounting, idle]) == ["used"])
    }

    // MARK: - network prune: until

    private let logger = Logger(label: "test")

    @Test func untilIsTakenOutOfTheListFiltersAndPruneStaysOnUnusedNetworks() throws {
        let (list, until) = try NetworkPruneRoute.pruneFilters(#"{"until":["1h"],"label":["a=b"]}"#, logger: logger)
        #expect(list == ["label": ["a=b"], "dangling": ["true"]])
        let cutoff = try #require(until)
        #expect(abs(cutoff.timeIntervalSinceNow + 3600) < 5)
    }

    @Test func pruneIsLimitedToUnusedNetworksWhateverTheFilters() throws {
        #expect(try NetworkPruneRoute.pruneFilters(nil, logger: logger).list == ["dangling": ["true"]])
        #expect(try NetworkPruneRoute.pruneFilters(#"{"dangling":["false"]}"#, logger: logger).list == ["dangling": ["true"]])
        #expect(try NetworkPruneRoute.pruneFilters(nil, logger: logger).until == nil)
    }

    @Test func anInvalidUntilIsABadRequest() {
        #expect(throws: Abort.self) { try NetworkPruneRoute.pruneFilters(#"{"until":["not-a-time"]}"#, logger: logger) }
        #expect(throws: Abort.self) { try NetworkPruneRoute.pruneFilters(#"{"until":["1h","2h"]}"#, logger: logger) }
    }

    @Test func onlyANetworkKnownToBeOlderThanTheCutoffIsPruned() {
        let cutoff = Date(timeIntervalSince1970: 2_000_000_000)
        #expect(NetworkPruneRoute.wasCreated("2020-01-01T00:00:00.000Z", before: cutoff))
        #expect(NetworkPruneRoute.wasCreated("2020-01-01T00:00:00Z", before: cutoff))
        #expect(!NetworkPruneRoute.wasCreated("2040-01-01T00:00:00.000Z", before: cutoff))
        // An unknown creation date, which is reported as the epoch, or an unreadable one: kept.
        #expect(!NetworkPruneRoute.wasCreated("1970-01-01T00:00:00Z", before: cutoff))
        #expect(!NetworkPruneRoute.wasCreated("", before: cutoff))
    }
}
