/// Runs rootfs writes one at a time per container. Each write replaces the whole
/// filesystem file, so of two overlapping ones the first would be lost.
actor RootfsWriteAdmission {
    private struct Gate {
        let admission = VMLifecycleAdmission(limit: 1)
        var users = 0
    }

    private var gates: [String: Gate] = [:]

    func withSlot(containerId: String, _ write: @Sendable () async throws -> Void) async throws {
        let admission = enter(containerId: containerId)
        defer { leave(containerId: containerId) }
        try await admission.withSlot(write)
    }

    private func enter(containerId: String) -> VMLifecycleAdmission {
        gates[containerId, default: Gate()].users += 1
        return gates[containerId, default: Gate()].admission
    }

    private func leave(containerId: String) {
        guard let users = gates[containerId]?.users, users > 1 else {
            gates[containerId] = nil
            return
        }
        gates[containerId]?.users = users - 1
    }
}
