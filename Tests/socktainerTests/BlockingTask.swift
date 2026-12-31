import Foundation

/// Runs work that blocks its thread, such as reading a pipe to EOF, on a dispatch thread.
/// Swift's shared pool has one thread per core: blocking tests can hold them all on a CI
/// runner, and then nothing is left to run the code they wait for. The priority is above the
/// tests' own: a full pool also stops dispatch queues of the same priority.
func blockingTask<T: Sendable>(_ work: @escaping @Sendable () throws -> T) -> Task<T, any Error> {
    let (results, continuation) = AsyncStream.makeStream(of: Result<T, any Error>.self)
    DispatchQueue.global(qos: .userInitiated).async {
        continuation.yield(Result(catching: work))
        continuation.finish()
    }
    return Task {
        for await result in results { return try result.get() }
        throw CancellationError()
    }
}
