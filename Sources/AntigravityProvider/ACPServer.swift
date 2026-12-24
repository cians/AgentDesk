import Foundation
import ProcessKit

/// The server of one store: started on first use and again after it dies.
actor ACPServer {
    private let connect: @Sendable () async throws -> any LineTransport
    private var current: (id: UUID, task: Task<ACPConnection, any Error>)?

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
            return try await task.value
        } catch {
            if current?.id == id { current = nil }
            throw error
        }
    }

    func shutdown() async {
        let attempt = current
        current = nil
        (try? await attempt?.task.value)?.terminate()
    }
}
