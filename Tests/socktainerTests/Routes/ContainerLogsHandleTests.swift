import Foundation
import Testing

@testable import socktainer

/// `ContainerClient.logs(id:)` returns two open handles, the container's log
/// and its boot log. The logs route reads one, so it must close the other: a
/// handle left open leaks one descriptor per request until the process runs
/// out ("Too many open files").
@Suite("ContainerLogsRoute — log handles")
struct ContainerLogsHandleTests {

    /// A pipe whose write end is wrapped in a FileHandle. Once that handle is
    /// closed, a non-blocking read of the read end sees EOF; while it is open,
    /// the read would block, so it fails with EAGAIN instead.
    private struct ProbedHandle {
        let handle: FileHandle
        let readEnd: Int32

        init() throws {
            var fds: [Int32] = [0, 0]
            guard pipe(&fds) == 0 else { throw POSIXError(.EMFILE) }
            _ = fcntl(fds[0], F_SETFL, fcntl(fds[0], F_GETFL) | O_NONBLOCK)
            readEnd = fds[0]
            handle = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        }

        var isClosed: Bool {
            var byte: UInt8 = 0
            return read(readEnd, &byte, 1) == 0
        }

        func cleanUp() {
            try? handle.close()
            close(readEnd)
        }
    }

    @Test("The container log is returned and the boot log is closed")
    func closesBootLog() throws {
        let log = try ProbedHandle()
        let bootLog = try ProbedHandle()
        defer {
            log.cleanUp()
            bootLog.cleanUp()
        }

        let taken = ContainerLogsRoute.takeLogHandle([log.handle, bootLog.handle], boot: false)

        #expect(taken === log.handle)
        #expect(!log.isClosed)
        #expect(bootLog.isClosed)
    }

    @Test("Asking for the boot log closes the container log")
    func closesContainerLogForBoot() throws {
        let log = try ProbedHandle()
        let bootLog = try ProbedHandle()
        defer {
            log.cleanUp()
            bootLog.cleanUp()
        }

        let taken = ContainerLogsRoute.takeLogHandle([log.handle, bootLog.handle], boot: true)

        #expect(taken === bootLog.handle)
        #expect(log.isClosed)
        #expect(!bootLog.isClosed)
    }

    @Test("A missing handle returns nil and closes the rest")
    func missingHandle() throws {
        let log = try ProbedHandle()
        defer { log.cleanUp() }

        #expect(ContainerLogsRoute.takeLogHandle([log.handle], boot: true) == nil)
        #expect(log.isClosed)
        #expect(ContainerLogsRoute.takeLogHandle([], boot: false) == nil)
    }
}
