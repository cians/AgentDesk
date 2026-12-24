import Foundation

/// The environment of the user's interactive login shell.
///
/// Apps launched from Finder get a minimal `PATH`, so CLIs installed through Homebrew, npm or
/// `~/.local/bin` (and the `node` some of them need) would not be found. The value is captured
/// once per launch, kept in memory only, and never logged: it may contain credentials.
public actor ShellEnvironment {
    public static let shared = ShellEnvironment()

    private var captured: Task<[String: String], Never>?

    public init() {}

    /// The environment child processes should run with.
    public func variables() async -> [String: String] {
        if let captured { return await captured.value }
        let task = Task { await Self.capture() }
        captured = task
        return await task.value
    }

    private static let marker = "__AGENTDESK_ENV__"

    private static func capture() async -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        // Start from a clean slate so variables of a process that happens to have launched
        // AgentDesk (for example another coding agent) do not leak into the clients.
        var base = inherited.filter { key, _ in
            ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "SSH_AUTH_SOCK"].contains(key)
        }
        base["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        base["TERM"] = "dumb"
        if base["LANG"] == nil { base["LANG"] = "en_US.UTF-8" }

        let shell = base["SHELL"] ?? "/bin/zsh"
        let script = "printf '%s\\0' '\(marker)'; /usr/bin/env -0; printf '%s\\0' '\(marker)'"
        let result = try? await CommandRunner.run(
            URL(filePath: shell), ["-l", "-i", "-c", script], environment: base, timeout: .seconds(10)
        )
        var environment = base
        if let output = result?.standardOutput, let parsed = parse(output) {
            environment.merge(parsed) { _, new in new }
        }
        environment["PATH"] = mergedPath(environment["PATH"], home: base["HOME"] ?? NSHomeDirectory())
        for key in ["SHLVL", "PWD", "OLDPWD", "_"] { environment[key] = nil }
        return environment
    }

    /// Extracts the NUL-separated entries between the two markers; anything a profile script
    /// prints before or after is ignored.
    static func parse(_ output: Data) -> [String: String]? {
        let fields = output.split(separator: 0, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        // Profile output without a trailing NUL ends up glued to the first marker.
        guard let start = fields.firstIndex(where: { $0.hasSuffix(marker) }),
              let end = fields[(start + 1)...].firstIndex(of: marker)
        else { return nil }
        return fields[(start + 1)..<end].reduce(into: [:]) { result, field in
            guard let separator = field.firstIndex(of: "=") else { return }
            result[String(field[..<separator])] = String(field[field.index(after: separator)...])
        }
    }

    static func mergedPath(_ path: String?, home: String) -> String {
        let wellKnown = [
            "\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.gemini/bin",
            "\(home)/.bun/bin", "\(home)/.volta/bin", "\(home)/.npm-global/bin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ]
        var seen = Set<String>()
        return ((path ?? "").split(separator: ":").map(String.init) + wellKnown)
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .joined(separator: ":")
    }
}

public enum ExecutableLocator {
    /// Finds `name` in the login shell's `PATH`. `override` wins when it points to an executable.
    public static func locate(_ name: String, override: String? = nil) async -> URL? {
        if let override, !override.isEmpty {
            let path = (override as NSString).expandingTildeInPath
            return isExecutable(path) ? URL(filePath: path) : nil
        }
        let path = await ShellEnvironment.shared.variables()["PATH"] ?? ""
        return path.split(separator: ":")
            .map { "\($0)/\(name)" }
            .first(where: isExecutable)
            .map { URL(filePath: $0) }
    }

    private static func isExecutable(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }
}
