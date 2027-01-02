import ContainerAPIClient
import ContainerResource
import Foundation

extension RuntimeStatus {
    /// Running, or still stopping: moby's container is running until its process exits, and a
    /// start of it does nothing. Apple refuses one: "expected to be in booted state, got: stopping".
    var isActive: Bool { self == .running || self == .stopping }
}

/// Whether `error` is Apple's refusal of a bootstrap or start that another request already
/// did: "container expected to be in <state> state, got: booted|running". Matches
/// `description`, which is not localized and includes a wrapped cause.
func isBenignStartRace(_ error: Error) -> Bool {
    let message = String(describing: error)
    return message.contains("container expected to be in")
        && (message.contains("got: booted") || message.contains("got: running"))
}

/// Fails an attach parked for a start that found the container running: it was booted with
/// other stdio.
struct StartRaceLostError: Error, CustomStringConvertible {
    let containerId: String
    var description: String {
        "container \(containerId) was started by another request; this attach's stdio is not connected"
    }
}

/// A start that could not tell whether the container is running, and so tried nothing: unlike
/// another failed start, it records no exit code.
struct StartStateUnknownError: Error, CustomStringConvertible {
    let underlying: any Error
    var description: String { "could not tell whether the container is running: \(underlying)" }
}

/// Who asked for a start.
enum ContainerStartReason: Sendable, Equatable {
    /// `/start`: begins a new restart-policy lifecycle.
    case user
    /// The restart policy, for the run of generation `after`.
    case restartPolicy(after: Int)
    /// Recovery at startup, which saw generation `after`; the run counts as attempt `attempts`.
    case recovery(after: Int, attempts: Int)

    /// The generation an automatic start is for: a newer start or an explicit stop supersedes it.
    var after: Int? {
        switch self {
        case .user: nil
        case .restartPolicy(let after), .recovery(let after, _): after
        }
    }
}

/// How a start that did not fail ended.
enum ContainerStartOutcome: Sendable, Equatable {
    /// It launched the run, or adopted one started outside socktainer; the caller sets the run up
    /// and observes it at `generation` (`ContainerRestartState`), which no other start gets.
    case started(generation: Int)
    /// The container's run is set up by the start that launched it.
    case alreadyRunning
    /// Not wanted any more (`ContainerStartReason`).
    case superseded
}

/// The Apple Container calls a start makes, replaced in tests.
struct ContainerStartSteps: Sendable {
    var lookup: @Sendable () async throws -> ContainerSnapshot?
    var prepare: @Sendable (ContainerSnapshot) async throws -> Void
    var bootstrap: @Sendable ([FileHandle?]) async throws -> any ClientProcess
    var beforeStart: @Sendable (String) async throws -> Void = { try await ExtraHostsFile.refresh(containerId: $0) }
    var waitForExit: ContainerRestartRecovery.ExitWaiter = { try await ContainerInitExitWaiter.wait(nativeId: $0) }
    var retryDelayNs: UInt64 = 100_000_000
    var admission = VMLifecycleAdmission.shared

    /// `lookup`, retried when it failed: a start may not guess the container's state. A
    /// `ClientContainerError` is an answer and is rethrown; another failure, once every attempt
    /// failed, throws `StartStateUnknownError`: the start tried nothing.
    func lookupForStart(id: String, attempts: Int = 3) async throws -> ContainerSnapshot {
        var attempt = 0
        while true {
            attempt += 1
            do {
                guard let container = try await lookup() else { throw ClientContainerError.notFound(id: id) }
                return container
            } catch let error as ClientContainerError {
                throw error
            } catch {
                if attempt >= attempts { throw StartStateUnknownError(underlying: error) }
                if retryDelayNs > 0 { try? await Task.sleep(nanoseconds: retryDelayNs) }
            }
        }
    }

    /// Whether the container is known to run after an error; one that is stopping is given 2s to
    /// stop, so the next start does not take it for a run.
    func runsAfterFailure(id: String) async -> Bool {
        for _ in 0..<20 {
            let status = (try? await lookupForStart(id: id))?.status
            if status != .stopping { return status == .running }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }
}

/// Runs the starts, restarts and adoptions of a container, and the copies into a stopped one, one
/// at a time, so each run has one owner. A stop or kill does not wait for the gate, as it must
/// work while a start hangs; a launch waits for those in progress instead. Take a
/// `VMLifecycleAdmission` slot only inside the gate, so that waiting for a container never holds
/// up others.
actor ContainerLifecycleGate {
    static let shared = ContainerLifecycleGate()
    /// Keeps deletes and copies into a stopped container apart. Deletes can't take `shared`: they
    /// must work while a start hangs, and a failed start deletes an `--rm` container holding it.
    /// A copy takes `shared` first.
    static let files = ContainerLifecycleGate()

    /// Those waiting for the gate, by the id of each gate held.
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var stops: [String: Int] = [:]
    private var stopWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// How many wait for the gate of `id`.
    func waiting(id: String) -> Int { waiters[id]?.count ?? 0 }

    /// Runs `body` once no other body for `id` is running.
    func serialized<T: Sendable>(id: String, _ body: @Sendable () async throws -> T) async rethrows -> T {
        if waiters[id] == nil {
            waiters[id] = []
        } else {
            await withCheckedContinuation { waiters[id]?.append($0) }
        }
        defer { release(id) }
        return try await body()
    }

    /// Runs `body`, a stop of `id`, at once.
    func stopping(id: String, _ body: @Sendable () async throws -> Void) async rethrows {
        stops[id, default: 0] += 1
        defer { endStop(id) }
        try await body()
    }

    func isStopping(id: String) -> Bool {
        stops[id] != nil
    }

    /// Waits until no stop of `id` is in progress.
    func stopsFinished(id: String) async {
        guard stops[id] != nil else { return }
        await withCheckedContinuation { stopWaiters[id, default: []].append($0) }
    }

    private func endStop(_ id: String) {
        let left = stops[id, default: 1] - 1
        stops[id] = left > 0 ? left : nil
        guard left <= 0, let waiting = stopWaiters.removeValue(forKey: id) else { return }
        for continuation in waiting { continuation.resume() }
    }

    /// Hands the gate to the next waiter, if any.
    private func release(_ id: String) {
        if waiters[id]?.isEmpty == false {
            waiters[id]?.removeFirst().resume()
        } else {
            waiters[id] = nil
        }
    }
}
