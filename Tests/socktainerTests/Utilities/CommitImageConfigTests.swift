import ContainerResource
import ContainerizationOCI
import Foundation
import Testing

@testable import socktainer

@Suite("CommitImageConfig")
struct CommitImageConfigTests {

    @Test("the image's entrypoint is split off the command line")
    func splitsImageEntrypoint() {
        let container = makeProcessSnapshot(executable: "/docker-entrypoint.sh", arguments: ["nginx", "-g", "daemon off;"])
        let config = fromContainer(container, image: .init(entrypoint: ["/docker-entrypoint.sh"]))
        #expect(config.entrypoint == ["/docker-entrypoint.sh"])
        #expect(config.cmd == ["nginx", "-g", "daemon off;"])
    }

    @Test("without an image entrypoint the whole command line is Cmd")
    func noImageEntrypoint() {
        let container = makeProcessSnapshot(executable: "/bin/sh", arguments: ["-c", "sleep 1"])
        let config = fromContainer(container, image: nil)
        #expect(config.entrypoint == nil)
        #expect(config.cmd == ["/bin/sh", "-c", "sleep 1"])
    }

    @Test("an entrypoint overridden at create time becomes the image entrypoint")
    func overriddenEntrypoint() {
        let container = makeProcessSnapshot(executable: "/bin/echo", arguments: ["hi"])
        let config = fromContainer(container, image: .init(entrypoint: ["/docker-entrypoint.sh"]))
        #expect(config.entrypoint == ["/bin/echo"])
        #expect(config.cmd == ["hi"])
    }

    @Test("an entrypoint with no arguments leaves Cmd unset")
    func entrypointOnly() {
        let container = makeProcessSnapshot(executable: "/entry", arguments: [])
        let config = fromContainer(container, image: .init(entrypoint: ["/entry"]))
        #expect(config.entrypoint == ["/entry"])
        #expect(config.cmd == nil)
    }

    @Test("env, workdir, stop signal and user labels are kept; socktainer labels and root user are not")
    func copiesProcessAndLabels() {
        var container = makeProcessSnapshot(executable: "/bin/sh", arguments: [], user: .id(uid: 0, gid: 0))
        container.configuration.initProcess.environment = ["PATH=/bin", "A=1"]
        container.configuration.initProcess.workingDirectory = "/app"
        container.configuration.stopSignal = "SIGINT"
        container.configuration.labels = [
            "app": "web",
            "io.github.socktainer.id-seed": "seed",
            "socktainer.healthcheck": "{}",
            "com.socktainer.anonymous-volumes": "[]",
        ]
        let config = fromContainer(container, image: nil)
        #expect(config.env == ["PATH=/bin", "A=1"])
        #expect(config.workingDir == "/app")
        #expect(config.stopSignal == "SIGINT")
        #expect(config.labels == ["app": "web"])
        #expect(config.user == nil)
    }

    @Test("the source image's exposed ports and volumes and the stored healthcheck are carried over")
    func carriesImageFieldsAndHealthcheck() {
        var container = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        container.configuration.labels = [HealthCheckManager.healthcheckLabel: #"{"Test":["CMD","true"],"Interval":1000000000}"#]
        let image = CommitImageConfig.SourceImage(entrypoint: nil, exposedPorts: ["80/tcp"], volumes: ["/data"])
        let config = fromContainer(container, image: image)
        #expect(config.exposedPorts == ["80/tcp"])
        #expect(config.volumes == ["/data"])
        #expect(config.healthcheck?.Test == ["CMD", "true"])
        #expect(config.labels.isEmpty)
        let dict = config.toDict()
        #expect((dict["Healthcheck"] as? [String: Any])?["Interval"] as? Int == 1_000_000_000)
    }

    @Test("the default working directory \"/\" is left unset")
    func defaultWorkingDirectory() {
        let config = fromContainer(makeProcessSnapshot(executable: "/bin/sh", arguments: []), image: nil)
        #expect(config.workingDir == nil)
    }

    @Test("a create record gives the exact split, an empty entrypoint override included")
    func createRecordWins() throws {
        var container = makeProcessSnapshot(executable: "sh", arguments: ["-c", "true"])
        let record = CommitImageConfig.CreateRecord(
            Entrypoint: [], Cmd: ["sh", "-c", "true"], ExposedPorts: ["9000/tcp"], Volumes: ["/cache"],
            ImageLabels: ["from": "image", "both": "image"], ImageStopSignal: "SIGQUIT")
        container.configuration.labels = record.labels().merging(["both": "container"]) { _, new in new }

        let config = fromContainer(container, image: .init(entrypoint: ["/docker-entrypoint.sh"]))
        #expect(config.entrypoint == nil)
        #expect(config.cmd == ["sh", "-c", "true"])
        #expect(config.exposedPorts == ["9000/tcp"])
        #expect(config.volumes == ["/cache"])
        #expect(config.labels == ["from": "image", "both": "container"])
        #expect(config.stopSignal == "SIGQUIT")
    }

    @Test("the env recorded before the create route's rewrites is committed, not the rewritten one")
    func recordedEnvWins() {
        var container = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        container.configuration.initProcess.environment = ["DB=postgres://192.168.64.1:5432"]
        var record = CommitImageConfig.CreateRecord(
            Entrypoint: [], Cmd: ["/bin/sh"], ExposedPorts: [], Volumes: [], ImageLabels: [:], ImageStopSignal: nil)
        container.configuration.labels = record.labels()
        #expect(fromContainer(container, image: nil).env == ["DB=postgres://192.168.64.1:5432"])

        record.Env = ["DB=postgres://127.0.0.1:5432"]
        container.configuration.labels = record.labels()
        #expect(fromContainer(container, image: nil).env == ["DB=postgres://127.0.0.1:5432"])
    }

    @Test("without a record the source image's labels and stop signal are used")
    func sourceImageLabelsAndStopSignal() {
        var container = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        container.configuration.labels = ["app": "web"]
        let image = CommitImageConfig.SourceImage(labels: ["org.opencontainers.image.source": "x", "app": "image"], stopSignal: "SIGQUIT")
        let config = fromContainer(container, image: image)
        #expect(config.labels == ["org.opencontainers.image.source": "x", "app": "web"])
        #expect(config.stopSignal == "SIGQUIT")
    }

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
        var container = makeProcessSnapshot(executable: "/e", arguments: [])
        container.configuration.labels = labels
        #expect(CommitImageConfig.CreateRecord.read(container) == record)
        let config = fromContainer(container, image: nil)
        #expect(config.exposedPorts.count == 1000)
        #expect(config.volumes == ["/cache"])
        #expect(config.labels == ["big": String(repeating: "x", count: 5000)])
    }

    @Test("a partial requested healthcheck is merged over the container's")
    func healthcheckMerge() {
        var container = SynthesizedImageConfig()
        container.healthcheck = HealthcheckConfig(Test: ["CMD", "true"], Interval: 1, Timeout: 2, Retries: 3, StartPeriod: 4)
        var requested = SynthesizedImageConfig()
        requested.healthcheck = HealthcheckConfig(Test: nil, Interval: 5, Timeout: nil, Retries: nil, StartPeriod: nil)
        let merged = CommitImageConfig.merge(requested, container: container)
        #expect(merged.healthcheck?.Test == ["CMD", "true"])
        #expect(merged.healthcheck?.Interval == 5)
    }

    @Test("opt-in socktainer labels the user set are kept")
    func userOptInLabelsKept() {
        var container = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        container.configuration.labels = [ContainerCreateRoute.rewriteLoopbackLabel: "true", "socktainer.restart-policy": "{}"]
        let config = fromContainer(container, image: nil)
        #expect(config.labels == [ContainerCreateRoute.rewriteLoopbackLabel: "true"])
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

    @Test("a published port range exposes every port in it")
    func publishedPortRange() throws {
        var container = makeProcessSnapshot(executable: "/bin/sh", arguments: [])
        let port = try JSONDecoder().decode(
            PublishPort.self,
            from: Data(#"{"hostAddress":"0.0.0.0","hostPort":8000,"containerPort":8000,"proto":"tcp","count":3}"#.utf8))
        container.configuration.publishedPorts = [port]
        let config = fromContainer(container, image: nil)
        #expect(config.exposedPorts == ["8000/tcp", "8001/tcp", "8002/tcp"])
    }

    @Test("a non-root user is kept")
    func nonRootUser() {
        let byId = fromContainer(makeProcessSnapshot(executable: "/a", arguments: [], user: .id(uid: 1000, gid: 1000)), image: nil)
        #expect(byId.user == "1000:1000")
        let byName = fromContainer(makeProcessSnapshot(executable: "/a", arguments: [], user: .raw(userString: "nobody")), image: nil)
        #expect(byName.user == "nobody")
    }

    @Test("merge fills empty request fields from the container")
    func mergeFillsGaps() {
        var container = SynthesizedImageConfig()
        container.user = "app"
        container.env = ["A=container", "B=container"]
        container.labels = ["x": "container", "y": "container"]
        container.entrypoint = ["/entry"]
        container.cmd = ["serve"]
        container.workingDir = "/srv"
        container.stopSignal = "SIGTERM"
        container.exposedPorts = ["80/tcp"]

        var requested = SynthesizedImageConfig()
        requested.env = ["A=user"]
        requested.labels = ["x": "user"]
        requested.exposedPorts = ["443/tcp"]

        let merged = CommitImageConfig.merge(requested, container: container)
        #expect(merged.user == "app")
        #expect(merged.env == ["A=user", "B=container"])
        #expect(merged.labels == ["x": "user", "y": "container"])
        #expect(merged.entrypoint == ["/entry"])
        #expect(merged.cmd == ["serve"])
        #expect(merged.workingDir == "/srv")
        #expect(merged.stopSignal == "SIGTERM")
        #expect(merged.exposedPorts == ["80/tcp", "443/tcp"])
    }

    @Test("a requested CMD keeps the container's entrypoint")
    func requestedCmdKeepsEntrypoint() {
        var container = SynthesizedImageConfig()
        container.entrypoint = ["/entry"]
        container.cmd = ["serve"]
        var requested = SynthesizedImageConfig()
        requested.cmd = ["debug"]

        let merged = CommitImageConfig.merge(requested, container: container)
        #expect(merged.entrypoint == ["/entry"])
        #expect(merged.cmd == ["debug"])
    }

    @Test("a requested ENTRYPOINT drops the container's Cmd")
    func requestedEntrypointDropsCmd() {
        var container = SynthesizedImageConfig()
        container.entrypoint = ["/entry"]
        container.cmd = ["serve"]
        var requested = SynthesizedImageConfig()
        requested.entrypoint = ["/other"]

        let merged = CommitImageConfig.merge(requested, container: container)
        #expect(merged.entrypoint == ["/other"])
        #expect(merged.cmd == nil)
    }
}

/// `fromContainer` with the container's own create record, as the commit route reads it.
private func fromContainer(_ container: ContainerSnapshot, image: CommitImageConfig.SourceImage?) -> SynthesizedImageConfig {
    CommitImageConfig.fromContainer(container, record: CommitImageConfig.CreateRecord.read(container), image: image)
}
