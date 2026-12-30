import Foundation
import Testing

@testable import socktainer

@Suite("ExecManager.waitForExitCode")
struct ExecExitCodeWaitTests {

    private func makeStartedExec(in manager: ExecManager, containerHexId: String? = nil) async -> String {
        let execId = await manager.create(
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
        _ = await manager.markStarted(id: execId)
        return execId
    }

    @Test("returns immediately when the exit code is already recorded")
    func alreadyRecorded() async {
        let manager = ExecManager()
        let execId = await makeStartedExec(in: manager)
        await manager.setExitCode(id: execId, code: 42)

        let code = await manager.waitForExitCode(id: execId)

        #expect(code == 42)
    }

    @Test("blocks until a late exit code lands instead of returning nil at pipe EOF")
    func waitsForLateExitCode() async {
        let manager = ExecManager()
        let execId = await makeStartedExec(in: manager)

        let outcome = await manager.waitForExitCodeOutcome(
            id: execId,
            timeoutNanoseconds: 120_000_000_000,
            onWaiterRegistered: {
                Task {
                    await manager.setExitCode(id: execId, code: 42)
                }
            }
        )

        #expect(outcome == .exited(42))
    }

    enum PurgeTiming: CaseIterable {
        case beforeWait
        case afterExit
        case duringWait
    }

    @Test("a purged exec returns nil without waiting for the deadline", arguments: PurgeTiming.allCases)
    func purgedExec(timing: PurgeTiming) async {
        let manager = ExecManager()
        let instance = UUID().uuidString
        let execId = await makeStartedExec(in: manager, containerHexId: instance)
        if timing == .afterExit {
            await manager.setExitCode(id: execId, code: 42)
        }
        if timing != .duringWait {
            await manager.removeAll(forContainerHexId: instance)
        }

        let onWaiterRegistered: (@Sendable () -> Void)?
        if timing == .duringWait {
            onWaiterRegistered = {
                Task {
                    await manager.removeAll(forContainerHexId: instance)
                }
            }
        } else {
            onWaiterRegistered = nil
        }

        let outcome = await manager.waitForExitCodeOutcome(
            id: execId,
            timeoutNanoseconds: 120_000_000_000,
            onWaiterRegistered: onWaiterRegistered
        )

        #expect(outcome == .purged)
        #expect(await manager.get(id: execId) == nil)
    }

    @Test("waitForExitCode returns nil when the exec is purged")
    func waitForExitCodeReturnsNilWhenPurged() async {
        let manager = ExecManager()
        let instance = UUID().uuidString
        let execId = await makeStartedExec(in: manager, containerHexId: instance)
        await manager.removeAll(forContainerHexId: instance)

        let code = await manager.waitForExitCode(id: execId, timeoutNanoseconds: 120_000_000_000)

        #expect(code == nil)
    }

    @Test("gives up after the timeout when no exit code is ever recorded")
    func timesOutWhenNeverRecorded() async {
        let manager = ExecManager()
        let execId = await makeStartedExec(in: manager)

        let outcome = await manager.waitForExitCodeOutcome(id: execId, timeoutNanoseconds: 50_000_000)

        #expect(outcome == .timedOut)
    }

    @Test("cancelling a waiter unblocks it without waiting for the deadline")
    func cancelledWaiterUnblocks() async {
        let manager = ExecManager()
        let execId = await makeStartedExec(in: manager)

        let registered = AsyncStream<Void>.makeStream()
        let waiter = Task {
            await manager.waitForExitCodeOutcome(
                id: execId,
                timeoutNanoseconds: 120_000_000_000,
                onWaiterRegistered: {
                    registered.continuation.yield()
                }
            )
        }

        for await _ in registered.stream { break }
        waiter.cancel()

        let outcome = await waiter.value
        #expect(outcome == .cancelled)
    }
}
