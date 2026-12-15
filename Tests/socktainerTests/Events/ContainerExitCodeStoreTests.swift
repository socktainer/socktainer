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
        let generation = await store.endLaunch(id: "race", .launched)
        await store.endLaunch(id: "race", .lostRace)
        #expect(await store.get(id: "race") == nil)
        #expect(await store.set(id: "race", code: 3, generation: generation))
        #expect(await store.waitForCode(id: "race") == 3)
    }

    @Test("a lost race keeps a code the winning run recorded since the launch began")
    func lostRaceKeepsWinnersCode() async {
        let store = ContainerExitCodeStore()
        await store.set(id: "won", code: 9)
        await store.beginLaunch(id: "won")
        await store.set(id: "won", code: 3)
        await store.endLaunch(id: "won", .lostRace)
        #expect(await store.get(id: "won") == 3)
    }

    @Test("a lost race to a start outside socktainer drops the previous code")
    func lostRaceDropsPreviousCode() async {
        let store = ContainerExitCodeStore()
        await store.set(id: "external", code: 9)
        await store.beginLaunch(id: "external")
        await store.endLaunch(id: "external", .lostRace)
        #expect(await store.get(id: "external") == nil)
        #expect(await store.lastRecorded(id: "external") == nil)
    }

    @Test("a failed start shows the previous code again, also to a waiter parked meanwhile")
    func failedStartShowsCode() async throws {
        let store = ContainerExitCodeStore()
        await store.set(id: "failed", code: 9)
        await store.beginLaunch(id: "failed")
        await store.beginLaunch(id: "failed")
        let waiter = Task { await store.waitForCode(id: "failed") }
        try await Task.sleep(nanoseconds: 100_000_000)
        await store.endLaunch(id: "failed", .failed)
        #expect(await store.get(id: "failed") == nil, "the other launch is still in flight")
        await store.endLaunch(id: "failed", .failed)
        #expect(await store.get(id: "failed") == 9)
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
