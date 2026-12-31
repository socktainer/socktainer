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

if options.autoStart {
    await AppleContainerBootstrap.ensureRunning()
}

if options.checkCompatibility {
    await AppleContainerVersionCheck.performCompatibilityCheck()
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
try prepareUnixSocket(for: app, homeDirectory: homeDirectory)
if options.dockerContext,
    let homeDir = homeDirectory,
    !homeDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
{
    DockerContextSetup.install(homeDirectory: homeDir)
}
app.storage[VolumeSyncModeKey.self] = Filesystem.SyncMode.resolve(from: options.volumeSync)
app.storage[DNSModeKey.self] = dnsMode
do {
    try await configure(app, dnsUpstreamCLI: options.dnsUpstream)
} catch {
    // Report the reason and exit; an error thrown from top level would
    // otherwise abort the process with a Swift runtime trap.
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(78)  // EX_CONFIG
}

// Start the app
try await app.startup()
do {
    try openUnixSocketToAllUsers(homeDirectory: homeDirectory)
} catch {
    try? await app.asyncShutdown()
    throw error
}
try await app.running?.onStop.get()
