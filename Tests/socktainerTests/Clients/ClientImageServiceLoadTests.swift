import ContainerAPIClient
import ContainerPersistence
import Containerization
import ContainerizationArchive
import ContainerizationOCI
import Foundation
import Logging
import Testing

@testable import socktainer

@Suite("ClientImageService load")
struct ClientImageServiceLoadTests {

    @Test("a single-manifest OCI tarball loads")
    func baselineTarballLoads() async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }

        let manifest = try fixture.writeImage()
        try fixture.writeTopIndex(manifests: [fixture.tagged(manifest, as: "crafted-baseline:latest")])

        let loaded = try await fixture.load(fixture.makeTarball())

        #expect(loaded == ["docker.io/library/crafted-baseline:latest"])
        let stored = try await ImageStore(path: fixture.storeDir).get(reference: "docker.io/library/crafted-baseline:latest")
        let storedIndex = try await stored.index()
        #expect(storedIndex.manifests.map(\.digest) == [manifest.digest])
    }

    @Test("a compressed tarball loads", arguments: [Filter.gzip])
    func compressedTarballLoads(compression: Filter) async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }

        let manifest = try fixture.writeImage()
        try fixture.writeTopIndex(manifests: [fixture.tagged(manifest, as: "crafted-compressed:latest")])

        let loaded = try await fixture.load(fixture.makeCompressedTarball(compression))

        #expect(loaded == ["docker.io/library/crafted-compressed:latest"])
    }

    @Test("a sparse multi-platform index (docker save v25+) loads the present platform")
    func sparseIndexLoadsPresentPlatform() async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }

        let manifest = try fixture.writeImage()
        try fixture.writeTopIndex(manifests: [
            fixture.tagged(manifest, as: "crafted-sparse:latest"),
            fixture.tagged(fixture.manifestWithoutBlobs(arch: "amd64"), as: "crafted-sparse:latest"),
        ])

        let loaded = try await fixture.load(fixture.makeTarball())

        #expect(loaded == ["docker.io/library/crafted-sparse:latest"])
    }

    @Test("a nested sparse index, the exact shape of docker save v25+, loads the present platform")
    func nestedSparseIndexLoadsPresentPlatform() async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }

        let manifest = try fixture.writeImage()
        let nested = try fixture.nestedIndex(of: [manifest, fixture.manifestWithoutBlobs(arch: "amd64")])
        try fixture.writeTopIndex(manifests: [fixture.tagged(nested, as: "crafted-nested:latest")])

        let loaded = try await fixture.load(fixture.makeTarball())

        #expect(loaded == ["docker.io/library/crafted-nested:latest"])
    }

    @Test("a tarball with no loadable manifest is rejected")
    func tarballWithNoLoadableManifestIsRejected() async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }

        try fixture.writeTopIndex(manifests: [fixture.tagged(fixture.manifestWithoutBlobs(arch: "arm64"), as: "crafted-hollow:latest")])
        let tarball = try fixture.makeTarball()

        await #expect(throws: OCILayoutPruner.PruneError.nothingLoadable) {
            try await fixture.load(tarball)
        }
    }

    @Test("a legacy docker-archive tarball with an empty manifest list is rejected")
    func legacyEmptyManifestTarballIsRejected() async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }

        let tarball = try fixture.makeLegacyTarballWithEmptyManifest()

        await #expect(throws: OCILayoutPruner.PruneError.nothingLoadable) {
            try await fixture.load(tarball)
        }
    }

    @Test("a multi-tag save sharing one manifest blob loads every tag, even when its blobs are already in the store")
    func multiTagSaveLoadsEveryTag() async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }

        let manifest = try fixture.writeImage()
        try fixture.writeTopIndex(manifests: [
            fixture.tagged(manifest, as: "crafted-one:latest"),
            fixture.tagged(manifest, as: "crafted-two:latest"),
        ])

        let tarball = try fixture.makeTarball()
        let loaded = try await fixture.load(tarball)
        let reloaded = try await fixture.load(tarball)

        let bothTags = [
            "docker.io/library/crafted-one:latest",
            "docker.io/library/crafted-two:latest",
        ]
        #expect(loaded == bothTags)
        #expect(reloaded == bothTags)
    }

    @Test("a deleted image loads again from the same tarball")
    func deletedImageLoadsAgain() async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }

        let manifest = try fixture.writeImage()
        try fixture.writeTopIndex(manifests: [
            fixture.tagged(manifest, as: "crafted-one:latest"),
            fixture.tagged(manifest, as: "crafted-two:latest"),
        ])
        let tarball = try fixture.makeTarball()
        _ = try await fixture.load(tarball)

        let store = try ImageStore(path: fixture.storeDir)
        try await store.delete(reference: "docker.io/library/crafted-one:latest", performCleanup: true)
        try await store.delete(reference: "docker.io/library/crafted-two:latest", performCleanup: true)

        let reloaded = try await fixture.load(tarball)

        #expect(
            reloaded == [
                "docker.io/library/crafted-one:latest",
                "docker.io/library/crafted-two:latest",
            ])
    }

    @Test("a saved image loads back into an empty store")
    func savedImageLoadsBackIntoEmptyStore() async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }

        let manifest = try fixture.writeImage()
        try fixture.writeTopIndex(manifests: [fixture.tagged(manifest, as: "crafted-roundtrip:latest")])
        _ = try await fixture.load(fixture.makeTarball())

        let saved = try await fixture.saveTarball(references: ["docker.io/library/crafted-roundtrip:latest"])

        let reloaded = try await fixture.loadIntoEmptyStore(saved)

        #expect(reloaded == ["docker.io/library/crafted-roundtrip:latest"])
    }

    @Test("a multi-tag save loads back into an empty store with every tag")
    func multiTagSaveLoadsBackIntoEmptyStore() async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }

        let manifest = try fixture.writeImage()
        try fixture.writeTopIndex(manifests: [
            fixture.tagged(manifest, as: "crafted-one:latest"),
            fixture.tagged(manifest, as: "crafted-two:latest"),
        ])
        _ = try await fixture.load(fixture.makeTarball())

        let saved = try await fixture.saveTarball(
            references: [
                "docker.io/library/crafted-one:latest",
                "docker.io/library/crafted-two:latest",
            ])

        let reloaded = try await fixture.loadIntoEmptyStore(saved)

        #expect(
            reloaded == [
                "docker.io/library/crafted-one:latest",
                "docker.io/library/crafted-two:latest",
            ])
    }

    /// busybox:1.33 has these media types.
    @Test(
        "save of a pulled image with Docker media types loads back, with or without a platform",
        arguments: [true, false])
    func savesPulledDockerMediaTypeImage(withPlatform: Bool) async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }
        let reference = try await fixture.storePartialDockerImage()

        let saved = try await fixture.saveTarball(references: [reference], platform: withPlatform ? Platform(arch: "arm64", os: "linux") : nil)

        #expect(try await fixture.loadIntoEmptyStore(saved) == [reference])
    }

    @Test("save of several stored platforms puts the host's last, which a load keeps", arguments: [true, false])
    func savesHostPlatformLast(listed: Bool) async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }
        let host = Platform.current.architecture
        var manifests = try [host, "s390x"].map { try fixture.writeImage(arch: $0) }
        if !listed { manifests[0].platform = nil }
        let reference = try await fixture.storeImage(index: fixture.nestedIndex(of: manifests))

        let saved = try await fixture.saveTarball(references: [reference])

        #expect(try fixture.savedArchitectures(in: saved) == ["s390x", host])
    }

    @Test("save --platform checks the config of a manifest without a platform", arguments: ["arm64", "s390x"])
    func savePlatformChecksConfig(arch: String) async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }
        var manifest = try fixture.writeImage()
        manifest.platform = nil
        let reference = try await fixture.storeImage(index: fixture.nestedIndex(of: [manifest]))

        let saved = try? await fixture.saveTarball(references: [reference], platform: Platform(arch: arch, os: "linux"))

        #expect((saved != nil) == (arch == "arm64"))
    }

    @Test("save --platform checks the config of a manifest listed without a variant", arguments: ["v7", "v6"])
    func savePlatformChecksConfigVariant(variant: String) async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }
        let manifest = try fixture.writeImage(arch: "arm", configVariant: "v7")
        let reference = try await fixture.storeImage(index: fixture.nestedIndex(of: [manifest]))

        let saved = try? await fixture.saveTarball(references: [reference], platform: Platform(arch: "arm", os: "linux", variant: variant))

        #expect((saved != nil) == (variant == "v7"))
    }

    @Test("save of a platform the image lacks, or whose blobs are missing, is a not-found error", arguments: ["s390x", "amd64"])
    func saveOfAbsentPlatformFails(arch: String) async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }
        let reference = try await fixture.storePartialDockerImage()

        await #expect {
            _ = try await fixture.saveTarball(references: [reference], platform: Platform(arch: arch, os: "linux"))
        } throws: { error in
            guard case ClientImageError.notFound = error else { return false }
            return true
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.exportDir.path).isEmpty)
    }

    @Test("concurrent loads into one store keep every tag (#518)")
    func concurrentLoadsKeepEveryTag() async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }

        let manifest = try fixture.writeImage()
        let rounds = 10
        var tarballs: [(URL, URL)] = []
        for round in 0..<rounds {
            try fixture.writeTopIndex(manifests: [fixture.tagged(manifest, as: "crafted-a:\(round)")])
            let first = try fixture.makeTarball(named: "a-\(round).tar")
            try fixture.writeTopIndex(manifests: [fixture.tagged(manifest, as: "crafted-b:\(round)")])
            let second = try fixture.makeTarball(named: "b-\(round).tar")
            tarballs.append((first, second))
        }

        for (first, second) in tarballs {
            async let loadedFirst = fixture.load(first)
            async let loadedSecond = fixture.load(second)
            _ = try await (loadedFirst, loadedSecond)
        }

        let stored = Set(try await ImageStore(path: fixture.storeDir).list().map(\.reference))
        let expected = Set(
            (0..<rounds).flatMap { round in
                ["docker.io/library/crafted-a:\(round)", "docker.io/library/crafted-b:\(round)"]
            })
        #expect(expected.subtracting(stored).isEmpty, "lost tags: \(expected.subtracting(stored).sorted())")
    }

    @Test("the shared store is one instance per path")
    func sharedStoreIsOneInstancePerPath() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shared-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = try SharedImageStore.store(path: dir)
        let second = try SharedImageStore.store(path: dir.appendingPathComponent("sub/.."))
        let other = try SharedImageStore.store(path: dir.appendingPathComponent("other"))

        #expect(first === second)
        #expect(first !== other)
    }

    @Test("a domain-less name in the tarball is stored under its canonical key")
    func shortNameStoredCanonical() async throws {
        let fixture = try ImageTarballFixture()
        defer { fixture.cleanUp() }

        let manifest = try fixture.writeImage()
        try fixture.writeTopIndex(manifests: [fixture.named(manifest, ["io.containerd.image.name": "crafted-short:latest"])])

        let loaded = try await fixture.load(fixture.makeTarball())

        #expect(loaded == ["docker.io/library/crafted-short:latest"])
    }

    @Test("the canonical name is stamped into the Apple name annotation")
    func stampsCanonicalAnnotation() {
        let config = ContainerSystemConfig()
        func stamped(_ annotations: [String: String]?) -> String? {
            let descriptor = Descriptor(
                mediaType: MediaTypes.imageManifest, digest: "sha256:" + String(repeating: "a", count: 64), size: 1, annotations: annotations)
            return ClientImageService.canonicallyNamed(descriptor, containerSystemConfig: config).annotations?[AnnotationKeys.containerizationImageName]
        }
        #expect(
            stamped([AnnotationKeys.containerizationImageName: "mongo", AnnotationKeys.containerdImageName: "docker.io/library/other:1"])
                == "docker.io/library/mongo:latest")
        #expect(stamped([AnnotationKeys.containerdImageName: "docker.io/library/mongo:7"]) == "docker.io/library/mongo:7")
        #expect(stamped([AnnotationKeys.openContainersImageName: "busybox:latest"]) == "docker.io/library/busybox:latest")
        #expect(stamped([AnnotationKeys.openContainersImageName: "latest"]) == nil)
        #expect(stamped(nil) == nil)
    }
}

private struct ImageTarballFixture {
    let workDir: URL
    let layoutDir: URL
    let storeDir: URL
    let service = ClientImageService(containerSystemConfig: ContainerSystemConfig())
    let logger = Logger(label: "test")

    init() throws {
        workDir = FileManager.default.temporaryDirectory.appendingPathComponent("image-load-\(UUID().uuidString)")
        layoutDir = workDir.appendingPathComponent("layout")
        storeDir = workDir.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: layoutDir.appendingPathComponent("blobs/sha256"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try Data(#"{"imageLayoutVersion":"1.0.0"}"#.utf8).write(to: layoutDir.appendingPathComponent("oci-layout"))
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: workDir)
    }

    /// Stores an image as a pull does: Docker media types, arm64 blobs only, amd64 just listed.
    func storePartialDockerImage() async throws -> String {
        let manifest = try writeImage(docker: true)
        let absent = manifestWithoutBlobs(arch: "amd64")
        let index = try writeBlob(JSONEncoder().encode(Index(mediaType: MediaTypes.dockerManifestList, manifests: [manifest, absent])))
        return try await storeImage(index: Descriptor(mediaType: MediaTypes.dockerManifestList, digest: index.digest, size: index.size))
    }

    /// Not through the service, whose pruner drops manifests without blobs from the index.
    func storeImage(index: Descriptor) async throws -> String {
        try writeTopIndex(manifests: [tagged(index, as: "crafted-stored:latest")])
        return try await SharedImageStore.store(path: storeDir).load(from: layoutDir)[0].reference
    }

    /// The architecture of each `manifest.json` entry, in order.
    func savedArchitectures(in tarball: URL) throws -> [String] {
        let extracted = workDir.appendingPathComponent("extracted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        try ArchiveUtility.extract(tarPath: tarball, to: extracted)
        let entries = try JSONDecoder().decode([TarManifest].self, from: Data(contentsOf: extracted.appendingPathComponent("manifest.json")))
        return try entries.map { entry in
            let config = try Data(contentsOf: extracted.appendingPathComponent(#require(entry.config)))
            return try JSONDecoder().decode(Platform.self, from: config).architecture
        }
    }

    /// `configVariant` is named only by the config, not by the returned index entry.
    func writeImage(
        arch: String = "arm64", configVariant: String? = nil, content: String = "hello from crafted image\n", docker: Bool = false
    ) throws -> Descriptor {
        let variant = configVariant.map { #""variant":"\#($0)","# } ?? ""
        let layer = try writeLayerBlob(content: content)
        let config = try writeBlob(
            Data(#"{"architecture":"\#(arch)",\#(variant)"os":"linux","config":{},"rootfs":{"type":"layers","diff_ids":["\#(layer.digest)"]}}"#.utf8))
        let manifest = Manifest(
            mediaType: docker ? MediaTypes.dockerManifest : MediaTypes.imageManifest,
            config: Descriptor(mediaType: docker ? MediaTypes.dockerImageConfig : MediaTypes.imageConfig, digest: config.digest, size: config.size),
            layers: [Descriptor(mediaType: docker ? MediaTypes.dockerImageLayer : MediaTypes.imageLayer, digest: layer.digest, size: layer.size)]
        )
        let written = try writeBlob(JSONEncoder().encode(manifest))
        return Descriptor(
            mediaType: docker ? MediaTypes.dockerManifest : MediaTypes.imageManifest,
            digest: written.digest,
            size: written.size,
            platform: Platform(arch: arch, os: "linux")
        )
    }

    func named(_ descriptor: Descriptor, _ annotations: [String: String]) -> Descriptor {
        Descriptor(
            mediaType: descriptor.mediaType, digest: descriptor.digest, size: descriptor.size, annotations: annotations,
            platform: descriptor.platform)
    }

    func tagged(_ descriptor: Descriptor, as reference: String) -> Descriptor {
        Descriptor(
            mediaType: descriptor.mediaType,
            digest: descriptor.digest,
            size: descriptor.size,
            annotations: [
                "io.containerd.image.name": "docker.io/library/\(reference)",
                "org.opencontainers.image.ref.name": reference,
            ],
            platform: descriptor.platform
        )
    }

    func manifestWithoutBlobs(arch: String) -> Descriptor {
        Descriptor(
            mediaType: MediaTypes.imageManifest,
            digest: "sha256:" + String(repeating: "a", count: 64),
            size: 500,
            platform: Platform(arch: arch, os: "linux")
        )
    }

    func nestedIndex(of manifests: [Descriptor]) throws -> Descriptor {
        let written = try writeBlob(JSONEncoder().encode(Index(manifests: manifests)))
        return Descriptor(mediaType: MediaTypes.index, digest: written.digest, size: written.size)
    }

    func writeTopIndex(manifests: [Descriptor]) throws {
        try JSONEncoder().encode(Index(manifests: manifests)).write(to: layoutDir.appendingPathComponent("index.json"))
    }

    func makeTarball(named name: String = "image.tar") throws -> URL {
        let tarball = workDir.appendingPathComponent(name)
        try ArchiveUtility.create(tarPath: tarball, from: layoutDir)
        return tarball
    }

    func makeCompressedTarball(_ compression: Filter) throws -> URL {
        let tarball = workDir.appendingPathComponent("image.tar.\(compression.rawValue)")
        let writer = try ArchiveWriter(format: .paxRestricted, filter: compression, file: tarball)
        try writer.archiveDirectory(layoutDir)
        try writer.finishEncoding()
        return tarball
    }

    func makeLegacyTarballWithEmptyManifest() throws -> URL {
        let legacyDir = workDir.appendingPathComponent("legacy")
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: legacyDir.appendingPathComponent("manifest.json"))
        let tarball = workDir.appendingPathComponent("legacy.tar")
        try ArchiveUtility.create(tarPath: tarball, from: legacyDir)
        return tarball
    }

    func load(_ tarball: URL) async throws -> [String] {
        try await load(tarball, into: storeDir)
    }

    func loadIntoEmptyStore(_ tarball: URL) async throws -> [String] {
        try await load(tarball, into: workDir.appendingPathComponent("store-\(UUID().uuidString)"))
    }

    var exportDir: URL { workDir.appendingPathComponent("export") }

    func saveTarball(references: [String], platform: Platform? = nil) async throws -> URL {
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let saved = try await service.exportTarball(
            resolvedReferences: references,
            platform: platform,
            appleContainerAppSupportUrl: storeDir,
            logger: logger,
            temporaryDirectory: exportDir
        )
        let kept = workDir.appendingPathComponent("saved-\(UUID().uuidString).tar")
        try FileManager.default.moveItem(at: saved, to: kept)
        return kept
    }

    private func load(_ tarball: URL, into store: URL) async throws -> [String] {
        try await service.load(
            tarballPath: tarball,
            platform: Platform(arch: "arm64", os: "linux"),
            appleContainerAppSupportUrl: store,
            logger: logger
        )
    }

    private func writeLayerBlob(content: String) throws -> (digest: String, size: Int64) {
        let rootfs = workDir.appendingPathComponent("rootfs")
        try FileManager.default.createDirectory(at: rootfs, withIntermediateDirectories: true)
        try Data(content.utf8).write(to: rootfs.appendingPathComponent("hello.txt"))
        let layerTar = workDir.appendingPathComponent("layer.tar")
        try ArchiveUtility.create(tarPath: layerTar, from: rootfs)
        return try writeBlob(Data(contentsOf: layerTar))
    }

    private func writeBlob(_ data: Data) throws -> (digest: String, size: Int64) {
        let digest = "sha256:" + data.sha256Hex()
        try data.write(to: layoutDir.appendingPathComponent("blobs/sha256/\(digest.dropFirst("sha256:".count))"))
        return (digest, Int64(data.count))
    }
}
