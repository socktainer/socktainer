import Foundation
import Testing

@testable import socktainer

@Suite("ContainerExitCodeStore — waitForCode")
struct ContainerExitCodeStoreTests {

    @Test("a recovered waiter cannot overwrite a later run's exit code")
    func rejectsStaleRecoveredWaiter() async {
        let store = ContainerExitCodeStore()
        let token = await store.currentGeneration(id: "reused")
        await store.remove(id: "reused")
        await store.set(id: "reused", code: 11)
        #expect(await store.set(id: "reused", code: 7, generation: token) == false)
        #expect(await store.get(id: "reused") == 11)
    }

    @Test("a recovered waiter for the current run publishes the real code")
    func acceptsCurrentRecoveredWaiter() async {
        let store = ContainerExitCodeStore()
        let token = await store.currentGeneration(id: "current")
        #expect(await store.set(id: "current", code: 23, generation: token))
        #expect(await store.get(id: "current") == 23)
    }

    @Test("waitForCode returns immediately when the code is already recorded")
    func returnsAlreadyRecorded() async throws {
        let store = ContainerExitCodeStore()
        let id = "ctr-pre-\(Int.random(in: 10000...99999))"
        await store.set(id: id, code: 7)
        let code = await store.waitForCode(id: id)
        #expect(code == 7)
    }

    @Test("waitForCode suspends until set() records the code, then returns it")
    func resumesOnSet() async throws {
        let store = ContainerExitCodeStore()
        let id = "ctr-wait-\(Int.random(in: 10000...99999))"

        // Start awaiting before the code exists — this must suspend, not return 0.
        let waiter = Task { await store.waitForCode(id: id) }

        // Once the waiter has registered, record the real code.
        try #require(try await pollUntil(timeoutSeconds: 30) { await store.isAwaited(id: id) })
        await store.set(id: id, code: 42)

        let code = try await boundedValue(waiter)
        #expect(code == 42, "must deliver the recorded code, not a 0 fallback")
    }

    @Test("a launch hides the previous code from waits, not from inspect")
    func launchHidesPreviousCode() async {
        let store = ContainerExitCodeStore()
        await store.set(id: "c", code: 9)
        let generation = await store.beginLaunch(id: "c", hexId: "c-hex")
        #expect(await store.get(id: "c") == nil)
        #expect(await store.lastCode(id: "c") == 9)
        await store.started(id: "c")
        #expect(await store.lastCode(id: "c") == nil, "the new run is current")
        #expect(await store.set(id: "c", code: 3, generation: generation))
        #expect(await store.get(id: "c") == 3)
    }

    @Test("a run's code reaches those who waited for it even after the next run launched, and no one else")
    func replacedRunsCode() async throws {
        let store = ContainerExitCodeStore()
        let first = await store.beginLaunch(id: "c", hexId: "c-hex")
        await store.started(id: "c")
        // `docker wait`, before a restart.
        let baseline = await store.waitBaseline(id: "c", nextExit: false)
        let waiter = Task { await store.waitForCode(id: "c") }
        try #require(try await pollUntil(timeoutSeconds: 30) { await store.isAwaited(id: "c") })
        let second = await store.beginLaunch(id: "c", hexId: "c-hex")
        await store.started(id: "c")
        let later = await store.waitBaseline(id: "c", nextExit: false)
        #expect(await !store.set(id: "c", code: 143, generation: first), "not the current run's")
        #expect(try await boundedValue(waiter) == 143)
        #expect(await store.get(id: "c", since: baseline) == 143)
        #expect(await store.get(id: "c", since: later) == nil)
        #expect(await store.get(id: "c") == nil)
        #expect(await store.lastCode(id: "c") == nil)
        #expect(await store.isLive(id: "c"))
        #expect(await store.set(id: "c", code: 0, generation: second))
        #expect(await store.get(id: "c", since: later) == 0)
    }

    @Test("a deleted container's late code does not reach one reusing its name")
    func lateCodeAfterForget() async {
        let store = ContainerExitCodeStore()
        let generation = await store.beginLaunch(id: "c", hexId: "c-hex")
        await store.started(id: "c")
        await store.forget(id: "c")
        #expect(await !store.set(id: "c", code: 9, generation: generation))
        #expect(await store.lastCode(id: "c") == nil)
    }

    @Test("a persisted code is restored only over nothing newer")
    func restoresCode() async {
        let store = ContainerExitCodeStore()
        await store.restore(id: "c", code: 7)
        #expect(await store.get(id: "c") == 7)
        _ = await store.beginLaunch(id: "d", hexId: "d-hex")
        await store.restore(id: "d", code: 7)
        #expect(await store.get(id: "d") == nil, "a start is launching a run")
    }

    @Test("a failed start records its code under the hex id too, whose code the launch cleared")
    func failedStartRecordsHexId() async {
        let store = ContainerExitCodeStore()
        // What the attach monitor records.
        await store.set(id: "c", code: 9)
        await store.set(id: "c-hex", code: 9)
        let generation = await store.beginLaunch(id: "c", hexId: "c-hex")
        #expect(await store.get(id: "c-hex") == nil)
        #expect(await store.recordFailedStart(id: "c", code: 128, generation: generation, alias: "c-hex") == 9)
        #expect(await store.get(id: "c-hex") == 9)
    }

    @Test("a container running after its exit was recorded is exiting, unless it was started since")
    func runningRun() async {
        let store = ContainerExitCodeStore()
        #expect(await store.runningRun(id: "c", startedAt: Date()) == .untracked)
        let generation = await store.beginLaunch(id: "c", hexId: "c-hex")
        await store.started(id: "c")
        let startedAt = Date()
        #expect(await store.runningRun(id: "c", startedAt: startedAt) == .tracked)
        #expect(await store.set(id: "c", code: 0, generation: generation))
        #expect(await store.runningRun(id: "c", startedAt: startedAt) == .exiting)
        // `container start`.
        #expect(await store.runningRun(id: "c", startedAt: Date().addingTimeInterval(1)) == .untracked)
        // Its exit is unknown: it may still run.
        await store.set(id: "c", code: ContainerExitCodeStore.waitFailureSentinel)
        #expect(await store.runningRun(id: "c", startedAt: startedAt) == .untracked)
        // A failed start's code is no run's exit.
        let failed = await store.beginLaunch(id: "c", hexId: "c-hex")
        _ = await store.recordFailedStart(id: "c", code: 128, generation: failed)
        #expect(await store.runningRun(id: "c", startedAt: startedAt) == .untracked)
    }
}

private struct WaitError: Error {}

@Suite("ContainerExitCodeStore — resolveExitCode retry")
struct ResolveExitCodeTests {

    @Test("returns the code immediately when wait() succeeds first try")
    func succeedsFirstTry() async {
        var calls = 0
        let code = await ContainerExitCodeStore.resolveExitCode(retryDelayNs: 0) {
            calls += 1
            return 7
        }
        #expect(code == 7)
        #expect(calls == 1)
    }

    // A transient throw from the wait XPC round-trip must NOT be recorded as a fake exit
    // code of 0. Retrying yields the authoritative code (7).
    @Test("retries past transient throws and returns the real code")
    func retriesPastTransientThrows() async {
        var calls = 0
        let code = await ContainerExitCodeStore.resolveExitCode(retryDelayNs: 0) {
            calls += 1
            if calls < 3 { throw WaitError() }
            return 7
        }
        #expect(code == 7, "transient wait() failures must not collapse into exit code 0")
        #expect(calls == 3)
    }

    @Test("returns the failure sentinel (not 0) when every attempt throws")
    func sentinelOnPersistentFailure() async {
        var calls = 0
        let code = await ContainerExitCodeStore.resolveExitCode(maxAttempts: 4, retryDelayNs: 0) {
            calls += 1
            throw WaitError()
        }
        #expect(code == ContainerExitCodeStore.waitFailureSentinel)
        #expect(code != 0, "a failed wait must be distinguishable from a genuine exit-0")
        #expect(calls == 4)
    }
}
