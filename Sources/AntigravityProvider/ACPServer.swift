import Foundation
import ProcessKit

/// The server of one store: started on first use, again after it dies, and again when a conversation
/// it has in memory was continued by another process.
///
/// `agy` never rereads a conversation, not even after `session/close`. A prompt sent to a process with
/// an outdated copy would overwrite what the other process has added.
actor ACPServer {
    private let connect: @Sendable () async throws -> any LineTransport
    private var current: (id: UUID, task: Task<ACPConnection, any Error>)?
    /// Every process that may still be running. One that was replaced goes when its last session does.
    private var connections: [WeakConnection] = []

    private struct WeakConnection {
        weak var connection: ACPConnection?
    }

    init(connect: @escaping @Sendable () async throws -> any LineTransport) {
        self.connect = connect
    }

    /// Concurrent first calls share one process and one handshake.
    func connection() async throws -> ACPConnection {
        while let attempt = current {
            let connection = try await attempt.task.value
            if await !connection.isClosed { return connection }
            if current?.id == attempt.id { current = nil }
        }
        let id = UUID()
        let task = Task { [connect] in try await ACPConnection.open(connect()) }
        current = (id, task)
        do {
            let connection = try await task.value
            connections.removeAll { $0.connection == nil }
            connections.append(WeakConnection(connection: connection))
            return connection
        } catch {
            if current?.id == id { current = nil }
            throw error
        }
    }

    /// A process that has the conversation open, or else one that will read it as it is now.
    /// - Parameter lastChange: When the conversation was last changed, read before this call.
    func connection(for conversationID: String, lastChange: Date?) async throws -> ACPConnection {
        if let connection = await liveConnection(of: conversationID) { return connection }
        while true {
            let connection = try await connection()
            if await connection.willRead(conversationID, lastChange: lastChange) { return connection }
            // Someone else may have replaced it meanwhile.
            if let attempt = current, (try? await attempt.task.value) === connection, current?.id == attempt.id {
                current = nil
            }
        }
    }

    /// The process in which a session of the conversation is open.
    func liveConnection(of conversationID: String) async -> ACPConnection? {
        for case let connection? in connections.map(\.connection)
        where await connection.liveDirectory(of: conversationID) != nil { return connection }
        return nil
    }

    func shutdown() async {
        let attempt = current
        current = nil
        (try? await attempt?.task.value)?.terminate()
        for entry in connections { entry.connection?.terminate() }
        connections = []
    }
}
