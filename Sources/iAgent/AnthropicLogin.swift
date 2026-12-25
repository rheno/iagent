import Foundation
import Security

/// `iagent --login anthropic`: Claude Console login in the browser, done by Anthropic's own `ant` CLI, which ships next
/// to iAgent as `iagent-ant` (scripts/fetch-ant.sh). iAgent never handles the login itself: it only asks the helper for
/// a short-lived access token, which the helper renews.
enum AnthropicLogin {
    static let hint = "Run: iagent --login anthropic"

    /// Code signed by Anthropic's Developer ID as the ant CLI. Anything else in the helper's place is not run (CWE-426).
    static let requirement = #"anchor apple generic and certificate leaf[subject.OU] = "Q6L2SF6YDW" and identifier "ant""#

    /// iAgent's own store, not `~/.config/anthropic`: Claude Code reads that one and could switch its billing to this
    /// login. `~/.iagent` is a sensitive path, so the model can't read it (see `PathPolicy`).
    static let store = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".iagent/anthropic")

    static var isSignedIn: Bool {
        FileManager.default.fileExists(atPath: store.appendingPathComponent("credentials/default.json").path)
    }

    static func login() async throws {
        guard isatty(STDIN_FILENO) != 0 else { throw AgentError("--login anthropic needs a terminal. In scripts, use --api-key-env.") }
        let helper = try verifiedHelper()
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try runInTerminal([helper.path, "auth", "login"], environment: environment()) == 0, isSignedIn else {
            throw AgentError("Anthropic login didn't finish. \(hint)")
        }
        emit(Style.green("✓ Signed in to Anthropic.") + " Usage is billed to your Console organization.\n")
        emit("  Start with: iagent --provider anthropic\n")
    }

    static func logout() async throws {
        guard isSignedIn else { emit("Not signed in to Anthropic.\n"); return }
        // --all also forgets the organization and workspace, so the next login can pick others.
        let r = try await runCommand([verifiedHelper().path, "auth", "logout", "--all"], environment: environment())
        guard r.ok, !isSignedIn else { throw AgentError("Couldn't sign out of Anthropic: \(Sanitize.terminal(r.combined + r.note))") }
        emit("Signed out of Anthropic.\n")
    }

    /// A current access token. Asked for before every model call, since it expires during a long session.
    static func accessToken() async throws -> String {
        guard isSignedIn else { throw AgentError("Not signed in to Anthropic. \(hint)") }
        let r = try await runCommand([verifiedHelper().path, "auth", "print-credentials", "--access-token"], environment: environment())
        if Task.isCancelled { throw CancellationError() }
        let token = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard r.ok, !token.isEmpty, !token.contains(where: \.isWhitespace) else {
            // stderr only: stdout could hold a token.
            throw AgentError("Couldn't renew the Anthropic login. \(hint)\n\(Sanitize.terminal(r.stderr + r.note))")
        }
        Redact.register(token)
        return token
    }

    /// The bundled helper, next to the real iagent binary (not looked up on PATH), once its signature checks out.
    static func verifiedHelper() throws -> URL {
        guard let exe = Bundle.main.executableURL else { throw AgentError("Couldn't find iAgent's own folder") }
        return try verified(realPath(exe).deletingLastPathComponent().appendingPathComponent("iagent-ant"))
    }

    static func verified(_ helper: URL) throws -> URL {
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw AgentError("The Anthropic login helper is missing: \(helper.path). Keep iagent-ant next to iagent, or fetch it with scripts/fetch-ant.sh.")
        }
        var code: SecStaticCode?
        var rule: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCreateWithPath(helper as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule,
              SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess else {
            throw AgentError("\(helper.path) isn't signed by Anthropic, so iAgent won't run it. Fetch it again with scripts/fetch-ant.sh.")
        }
        return helper
    }

    /// The child environment without any ANTHROPIC_* setting: one could send the login to another server, or put
    /// another key or profile in its place.
    static func environment(_ base: [String: String] = SecretEnv.childEnvironment) -> [String: String] {
        var env = base.filter { !$0.key.hasPrefix("ANTHROPIC_") }
        env["ANTHROPIC_CONFIG_DIR"] = store.path
        return env
    }

    /// Runs a program on this terminal and returns its exit status. Not `Process`: that puts the child in a background
    /// process group, where reading a pasted login code would stop it and Ctrl-C wouldn't reach it.
    private static func runInTerminal(_ argv: [String], environment: [String: String]) throws -> Int32 {
        var args: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        var env: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (args + env).forEach { free($0) } }
        var pid: pid_t = 0
        let error = posix_spawn(&pid, argv[0], nil, nil, &args, &env)
        guard error == 0 else { throw AgentError("Could not run \(argv[0]): \(String(cString: strerror(error)))") }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 { guard errno == EINTR else { return -1 } }
        return status & 0x7F == 0 ? (status >> 8) & 0xFF : -1
    }
}
