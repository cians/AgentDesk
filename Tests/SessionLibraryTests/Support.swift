import AgentCore
import Foundation
import Synchronization
import Testing
@testable import SessionLibrary

let testHome = "/Users/tester"
let testWorkspaces = "\(testHome)/Library/Application Support/AgentDesk/Workspaces"

/// `.git` entries held in memory, recording every directory that was looked at.
final class FakeFileSystem: ProjectFileSystem {
    private let entries: [String: GitEntry]
    private let queries = Mutex<[String]>([])

    init(_ entries: [String: GitEntry] = [:]) {
        self.entries = entries
    }

    var queried: [String] { queries.withLock { $0 } }

    func gitEntry(in directory: String) -> GitEntry? {
        queries.withLock { $0.append(directory) }
        // The real volume ignores case.
        return entries.first { $0.key.lowercased() == directory.lowercased() }?.value
    }
}

func makeResolver(_ fileSystem: FakeFileSystem = FakeFileSystem()) -> ProjectResolver {
    ProjectResolver(homeDirectory: testHome, workspacesRoot: testWorkspaces, fileSystem: fileSystem)
}

/// A fresh directory, removed again when the test is done with it.
final class TemporaryDirectory: Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "SessionLibraryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    var names: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path).sorted()) ?? []
    }
}
