import Foundation

/// The user's login-shell `PATH`, for git and the hooks and filters it runs (husky, lint-staged,
/// git-lfs). An app launched from the Dock inherits launchd's minimal PATH, where those tools
/// aren't found. Resolved once (running `$SHELL -l -i -c` with a timeout) and cached.
actor LoginShellPath {
    static let shared = LoginShellPath()

    /// Set to false (tests) to skip running the shell; the fallback PATH is used.
    nonisolated(unsafe) static var queriesShell = true

    private var task: Task<String, Never>?

    /// The PATH to give git processes.
    func path() async -> String {
        if let task { return await task.value }
        let t = Task.detached(priority: .utility) { () -> String in
            let shellDirs = Self.queriesShell ? await Self.queryShell() : nil
            return Self.merge(shell: shellDirs, inherited: ProcessInfo.processInfo.environment["PATH"])
        }
        task = t
        return await t.value
    }

    /// Login-shell directories first, then the inherited PATH, then common tool locations.
    static func merge(shell: [String]?, inherited: String?) -> String {
        var dirs = shell ?? []
        dirs += (inherited ?? "").split(separator: ":").map(String.init)
        dirs += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        return dirs.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
    }

    private static func queryShell() async -> [String]? {
        let env = ProcessInfo.processInfo.environment
        let shell = env["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        guard FileManager.default.isExecutableFile(atPath: shell) else { return nil }
        // Markers fence the value off from anything rc files print.
        let marker = "__FIEN_PATH__"
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let out = try? await GitRunner.launch(
            URL(fileURLWithPath: shell), ["-l", "-i", "-c", "printf '\(marker)%s\(marker)' \"$PATH\""],
            in: home, timeout: 4) else { return nil }
        let parts = out.stdoutString.components(separatedBy: marker)
        guard parts.count >= 3 else { return nil }
        let dirs = parts[1].split(separator: ":").map(String.init)
        return dirs.isEmpty ? nil : dirs
    }
}
