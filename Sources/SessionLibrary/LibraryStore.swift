import Foundation
import os

/// Loads and saves `LibraryState` as JSON.
public actor LibraryStore {
    private static let logger = Logger(subsystem: "AgentDesk", category: "SessionLibrary")

    private let file: URL
    private let delay: Duration
    private let write: @Sendable (Data, URL) throws -> Void
    /// Saved but not yet on disk, either waiting for the delay or because writing failed.
    private var pending: LibraryState?
    private var scheduledWrite: Task<Void, Never>?
    /// A file we could not read is still in place and must be moved before anything is written.
    private var mustSetAside = false

    public init(file: URL) {
        self.init(file: file, delay: .milliseconds(500))
    }

    init(
        file: URL,
        delay: Duration,
        write: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) {
        self.file = file
        self.delay = delay
        self.write = write
    }

    /// Returns defaults when the file is missing. A damaged file is moved aside, never overwritten.
    public func load() async -> LibraryState {
        if let pending { return pending }
        do {
            return try JSONDecoder().decode(LibraryState.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            return LibraryState()
        } catch {
            Self.logger.error("Library file is unreadable: \(error)")
            mustSetAside = true
            do {
                try setAside()
            } catch {
                Self.logger.error("Could not move the library file aside: \(error)")
            }
            return LibraryState()
        }
    }

    /// Coalesces bursts of changes into one atomic write.
    public func save(_ state: LibraryState) async {
        pending = state
        // The timer is not restarted, so continuous changes cannot postpone the write forever.
        guard scheduledWrite == nil else { return }
        scheduledWrite = Task { [delay] in
            try? await Task.sleep(for: delay)
            // `flush` may have done the work while this was waiting for its turn.
            guard !Task.isCancelled else { return }
            writePending()
        }
    }

    /// Writes pending changes immediately. Called when the app quits.
    public func flush() async {
        writePending()
    }

    private func writePending() {
        scheduledWrite?.cancel()
        scheduledWrite = nil
        guard let state = pending else { return }
        do {
            if mustSetAside { try setAside() }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(state)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try write(data, file)
            pending = nil
        } catch {
            // `pending` stays, so the next save or flush tries again.
            Self.logger.error("Could not save the library: \(error)")
        }
    }

    private func setAside() throws {
        let timestamp = Int(Date().timeIntervalSince1970 * 1000)
        let name = "\(file.deletingPathExtension().lastPathComponent).damaged-\(timestamp).json"
        try FileManager.default.moveItem(at: file, to: file.deletingLastPathComponent().appending(path: name))
        mustSetAside = false
    }
}
