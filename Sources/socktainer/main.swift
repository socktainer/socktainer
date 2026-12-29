import ArgumentParser
import BuildInfo
import ContainerResource
import Foundation
import Vapor

// Parse CLI before starting the app
let options = CLIOptions.parseOrExit()

if options.version {
    print("socktainer: \(getBuildVersion()) (git commit: \(getBuildGitCommit()))")
    exit(0)
}

// Standalone check: report and exit before anything that binds the socket,
// auto-starts Apple Container's service or touches Docker contexts.
if options.checkCompatibilityOnly {
    exit(await AppleContainerVersionCheck.runCompatibilityCheckOnly())
}

let dnsMode: DNSMode
do {
    dnsMode = try DNSMode.resolve(flag: options.dnsMode)
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(64)  // EX_USAGE
}

let socketChoice: SocketPathChoice
do {
    socketChoice = try resolveSocketPath(flag: options.socketPath)
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(64)  // EX_USAGE
}
let socketPath = socketChoice.path

let stateDirectory: URL
do {
    stateDirectory = try StateDirectory.resolve(flag: options.stateDir)
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(64)  // EX_USAGE
}
if !StateDirectory.isDefault(stateDirectory) {
    do {
        try StateDirectory.prepare(stateDirectory)
    } catch {
        FileHandle.standardError.write(Data("error: cannot create the state directory \(stateDirectory.path): \(error)\n".utf8))
        exit(73)  // EX_CANTCREAT
    }
}

if options.autoStart {
    await AppleContainerBootstrap.ensureRunning()
}

if options.checkCompatibility {
    await AppleContainerVersionCheck.performCompatibilityCheck()
}

// Held until the process ends. Taken before the socket is touched, and after Apple Container
// had a chance to create the default directory, which is its own.
let stateDirectoryLock: StateDirectoryLock
do {
    stateDirectoryLock = try StateDirectoryLock(stateDirectory)
} catch {
    FileHandle.standardError.write(Data("error: cannot use the state directory \(stateDirectory.path): \(error)\n".utf8))
    exit(73)  // EX_CANTCREAT
}

// Ignore real CLI args for Vapor: always behave like `socktainer serve`
let executable = CommandLine.arguments.first ?? "socktainer"
let vaporArgs = [executable, "serve"]

// Detect environment and set up logging
var env = try Environment.detect(arguments: vaporArgs)
try LoggingSystem.bootstrap(from: &env)

// Create and configure the Vapor application
let app = try await Application.make(env)
let homeDirectory = ProcessInfo.processInfo.environment["HOME"]
do {
    try prepareUnixSocket(for: app, socketPath: socketPath, isDefaultPath: socketChoice.isDefault)
} catch {
    // Typically a custom socket's directory open to other users: report it, rather than
    // abort with a Swift runtime trap.
    FileHandle.standardError.write(Data("error: cannot prepare the socket \(socketPath): \(error)\n".utf8))
    try? await app.asyncShutdown()
    exit(73)  // EX_CANTCREAT
}
if options.dockerContext,
    let homeDir = homeDirectory,
    !homeDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
{
    DockerContextSetup.install(homeDirectory: homeDir, socketPath: socketPath)
}
app.storage[VolumeSyncModeKey.self] = Filesystem.SyncMode.resolve(from: options.volumeSync)
app.storage[DNSModeKey.self] = dnsMode
app.storage[StateDirectoryKey.self] = stateDirectory
do {
    try await configure(app, dnsUpstreamCLI: options.dnsUpstream, dnsPortCLI: options.dnsPort)
} catch {
    // Report the reason and exit; an error thrown from top level would
    // otherwise abort the process with a Swift runtime trap.
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(78)  // EX_CONFIG
}

// Start the app
try await app.startup()
do {
    try openSocketToAllUsers(at: socketPath)
} catch {
    try? await app.asyncShutdown()
    throw error
}
try await app.running?.onStop.get()
