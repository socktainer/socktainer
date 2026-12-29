import Foundation
import Testing
import Vapor

@testable import socktainer

@Suite class SocketUtilityTests {
    private var app: Application

    init() async throws {
        app = try await Application.make(.testing)
    }

    @Test
    func testPrepareUnixSocketThrowsWhenHomeIsMissing() async throws {
        do {
            try prepareUnixSocket(for: app, homeDirectory: nil)
            Issue.record("Expected prepareUnixSocket to throw when homeDirectory is nil")
        } catch {
            // Expected error, test passes
        }

        // Explicitly shutdown at the end of the test
        try await app.asyncShutdown()
    }

    @Test
    func testPrepareUnixSocketCreatesDirectoryAndRemovesOldSocket() async throws {
        let fileManager = FileManager.default
        let tempHome = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let socketDir = tempHome.appendingPathComponent(".socktainer")
        let socketPath = socketDir.appendingPathComponent("container.sock")

        try fileManager.createDirectory(at: socketDir, withIntermediateDirectories: true)
        fileManager.createFile(atPath: socketPath.path, contents: Data())

        try prepareUnixSocket(for: app, homeDirectory: tempHome.path)

        #expect(fileManager.fileExists(atPath: socketDir.path))
        #expect(!fileManager.fileExists(atPath: socketPath.path))
        #expect(app.http.server.configuration.address == .unixDomainSocket(path: socketPath.path))

        try? fileManager.removeItem(at: tempHome)

        // Explicitly shutdown at the end of the test
        try await app.asyncShutdown()

    }
}

@Suite("SocketUtility permissions")
struct SocketUtilityPermissionsTests {

    private func makeShortTempDirectory() -> String {
        "/tmp/skt-\(UUID().uuidString.prefix(8))"
    }

    private func posixPermissions(of path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    @Test("A missing socket directory is created owner-only (0700)")
    func createsMissingDirectoryOwnerOnly() throws {
        let directory = makeShortTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        try restrictDirectoryToOwner(at: directory)

        #expect(try posixPermissions(of: directory) == 0o700)
    }

    @Test("An existing socket directory with loose permissions is corrected to 0700")
    func correctsExistingDirectoryToOwnerOnly() throws {
        let directory = makeShortTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])

        try restrictDirectoryToOwner(at: directory)

        #expect(try posixPermissions(of: directory) == 0o700)
    }

    @Test("A bound unix socket is opened to all users (0666)")
    func opensBoundSocketToAllUsers() throws {
        let directory = makeShortTempDirectory()
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let socketPath = "\(directory)/container.sock"

        let fd = try boundUnixSocket(at: socketPath)
        defer { close(fd) }

        try openSocketToAllUsers(at: socketPath)

        #expect(try posixPermissions(of: socketPath) == 0o666)
    }

    private func boundUnixSocket(at path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(.EIO)
        }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = path.utf8CString
        try #require(pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            pathBytes.withUnsafeBytes { source in
                destination.copyMemory(from: UnsafeRawBufferPointer(rebasing: source.prefix(destination.count)))
            }
        }

        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if bindResult != 0 {
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return fd
    }
}

@Suite("SocketUtility socket path")
struct SocketPathTests {

    @Test("No flag nor env: the default socket under HOME")
    func defaultsUnderHome() throws {
        let choice = try resolveSocketPath(flag: nil, environment: ["HOME": "/Users/test"])
        #expect(choice == SocketPathChoice(path: "/Users/test/.socktainer/container.sock", isDefault: true))
    }

    @Test("SOCKTAINER_SOCKET_PATH moves the socket")
    func envMovesSocket() throws {
        let choice = try resolveSocketPath(
            flag: nil, environment: ["HOME": "/Users/test", "SOCKTAINER_SOCKET_PATH": "/tmp/skt-env/api.sock"])
        #expect(choice == SocketPathChoice(path: "/tmp/skt-env/api.sock", isDefault: false))
    }

    @Test("--socket-path wins over SOCKTAINER_SOCKET_PATH, and is standardized")
    func flagWinsOverEnv() throws {
        let choice = try resolveSocketPath(
            flag: "/tmp/skt-flag/./sub/../api.sock",
            environment: ["HOME": "/Users/test", "SOCKTAINER_SOCKET_PATH": "/tmp/skt-env/api.sock"])
        #expect(choice == SocketPathChoice(path: "/tmp/skt-flag/api.sock", isDefault: false))
    }

    @Test("An empty SOCKTAINER_SOCKET_PATH is ignored")
    func emptyEnvIgnored() throws {
        let choice = try resolveSocketPath(flag: nil, environment: ["HOME": "/Users/test", "SOCKTAINER_SOCKET_PATH": ""])
        #expect(choice.isDefault)
    }

    @Test("A custom path needs no HOME")
    func customPathNeedsNoHome() throws {
        #expect(try resolveSocketPath(flag: "/tmp/skt/api.sock", environment: [:]).path == "/tmp/skt/api.sock")
    }

    @Test("The default path without HOME is an error")
    func defaultWithoutHomeThrows() {
        #expect(throws: UnixSocketError.self) {
            try resolveSocketPath(flag: nil, environment: [:])
        }
    }

    @Test("A relative path is refused, naming its source", arguments: ["--socket-path", "SOCKTAINER_SOCKET_PATH"])
    func relativePathRefused(source: String) {
        let flag: String? = source == "--socket-path" ? "api.sock" : nil
        let env = source == "SOCKTAINER_SOCKET_PATH" ? ["SOCKTAINER_SOCKET_PATH": "api.sock"] : [:]
        do {
            _ = try resolveSocketPath(flag: flag, environment: env)
            Issue.record("Expected a relative socket path to be refused")
        } catch {
            #expect("\(error)".contains(source))
            #expect("\(error)".contains("must be absolute"))
        }
    }

    @Test("A path too long for a Unix socket is refused")
    func overlongPathRefused() {
        let path = "/tmp/" + String(repeating: "a", count: maxUnixSocketPathBytes)
        #expect(throws: UnixSocketError.self) {
            try resolveSocketPath(flag: path, environment: [:])
        }
    }
}

@Suite("SocketUtility custom socket directory")
struct CustomSocketDirectoryTests {

    private func makeShortTempDirectory() -> String {
        "/tmp/skt-\(UUID().uuidString.prefix(8))"
    }

    private func posixPermissions(of path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private func withApp(_ body: (Application) throws -> Void) async throws {
        let app = try await Application.make(.testing)
        do {
            try body(app)
        } catch {
            try await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    /// Leaves a socket file at `path`, as an instance that did not clean up does.
    private func makeSocket(at path: String) throws {
        // Never listening: a child process another test spawns meanwhile may keep a copy of
        // the descriptor, and so would keep a listening socket served.
        close(try bindSocket(at: path))
    }

    /// Serves on a socket at `path`, as a running instance does, until the result is closed.
    private func listen(at path: String) throws -> Int32 {
        let fd = try bindSocket(at: path)
        try #require(Darwin.listen(fd, 16) == 0)
        return fd
    }

    private func bindSocket(at path: String, type: Int32 = SOCK_STREAM) throws -> Int32 {
        let fd = socket(AF_UNIX, type, 0)
        try #require(fd >= 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(bound == 0)
        return fd
    }

    private func chmod(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    @Test("A socket another process serves on is refused, and left as it is", arguments: [true, false])
    func refusesSocketInUse(isDefaultPath: Bool) async throws {
        let directory = makeShortTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let socketPath = "\(directory)/api.sock"
        let fd = try listen(at: socketPath)
        defer { close(fd) }

        try await withApp { app in
            #expect {
                try prepareUnixSocket(for: app, socketPath: socketPath, isDefaultPath: isDefaultPath)
            } throws: {
                if case UnixSocketError.socketInUse(path: socketPath) = $0 { true } else { false }
            }
            #expect(app.controlSocketPath == nil)
        }
        #expect(try isSocketInUse(at: socketPath))
    }

    @Test("A path another instance is starting on is refused until that one shuts down", arguments: [true, false])
    func refusesPathOfStartingInstance(isDefaultPath: Bool) async throws {
        let directory = makeShortTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let socketPath = "\(directory)/api.sock"

        // Not serving yet: it only does once the app starts.
        let starting = try await Application.make(.testing)
        try prepareUnixSocket(for: starting, socketPath: socketPath, isDefaultPath: isDefaultPath)
        try await withApp { app in
            #expect {
                try prepareUnixSocket(for: app, socketPath: socketPath, isDefaultPath: isDefaultPath)
            } throws: {
                if case UnixSocketError.socketInUse(path: socketPath) = $0 { true } else { false }
            }
        }
        try await starting.asyncShutdown()

        try await withApp { app in
            try prepareUnixSocket(for: app, socketPath: socketPath, isDefaultPath: isDefaultPath)
        }
    }

    @Test("A socket that cannot be checked is refused, and left as it is", arguments: [true, false])
    func refusesUncheckableSocket(isDefaultPath: Bool) async throws {
        let directory = makeShortTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let socketPath = "\(directory)/api.sock"
        // In use, but a stream connection to it fails with EPROTOTYPE, not ECONNREFUSED.
        let fd = try bindSocket(at: socketPath, type: SOCK_DGRAM)
        defer { close(fd) }

        try await withApp { app in
            #expect {
                try prepareUnixSocket(for: app, socketPath: socketPath, isDefaultPath: isDefaultPath)
            } throws: {
                if case UnixSocketError.socketCheckFailed(path: socketPath, reason: _) = $0 { true } else { false }
            }
        }
        #expect(FileManager.default.fileExists(atPath: socketPath))
    }

    @Test("A directory or file at the socket path is refused, and left as it is", arguments: [true, false])
    func refusesNonSocket(isDirectory: Bool) async throws {
        let directory = makeShortTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let target = "\(directory)/project"
        let content = isDirectory ? "\(target)/file" : target
        try FileManager.default.createDirectory(
            atPath: isDirectory ? target : directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try "precious".write(toFile: content, atomically: false, encoding: .utf8)

        try await withApp { app in
            #expect {
                try prepareUnixSocket(for: app, socketPath: target, isDefaultPath: false)
            } throws: {
                if case UnixSocketError.notASocket(path: target) = $0 { true } else { false }
            }
        }
        #expect(try String(contentsOfFile: content, encoding: .utf8) == "precious")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory) == ["project"])
    }

    @Test("An owner-only directory whose access control list lets others in is refused, a deny entry is fine")
    func checksAccessControlList() async throws {
        let directory = makeShortTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        try chmod("+a", "everyone deny delete", directory)
        try requireOwnerOnlyDirectory(at: directory)

        try chmod("+a", "everyone allow search", directory)
        #expect(try posixPermissions(of: directory) == 0o700)
        #expect(throws: UnixSocketError.self) { try requireOwnerOnlyDirectory(at: directory) }
    }

    @Test("A directory created with an inherited access grant is refused, and not left behind")
    func checksInheritedAccessControlList() throws {
        let parent = makeShortTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: parent) }
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try chmod("+a", "everyone allow search,file_inherit,directory_inherit", parent)
        #expect(throws: UnixSocketError.self) { try requireOwnerOnlyDirectory(at: "\(parent)/new/nested") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent) == [])
    }

    @Test("A missing custom socket directory is created owner-only, and the bound path recorded")
    func createsMissingDirectory() async throws {
        let directory = makeShortTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let socketPath = "\(directory)/api.sock"

        try await withApp { app in
            try prepareUnixSocket(for: app, socketPath: socketPath, isDefaultPath: false)
            #expect(app.http.server.configuration.address == .unixDomainSocket(path: socketPath))
            #expect(app.controlSocketPath == socketPath)
        }
        #expect(try posixPermissions(of: directory) == 0o700)
    }

    @Test("An existing owner-only custom directory is used as it is, its stale socket removed")
    func usesExistingPrivateDirectory() async throws {
        let directory = makeShortTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let socketPath = "\(directory)/api.sock"
        try makeSocket(at: socketPath)

        try await withApp { app in
            try prepareUnixSocket(for: app, socketPath: socketPath, isDefaultPath: false)
        }
        #expect(!FileManager.default.fileExists(atPath: socketPath))
        #expect(try posixPermissions(of: directory) == 0o700)
    }

    @Test("An existing custom directory open to others is refused, and left as it is")
    func refusesOpenDirectory() async throws {
        let directory = makeShortTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])

        try await withApp { app in
            #expect(throws: UnixSocketError.self) {
                try prepareUnixSocket(for: app, socketPath: "\(directory)/api.sock", isDefaultPath: false)
            }
            #expect(app.controlSocketPath == nil)
        }
        #expect(try posixPermissions(of: directory) == 0o755)
    }

    @Test("A symlink to a directory open to others is refused, whatever the link's own mode")
    func refusesSymlinkToOpenDirectory() async throws {
        let directory = makeShortTempDirectory()
        let link = makeShortTempDirectory()
        defer {
            try? FileManager.default.removeItem(atPath: link)
            try? FileManager.default.removeItem(atPath: directory)
        }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: directory)
        try #require(lchmod(link, 0o700) == 0)

        try await withApp { app in
            #expect(throws: UnixSocketError.self) {
                try prepareUnixSocket(for: app, socketPath: "\(link)/api.sock", isDefaultPath: false)
            }
        }
    }

    @Test("A symlink to an owner-only directory is accepted, whatever the link's own mode")
    func acceptsSymlinkToPrivateDirectory() async throws {
        let directory = makeShortTempDirectory()
        let link = makeShortTempDirectory()
        defer {
            try? FileManager.default.removeItem(atPath: link)
            try? FileManager.default.removeItem(atPath: directory)
        }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: directory)
        try #require(lchmod(link, 0o755) == 0)

        try await withApp { app in
            try prepareUnixSocket(for: app, socketPath: "\(link)/api.sock", isDefaultPath: false)
        }
    }
}
