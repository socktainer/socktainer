import ContainerAPIClient
import Containerization
import ContainerizationError
import ContainerizationOCI
import Foundation
import Vapor

public typealias Platform = ContainerizationOCI.Platform

public func currentPlatform() -> Platform {
    Platform.current
}

/// Docker's `GET /info` reports `Architecture` in the `uname -m` convention
/// (`aarch64`, `x86_64`), not the OCI/GOARCH convention (`arm64`, `amd64`) that
/// `Platform.current.architecture` returns. Clients that key off `/info`
/// Architecture (e.g. MiniStack's Lambda arch detection) reject `arm64`. Map to the
/// Docker/uname value so socktainer matches real Docker on Apple Silicon.
public func dockerInfoArchitecture(_ ociArchitecture: String) -> String {
    switch ociArchitecture {
    case "arm64", "aarch64": return "aarch64"
    case "amd64", "x86_64": return "x86_64"
    default: return ociArchitecture
    }
}

/// Parses `os/arch[/variant]` or a JSON OCI platform. A value that does not parse is a 400, as in moby.
public func platformOrThrow(_ platformString: String) throws -> Platform {
    let trimmed = platformString.trimmingCharacters(in: .whitespacesAndNewlines)

    if trimmed.first == "{" {
        guard let data = trimmed.data(using: .utf8) else {
            throw Abort(.badRequest, reason: "invalid JSON-encoded OCI platform object")
        }

        do {
            return try JSONDecoder().decode(Platform.self, from: data)
        } catch {
            throw Abort(.badRequest, reason: "invalid JSON-encoded OCI platform object")
        }
    }

    do {
        return try Platform(from: trimmed)
    } catch let error as ContainerizationError {
        throw Abort(.badRequest, reason: "invalid platform \"\(platformString)\": \(error)")
    }
}

/// The `platform` query value, or nil when it is missing or empty.
public func requestedPlatform(_ platform: String?) throws -> Platform? {
    guard let platform, !platform.isEmpty else {
        return nil
    }
    return try platformOrThrow(platform)
}

/// The `platform` query value, or the host's Linux platform when it is missing or empty. For the routes where moby
/// parses it with containerd's `platforms.Parse`: create, build, pull and import.
public func requestedPlatformOrHost(_ platform: String?) throws -> Platform {
    guard let platform, !platform.isEmpty else {
        return currentPlatform()
    }
    return try platformOrThrow(normalizedPlatformString(platform))
}

/// Trims and lowercases the value and expands a lone OS or architecture, as containerd's `platforms.Parse` does: `amd64` is
/// `linux/amd64`, `linux` is Linux on the host architecture. JSON is returned unchanged.
private func normalizedPlatformString(_ platform: String) -> String {
    let value = platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !value.hasPrefix("{") else { return platform }
    if loneOperatingSystems.contains(value) {
        return "\(value)/\(currentPlatform().architecture)"
    }
    // containerd's `normalizeArch` makes `armel` arm/v6, where `Platform(from:)` would make it arm/v7.
    if value == "armel" {
        return "linux/arm/v6"
    }
    if loneArchitectures.contains(value) {
        return "linux/\(value)"
    }
    return value
}

/// The operating systems `Platform(from:)` accepts.
private let loneOperatingSystems: Set<String> = ["linux", "windows", "darwin"]

/// containerd's known architectures (`isKnownArch`) and the aliases its `normalizeArch` maps onto them, except `armel`.
private let loneArchitectures: Set<String> = [
    "386", "amd64", "amd64p32", "arm", "armbe", "arm64", "arm64be", "ppc64", "ppc64le", "loong64", "mips", "mipsle",
    "mips64", "mips64le", "mips64p32", "mips64p32le", "ppc", "riscv", "riscv64", "s390", "s390x", "sparc", "sparc64",
    "wasm", "i386", "x86_64", "x86-64", "aarch64", "armhf",
]

public func requestedOrDefaultPlatform(_ requestedPlatform: Platform?) -> Platform {
    requestedPlatform ?? Platform.current
}

public func preferredPlatformMatches(
    _ leftPlatform: Platform?,
    over rightPlatform: Platform?,
    preferredPlatform: Platform
) -> Bool {
    let leftExactMatch = leftPlatform == preferredPlatform
    let rightExactMatch = rightPlatform == preferredPlatform
    if leftExactMatch != rightExactMatch {
        return leftExactMatch
    }

    let leftArchitectureMatch = leftPlatform?.architecture == preferredPlatform.architecture
    let rightArchitectureMatch = rightPlatform?.architecture == preferredPlatform.architecture
    if leftArchitectureMatch != rightArchitectureMatch {
        return leftArchitectureMatch
    }

    let leftOSMatch = leftPlatform?.os == preferredPlatform.os
    let rightOSMatch = rightPlatform?.os == preferredPlatform.os
    if leftOSMatch != rightOSMatch {
        return leftOSMatch
    }

    return false
}
