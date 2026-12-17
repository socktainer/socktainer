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

        // Give the waiter a moment to register, then record the real code.
        try await Task.sleep(nanoseconds: 100_000_000)
        await store.set(id: id, code: 42)

        let code = await waiter.value
        #expect(code == 42, "must deliver the recorded code, not a 0 fallback")
    }

    @Test("a start that loses to a concurrent launch waits for that run's code, not the previous one")
    func concurrentLaunches() async {
        let store = ContainerExitCodeStore()
        await store.set(id: "race", code: 9)
        await store.beginLaunch(id: "race")
        await store.beginLaunch(id: "race")
        await store.endLaunch(id: "race", launched: false)
        #expect(await store.get(id: "race", after: nil) == nil, "the other launch is still in flight")
        #expect(await store.get(id: "race") == 9)
        let generation = await store.endLaunch(id: "race", launched: true)
        #expect(await store.get(id: "race", after: nil) == nil)
        #expect(await store.set(id: "race", code: 3, generation: generation))
        #expect(await store.waitForCode(id: "race") == 3)
    }

    @Test("a start that does not launch keeps a code the running run recorded meanwhile")
    func keepsCodeRecordedMeanwhile() async {
        let store = ContainerExitCodeStore()
        await store.set(id: "won", code: 9)
        await store.beginLaunch(id: "won")
        await store.set(id: "won", code: 5)
        await store.endLaunch(id: "won", launched: false)
        #expect(await store.get(id: "won", after: nil) == 5)
    }

    @Test("a code recorded while a launch is in flight stays hidden from waits until it settles")
    func recordedDuringLaunch() async throws {
        let store = ContainerExitCodeStore()
        await store.set(id: "late", code: 9)
        await store.beginLaunch(id: "late")
        let waiter = Task { await store.waitForCode(id: "late") }
        try await Task.sleep(nanoseconds: 100_000_000)
        // E.g. a concurrent start that failed, or the previous run's late recorder.
        await store.set(id: "late", code: 128)
        #expect(await store.get(id: "late", after: nil) == nil)
        let generation = await store.endLaunch(id: "late", launched: true)
        await store.set(id: "late", code: 0, generation: generation)
        #expect(await waiter.value == 0, "the launched run's code, not the one recorded meanwhile")
    }

    @Test("when no start launches, the previous code shows again, also to a waiter parked meanwhile")
    func noLaunchShowsCode() async throws {
        let store = ContainerExitCodeStore()
        await store.set(id: "failed", code: 9)
        await store.beginLaunch(id: "failed")
        await store.beginLaunch(id: "failed")
        let waiter = Task { await store.waitForCode(id: "failed") }
        try await Task.sleep(nanoseconds: 100_000_000)
        await store.endLaunch(id: "failed", launched: false)
        #expect(await store.get(id: "failed", after: nil) == nil, "the other launch is still in flight")
        await store.endLaunch(id: "failed", launched: false)
        #expect(await store.get(id: "failed", after: nil) == 9)
        #expect(await waiter.value == 9)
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
