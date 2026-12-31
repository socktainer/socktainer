import ContainerizationError
import Foundation
import Testing

@testable import socktainer

@Suite("Apple Container version check")
struct AppleContainerVersionCheckTests {

    @Test("interrupted connections report the Apple Container service as unavailable")
    func interruptedConnection() async {
        let error = await capturedError {
            throw ContainerizationError(.interrupted, message: "XPC connection error: Connection invalid")
        }

        #expect(error == .appleContainerUnavailable)
        #expect(error?.localizedDescription.contains("container system status") == true)
        #expect(error?.localizedDescription.contains("container system start") == true)
        #expect(error?.localizedDescription.contains("incompatible") == false)
    }

    @Test("XPC response timeouts report the Apple Container service as unavailable")
    func xpcResponseTimeout() async {
        let error = await capturedError {
            throw ContainerizationError(
                .internalError,
                message: "XPC timeout for request to com.apple.container.apiserver/Ping"
            )
        }

        #expect(error == .appleContainerUnavailable)
    }

    @Test("typed timeouts report the Apple Container service as unavailable")
    func typedTimeout() async {
        let error = await capturedError {
            throw ContainerizationError(.timeout, message: "Connection timed out")
        }

        #expect(error == .appleContainerUnavailable)
    }

    @Test("other internal errors remain version detection failures")
    func otherInternalError() async {
        let underlyingError = ContainerizationError(
            .internalError,
            message: "failed to decode apiServerVersion in health check"
        )
        let error = await capturedError {
            throw underlyingError
        }

        #expect(error == .versionDetectionFailed(underlyingError.localizedDescription))
    }

    @Test("a reachable service with the wrong version reports the version mismatch")
    func incompatibleVersion() async {
        let error = await capturedError {
            "apiserver version 99.0.0"
        }

        #expect(
            error
                == .incompatibleVersion(
                    detected: "99.0.0",
                    expected: getAppleContainerVersion()
                )
        )
    }

    @Test("error message text does not determine the failure classification")
    func doesNotClassifyLocalizedDescription() async {
        let underlyingError = NSError(
            domain: "AppleContainerVersionCheckTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "XPC connection interrupted"]
        )
        let error = await capturedError {
            throw underlyingError
        }

        #expect(error == .versionDetectionFailed("XPC connection interrupted"))
    }

    @Test("a source build of the required version reports a mismatch with its full version")
    func sourceBuild() async {
        let version = "\(getAppleContainerVersion())-3-g1f2bfcf"
        let error = await capturedError { version }

        #expect(error == .incompatibleVersion(detected: version, expected: getAppleContainerVersion()))
    }

    @Test("the required version passes, bare or in a version banner")
    func requiredVersion() async throws {
        let version = getAppleContainerVersion()
        try await AppleContainerVersionCheck.checkCompatibility { version }
        try await AppleContainerVersionCheck.checkCompatibility {
            "container-apiserver version \(version) (build: release, commit: 1f2bfcf)"
        }
    }

    @Test(
        "only the required version or a newer patch release of it is compatible",
        arguments: [
            ("1.6.0", "1.6.0", true),
            ("1.6.1", "1.6.0", true),
            ("1.6.10", "1.6.9", true),
            ("1.6.0", "1.6.1", false),
            ("1.6.9", "1.6.10", false),
            ("1.7.1", "1.6.0", false),
            ("2.6.1", "1.6.0", false),
            ("1.6.0-3-g1f2bfcf", "1.6.0", false),
            ("1.6.1-rc.1", "1.6.0", false),
            ("1.6.1", "1.6.0-rc.1", false),
            ("1.6.0-rc.1", "1.6.0-rc.1", true),
            ("0.0.0", "1.6.0", false),
            ("1f2bfcf", "1.6.0", false),
        ])
    func compatibility(detected: String, required: String, compatible: Bool) {
        #expect(AppleContainerVersionCheck.isCompatible(detected: detected, required: required) == compatible)
    }

    private func capturedError(
        fetchAPIServerVersion: @escaping @Sendable () async throws -> String
    ) async -> AppleContainerVersionCheck.VersionCheckError? {
        do {
            try await AppleContainerVersionCheck.checkCompatibility(
                fetchAPIServerVersion: fetchAPIServerVersion
            )
            Issue.record("Expected compatibility check to fail")
            return nil
        } catch let error as AppleContainerVersionCheck.VersionCheckError {
            return error
        } catch {
            Issue.record("Unexpected error: \(error)")
            return nil
        }
    }
}

@Suite("Apple Container compatibility action")
struct AppleContainerCompatibilityActionTests {

    @Test("a version mismatch warns and does not abort")
    func versionMismatchWarnsAndContinues() {
        let error = AppleContainerVersionCheck.VersionCheckError.incompatibleVersion(
            detected: "1.2.2",
            expected: "1.2.0"
        )

        let action = AppleContainerVersionCheck.compatibilityAction(for: error)

        guard case .proceedWithWarning(let message) = action else {
            Issue.record("Expected .proceedWithWarning, got \(action)")
            return
        }
        #expect(message.contains("1.2.2"))
        #expect(message.contains("1.2.0"))
    }

    @Test("an unreachable Apple Container service still aborts")
    func unavailableServiceStillAborts() {
        let action = AppleContainerVersionCheck.compatibilityAction(for: .appleContainerUnavailable)

        guard case .abort = action else {
            Issue.record("Expected .abort, got \(action)")
            return
        }
    }

    @Test("a version detection failure still aborts")
    func detectionFailureStillAborts() {
        let action = AppleContainerVersionCheck.compatibilityAction(
            for: .versionDetectionFailed("boom")
        )

        guard case .abort = action else {
            Issue.record("Expected .abort, got \(action)")
            return
        }
    }
}

@Suite("Apple Container check-only outcome")
struct AppleContainerCheckOnlyOutcomeTests {

    @Test("a matching version reports both versions and exits 0")
    func compatible() async {
        let required = getAppleContainerVersion()
        let outcome = await AppleContainerVersionCheck.checkOnlyOutcome {
            "container-apiserver version \(required) (build: release, commit: abc1234)"
        }

        #expect(outcome.exitCode == 0)
        #expect(outcome.message.contains("requires \(required)"))
        #expect(outcome.message.contains("reports \(required)"))
    }

    @Test("a newer patch release of the required version reports both versions and exits 0")
    func newerPatch() async throws {
        let required = getAppleContainerVersion()
        var components = required.split(separator: ".").map(String.init)
        let patch = try #require(components.last.flatMap { Int($0) })
        components[components.count - 1] = String(patch + 1)
        let newer = components.joined(separator: ".")
        let outcome = await AppleContainerVersionCheck.checkOnlyOutcome { newer }

        #expect(outcome.exitCode == 0)
        #expect(outcome.message.contains("requires \(required)"))
        #expect(outcome.message.contains("reports \(newer)"))
    }

    @Test("a version mismatch reports both versions and exits 1")
    func incompatible() async {
        let outcome = await AppleContainerVersionCheck.checkOnlyOutcome {
            "container-apiserver version 99.0.0"
        }

        #expect(outcome.exitCode == 1)
        #expect(outcome.message.contains("requires \(getAppleContainerVersion())"))
        #expect(outcome.message.contains("reports 99.0.0"))
        #expect(!outcome.message.contains("--no-check-compatibility"))
    }

    @Test("an unreachable service exits 69 and says how to start it")
    func unavailable() async {
        let outcome = await AppleContainerVersionCheck.checkOnlyOutcome {
            throw ContainerizationError(.interrupted, message: "XPC connection error: Connection invalid")
        }

        #expect(outcome.exitCode == 69)
        #expect(outcome.message.contains("requires \(getAppleContainerVersion())"))
        #expect(outcome.message.contains("container system start"))
    }

    @Test("an empty reported version is unreadable and exits 69, not a mismatch")
    func emptyVersion() async {
        for reported in ["", "  \n"] {
            let outcome = await AppleContainerVersionCheck.checkOnlyOutcome { reported }

            #expect(outcome.exitCode == 69)
            #expect(outcome.message.contains("empty version"))
        }
    }

    @Test("an undetectable version exits 69")
    func detectionFailed() async {
        let outcome = await AppleContainerVersionCheck.checkOnlyOutcome {
            throw ContainerizationError(.internalError, message: "failed to decode apiServerVersion")
        }

        #expect(outcome.exitCode == 69)
        #expect(outcome.message.contains("failed to decode apiServerVersion"))
    }
}
