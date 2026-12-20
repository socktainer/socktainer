import ContainerResource
import ContainerizationOCI
import Foundation
import Testing

@testable import socktainer

@Suite("CommitImageConfig")
struct CommitImageConfigTests {

    @Test("an oversized record is split over labels within the length limit and read back whole")
    func oversizedRecordSplitsOverLabels() throws {
        let record = CommitImageConfig.CreateRecord(
            Entrypoint: ["/e"], Cmd: [String(repeating: "y", count: 5000)],
            ExposedPorts: (1...1000).map { "\($0)/tcp" }, Volumes: ["/cache"],
            ImageLabels: ["big": String(repeating: "x", count: 5000)], ImageStopSignal: nil)
        let labels = record.labels()
        #expect(labels.count > 1)
        for (key, value) in labels {
            #expect(CommitImageConfig.CreateRecord.isRecordLabel(key))
            try ResourceLabels.validateLabel(key: key, value: value)
        }
        let container = try makeContainerSnapshot(nativeId: "web", networks: [], labels: labels)
        #expect(CommitImageConfig.CreateRecord.read(container) == record)
    }

    @Test("the create record is hidden from restored labels")
    func recordHiddenFromRestore() {
        let restored = LabelNormalization.restore([
            CommitImageConfig.CreateRecord.label: "{", CommitImageConfig.CreateRecord.label + ".1": "}",
            CommitImageConfig.CreateRecord.label + ".3": "", "app": "web",
        ])
        #expect(restored == ["app": "web"])
    }

    @Test("request labels named like the create record are reserved")
    func recordKeysReserved() {
        typealias Record = CommitImageConfig.CreateRecord
        #expect(Record.reservedKey(in: ["socktainer.create-config": "x"]) == "socktainer.create-config")
        #expect(Record.reservedKey(in: ["Socktainer.Create-Config.1": "x"]) == "Socktainer.Create-Config.1")
        #expect(Record.reservedKey(in: ["socktainer.create-config.extra": "x", "app": "web"]) == nil)
    }

    @Test("volume and network labels keep a user label named like the create record")
    func recordKeptForOtherResources() {
        let labels = [CommitImageConfig.CreateRecord.label: "mine"]
        #expect(LabelNormalization.restore(labels, hidingCreateRecord: false) == labels)
        #expect(
            ClientVolumeService.convert(
                ContainerResource.VolumeConfiguration(name: "v", source: "/tmp/v", labels: labels)
            ).Labels == labels)
    }
}
