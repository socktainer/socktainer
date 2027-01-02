import ContainerResource
import Darwin.membership
import Foundation
import Logging

/// A staged upload could not be read back or recorded.
///
/// Reported rather than absorbed: a manifest that cannot be read means the
/// container is about to start without files a client was told it had, and an
/// empty list is indistinguishable from having staged nothing.
enum PreStartInjectionError: Error, CustomStringConvertible {
    case unreadableManifest(containerId: String, underlying: Error)
    case unrecordedCreateOptions(underlying: Error)

    var description: String {
        switch self {
        case .unreadableManifest(let id, let underlying):
            return "Staged files for container \(id) could not be read: \(underlying)"
        case .unrecordedCreateOptions(let underlying):
            return "Container create options could not be recorded: \(underlying)"
        }
    }
}

/// Files copied into a container that had never been started.
///
/// The runtime builds a container's filesystem at start, not at create
/// (apple/container#1398, closed as intentional), so `docker cp` before start
/// has nothing to write into. The files are held here and mounted into place
/// when the container is started, one mount per file: mounting the parent
/// directory instead would hide whatever the image put there.
actor PreStartInjectionStore {
    static let shared = PreStartInjectionStore()

    struct StagedFile: Codable, Sendable {
        let guestPath: String
        let hostPath: String

        var mount: Filesystem { .virtiofs(source: hostPath, destination: guestPath, options: []) }
    }

    /// A create in flight: its options are on record before the container exists,
    /// and stay so only if that create is the one that makes the container.
    struct CreateClaim: Sendable {
        let containerId: String
        fileprivate let token = UUID()
        fileprivate let hexId: String?
        fileprivate let autoRemove: Bool
    }

    private var stagingRoot: URL?
    /// Options of the containers that were created.
    private var autoRemove: [String: Bool] = [:]
    /// Docker ids of the containers created since socktainer started, by name.
    private var owners: [String: String] = [:]
    /// Options of the creates still in flight, by name, oldest first.
    private var claims: [String: [CreateClaim]] = [:]
    private var autoRemoveURL: URL?
    private var logger = Logger(label: "PreStartInjectionStore")
    /// Docker ids of the containers whose recorded `autoRemove` a failed start or an exit
    /// observer has claimed (`claimAutoRemove`): by creation, as a container reusing the name
    /// has its own.
    private var autoRemoveClaimed: Set<String> = []

    func configure(storageDirectory: URL, logger: Logger) {
        self.logger = logger
        let staging = storageDirectory.appendingPathComponent("socktainer-prestart")
        stagingRoot = staging
        if FileManager.default.fileExists(atPath: staging.path) {
            do {
                try restrictDirectoryToOwner(at: staging.path)
            } catch {
                logger.error("Could not make \(staging.path) owner-only: \(error)")
            }
            grantReadToStagedFiles(in: staging)
        }
        let url = storageDirectory.appendingPathComponent("socktainer-prestart-create-options.json")
        autoRemoveURL = url
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            autoRemove = try JSONDecoder().decode([String: Bool].self, from: Data(contentsOf: url))
        } catch {
            // Startup continues: the options only affect containers rebuilt later,
            // and refusing to serve at all would be a worse answer than losing them.
            logger.error("Recorded container create options are unusable: \(error)")
        }
    }

    /// Record what a container is about to be created with, so a container rebuilt
    /// to carry staged files is rebuilt the same way. Recorded before the create, as
    /// a claim the create then confirms or withdraws: a create that fails, on a name
    /// already taken above all, must not take away the options of the container
    /// holding that name.
    func claimCreateOptions(containerId: String, hexId: String? = nil, autoRemove remove: Bool) throws -> CreateClaim {
        let claim = CreateClaim(containerId: containerId, hexId: hexId, autoRemove: remove)
        claims[containerId, default: []].append(claim)
        do {
            try persistCreateOptions()
        } catch {
            drop(claim)
            throw error
        }
        return claim
    }

    /// The create made the container: its options are the container's. What an earlier container
    /// known to have had the name left staged goes.
    func confirm(_ claim: CreateClaim) {
        drop(claim)
        if !isOwner(claim.hexId, of: claim.containerId) { removeStagedFiles(claim.containerId) }
        owners[claim.containerId] = claim.hexId
        autoRemove[claim.containerId] = claim.autoRemove
        persistAfterCreate()
    }

    /// The create failed: forget its options, and only them.
    func withdraw(_ claim: CreateClaim) {
        drop(claim)
        persistAfterCreate()
    }

    private func drop(_ claim: CreateClaim) {
        claims[claim.containerId]?.removeAll { $0.token == claim.token }
        if claims[claim.containerId]?.isEmpty == true {
            claims[claim.containerId] = nil
        }
    }

    enum AutoRemoveClaim { case claimed, taken, notRecorded, nameReused }

    /// `claimed` for one caller only when the container was created with `autoRemove`, so
    /// concurrent failed starts and exit observers (`claimForExit`) remove it once.
    /// `hexId`: the Docker id of the creation being removed. Stays `taken` after the claimer's
    /// delete clears the recorded option. `nameReused`: the option is that of a newer container.
    func claimAutoRemove(containerId: String, hexId: String) -> AutoRemoveClaim {
        if autoRemoveClaimed.contains(hexId) { return .taken }
        guard isOwner(hexId, of: containerId) else { return .nameReused }
        guard autoRemove[containerId] == true else { return .notRecorded }
        autoRemoveClaimed.insert(hexId)
        return .claimed
    }

    /// Whether what is recorded under the name may be that of the container created as `hexId`.
    private func isOwner(_ hexId: String?, of containerId: String) -> Bool {
        guard let hexId, let owner = owners[containerId] else { return true }
        return owner == hexId
    }

    func releaseAutoRemoveClaim(hexId: String) {
        autoRemoveClaimed.remove(hexId)
    }

    /// The options of the container, or of the create making it before it is done.
    func createOptions(containerId: String) -> ContainerCreateOptions {
        ContainerCreateOptions(
            autoRemove: autoRemove[containerId] ?? claims[containerId]?.last?.autoRemove ?? false)
    }

    /// Reported, not thrown: the create it follows has already happened or failed,
    /// and the options in memory are right either way.
    private func persistAfterCreate() {
        do {
            try persistCreateOptions()
        } catch {
            logger.error("\(error)")
        }
    }

    private func persistCreateOptions() throws {
        guard let autoRemoveURL else { return }
        // A create still in flight wins on disk: if socktainer stops before it is
        // confirmed, the container it made (if any) is the one holding the name.
        var recorded = autoRemove
        for (id, pending) in claims {
            if let last = pending.last {
                recorded[id] = last.autoRemove
            }
        }
        do {
            try JSONEncoder().encode(recorded).write(to: autoRemoveURL)
        } catch {
            throw PreStartInjectionError.unrecordedCreateOptions(underlying: error)
        }
    }

    private func containerRoot(_ id: String) -> URL? {
        stagingRoot?.appendingPathComponent(id)
    }

    private func manifestURL(_ id: String) -> URL? {
        containerRoot(id)?.appendingPathComponent("manifest.json")
    }

    func pending(containerId: String) throws -> [StagedFile] {
        guard let url = manifestURL(containerId), FileManager.default.fileExists(atPath: url.path) else {
            return []
        }
        do {
            return try JSONDecoder().decode([StagedFile].self, from: Data(contentsOf: url))
        } catch {
            throw PreStartInjectionError.unreadableManifest(containerId: containerId, underlying: error)
        }
    }

    /// The staged files as mounts, ready to be added to a container's configuration.
    func mounts(containerId: String) throws -> [Filesystem] {
        try pending(containerId: containerId).map(\.mount)
    }

    /// Hold one uploaded file until the container is started. The staged copy
    /// mirrors the guest path, so two files never collide. `hexId`: the container's Docker id. If
    /// its create is not confirmed yet, what an earlier container left goes now, not this file then.
    func stage(containerId: String, hexId: String? = nil, guestPath: String, source: URL, mode: UInt32) throws {
        guard let stagingRoot, let root = containerRoot(containerId) else { return }
        // The uploads may be secrets and keep the modes clients gave them, while the state
        // directory may be open to other users.
        try restrictDirectoryToOwner(at: stagingRoot.path)
        if !isOwner(hexId, of: containerId), claims[containerId]?.contains(where: { $0.hexId == hexId }) == true {
            try clear(containerId: containerId)
            owners[containerId] = hexId
        }
        let destination = stagedFileURL(root: root, guestPath: guestPath)
        var files = try pending(containerId: containerId).filter { $0.guestPath != guestPath }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Staged into place only once the copy is on disk: removing the previous
        // file first would lose an upload the container had already accepted if
        // the copy then failed.
        let incoming = destination.appendingPathExtension("incoming-\(UUID().uuidString)")
        do {
            try FileManager.default.copyItem(at: source, to: incoming)
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: mode & 0o777)], ofItemAtPath: incoming.path)
            grantRead(to: incoming.path)
            // Not replaceItemAt: it fails on an unreadable destination, and keeps its mode and ACL.
            var renamed = rename(incoming.path, destination.path)
            if renamed != 0, errno == EISDIR, !destination.pathComponents.contains("..") {
                // An earlier copy to a path below this one failed.
                removeEmptyDirectories(at: destination)
                renamed = rename(incoming.path, destination.path)
            }
            guard renamed == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            throw error
        }

        files.append(StagedFile(guestPath: guestPath, hostPath: destination.path))
        if let manifest = manifestURL(containerId) {
            try JSONEncoder().encode(files).write(to: manifest)
        }
    }

    /// Removes the directory and those in it, except where there is a file.
    private func removeEmptyDirectories(at url: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] {
            removeEmptyDirectories(at: url.appendingPathComponent(name))
        }
        rmdir(url.path)
    }

    /// For files staged by a version that did not grant read access: once each, as a container
    /// that kept running may use them.
    private func grantReadToStagedFiles(in staging: URL) {
        for id in (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [] {
            for file in (try? pending(containerId: id)) ?? [] {
                grantRead(to: file.hostPath)
            }
        }
    }

    /// Lets this user read the file whatever its mode, which the guest sees and may change, for
    /// exports. Set before the file is in use: `lstat` and `unlink` fail with ERANGE while an
    /// ACL changes. One that has the grant is left alone.
    private func grantRead(to path: String) {
        var acl: acl_t? = acl_init(1)
        defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
        var entry: acl_entry_t?
        var user = UUID().uuid
        // Read data alone does not let clonefile(2) through.
        let permissions = [ACL_READ_DATA, ACL_READ_ATTRIBUTES, ACL_READ_EXTATTRIBUTES, ACL_READ_SECURITY]
            .reduce(acl_permset_mask_t(0)) { $0 | acl_permset_mask_t($1.rawValue) }
        let granted =
            acl != nil && acl_create_entry(&acl, &entry) == 0
            && acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0
            && mbr_uid_to_uuid(geteuid(), &user) == 0
            && acl_set_qualifier(entry, &user) == 0
            && acl_set_permset_mask_np(entry, permissions) == 0
            && (Self.hasACL(path, acl) || acl_set_link_np(path, ACL_TYPE_EXTENDED, acl) == 0)
        if !granted {
            // Only an export of a file without an owner read bit needs it.
            logger.warning("Could not grant read access to \(path): \(String(cString: strerror(errno)))")
        }
    }

    private static func hasACL(_ path: String, _ acl: acl_t?) -> Bool {
        func text(_ acl: acl_t?) -> String? {
            guard let acl, let text = acl_to_text(acl, nil) else { return nil }
            defer { acl_free(text) }
            return String(cString: text)
        }
        guard let current = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(current)) }
        return text(current) == text(acl)
    }

    /// Where a staged file is kept: under the container's root, at its guest path.
    private func stagedFileURL(root: URL, guestPath: String) -> URL {
        let relative = guestPath.hasPrefix("/") ? String(guestPath.dropFirst()) : guestPath
        return root.appendingPathComponent("files").appendingPathComponent(relative)
    }

    /// Carry staged files and create options over to a new name, all or nothing:
    /// on a throw, both are still under the old name. A record left under the new
    /// name by a container gone since is replaced, so moving back undoes a move.
    func move(from oldId: String, to newId: String) throws {
        let previous = (autoRemove, owners)
        autoRemove[newId] = autoRemove.removeValue(forKey: oldId)
        owners[newId] = owners.removeValue(forKey: oldId)
        do {
            if autoRemove != previous.0 {
                try persistCreateOptions()
            }
            try moveStagedFiles(from: oldId, to: newId)
        } catch {
            (autoRemove, owners) = previous
            try? persistCreateOptions()
            throw error
        }
    }

    private func moveStagedFiles(from oldId: String, to newId: String) throws {
        guard let oldRoot = containerRoot(oldId), let newRoot = containerRoot(newId) else { return }
        guard FileManager.default.fileExists(atPath: oldRoot.path) else {
            // Left by a container gone since: the renamed one would start with them.
            return removeStagedFiles(newId)
        }
        let files = try pending(containerId: oldId)
        try? FileManager.default.removeItem(at: newRoot)
        try FileManager.default.moveItem(at: oldRoot, to: newRoot)
        // Derived from the guest path rather than the old host path, so the paths
        // stay right whatever state an earlier move left the manifest in.
        let moved = files.map {
            StagedFile(guestPath: $0.guestPath, hostPath: stagedFileURL(root: newRoot, guestPath: $0.guestPath).path)
        }
        do {
            if let manifest = manifestURL(newId) {
                try JSONEncoder().encode(moved).write(to: manifest)
            }
        } catch {
            try? FileManager.default.moveItem(at: newRoot, to: oldRoot)
            throw error
        }
    }

    /// `hexId`: the container removed; what a newer one has recorded under the name stays.
    func clear(containerId: String, hexId: String? = nil) throws {
        guard isOwner(hexId, of: containerId) else { return }
        removeStagedFiles(containerId)
        owners[containerId] = nil
        if autoRemove.removeValue(forKey: containerId) != nil {
            try persistCreateOptions()
        }
    }

    private func removeStagedFiles(_ containerId: String) {
        if let root = containerRoot(containerId) {
            // Cleanup only: a staging directory that outlives its container is
            // reclaimed on the next stage, and refusing the delete over it would
            // strand the container instead.
            try? FileManager.default.removeItem(at: root)
        }
    }
}
