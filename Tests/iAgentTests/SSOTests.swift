import Foundation
import Security
import Testing
@testable import iAgent

// Everything here is fake: an in-memory store instead of the Keychain, canned replies instead of OpenAI, and a
// throwaway RSA key. Only the callback test opens a socket, on 127.0.0.1.

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let client = "oaiapp_test"

/// Signs ID tokens the way OpenAI does and publishes the matching JWKS.
private struct Signer {
    let key: SecKey
    let jwks: Data

    init() {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        key = SecKeyCreateRandomKey(attributes as CFDictionary, nil)!
        // PKCS#1: 30 82 .. .. | 02 82 01 01 00 <256-byte modulus> | 02 03 01 00 01
        let der = SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil)! as Data
        let n = der.dropFirst(9).prefix(256)
        jwks = try! JSON.data(["keys": [["kty": "RSA", "kid": "k1", "alg": "RS256", "n": Data(n).base64URL, "e": "AQAB"]]])
    }

    func token(_ changes: [String: Any] = [:], nonce: String, alg: String = "RS256") -> String {
        var claims: [String: Any] = ["iss": OpenAISSO.issuer, "aud": client, "sub": "user-1", "email": "test@example.com",
                                     "exp": now.timeIntervalSince1970 + 3600, "nonce": nonce]
        claims.merge(changes) { $1 }
        let signed = try! JSON.data(["alg": alg, "kid": "k1"]).base64URL + "." + JSON.data(claims).base64URL
        let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(signed.utf8) as CFData, nil)! as Data
        return signed + "." + signature.base64URL
    }
}

/// In-memory session store and token server.
private final class FakeOpenAI: @unchecked Sendable {
    var stored: OpenAISession?
    var replies: [String: (Int, Data)] = [:]
    var bodies: [String] = []

    func reply(_ url: String, _ status: Int, _ body: [String: Any]) { replies[url] = (status, try! JSON.data(body)) }

    var env: SSOEnvironment {
        SSOEnvironment(load: { self.stored }, save: { self.stored = $0 }, send: { request in
            self.bodies.append(request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? "")
            guard let r = self.replies[request.url!.absoluteString] else { return (Data(), 500) }
            return (r.1, r.0)
        }, now: { now })
    }

    static func session(expiresIn: Double) -> OpenAISession {
        OpenAISession(hostID: "urn:uuid:test", clientID: client, subject: "user-1", accessToken: "old-access-token",
                      refreshToken: "old-refresh-token", expiresAt: now.addingTimeInterval(expiresIn))
    }
}

@Suite struct SSORoutingTests {
    @Test func signInTokensGoOnlyToTheAPIThatIssuedThem() {
        #expect(SSO.applies(to: URL(string: "https://api.anthropic.com")!, kind: .anthropic))
        #expect(SSO.applies(to: URL(string: "https://api.openai.com/v1")!, kind: .openai))
        for bad in ["http://api.openai.com/v1", "https://api.openai.com.evil.example/v1", "https://api.openai.com:8443/v1",
                    "https://x@api.openai.com/v1", "https://openrouter.ai/api/v1", "https://api.anthropic.com"] {
            #expect(!SSO.applies(to: URL(string: bad)!, kind: .openai), "\(bad)")
        }
    }

    @Test func officialAPIsUseTheSignIn() throws {
        var c = Config()
        c.provider = "openai"
        c.model = "m"
        #expect(try c.makeProvider() is OpenAIResponsesProvider)
        c.baseURL = "https://gw.example.com/v1"
        c.apiKey = "gateway-key-123"
        #expect(try c.makeProvider() is OpenAICompatibleProvider)
    }

    @Test func anExplicitKeyStillWorks() {
        let url = URL(string: "https://api.openai.com/v1")!
        #expect(Config().usesSSO(url, kind: .openai))
        for key in ["apiKey", "apiKeyEnv", "apiKeyKeychain"] {
            var c = Config()
            c.apply([key: "x"])
            #expect(!c.usesSSO(url, kind: .openai), "\(key)")
        }
    }

    @Test func keyVariablesNoLongerPickAProvider() {
        let env = ["ANTHROPIC_API_KEY": "a", "OPENAI_API_KEY": "b", "OPENROUTER_API_KEY": "c"]
        let c = Config()
        #expect(c.autodetectProvider(env, anthropic: false, openai: false) == "openrouter")
        #expect(c.autodetectProvider(env, anthropic: false, openai: true) == "openai")
        #expect(c.autodetectProvider([:], anthropic: true, openai: true) == "anthropic")
    }

    @Test func antCredentialsAreASecretFile() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(PathPolicy.isSensitive(home.appendingPathComponent(".config/anthropic/credentials/work.json")))
    }

    @Test func theLoginMenuOffersOnlyPermittedLoginsAndEscCancels() async {
        #expect(SSO.methods.map(\.provider) == ["anthropic", "openai", nil])   // the last one is what Esc picks
        // Without a terminal the menu can't be answered, so it must not be shown.
        await #expect(throws: AgentError.self) { try await SSO.login(SSO.menu, newAccount: false) { _ in Issue.record("shown"); return nil } }
    }

    @Test func onlyAnthropicsOwnBinaryIsRunAsTheLoginHelper() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let helper = dir.appendingPathComponent("iagent-ant")
        #expect(throws: AgentError.self) { try AnthropicLogin.verified(helper) }   // missing
        try "#!/bin/sh\necho token\n".write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        #expect(throws: AgentError.self) { try AnthropicLogin.verified(helper) }   // unsigned
        #expect(throws: AgentError.self) { try AnthropicLogin.verified(URL(fileURLWithPath: "/bin/ls")) }   // signed by someone else
    }

    static let fetched = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../.build/debug/iagent-ant").standardizedFileURL

    /// Only where scripts/fetch-ant.sh has been run. Offline: signed out, with its store in a temp folder.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: fetched.path))) func theFetchedHelperIsAcceptedAndRuns() async throws {
        let helper = try AnthropicLogin.verified(Self.fetched)
        var env = AnthropicLogin.environment()
        env["ANTHROPIC_CONFIG_DIR"] = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let r = try await runCommand([helper.path, "auth", "print-credentials", "--access-token"], environment: env)
        #expect(!r.ok && r.stdout.isEmpty && r.stderr.contains("not logged in"))
    }

    @Test func theLoginHelperIgnoresAnthropicSettingsFromTheEnvironment() {
        let env = AnthropicLogin.environment(["ANTHROPIC_BASE_URL": "https://evil.example", "ANTHROPIC_CONSOLE_URL": "https://evil.example",
                                              "ANTHROPIC_API_KEY": "k", "ANTHROPIC_PROFILE": "other", "ANTHROPIC_CONFIG_DIR": "/tmp/x", "PATH": "/bin"])
        #expect(env == ["PATH": "/bin", "ANTHROPIC_CONFIG_DIR": AnthropicLogin.store.path])
        #expect(AnthropicLogin.store.path.hasSuffix("/.iagent/anthropic"))   // not Claude Code's ~/.config/anthropic
    }

    @Test func anAccessTokenIsSentAsABearerTokenAndAskedForEachTime() async throws {
        let url = URL(string: "https://api.anthropic.com")!
        var asked = 0
        let login = AnthropicProvider(baseURL: url, accessToken: { asked += 1; return "token-\(asked)" }, model: "m", maxTokens: 1,
                                      effort: nil, thinking: false, extraHeaders: [:])
        for n in 1...2 {
            var req = URLRequest(url: url)
            try await login.authorize(&req)
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer token-\(n)" && req.value(forHTTPHeaderField: "x-api-key") == nil)
        }
        var req = URLRequest(url: url)
        try await AnthropicProvider(baseURL: url, apiKey: "k", model: "m", maxTokens: 1, effort: nil, thinking: false, extraHeaders: [:]).authorize(&req)
        #expect(req.value(forHTTPHeaderField: "x-api-key") == "k" && req.value(forHTTPHeaderField: "Authorization") == nil)
    }
}

@Suite struct OpenAISignInTests {
    private func attempt(_ id: String? = nil) -> OpenAISSO.Attempt {
        OpenAISSO.Attempt(clientID: id, hostID: "urn:uuid:test", redirectURI: "http://127.0.0.1:1455/auth/callback")
    }

    private func query(_ url: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") })
    }

    @Test func firstSignInRegistersAndLaterOnesReuseTheClient() {
        let first = query(attempt().url), later = query(attempt(client).url)
        #expect(first["client_id"] == "dynamic_agent_client" && first["agent_name_hint"] == "iAgent")
        #expect(later["client_id"] == client && later["agent_name_hint"] == nil)
        #expect(first["code_challenge_method"] == "S256" && first["code_challenge"]?.count == 43)
        #expect(first["scope"]?.contains(OpenAISSO.planScope) == true)
        #expect(first["state"] != later["state"] && first["nonce"] != later["nonce"])
        #expect(OpenAISSO.form([("a", "x+y&z=1 2")]) == "a=x%2By%26z%3D1%202")
    }

    @Test func callbacksMustMatchTheAttempt() throws {
        let a = attempt()
        #expect(try a.accept(["code": "c", "state": "wrong", "client_id": client]) == nil)   // ignored, not fatal
        #expect(try a.accept(["code": "c", "state": a.state, "client_id": client])?.clientID == client)
        #expect(throws: AgentError.self) { try a.accept(["code": "c", "state": a.state]) }    // no issued client
        #expect(throws: AgentError.self) { try a.accept(["error": "access_denied", "state": a.state]) }
        #expect(throws: AgentError.self) { try a.accept(["code": "c", "state": a.state, "client_id": client, "iss": "https://evil.example"]) }
        let known = attempt(client)
        #expect(try known.accept(["code": "c", "state": known.state])?.clientID == client)
        #expect(throws: AgentError.self) { try known.accept(["code": "c", "state": known.state, "client_id": "oaiapp_other"]) }
    }

    @Test func idTokensAreVerified() throws {
        let signer = Signer()
        func check(_ token: String, jwks: Data? = nil) throws -> String {
            try IDToken.verify(token, jwks: jwks ?? signer.jwks, issuer: OpenAISSO.issuer, audience: client, nonce: "n", now: now).subject
        }
        #expect(try check(signer.token(nonce: "n")) == "user-1")
        let bad = [signer.token(nonce: "other"), signer.token(["aud": "someone-else"], nonce: "n"),
                   signer.token(["aud": [client, "someone-else"]], nonce: "n"), signer.token(["iss": "https://evil.example"], nonce: "n"),
                   signer.token(["exp": now.timeIntervalSince1970 - 3600], nonce: "n"), signer.token(nonce: "n", alg: "none"),
                   signer.token(nonce: "n", alg: "HS256"), "a.b.c", ""]
        for token in bad { #expect(throws: AgentError.self) { try check(token) } }
        #expect(throws: AgentError.self) { try check(signer.token(nonce: "n"), jwks: Signer().jwks) }   // another key
    }

    private func exchange(_ session: OpenAISession, scope: String = "openid \(OpenAISSO.planScope)", subject: String = "user-1") async throws -> (FakeOpenAI, OpenAISession) {
        let fake = FakeOpenAI(), signer = Signer(), a = attempt(session.clientID)
        fake.stored = session
        fake.replies[OpenAISSO.jwksURL] = (200, signer.jwks)
        fake.reply(OpenAISSO.tokenURL, 200, ["access_token": "new-access-token", "refresh_token": "new-refresh-token", "token_type": "Bearer",
                                             "expires_in": 3600, "scope": scope, "id_token": signer.token(["sub": subject], nonce: a.nonce)])
        do {
            let s = try await OpenAISSO(env: fake.env).finish(a, code: "c", clientID: client, session: session, keepClient: true)
            #expect(fake.bodies[0].contains("code_verifier=\(a.verifier)"))
            return (fake, s)
        } catch {
            #expect(fake.stored?.accessToken == session.accessToken)   // a failed sign-in stores no token
            throw error
        }
    }

    @Test func aVerifiedSignInIsStored() async throws {
        let (fake, s) = try await exchange(OpenAISession(hostID: "urn:uuid:test"))
        #expect(s.accessToken == "new-access-token" && s.subject == "user-1" && s.clientID == client && s.hostID == "urn:uuid:test")
        #expect(fake.stored == s)
        #expect(!Redact.secrets("new-refresh-token").text.contains("new-refresh-token"))
    }

    @Test func missingPlanPermissionOrAnotherAccountIsRefused() async {
        await #expect(throws: AgentError.self) { try await exchange(OpenAISession(), scope: "openid email") }
        await #expect(throws: AgentError.self) { try await exchange(FakeOpenAI.session(expiresIn: 0), subject: "user-2") }
    }

    @Test func theCallbackServerIgnoresStrayRequests() async throws {
        #expect(LoopbackServer.callback("GET /auth/callback?code=a%2Bb&state=s HTTP/1.1\r\n") == ["code": "a+b", "state": "s"])
        #expect(LoopbackServer.callback("GET /favicon.ico HTTP/1.1\r\n") == nil)
        #expect(LoopbackServer.callback("POST /auth/callback?code=a HTTP/1.1\r\n") == nil)

        let server = try LoopbackServer(ports: [0])
        defer { server.close() }
        let uri = server.redirectURI
        #expect(uri.hasPrefix("http://127.0.0.1:"))
        let browser = Task {
            var statuses: [Int] = []
            for q in ["?state=wrong&code=x", "?state=right&code=ok"] {
                let (_, r) = try await URLSession(configuration: .ephemeral).data(from: URL(string: uri + q)!)
                statuses.append((r as! HTTPURLResponse).statusCode)
            }
            return statuses
        }
        let code = try await server.waitForCallback(timeout: 10) { $0["state"] == "right" ? $0["code"] : nil }
        #expect(code == "ok")
        #expect(try await browser.value == [400, 200])
    }
}

@Suite(.serialized) struct OpenAIRenewalTests {
    @Test func aFreshTokenIsReusedAndAnOldOneRenewedOnce() async throws {
        let fake = FakeOpenAI()
        fake.stored = FakeOpenAI.session(expiresIn: 3600)
        #expect(try await OpenAISSO(env: fake.env).accessToken() == "old-access-token")
        #expect(fake.bodies.isEmpty)

        fake.stored = FakeOpenAI.session(expiresIn: 30)
        fake.reply(OpenAISSO.tokenURL, 200, ["access_token": "renewed-access", "refresh_token": "renewed-refresh", "token_type": "Bearer", "expires_in": 3600])
        let sso = OpenAISSO(env: fake.env)
        async let a = sso.accessToken()
        async let b = sso.accessToken()
        let tokens = try await [a, b]
        #expect(tokens == ["renewed-access", "renewed-access"])
        #expect(fake.bodies.count == 1 && fake.bodies[0].contains("refresh_token=old-refresh-token") && !fake.bodies[0].contains("scope="))
        #expect(fake.stored?.refreshToken == "renewed-refresh")
    }

    @Test func onlyADeadRefreshTokenEndsTheSignIn() async {
        let fake = FakeOpenAI()
        fake.stored = FakeOpenAI.session(expiresIn: 0)
        fake.reply(OpenAISSO.tokenURL, 503, ["error": "temporarily_unavailable"])
        await #expect(throws: AgentError.self) { try await OpenAISSO(env: fake.env).accessToken() }
        #expect(fake.stored?.refreshToken == "old-refresh-token")

        fake.reply(OpenAISSO.tokenURL, 400, ["error": "invalid_grant"])
        await #expect(throws: AgentError.self) { try await OpenAISSO(env: fake.env).accessToken() }
        #expect(fake.stored?.refreshToken == nil && fake.stored?.accessToken == nil)
        #expect(fake.stored?.clientID == client && fake.stored?.hostID == "urn:uuid:test")   // reused at the next sign-in
    }

    @Test func signingOutRevokesAndClearsTheTokens() async throws {
        let fake = FakeOpenAI()
        fake.stored = FakeOpenAI.session(expiresIn: 3600)
        fake.replies[OpenAISSO.revokeURL] = (200, Data())
        try await OpenAISSO(env: fake.env).logout()
        #expect(fake.bodies.count == 1 && fake.bodies[0].contains("token=old-refresh-token"))
        #expect(fake.stored?.refreshToken == nil && fake.stored?.clientID == client)
    }

    @Test func errorBodiesAreNeverEchoed() {
        #expect(OpenAISSO.errorCode(Data(#"{"error": {"code": "token_expired"}}"#.utf8)) == "token_expired")
        #expect(OpenAISSO.errorCode(Data(#"{"error": "bad token: Secret-Value"}"#.utf8)) == "unknown error")
    }
}

@Suite struct ResponsesProviderTests {
    private let provider = OpenAIResponsesProvider(baseURL: URL(string: "https://api.openai.com/v1")!, model: "m", extraHeaders: [:]) { "t" }
    private let quiet = StreamCallbacks(onText: { _ in }, onThinking: { _ in })

    private func lines(_ events: [[String: Any]]) -> AsyncStream<String> {
        AsyncStream { c in
            for e in events { c.yield("data: " + JSON.string(e)) }
            c.finish()
        }
    }

    private let reasoning: [String: Any] = ["type": "reasoning", "id": "rs_1", "encrypted_content": "blob"]
    private let call: [String: Any] = ["type": "function_call", "id": "fc_1", "call_id": "call_1", "namespace": "iagent",
                                       "name": "read_file", "arguments": #"{"path":"a"}"#]
    private var events: [[String: Any]] {
        [["type": "response.output_text.delta", "delta": "Hi"], ["type": "response.output_item.done", "item": reasoning],
         ["type": "response.output_item.done", "item": call]]
    }

    @Test func aCompletedStreamBecomesATurnThatReplaysUnchanged() async throws {
        let usage: [String: Any] = ["input_tokens": 10, "output_tokens": 4, "input_tokens_details": ["cached_tokens": 6]]
        let turn = try await provider.parse(lines(events + [["type": "response.completed", "response": ["usage": usage]]]), callbacks: quiet)
        #expect(turn.text == "Hi" && turn.toolCalls.map(\.name) == ["read_file"] && turn.toolCalls[0].id == "call_1")
        #expect(turn.usage.input == 10 && turn.usage.output == 4 && turn.usage.cacheRead == 6)

        let body = provider.body(system: "sys", messages: [.user("q"), .assistant(turn), .toolResult(callId: "call_1", content: "out", isError: false)],
                                 tools: Toolbox.all(apple: false, localOnly: false))
        let input = body["input"] as! [[String: Any]]
        #expect(input.map { $0["type"] as? String } == ["message", "reasoning", "function_call", "function_call_output"])
        #expect(JSON.string(input[1]) == JSON.string(reasoning) && JSON.string(input[2]) == JSON.string(call))
        #expect(body["store"] as? Bool == false && body["stream"] as? Bool == true && body["instructions"] as? String == "sys")
        #expect(body["max_output_tokens"] == nil)
        let group = (body["tools"] as! [[String: Any]])[0]
        #expect(group["type"] as? String == "namespace" && !(group["tools"] as! [[String: Any]]).isEmpty)
    }

    @Test func onlyATerminalEventFinishesTheTurn() async throws {
        await #expect(throws: AgentError.self) { try await provider.parse(lines(events), callbacks: quiet) }
        let failed: [String: Any] = ["type": "response.failed", "response": ["error": ["code": "subscription_sharing_usage_limit_exceeded"]]]
        do {
            _ = try await provider.parse(lines(events + [failed]), callbacks: quiet)
            Issue.record("a failed response must throw")
        } catch let error as AgentError {
            #expect(OpenAIResponsesProvider.explain(error).message.contains(OpenAISSO.usageURL))
        }
        func incomplete(_ reason: String) async throws -> AssistantTurn {
            try await provider.parse(lines(events + [["type": "response.incomplete", "response": ["incomplete_details": ["reason": reason]]]]), callbacks: quiet)
        }
        #expect(try await incomplete("max_output_tokens").stopReason == "length")
        let filtered = try await incomplete("content_filter")
        #expect(filtered.stopReason == "refusal" && filtered.toolCalls.isEmpty && filtered.rawBlocks == nil)
    }
}
