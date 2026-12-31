import Testing

@testable import socktainer

/// Regression tests for issue #258's DoD item: attach-WS (and the HTTP attach route, which
/// shares this exact sequence) must persist only an observed exit code, never a synthetic
/// value, when the wait() XPC round-trip throws transiently. `wait` is injectable so this is
/// verified end to end — retry, dual-id recording, and auto-remove dispatch — without a live
/// Apple Container process.
@Suite("ContainerProcessExitMonitor")
struct ContainerProcessExitMonitorTests {

    @Test("a transient wait() throw does not surface as a synthetic exit code under either id")
    func transientThrowStillRecordsTheObservedCode() async {
        let hexId = "hex-\(Int.random(in: 100000...999999))"
        let nativeId = "native-\(Int.random(in: 100000...999999))"
        var calls = 0

        let code = await ContainerProcessExitMonitor.run(
            wait: {
                calls += 1
                if calls < 3 { throw TransientWaitError() }
                return 7
            },
            hexId: hexId,
            nativeId: nativeId,
            fallbackImage: "alpine:latest",
            fallbackLabels: [:],
            dnsServer: nil,
            broadcaster: nil,
            runEpoch: 0,
            codeGeneration: await ContainerExitCodeStore.shared.currentGeneration(id: nativeId),
            outputFlushGraceNs: 0,
            exitCodeRetryDelayNs: 0
        )

        #expect(code == 7, "the retried, authoritative code must be returned, not a synthetic -1")
        #expect(calls == 3)
        #expect(await ContainerExitCodeStore.shared.get(id: nativeId) == 7)
        #expect(await ContainerExitCodeStore.shared.get(id: hexId) == 7)

        await ContainerExitCodeStore.shared.remove(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: hexId)
    }

    @Test("a run's late exit does not overwrite the code of a start that came after it")
    func lateExitKeepsNewerCode() async {
        let hexId = "hex-\(Int.random(in: 100000...999999))"
        let nativeId = "native-\(Int.random(in: 100000...999999))"

        let code = await ContainerProcessExitMonitor.run(
            wait: {
                // A restart's start failed while this run's exit was being resolved.
                let generation = await ContainerExitCodeStore.shared.beginLaunch(id: nativeId, hexId: hexId)
                _ = await ContainerExitCodeStore.shared.recordFailedStart(id: nativeId, code: ContainerStartRoute.unknownExitCode, generation: generation)
                return 0
            },
            hexId: hexId,
            nativeId: nativeId,
            fallbackImage: "alpine:latest",
            fallbackLabels: [:],
            dnsServer: nil,
            broadcaster: nil,
            runEpoch: 0,
            codeGeneration: await ContainerExitCodeStore.shared.currentGeneration(id: nativeId),
            outputFlushGraceNs: 0,
            exitCodeRetryDelayNs: 0
        )

        #expect(code == 0)
        #expect(await ContainerExitCodeStore.shared.get(id: nativeId) == ContainerStartRoute.unknownExitCode)
        #expect(await ContainerExitCodeStore.shared.get(id: hexId) == nil)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("a run whose monitor begins after a later start failed keeps that start's code")
    func lateMonitorKeepsFailedStartCode() async {
        let hexId = "hex-\(Int.random(in: 100000...999999))"
        let nativeId = "native-\(Int.random(in: 100000...999999))"
        // Handed over with the process when the run started.
        let codeGeneration = await ContainerExitCodeStore.shared.currentGeneration(id: nativeId)
        _ = await ContainerExitCodeStore.shared.recordFailedStart(
            id: nativeId, code: ContainerStartRoute.unknownExitCode,
            generation: await ContainerExitCodeStore.shared.beginLaunch(id: nativeId, hexId: hexId))

        _ = await ContainerProcessExitMonitor.run(
            wait: { 0 },
            hexId: hexId,
            nativeId: nativeId,
            fallbackImage: "alpine:latest",
            fallbackLabels: [:],
            dnsServer: nil,
            broadcaster: nil,
            runEpoch: 0,
            codeGeneration: codeGeneration,
            outputFlushGraceNs: 0,
            exitCodeRetryDelayNs: 0
        )

        #expect(await ContainerExitCodeStore.shared.get(id: nativeId) == ContainerStartRoute.unknownExitCode)
        #expect(await ContainerExitCodeStore.shared.get(id: hexId) == nil)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
    }

    @Test("wait() failing on every attempt records the failure sentinel, not exit code 0")
    func persistentFailureRecordsSentinelNotZero() async {
        let hexId = "hex-\(Int.random(in: 100000...999999))"
        let nativeId = "native-\(Int.random(in: 100000...999999))"

        let code = await ContainerProcessExitMonitor.run(
            wait: { throw TransientWaitError() },
            hexId: hexId,
            nativeId: nativeId,
            fallbackImage: "alpine:latest",
            fallbackLabels: [:],
            dnsServer: nil,
            broadcaster: nil,
            runEpoch: 0,
            codeGeneration: await ContainerExitCodeStore.shared.currentGeneration(id: nativeId),
            outputFlushGraceNs: 0,
            exitCodeRetryDelayNs: 0
        )

        #expect(code == ContainerExitCodeStore.waitFailureSentinel)
        #expect(await ContainerExitCodeStore.shared.get(id: nativeId) == ContainerExitCodeStore.waitFailureSentinel)
        #expect(await ContainerExitCodeStore.shared.get(id: hexId) == ContainerExitCodeStore.waitFailureSentinel)

        await ContainerExitCodeStore.shared.remove(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: hexId)
    }

    @Test("a --rm container marked for auto-remove is cleaned up after exit; its staged files only if it surely exited", arguments: [true, false])
    func autoRemoveMarkedContainerIsCleanedUp(exited: Bool) async throws {
        let hexId = "hex-\(Int.random(in: 100000...999999))"
        let nativeId = "native-\(Int.random(in: 100000...999999))"
        await ContainerInfoCache.shared.set(hexId: hexId, nativeId: nativeId, image: "alpine:latest", labels: [:], ip: nil)
        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: nativeId)
        let store = PreStartInjectionStore.shared
        await store.confirm(try await store.claimCreateOptions(containerId: nativeId, hexId: hexId, autoRemove: true))

        _ = await ContainerProcessExitMonitor.run(
            wait: {
                guard exited else { throw TransientWaitError() }
                return 0
            },
            hexId: hexId,
            nativeId: nativeId,
            fallbackImage: "alpine:latest",
            fallbackLabels: [:],
            dnsServer: nil,
            broadcaster: nil,
            runEpoch: 0,
            codeGeneration: await ContainerExitCodeStore.shared.currentGeneration(id: nativeId),
            outputFlushGraceNs: 0,
            exitCodeRetryDelayNs: 0
        )

        #expect(await ContainerInfoCache.shared.get(id: nativeId) == nil, "the cache entry must be cleared once auto-remove cleanup runs")
        // `clear` drops the staged files along with this record.
        #expect(await store.createOptions(containerId: nativeId).autoRemove == !exited)

        try await store.clear(containerId: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: hexId)
    }

    @Test("a --rm container a failed start has claimed is left to that start")
    func autoRemoveClaimedByFailedStart() async throws {
        let hexId = "hex-\(Int.random(in: 100000...999999))"
        let nativeId = "native-\(Int.random(in: 100000...999999))"
        await ContainerInfoCache.shared.set(hexId: hexId, nativeId: nativeId, image: "alpine:latest", labels: [:], ip: nil)
        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: nativeId)
        let claim = try await PreStartInjectionStore.shared.claimCreateOptions(containerId: nativeId, autoRemove: true)
        await PreStartInjectionStore.shared.confirm(claim)
        // A failed start (`handleFailedStart`) claimed the recorded --rm before this exit.
        #expect(await PreStartInjectionStore.shared.claimAutoRemove(containerId: nativeId, hexId: hexId) == .claimed)

        _ = await ContainerProcessExitMonitor.run(
            wait: { 0 },
            hexId: hexId,
            nativeId: nativeId,
            fallbackImage: "alpine:latest",
            fallbackLabels: [:],
            dnsServer: nil,
            broadcaster: nil,
            runEpoch: 0,
            codeGeneration: await ContainerExitCodeStore.shared.currentGeneration(id: nativeId),
            outputFlushGraceNs: 0,
            exitCodeRetryDelayNs: 0
        )

        #expect(await ContainerInfoCache.shared.get(id: nativeId) != nil, "the failed start cleans up, not the observer")
        #expect(await PreStartInjectionStore.shared.claimAutoRemove(containerId: nativeId, hexId: hexId) == .taken)

        await ContainerInfoCache.shared.remove(id: nativeId)
        try await PreStartInjectionStore.shared.clear(containerId: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: hexId)
    }

    @Test("an exit observer leaves a --rm container whose failed start claimed it and deleted it since")
    func autoRemoveClaimedAndDeletedByFailedStart() async throws {
        let hexId = "hex-\(Int.random(in: 100000...999999))"
        let nativeId = "native-\(Int.random(in: 100000...999999))"
        await ContainerInfoCache.shared.markAutoRemove(hexId: hexId, nativeId: nativeId)
        let claim = try await PreStartInjectionStore.shared.claimCreateOptions(containerId: nativeId, autoRemove: true)
        await PreStartInjectionStore.shared.confirm(claim)
        #expect(await PreStartInjectionStore.shared.claimAutoRemove(containerId: nativeId, hexId: hexId) == .claimed)
        // The failed start's delete drops the recorded option before the observer claims.
        try await PreStartInjectionStore.shared.clear(containerId: nativeId)

        #expect(await !ContainerAutoRemoveCleanup.claimForExit(markId: hexId, nativeId: nativeId))
    }

    @Test("a late exit of a reaped --rm container leaves a same-name container's --rm record, claim and mark")
    func lateExitLeavesSameNameContainer() async throws {
        let oldHex = "hex-\(Int.random(in: 100000...999999))"
        let newHex = "hex-\(Int.random(in: 100000...999999))"
        let nativeId = "native-\(Int.random(in: 100000...999999))"
        await ContainerInfoCache.shared.markAutoRemove(hexId: oldHex, nativeId: nativeId)
        // Created again under the name while the reaped one's monitor was in its flush grace.
        let claim = try await PreStartInjectionStore.shared.claimCreateOptions(containerId: nativeId, hexId: newHex, autoRemove: true)
        await PreStartInjectionStore.shared.confirm(claim)
        await ContainerInfoCache.shared.markAutoRemove(hexId: newHex, nativeId: nativeId)

        _ = await ContainerProcessExitMonitor.run(
            wait: { 0 },
            hexId: oldHex,
            nativeId: nativeId,
            fallbackImage: "alpine:latest",
            fallbackLabels: [:],
            dnsServer: nil,
            broadcaster: nil,
            runEpoch: 0,
            codeGeneration: await ContainerExitCodeStore.shared.currentGeneration(id: nativeId),
            outputFlushGraceNs: 0,
            exitCodeRetryDelayNs: 0
        )

        #expect(await PreStartInjectionStore.shared.createOptions(containerId: nativeId).autoRemove)
        #expect(
            await ContainerAutoRemoveCleanup.claimForExit(markId: nativeId, nativeId: nativeId),
            "the new container's exit observer still cleans it up")
        #expect(await PreStartInjectionStore.shared.claimAutoRemove(containerId: nativeId, hexId: newHex) == .taken)

        try await PreStartInjectionStore.shared.clear(containerId: nativeId)
        await ContainerExitCodeStore.shared.remove(id: nativeId)
        await ContainerExitCodeStore.shared.remove(id: oldHex)
    }
}

private struct TransientWaitError: Error {}
