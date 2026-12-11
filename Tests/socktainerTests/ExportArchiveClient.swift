import ContainerResource
import Foundation

@testable import socktainer

/// Archive client whose `exportRootfs` writes `exportResult` to a temp file and records it.
actor ExportArchiveClient: ClientArchiveProtocol {
    private let exportResult: Result<Data, ClientArchiveError>
    private var exportedFile: URL?

    init(exportResult: Result<Data, ClientArchiveError>) {
        self.exportResult = exportResult
    }

    func lastExportedFile() -> URL? { exportedFile }

    nonisolated func getRootfsPath(containerId: String) -> URL {
        URL(fileURLWithPath: "/nonexistent/rootfs.ext4")
    }

    func getArchive(container: ContainerSnapshot, path: String) async throws -> (tarData: Data, stat: PathStat) {
        throw ClientArchiveError.operationFailed(message: "not under test")
    }

    func statPath(container: ContainerSnapshot, path: String) async throws -> PathStat {
        throw ClientArchiveError.operationFailed(message: "not under test")
    }

    func putArchive(container: ContainerSnapshot, path: String, tarPath: URL, noOverwriteDirNonDir: Bool) async throws {
        throw ClientArchiveError.operationFailed(message: "not under test")
    }

    func exportRootfs(container: ContainerSnapshot) async throws -> URL {
        switch exportResult {
        case .failure(let error):
            throw error
        case .success(let data):
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("export-test-\(UUID().uuidString).tar")
            try data.write(to: url)
            exportedFile = url
            return url
        }
    }
}
