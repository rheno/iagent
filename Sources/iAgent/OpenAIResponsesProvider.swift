import Foundation

/// OpenAI's Responses API, paid by the user's ChatGPT plan (see OpenAISSO). A ChatGPT sign-in works only here, not on
/// Chat Completions. The plan route wants `store: false`, `stream: true`, functions grouped in a namespace, and no
/// `max_output_tokens`.
final class OpenAIResponsesProvider: LLMProvider {
    let baseURL: URL
    var model: String
    let extraHeaders: [String: String]
    private let token: () async throws -> String

    var label: String { "Using ChatGPT plan" }

    init(baseURL: URL, model: String, extraHeaders: [String: String], token: @escaping () async throws -> String) {
        self.baseURL = baseURL
        self.model = model
        self.extraHeaders = extraHeaders
        self.token = token
    }

    func complete(system: String,
                  messages: [ChatMessage],
                  tools: [Tool],
                  callbacks: StreamCallbacks) async throws -> AssistantTurn {
        var req = URLRequest(url: baseURL.appendingPathComponent("responses"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("Bearer \(try await token())", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSON.data(body(system: system, messages: messages, tools: tools))
        do {
            return try await parse(HTTP.streamLines(req), callbacks: callbacks)
        } catch let error as AgentError {
            throw Self.explain(error)
        }
    }

    func body(system: String, messages: [ChatMessage], tools: [Tool]) -> [String: Any] {
        var body: [String: Any] = ["model": model, "instructions": system, "input": encode(messages), "store": false, "stream": true]
        if !tools.isEmpty {
            // strict: false, since the tools' schemas have optional arguments that strict mode would make required.
            let functions = tools.map { tool -> [String: Any] in
                ["type": "function", "name": tool.name, "description": tool.description, "parameters": tool.schema, "strict": false]
            }
            body["tools"] = [["type": "namespace", "name": "iagent", "description": "Tools that act on the user's Mac.", "tools": functions]]
        }
        return body
    }

    /// Adds what the user can do about the plan's own errors.
    static func explain(_ error: AgentError) -> AgentError {
        let m = error.message
        if m.contains("subscription_sharing_usage_limit_exceeded") {
            return AgentError("You've reached a usage limit of your ChatGPT plan, or the limit you set for iAgent. Manage usage: \(OpenAISSO.usageURL)")
        }
        if m.contains("subscription_sharing_user_not_eligible") {
            return AgentError("This ChatGPT account or workspace can't share its plan with apps (it needs an eligible plan such as Plus or Pro).")
        }
        if m.hasPrefix("HTTP 401") { return AgentError("\(m)\nIf this keeps happening, sign in again. \(OpenAISSO.signInHint)") }
        return error
    }

    /// Builds the turn from the SSE lines. Only `response.completed` or `response.incomplete` ends a turn; a stream
    /// that stops earlier was cut off, as in AnthropicProvider.parse.
    func parse<Lines: AsyncSequence>(_ lines: Lines, callbacks: StreamCallbacks) async throws -> AssistantTurn
    where Lines.Element == String {
        var turn = AssistantTurn()
        var items: [[String: Any]] = []

        for try await line in lines {
            guard let payload = HTTP.sseData(line), let event = JSON.object(payload) else { continue }
            let type = event["type"] as? String
            switch type {
            case "response.output_text.delta", "response.refusal.delta":
                guard let d = event["delta"] as? String, !d.isEmpty else { break }
                turn.text += d
                callbacks.onText(d)
            case "response.reasoning_summary_text.delta":
                if let d = event["delta"] as? String, !d.isEmpty { callbacks.onThinking(d) }
            case "response.output_item.added":
                // A second message in one turn starts a new paragraph.
                if (event["item"] as? [String: Any])?["type"] as? String == "message", !turn.text.isEmpty {
                    turn.text += "\n\n"
                    callbacks.onText("\n\n")
                }
            case "response.output_item.done":
                guard let item = event["item"] as? [String: Any] else { break }
                items.append(item)
                if item["type"] as? String == "function_call", let id = item["call_id"] as? String, let name = item["name"] as? String {
                    turn.toolCalls.append(ToolCall(id: id, name: name, arguments: item["arguments"] as? String ?? ""))
                }
            case "response.completed", "response.incomplete":
                let response = event["response"] as? [String: Any]
                if let u = response?["usage"] as? [String: Any] {
                    turn.usage.input = u["input_tokens"] as? Int ?? 0
                    turn.usage.output = u["output_tokens"] as? Int ?? 0
                    turn.usage.cacheRead = (u["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
                }
                turn.rawBlocks = items
                turn.stopReason = "stop"
                if type == "response.incomplete" {
                    if (response?["incomplete_details"] as? [String: Any])?["reason"] as? String == "content_filter" {
                        // The agent stops here without running tools, so no call may stay in the history unanswered.
                        turn.stopReason = "refusal"
                        turn.toolCalls = []
                        turn.rawBlocks = nil
                    } else {
                        turn.stopReason = "length"
                    }
                }
                return turn
            case "response.failed", "error":
                let error = (event["response"] as? [String: Any])?["error"] ?? event["error"] ?? event
                throw AgentError("Provider error: \(JSON.string(error))")
            default:
                break
            }
        }
        throw AgentError("The connection to the model dropped before its reply finished, so the partial reply was discarded. Send your message again.")
    }

    /// The whole conversation every time: with `store: false` OpenAI keeps none of it. Output items go back unchanged,
    /// so the encrypted reasoning stays with the tool calls it led to.
    private func encode(_ messages: [ChatMessage]) -> [[String: Any]] {
        messages.flatMap { message -> [[String: Any]] in
            switch message {
            case .user(let text):
                return [["type": "message", "role": "user", "content": text]]
            case .assistant(let turn):
                if let raw = turn.rawBlocks { return raw }
                return turn.text.isEmpty ? [] : [["type": "message", "role": "assistant", "content": turn.text]]
            case .toolResult(let callId, let content, _):
                return [["type": "function_call_output", "call_id": callId, "output": content]]
            }
        }
    }
}
