import Foundation
import OrchCore
import OrchTransport

/// Reads agents and worktrees from the store of the `DaemonServer`.
///
/// The router is built before the server, because the server needs the command handler. `bind` closes the loop:
/// a call before `bind` finds nothing, so a command that arrives that early gets `unknown_target`.
public final class ServerEntityLookup: EntityLookup, @unchecked Sendable {
    private let lock = NSLock()
    private var server: DaemonServer?

    /// Creates a lookup with no server.
    public init() {}

    /// Sets the server. Call it one time, after the server exists.
    public func bind(_ server: DaemonServer) {
        lock.withLock { self.server = server }
    }

    public func agent(id: String) async -> AgentRecord? {
        await entity(kind: EntityKind.agent, id: id).flatMap { try? $0.decode(AgentRecord.self) }
    }

    public func worktree(id: String) async -> WorktreeRecord? {
        await entity(kind: EntityKind.worktree, id: id).flatMap { try? $0.decode(WorktreeRecord.self) }
    }

    private func entity(kind: String, id: String) async -> Entity? {
        guard let server = lock.withLock({ server }) else { return nil }
        return await server.store.entity(EntityKey(kind: kind, id: id))
    }
}
