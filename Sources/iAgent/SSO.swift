import AppKit
import CryptoKit
import Foundation
import Security

/// Browser login for the two first-party APIs, so no key sits in an environment variable or a file (CWE-522, CWE-798).
/// Anthropic: Claude Console login through the bundled `ant` CLI (see AnthropicLogin).
/// OpenAI: "Sign in with ChatGPT" for open-source tools (https://developers.openai.com/siwc/token-sharing-open-source).
enum SSO {
    /// A sign-in token goes only to the API it was issued for: https, the exact host, the default port. Any other
    /// base URL (gateway, proxy, look-alike host) keeps using its own API key.
    static func applies(to url: URL, kind: ProviderKind) -> Bool {
        guard url.scheme?.lowercased() == "https", url.port == nil || url.port == 443, url.user == nil else { return false }
        return url.host?.lowercased() == (kind == .anthropic ? "api.anthropic.com" : "api.openai.com")
    }

    /// Stands for "ask which one" where a provider name is expected.
    static let menu = "menu"

    /// The login menu. Claude subscriptions are missing on purpose: Anthropic doesn't let other apps offer claude.ai
    /// login (https://code.claude.com/docs/en/legal-and-compliance).
    static let methods: [(provider: String?, title: String)] = [
        ("anthropic", "Anthropic Console account · API usage billing"),
        ("openai", "ChatGPT account with subscription · Plus or Pro"),
        (nil, "Cancel"),   // last, since Esc picks the last option
    ]

    static func login(_ provider: String, newAccount: Bool,
                      choose: ([String]) -> Int? = { LineEditor(commands: []).choose("Select login method:", options: $0) }) async throws {
        switch provider {
        case menu:
            guard isatty(STDIN_FILENO) != 0 else { throw AgentError("--login needs a terminal to show its menu. Name the provider: --login anthropic or --login openai") }
            guard let i = choose(methods.map(\.title)), let picked = methods[i].provider else { emit("Login cancelled.\n"); return }
            try await login(picked, newAccount: newAccount)
        case "anthropic": try await AnthropicLogin.login()
        case "openai": try await OpenAISSO.shared.login(newAccount: newAccount)
        default: throw AgentError("--login takes anthropic or openai; other providers use an API key or need none")
        }
    }

    static func logout(_ provider: String) async throws {
        switch provider {
        case "anthropic": try await AnthropicLogin.logout()
        case "openai": try await OpenAISSO.shared.logout()
        default: throw AgentError("--logout takes anthropic or openai")
        }
    }
}

// MARK: - OpenAI (Sign in with ChatGPT)

/// The sign-in as stored in the Keychain. The host ID and issued client ID outlive a sign-out: OpenAI asks tools to
/// reuse them. The ID token is checked and dropped, not stored.
struct OpenAISession: Codable, Equatable {
    var hostID = "urn:uuid:" + UUID().uuidString.lowercased()
    var clientID: String?
    var subject: String?
    var email: String?
    var accessToken: String?
    var refreshToken: String?
    var expiresAt: Date?

    mutating func clearTokens() { accessToken = nil; refreshToken = nil; expiresAt = nil }
}

/// Where the session lives and how requests are sent; tests replace all of it with fakes.
struct SSOEnvironment {
    var load: () throws -> OpenAISession?
    var save: (OpenAISession) throws -> Void
    var send: (URLRequest) async throws -> (Data, Int)
    var now: () -> Date = { Date() }

    static let live = SSOEnvironment(load: SessionKeychain.load, save: SessionKeychain.save, send: { request in
        let (data, response) = try await HTTP.session.data(for: request)   // never follows redirects
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    })
}

actor OpenAISSO {
    static let shared = OpenAISSO()

    static let issuer = "https://auth.openai.com"
    static let authorizeURL = "https://auth.openai.com/api/accounts/authorize"
    static let tokenURL = "https://auth.openai.com/api/accounts/oauth/token"
    static let revokeURL = "https://auth.openai.com/api/accounts/oauth/revoke"
    static let jwksURL = "https://auth.openai.com/.well-known/jwks.json"
    static let resource = "https://api.openai.com/v1"
    /// First-time registration entry point; the callback returns the client ID to use from then on.
    static let registrationClient = "dynamic_agent_client"
    static let planScope = "chatgpt.tokens.use.direct"
    static let usageURL = "https://chatgpt.com/settings/usage"
    static let signInHint = "Run: iagent --login openai"

    static var isSignedIn: Bool { SessionKeychain.isSignedIn }

    private let env: SSOEnvironment
    private var session: OpenAISession?
    private var renewal: Task<OpenAISession, Error>?

    init(env: SSOEnvironment = .live) { self.env = env }

    // MARK: Tokens

    /// The current access token, renewed shortly before it expires.
    func accessToken() async throws -> String {
        if session == nil { session = try env.load() }
        if let token = fresh(session) { return token }
        // Unstructured on purpose: the refresh token is single-use, so Ctrl-C must not land between OpenAI replacing
        // it and iAgent saving the replacement.
        let task = renewal ?? Task { try await renew() }
        renewal = task
        defer { renewal = nil }
        let renewed = try await task.value
        session = renewed
        guard let token = fresh(renewed) else { throw AgentError("OpenAI returned an expired token. Check this Mac's clock.") }
        return token
    }

    private func fresh(_ s: OpenAISession?) -> String? {
        guard let s, let token = s.accessToken, let expiry = s.expiresAt,
              expiry.timeIntervalSince(env.now()) > 120 else { return nil }
        register(s)
        return token
    }

    private func register(_ s: OpenAISession) {
        Redact.register(s.accessToken)
        Redact.register(s.refreshToken)
    }

    private func renew() async throws -> OpenAISession {
        // Another iagent process may be renewing the same single-use token: take turns, then look again.
        let lock = try await RenewalLock.acquire()
        defer { lock.release() }
        guard var s = try env.load(), let refresh = s.refreshToken, let client = s.clientID else {
            session = nil
            throw AgentError("Not signed in to OpenAI. \(Self.signInHint)")
        }
        if fresh(s) != nil { return s }
        register(s)
        let (data, status) = try await post(Self.tokenURL, [("grant_type", "refresh_token"), ("client_id", client),
                                                            ("refresh_token", refresh), ("resource", Self.resource)])
        guard status == 200 else {
            let code = Self.errorCode(data)
            if Self.endedCodes.contains(code) {
                s.clearTokens()
                try env.save(s)
                session = nil
                throw AgentError("Your OpenAI sign-in has ended (\(code)). \(Self.signInHint)")
            }
            throw AgentError("Could not renew the OpenAI sign-in (HTTP \(status) \(code)). Try again in a moment.")
        }
        try apply(try TokenReply(data), to: &s)
        try env.save(s)
        return s
    }

    /// Error codes after which the refresh token can never work again; anything else keeps the sign-in.
    private static let endedCodes: Set<String> = ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
                                                  "refresh_token_invalidated", "refresh_token_reused"]

    private func apply(_ reply: TokenReply, to s: inout OpenAISession) throws {
        s.accessToken = reply.accessToken
        s.refreshToken = reply.refreshToken ?? s.refreshToken
        s.expiresAt = env.now().addingTimeInterval(reply.expiresIn)
        register(s)
    }

    struct TokenReply {
        let accessToken: String
        let refreshToken, idToken: String?
        let expiresIn: Double
        let scopes: Set<String>

        init(_ data: Data) throws {
            guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let token = o["access_token"] as? String, !token.isEmpty,
                  (o["token_type"] as? String)?.lowercased() == "bearer" else {
                throw AgentError("OpenAI sent an unexpected sign-in reply")
            }
            accessToken = token
            refreshToken = o["refresh_token"] as? String
            idToken = o["id_token"] as? String
            expiresIn = o["expires_in"] as? Double ?? 3600
            scopes = Set((o["scope"] as? String ?? "").split(separator: " ").map(String.init))
        }
    }

    // MARK: Sign in and out

    /// One sign-in attempt: the values the callback and the ID token must match.
    struct Attempt {
        let clientID: String?   // nil: first-time registration
        let hostID: String
        let redirectURI: String
        let state = OpenAISSO.random()
        let nonce = OpenAISSO.random()
        let verifier = OpenAISSO.random()

        var url: URL {
            var q: [(String, String)] = [("client_id", clientID ?? OpenAISSO.registrationClient)]
            if clientID == nil { q.append(("agent_name_hint", "iAgent")) }
            q += [("ext_agent_host_id", hostID), ("response_type", "code"), ("redirect_uri", redirectURI),
                  ("scope", "openid profile email offline_access resource.invoke \(OpenAISSO.planScope)"),
                  ("resource", OpenAISSO.resource), ("state", state), ("nonce", nonce),
                  ("code_challenge_method", "S256"),
                  ("code_challenge", Data(SHA256.hash(data: Data(verifier.utf8))).base64URL)]
            return URL(string: OpenAISSO.authorizeURL + "?" + OpenAISSO.form(q))!
        }

        /// The authorization code and client ID from the callback. nil: not an answer to this attempt (CSRF, CWE-352).
        func accept(_ params: [String: String]) throws -> (code: String, clientID: String)? {
            guard params["state"] == state else { return nil }
            if let iss = params["iss"], iss != OpenAISSO.issuer { throw AgentError("The sign-in answer came from another issuer") }
            if let error = params["error"] {
                throw AgentError(error == "access_denied" ? "Sign-in was declined in the browser." : "OpenAI refused the sign-in (\(error))")
            }
            guard let code = params["code"], !code.isEmpty else { throw AgentError("The sign-in answer had no code") }
            if let clientID {
                guard params["client_id"] == nil || params["client_id"] == clientID else {
                    throw AgentError("The sign-in answer was for a different registration")
                }
                return (code, clientID)
            }
            guard let issued = params["client_id"], !issued.isEmpty, issued != OpenAISSO.registrationClient else {
                throw AgentError("OpenAI didn't finish registering iAgent. Try signing in again.")
            }
            return (code, issued)
        }
    }

    func login(newAccount: Bool) async throws {
        let old = try env.load()
        var s = old ?? OpenAISession()
        if newAccount { s.clientID = nil; s.subject = nil; s.email = nil; s.clearTokens() }
        if old == nil { try env.save(s) }   // the host ID must exist before the first sign-in

        let server = try LoopbackServer()
        defer { server.close() }
        let attempt = Attempt(clientID: s.clientID, hostID: s.hostID, redirectURI: server.redirectURI)
        emit(Style.bold("Continue with ChatGPT") + " in your browser. If it doesn't open, visit:\n" + Style.dim(attempt.url.absoluteString) + "\n")
        NSWorkspace.shared.open(attempt.url)
        let answer = try await server.waitForCallback(timeout: 300) { try attempt.accept($0) }

        s = try await finish(attempt, code: answer.code, clientID: answer.clientID, session: s, keepClient: !newAccount)
        if newAccount, let old { _ = try? await revoke(old) }
        emit(Style.green("✓ You're using your ChatGPT plan") + (s.email.map { " (\(Sanitize.terminal($0)))" } ?? "") + "\n")
        emit("  iAgent's requests count toward your plan. Manage usage: \(Self.usageURL)\n")
        if let models = try? await models(), let first = models.first {
            emit("  Models: \(models.joined(separator: ", "))\n  Start with: iagent --provider openai -m \(first)\n")
        } else {
            emit("  Start with: iagent --provider openai -m <model>\n")
        }
    }

    /// Exchanges the code, checks who signed in and what they allowed, and only then stores the tokens.
    func finish(_ attempt: Attempt, code: String, clientID: String, session old: OpenAISession, keepClient: Bool) async throws -> OpenAISession {
        var s = old
        s.clientID = clientID
        if keepClient && old.clientID == nil { try env.save(s) }   // a failed exchange must not register a second client
        let (data, status) = try await post(Self.tokenURL, [("grant_type", "authorization_code"), ("client_id", clientID), ("code", code),
                                                            ("code_verifier", attempt.verifier), ("redirect_uri", attempt.redirectURI),
                                                            ("resource", Self.resource)])
        guard status == 200 else { throw AgentError("OpenAI sign-in failed (HTTP \(status) \(Self.errorCode(data))). Try again.") }
        let reply = try TokenReply(data)
        let (keys, keyStatus) = try await env.send(URLRequest(url: URL(string: Self.jwksURL)!, timeoutInterval: 30))
        guard keyStatus == 200, let idToken = reply.idToken else { throw AgentError("Could not verify the OpenAI sign-in") }
        let claims = try IDToken.verify(idToken, jwks: keys, issuer: Self.issuer, audience: clientID, nonce: attempt.nonce, now: env.now())
        if let subject = old.subject, subject != claims.subject {
            throw AgentError("You signed in with a different ChatGPT account. To switch accounts, run: iagent --login openai --new-account")
        }
        guard reply.scopes.contains(Self.planScope) else {
            throw AgentError("Signed in, but without permission to use your ChatGPT plan, so iAgent can't call OpenAI. Sign in again and allow it, or use an API key with --api-key-env.")
        }
        s.subject = claims.subject
        s.email = claims.email
        try apply(reply, to: &s)
        try env.save(s)
        session = s
        return s
    }

    func logout() async throws {
        guard var s = try env.load(), s.refreshToken != nil else { emit("Not signed in to OpenAI.\n"); return }
        let revoked = (try? await revoke(s)) ?? false
        s.clearTokens()
        try env.save(s)
        session = nil
        emit("Signed out of OpenAI on this Mac.\n")
        if !revoked {
            emit(Style.yellow("  OpenAI didn't confirm ending the session. Disconnect iAgent in ChatGPT Settings to be sure.") + "\n")
        }
    }

    private func revoke(_ s: OpenAISession) async throws -> Bool {
        guard let token = s.refreshToken, let client = s.clientID else { return true }
        return try await post(Self.revokeURL, [("token", token), ("token_type_hint", "refresh_token"), ("client_id", client)]).1 == 200
    }

    /// Models this ChatGPT account can use, in OpenAI's order.
    private func models() async throws -> [String] {
        var req = URLRequest(url: URL(string: Self.resource + "/models")!, timeoutInterval: 30)
        req.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        let (data, status) = try await env.send(req)
        guard status == 200, let list = JSON.object(String(decoding: data, as: UTF8.self))?["models"] as? [[String: Any]] else { return [] }
        return list.filter { $0["visibility"] as? String == "list" }.compactMap { $0["slug"] as? String }.map { Sanitize.terminal($0) }
    }

    // MARK: Helpers

    private func post(_ url: String, _ fields: [(String, String)]) async throws -> (Data, Int) {
        var req = URLRequest(url: URL(string: url)!, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = Data(Self.form(fields).utf8)
        return try await env.send(req)
    }

    /// Form encoding that also escapes `+`, `&` and `=`, which URLComponents leaves in values.
    static func form(_ fields: [(String, String)]) -> String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return fields.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: safe) ?? "")" }.joined(separator: "&")
    }

    /// The machine-readable code only: an error body could echo a token, so it is never shown.
    static func errorCode(_ data: Data) -> String {
        let o = JSON.object(String(decoding: data, as: UTF8.self))
        let code = o?["error"] as? String ?? (o?["error"] as? [String: Any])?["code"] as? String ?? ""
        return code.range(of: #"^[a-z0-9_]{1,64}$"#, options: .regularExpression) == nil ? "unknown error" : code
    }

    /// 256 random bits (SystemRandomNumberGenerator is cryptographically secure on Apple platforms).
    static func random() -> String { Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }).base64URL }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL s: String) {
        let b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: b + String(repeating: "=", count: (4 - b.count % 4) % 4))
    }
}

// MARK: - ID token (CWE-347)

enum IDToken {
    /// Checks signature, issuer, audience, expiry and nonce. Only RS256 is accepted, so a token can't pick `none` or HMAC.
    static func verify(_ token: String, jwks: Data, issuer: String, audience: String, nonce: String, now: Date) throws -> (subject: String, email: String?) {
        let failed = AgentError("OpenAI's sign-in token didn't pass verification. Try again.")
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let head = json(parts[0]), let claims = json(parts[1]), let signature = Data(base64URL: parts[2]),
              head["alg"] as? String == "RS256", let kid = head["kid"] as? String,
              let keys = ((try? JSONSerialization.jsonObject(with: jwks)) as? [String: Any])?["keys"] as? [[String: Any]],
              let jwk = keys.first(where: { $0["kid"] as? String == kid && $0["kty"] as? String == "RSA" }),
              let key = publicKey(jwk),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data("\(parts[0]).\(parts[1])".utf8) as CFData,
                                    signature as CFData, nil) else { throw failed }
        let audiences = claims["aud"] as? [String] ?? (claims["aud"] as? String).map { [$0] } ?? []
        guard claims["iss"] as? String == issuer, audiences.contains(audience),
              audiences.count == 1 || claims["azp"] as? String == audience,
              let exp = claims["exp"] as? Double, exp > now.timeIntervalSince1970 - 60,
              claims["nonce"] as? String == nonce,
              let subject = claims["sub"] as? String, !subject.isEmpty else { throw failed }
        return (subject, claims["email"] as? String)
    }

    private static func json(_ part: String) -> [String: Any]? {
        Data(base64URL: part).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }

    /// An RSA public key of at least 2048 bits, from its modulus and exponent (PKCS#1 DER, the format SecKey takes).
    private static func publicKey(_ jwk: [String: Any]) -> SecKey? {
        guard let n = (jwk["n"] as? String).flatMap(Data.init(base64URL:)), let e = (jwk["e"] as? String).flatMap(Data.init(base64URL:)),
              n.count >= 256, !e.isEmpty else { return nil }
        func der(_ tag: UInt8, _ body: Data) -> Data {
            var length = Data()
            if body.count < 128 {
                length.append(UInt8(body.count))
            } else {
                let bytes = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0.drop { $0 == 0 }) }
                length = Data([0x80 | UInt8(bytes.count)]) + bytes
            }
            return Data([tag]) + length + body
        }
        func integer(_ d: Data) -> Data { der(0x02, d.first! >= 0x80 ? Data([0]) + d : d) }
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        return SecKeyCreateWithData(der(0x30, integer(n) + integer(e)) as CFData, attributes as CFDictionary, nil)
    }
}

// MARK: - Session storage (CWE-312)

/// Stored through the Keychain API, not `/usr/bin/security`: the secret never appears in a process's arguments, and
/// macOS asks before another program (such as a command run by the bash tool) can read it.
struct KeychainItem {
    let service, label: String
    private static let signedIn = "signed in"

    private var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "default"]
    }

    /// Reads the item's comment only, so it never triggers a Keychain prompt.
    var isSignedIn: Bool {
        var out: CFTypeRef?
        let query = item.merging([kSecReturnAttributes: true]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return false }
        return (out as? [CFString: Any])?[kSecAttrComment] as? String == Self.signedIn
    }

    func read() throws -> Data? {
        var out: CFTypeRef?
        let status = SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw failure("read", status) }
        return data
    }

    func write(_ data: Data, signedIn: Bool) throws {
        let values: [CFString: Any] = [kSecValueData: data, kSecAttrLabel: label,
                                       kSecAttrComment: signedIn ? Self.signedIn : "signed out"]
        var status = SecItemUpdate(item as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(item.merging(values) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw failure("save", status) }
    }

    /// False when there was nothing to delete.
    func delete() throws -> Bool {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure("delete", status) }
        return status == errSecSuccess
    }

    private func failure(_ verb: String, _ status: OSStatus) -> AgentError {
        AgentError("Could not \(verb) \"\(label)\" in the Keychain: \(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")")
    }
}

enum SessionKeychain {
    private static let item = KeychainItem(service: "iagent-openai-sso", label: "iAgent: OpenAI sign-in")

    static var isSignedIn: Bool { item.isSignedIn }

    static func load() throws -> OpenAISession? {
        guard let data = try item.read() else { return nil }
        guard let session = try? JSONDecoder().decode(OpenAISession.self, from: data) else {
            throw AgentError("The OpenAI sign-in in your Keychain (iagent-openai-sso) is damaged. Delete it in Keychain Access and sign in again.")
        }
        return session
    }

    static func save(_ session: OpenAISession) throws {
        try item.write(JSONEncoder().encode(session), signedIn: session.refreshToken != nil)
    }
}

/// An empty lock file in this user's private temp folder; the lock itself ends with the process.
struct RenewalLock {
    private let fd: Int32

    static func acquire() async throws -> RenewalLock {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("iagent-openai-sso.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AgentError("Could not lock the OpenAI sign-in: \(String(cString: strerror(errno)))") }
        let deadline = Date().addingTimeInterval(45)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < deadline else { Darwin.close(fd); throw AgentError("Another iagent is still renewing the OpenAI sign-in. Try again.") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return RenewalLock(fd: fd)
    }

    func release() { Darwin.close(fd) }
}

// MARK: - Sign-in callback

/// Receives the browser's one redirect. Bound to 127.0.0.1, so nothing outside this Mac can reach it.
final class LoopbackServer {
    static let path = "/auth/callback"
    private let fd: Int32
    let port: UInt16
    var redirectURI: String { "http://127.0.0.1:\(port)\(Self.path)" }

    /// The port in OpenAI's example first, else any free one (only the port may differ between sign-ins).
    init(ports: [UInt16] = [1455, 0]) throws {
        for candidate in ports {
            let s = socket(AF_INET, SOCK_STREAM, 0)
            guard s >= 0 else { continue }
            var yes: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = candidate.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let ok = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(s, $0, size) == 0 && listen(s, 8) == 0 && getsockname(s, $0, &size) == 0
                }
            }
            if ok {
                _ = fcntl(s, F_SETFL, O_NONBLOCK)
                fd = s
                port = UInt16(bigEndian: addr.sin_port)
                return
            }
            Darwin.close(s)
        }
        throw AgentError("Could not open a local port for the sign-in answer")
    }

    func close() { Darwin.close(fd) }

    /// Waits for a callback that `accept` recognizes. Other requests (a favicon, a page guessing at the port) get an
    /// error page and the wait goes on.
    func waitForCallback<T>(timeout: Double, accept answer: ([String: String]) throws -> T?) async throws -> T {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else {
                try await Task.sleep(nanoseconds: 100_000_000)
                continue
            }
            defer { Darwin.close(client) }
            guard let params = Self.callback(read(client)) else { reply(client, "404 Not Found", "Not found."); continue }
            do {
                if let value = try answer(params) {
                    reply(client, "200 OK", "Signed in. You can close this tab and go back to iAgent.")
                    return value
                }
                reply(client, "400 Bad Request", "This isn't the sign-in iAgent is waiting for.")
            } catch {
                reply(client, "400 Bad Request", "Sign-in didn't finish. Go back to iAgent for details.")
                throw error
            }
        }
        throw AgentError("No answer from the browser within \(Int(timeout / 60)) minutes. \(OpenAISSO.signInHint)")
    }

    /// Query parameters of `GET /auth/callback?…`; nil for any other request.
    static func callback(_ request: String) -> [String: String]? {
        let line = request.prefix { !$0.isNewline }.split(separator: " ")
        guard line.count == 3, line[0] == "GET", let url = URLComponents(string: "http://127.0.0.1" + line[1]), url.path == path else { return nil }
        return Dictionary((url.queryItems ?? []).compactMap { i in i.value.map { (i.name, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    /// Up to 16 KB of request head, giving a silent connection (browsers open spares) two seconds.
    private func read(_ client: Int32) -> String {
        _ = fcntl(client, F_SETFL, 0)
        var limit = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 16_384, data.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = recv(client, &buffer, buffer.count, 0)
            guard n > 0 else { break }
            data.append(contentsOf: buffer[0..<n])
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func reply(_ client: Int32, _ status: String, _ message: String) {
        let html = "<!doctype html><meta charset=utf-8><title>iAgent</title><p style=\"font:16px system-ui;margin:4em\">\(message)</p>"
        let out = Array("HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n\(html)".utf8)
        _ = send(client, out, out.count, 0)
    }
}
