import Foundation
import Testing

@testable import socktainer

@Suite("ExecManager.waitForExitCode")
struct ExecExitCodeWaitTests {

    private func makeStartedExec(containerHexId: String? = nil) async -> String {
        let execId = await ExecManager.shared.create(
            config: ExecManager.ExecConfig(
                containerId: "devcontainer-lifecycle",
                cmd: ["sh", "-c", "exit 42"],
                attachStdin: false,
                attachStdout: true,
                attachStderr: true,
                tty: false,
                detach: false,
                env: [],
                user: nil,
                workingDir: nil,
                containerHexId: containerHexId
            )
        )
        _ = await ExecManager.shared.markStarted(id: execId)
        return execId
    }

    @Test("returns immediately when the exit code is already recorded")
    func alreadyRecorded() async {
        let execId = await makeStartedExec()
        await ExecManager.shared.setExitCode(id: execId, code: 42)

        let code = await ExecManager.shared.waitForExitCode(id: execId)

        #expect(code == 42)
        await ExecManager.shared.remove(id: execId)
    }

    @Test("blocks until a late exit code lands instead of returning nil at pipe EOF")
    func waitsForLateExitCode() async throws {
        let execId = await makeStartedExec()

        Task {
            try await Task.sleep(nanoseconds: 100_000_000)
            await ExecManager.shared.setExitCode(id: execId, code: 42)
        }

        // Well past the 12 s default: a starved CI runner can hold back the 100 ms
        // writer that long, and this checks the wait outlasts pipe EOF, not its length.
        let code = await ExecManager.shared.waitForExitCode(id: execId, timeoutNanoseconds: 120_000_000_000)

        #expect(code == 42)
        await ExecManager.shared.remove(id: execId)
    }

    enum PurgeTiming: CaseIterable { case beforeWait, afterExit, duringWait }

    @Test("a purged exec returns nil without waiting for the deadline", arguments: PurgeTiming.allCases)
    func purgedExec(timing: PurgeTiming) async {
        let instance = UUID().uuidString
        let execId = await makeStartedExec(containerHexId: instance)
        if timing == .duringWait {
            Task {
                try await Task.sleep(nanoseconds: 100_000_000)
                await ExecManager.shared.removeAll(forContainerHexId: instance)
            }
        } else {
            if timing == .afterExit {
                await ExecManager.shared.setExitCode(id: execId, code: 42)
            }
            await ExecManager.shared.removeAll(forContainerHexId: instance)
        }

        // Both a purge and a timeout return nil. Compare against the full deadline, not a scheduling budget.
        let timeout: UInt64 = 5_000_000_000
        let start = DispatchTime.now().uptimeNanoseconds
        let code = await ExecManager.shared.waitForExitCode(id: execId, timeoutNanoseconds: timeout)
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        #expect(code == nil)
        #expect(elapsed < timeout)
        #expect(await ExecManager.shared.get(id: execId) == nil)
    }

    @Test("gives up after the timeout when no exit code is ever recorded")
    func timesOutWhenNeverRecorded() async {
        let execId = await makeStartedExec()

        let code = await ExecManager.shared.waitForExitCode(id: execId, timeoutNanoseconds: 100_000_000)

        #expect(code == nil)
        await ExecManager.shared.remove(id: execId)
    }
}
