import ContainerizationArchive
import Foundation
import Testing

@testable import socktainer

@Suite("StagedCopyArchive.merge")
struct StagedCopyArchiveTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("staged-merge-\(UUID().uuidString)")

    /// A rootfs tar: `bin/busybox` with `bin/sh` and `bin/ls` hardlinked to it, `etc/conf.d/a`,
    /// and symlinks `lib` → `usr/lib`, `var/run` → `/run`, `etc/localtime` →
    /// `../usr/share/zoneinfo/UTC`, and the loop `loop1` → `loop2` → `loop1`.
    private func writeRootfsTar() throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("rootfs.tar")
        let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: url)
        func add(
            _ path: String, _ type: URLFileResourceType, data: String? = nil, link: String? = nil, symlink: String? = nil
        ) throws {
            let entry = WriteEntry()
            entry.path = path
            entry.fileType = type
            entry.permissions = type == .directory ? 0o755 : 0o644
            if let link { entry.hardlink = link }
            if let symlink { entry.symlinkTarget = symlink }
            entry.size = Int64(data?.utf8.count ?? 0)
            try writer.writeEntry(entry: entry, data: Data((data ?? "").utf8))
        }
        try add("bin", .directory)
        try add("bin/busybox", .regular, data: "busybox")
        try add("etc", .directory)
        try add("etc/conf.d", .directory)
        try add("etc/conf.d/a", .regular, data: "a")
        try add("bin/sh", .regular, link: "bin/busybox")
        try add("bin/ls", .regular, link: "bin/busybox")
        try add("usr", .directory)
        try add("usr/lib", .directory)
        try add("usr/share", .directory)
        try add("usr/share/zoneinfo", .directory)
        try add("usr/share/zoneinfo/UTC", .regular, data: "UTC")
        try add("lib", .symbolicLink, symlink: "usr/lib")
        try add("run", .directory)
        try add("var", .directory)
        try add("var/run", .symbolicLink, symlink: "/run")
        try add("etc/localtime", .symbolicLink, symlink: "../usr/share/zoneinfo/UTC")
        try add("loop1", .symbolicLink, symlink: "loop2")
        try add("loop2", .symbolicLink, symlink: "/loop1")
        try writer.finishEncoding()
        return url
    }

    private func merged(
        staged: [PreStartInjectionStore.StagedFile], excluding clientMounts: [String] = [],
        onSnapshot: (URL, URL) throws -> Void = { _, _ in }
    ) throws -> (entries: [String: WriteEntry], contents: [String: String]) {
        let output = dir.appendingPathComponent("merged.tar")
        try StagedCopyArchive.merge(
            rootfsTar: try writeRootfsTar(), staged: staged, excluding: clientMounts, into: output, onSnapshot: onSnapshot)
        var entries: [String: WriteEntry] = [:]
        var contents: [String: String] = [:]
        let reader = try ArchiveReader(file: output)
        for (entry, data) in reader {
            let path = StagedCopyArchive.normalize(entry.path ?? "")
            #expect(entries[path] == nil, "duplicate entry \(path)")
            entries[path] = entry
            contents[path] = String(decoding: data, as: UTF8.self)
        }
        return (entries, contents)
    }

    private func stageFile(_ name: String, _ contents: String) throws -> String {
        let url = dir.appendingPathComponent("host").appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    @Test("a staged copy over a hardlink target leaves the other links with the rootfs content")
    func hardlinkTargetShadowed() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try stageFile("busybox", "staged")

        let (entries, contents) = try merged(staged: [.init(guestPath: "/bin/busybox", hostPath: host)])

        #expect(contents["bin/busybox"] == "staged")
        #expect(entries["bin/busybox"]?.owner == 0)
        // bin/sh took over the rootfs content; bin/ls now links to it.
        #expect(contents["bin/sh"] == "busybox")
        #expect(entries["bin/sh"]?.hardlink == nil)
        #expect(entries["bin/ls"]?.hardlink == "bin/sh")
    }

    @Test("a staged copy over a hardlink replaces only that path")
    func hardlinkShadowed() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try stageFile("sh", "staged")

        let (entries, contents) = try merged(staged: [.init(guestPath: "/bin/sh", hostPath: host)])

        #expect(contents["bin/sh"] == "staged")
        #expect(entries["bin/sh"]?.hardlink == nil)
        #expect(contents["bin/busybox"] == "busybox")
        #expect(entries["bin/ls"]?.hardlink == "bin/busybox")
    }

    @Test("a staged directory replaces the rootfs subtree, keeping its files and symlinks")
    func directoryShadowsSubtree() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = dir.appendingPathComponent("host/conf.d")
        try FileManager.default.createDirectory(at: host.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "b".write(to: host.appendingPathComponent("sub/b"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: host.appendingPathComponent("link").path, withDestinationPath: "sub/b")

        let (entries, contents) = try merged(staged: [.init(guestPath: "/etc/conf.d", hostPath: host.path)])

        #expect(entries["etc/conf.d/a"] == nil)
        #expect(entries["etc/conf.d"]?.fileType == .directory)
        #expect(entries["etc/conf.d/sub"]?.fileType == .directory)
        #expect(contents["etc/conf.d/sub/b"] == "b")
        #expect(entries["etc/conf.d/link"]?.symlinkTarget == "sub/b")
    }

    @Test("parents missing from the rootfs are added as directories")
    func missingParents() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try stageFile("x", "x")

        let (entries, contents) = try merged(staged: [.init(guestPath: "/opt/app/x", hostPath: host)])

        #expect(entries["opt"]?.fileType == .directory)
        #expect(entries["opt/app"]?.fileType == .directory)
        #expect(contents["opt/app/x"] == "x")
        #expect(entries["etc"] != nil)
    }

    @Test("a staged copy under a symlinked directory lands in the link's target")
    func parentSymlink() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = try stageFile("tool", "tool")
        let pid = try stageFile("app.pid", "1")

        let (entries, contents) = try merged(staged: [
            .init(guestPath: "/lib/tool", hostPath: tool),
            .init(guestPath: "/var/run/app.pid", hostPath: pid),
        ])

        #expect(contents["usr/lib/tool"] == "tool")
        #expect(contents["run/app.pid"] == "1")
        #expect(entries["lib"]?.symlinkTarget == "usr/lib")
        #expect(entries["var/run"]?.symlinkTarget == "/run")
        #expect(entries["lib/tool"] == nil)
        #expect(entries["var/run/app.pid"] == nil)
    }

    @Test("a staged copy at a symlink replaces the link's target and keeps the link")
    func pathIsSymlink() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try stageFile("localtime", "Europe/Berlin")

        let (entries, contents) = try merged(staged: [.init(guestPath: "/etc/localtime", hostPath: host)])

        #expect(entries["etc/localtime"]?.fileType == .symbolicLink)
        #expect(entries["etc/localtime"]?.symlinkTarget == "../usr/share/zoneinfo/UTC")
        #expect(contents["usr/share/zoneinfo/UTC"] == "Europe/Berlin")
    }

    @Test("a staged copy under a client mount is left out once both are resolved through symlinks")
    func clientMountThroughSymlink() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try stageFile("x", "x")
        let staged: [PreStartInjectionStore.StagedFile] = [
            .init(guestPath: "/var/run/token", hostPath: host),
            .init(guestPath: "/run/app.pid", hostPath: host),
            .init(guestPath: "/runner/x", hostPath: host),
            .init(guestPath: "/lib/tool", hostPath: host),
        ]

        for mount in ["/run", "/var/run/"] {
            let (entries, contents) = try merged(staged: staged, excluding: [mount])

            #expect(entries["run/token"] == nil)
            #expect(entries["run/app.pid"] == nil)
            #expect(contents["runner/x"] == "x")
            #expect(contents["usr/lib/tool"] == "x")
        }
    }

    @Test("symlink resolution stays inside the rootfs and stops at a loop")
    func resolveBounds() throws {
        let symlinks = ["up": "../../..", "abs": "/etc", "loop1": "loop2", "loop2": "/loop1"]
        #expect(try StagedCopyArchive.resolve("/up/etc/x", symlinks: symlinks) == "etc/x")
        #expect(try StagedCopyArchive.resolve("/abs/../abs/x", symlinks: symlinks) == "etc/x")
        #expect(throws: (any Error).self) { _ = try StagedCopyArchive.resolve("/loop1/x", symlinks: symlinks) }
    }

    @Test("a staged file rewritten during the merge is read from its snapshot")
    func stagedFileRewrittenDuringMerge() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try stageFile("app.log", "before the guest wrote")
        var snapshots: [URL] = []

        let (entries, contents) = try merged(staged: [.init(guestPath: "/var/log/app.log", hostPath: host)]) { file, snapshot in
            // The guest truncates the file once its size was taken.
            try "x".write(to: file, atomically: false, encoding: .utf8)
            snapshots.append(snapshot)
        }

        #expect(contents["var/log/app.log"] == "before the guest wrote")
        #expect(entries["var/log/app.log"]?.size == 22)
        #expect(snapshots.count == 1)
        #expect(snapshots.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test("a staged file without an owner read bit is read with its mode left alone")
    func unreadableStagedFile() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try stageFile("secret", "hidden")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: host)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: host) }

        let (entries, contents) = try merged(staged: [.init(guestPath: "/etc/secret", hostPath: host)])

        #expect(contents["etc/secret"] == "hidden")
        #expect(entries["etc/secret"]?.permissions == 0o000)
        let attributes = try FileManager.default.attributesOfItem(atPath: host)
        #expect((attributes[.posixPermissions] as? NSNumber)?.uint16Value == 0o000)
        // The read grant is gone again.
        #expect(acl_get_link_np(host, ACL_TYPE_EXTENDED) == nil)
    }

    @Test("an unreadable staged file another export already granted read access to is read")
    func unreadableStagedFileWithGrant() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try stageFile("secret", "hidden")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: host)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: host) }
        // The grant a concurrent export holds while it clones.
        let chmod = try Process.run(
            URL(fileURLWithPath: "/bin/chmod"), arguments: ["+a", "\(NSUserName()) allow read,readattr,readextattr,readsecurity", host])
        chmod.waitUntilExit()
        #expect(chmod.terminationStatus == 0)

        let (entries, contents) = try merged(staged: [.init(guestPath: "/etc/secret", hostPath: host)])

        #expect(contents["etc/secret"] == "hidden")
        #expect(entries["etc/secret"]?.permissions == 0o000)
    }

    @Test("concurrent merges of an unreadable staged file all read it and leave no ACL behind")
    func concurrentUnreadableStagedFile() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try stageFile("secret", "hidden")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: host)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: host) }
        let rootfs = try writeRootfsTar()
        let staged: [PreStartInjectionStore.StagedFile] = [.init(guestPath: "/etc/secret", hostPath: host)]

        final class Failures: @unchecked Sendable {
            let lock = NSLock()
            var errors: [String] = []
        }
        let failures = Failures()
        // Many: an lstat fails only at the moment another merge changes the ACL.
        DispatchQueue.concurrentPerform(iterations: 512) { i in
            do {
                try StagedCopyArchive.merge(
                    rootfsTar: rootfs, staged: staged, into: dir.appendingPathComponent("merged-\(i).tar"))
            } catch {
                failures.lock.withLock { failures.errors.append("\(error)") }
            }
        }

        #expect(failures.errors.isEmpty)
        #expect(acl_get_link_np(host, ACL_TYPE_EXTENDED) == nil)
    }

    @Test("under a staged directory, a FIFO is written and a socket left out, like moby's tar")
    func specialFiles() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        // Short enough for a socket path.
        let host = URL(fileURLWithPath: "/private/tmp/sca-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: host, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: host) }
        try "f".write(to: host.appendingPathComponent("f"), atomically: true, encoding: .utf8)
        #expect(mkfifo(host.appendingPathComponent("pipe").path, 0o640) == 0)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let socketPath = host.appendingPathComponent("sock").path
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: socketPath.utf8.prefix(buffer.count - 1))
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0)

        let (entries, contents) = try merged(staged: [.init(guestPath: "/etc/d", hostPath: host.path)])

        #expect(contents["etc/d/f"] == "f")
        #expect(entries["etc/d/pipe"]?.fileType == .namedPipe)
        #expect(entries["etc/d/pipe"]?.permissions == 0o640)
        #expect(entries["etc/d/sock"] == nil)
    }

    @Test("a staged file gone when it is listed or written fails the merge")
    func stagedFileGone() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = try stageFile("a", "a")
        let b = try stageFile("b", "b")
        let staged: [PreStartInjectionStore.StagedFile] = [.init(guestPath: "/etc/a", hostPath: a), .init(guestPath: "/etc/b", hostPath: b)]

        #expect(throws: (any Error).self) {
            try merged(staged: staged) { file, _ in
                if file.path == a { try FileManager.default.removeItem(atPath: b) }
            }
        }
        #expect(throws: (any Error).self) { try merged(staged: staged) }
    }

    @Test("an entry under a staged directory gone or no longer a file when it is written is left out")
    func entryGoneBeforeWrite() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = dir.appendingPathComponent("host/d")
        try FileManager.default.createDirectory(at: host, withIntermediateDirectories: true)
        for name in ["a", "b", "c"] {
            try name.write(to: host.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        let (entries, contents) = try merged(staged: [.init(guestPath: "/etc/d", hostPath: host.path)]) { file, _ in
            guard file.lastPathComponent == "a" else { return }
            try FileManager.default.removeItem(at: host.appendingPathComponent("b"))
            try FileManager.default.removeItem(at: host.appendingPathComponent("c"))
            try FileManager.default.createDirectory(at: host.appendingPathComponent("c"), withIntermediateDirectories: false)
        }

        #expect(contents["etc/d/a"] == "a")
        #expect(entries["etc/d/b"] == nil)
        #expect(entries["etc/d/c"] == nil)
    }

    @Test("an unreadable staged subdirectory is recorded with its mode, without its contents")
    func unreadableSubdirectory() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = dir.appendingPathComponent("host/d")
        for (name, mode) in [("locked", 0o000), ("noread", 0o300)] {
            let sub = host.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try "x".write(to: sub.appendingPathComponent("x"), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: sub.path)
        }
        defer {
            for name in ["locked", "noread"] {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: host.appendingPathComponent(name).path)
            }
        }
        try "f".write(to: host.appendingPathComponent("f"), atomically: true, encoding: .utf8)

        let (entries, contents) = try merged(staged: [.init(guestPath: "/etc/d", hostPath: host.path)])

        #expect(contents["etc/d/f"] == "f")
        #expect(entries["etc/d/locked"]?.fileType == .directory)
        #expect(entries["etc/d/locked"]?.permissions == 0o000)
        #expect(entries["etc/d/noread"]?.permissions == 0o300)
        #expect(entries["etc/d/locked/x"] == nil)
    }

    @Test("a staged file missing on the host fails the merge")
    func missingHostFile() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: (any Error).self) {
            _ = try merged(staged: [.init(guestPath: "/etc/x", hostPath: dir.appendingPathComponent("nope").path)])
        }
    }
}
