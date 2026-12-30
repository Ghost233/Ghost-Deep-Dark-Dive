import Foundation

/// Accepts standard Chat Completions SSE, or one complete JSON response.
/// Tool arguments are never published as streaming text.
struct ChatStream {
    private(set) var text = ""
    private(set) var done = false
    private(set) var prefillDuration: TimeInterval?
    private(set) var decodeDuration: TimeInterval?
    var computeDuration: TimeInterval? {
        guard let prefillDuration, let decodeDuration else { return nil }
        return prefillDuration + decodeDuration
    }
    private(set) var reasoningTokens: Int?
    private(set) var phase = HTTPActivity.Phase.headers
    private var reason: String?
    private var functionName = ""
    private var arguments = ""
    private var toolID: String?
    let expectsTool: Bool

    init(expectsTool: Bool = false) { self.expectsTool = expectsTool }

    mutating func accept(_ line: String) throws {
        guard !line.isEmpty, !line.hasPrefix(":"), !line.hasPrefix("event:") else { return }
        let streamed = line.hasPrefix("data:")
        let payload = String(streamed ? line.dropFirst(5) : line[...]).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" {
            done = true
            return
        }
        typealias Object = [String: Any]
        guard !done, let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? Object
        else { throw ModelError.invalidReply }
        // A gateway can send an error after HTTP 200. Its message might echo
        // credentials or request data, so never include it in diagnostics.
        if let error = json["error"], !(error is NSNull) { throw ModelError.serviceError }
        guard let choices = json["choices"] as? [Object], choices.count <= 1 else { throw ModelError.invalidReply }
        if let timings = json["timings"] as? Object {
            func seconds(_ key: String) -> TimeInterval? {
                guard let n = timings[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                    n.doubleValue.isFinite, n.doubleValue >= 0
                else { return nil }
                return n.doubleValue / 1000
            }
            prefillDuration = seconds("prompt_ms") ?? prefillDuration
            decodeDuration = seconds("predicted_ms") ?? decodeDuration
        }
        if let usage = json["usage"] as? Object, let details = usage["completion_tokens_details"] as? Object,
            let tokens = details["reasoning_tokens"] as? Int, tokens >= 0
        {
            reasoningTokens = tokens
        }
        guard let choice = choices.first else { return }  // final usage
        guard reason == nil, (choice["index"] as? Int ?? 0) == 0,
            let delta = (choice["delta"] ?? choice["message"]) as? Object
        else { throw ModelError.invalidReply }
        if phase == .headers, let thought = (delta["reasoning_content"] ?? delta["reasoning"]) as? String,
            !thought.isEmpty
        {
            phase = .reasoning
        }
        if let part = delta["content"] as? String, !part.isEmpty {
            phase = .streaming
            text += part
        }
        if let calls = delta["tool_calls"] as? [Object], !calls.isEmpty {
            guard expectsTool, calls.count == 1, let call = calls.first,
                (call["index"] as? Int ?? 0) == 0,
                let function = call["function"] as? Object
            else { throw ModelError.invalidTool }
            if let id = call["id"] as? String, !id.isEmpty {
                guard toolID == nil || toolID == id else { throw ModelError.invalidTool }
                toolID = id
            }
            phase = .tool
            functionName += function["name"] as? String ?? ""
            arguments += function["arguments"] as? String ?? ""
        }
        guard text.utf8.count <= 65536, arguments.utf8.count <= 8192 else { throw ModelError.truncated }
        reason = choice["finish_reason"] as? String
        if !streamed { done = true }
    }

    // Some servers emit a tool call as literal text after a normal observation.
    // Keep split tag prefixes off the card. Decisions and actions always parse the unmodified output.
    static func observationText(_ value: String, streaming: Bool) -> String {
        let tag = "<tool_call>"
        if let start = value.range(of: tag)?.lowerBound {
            return String(value[..<start]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if streaming, let last = value.lastIndex(of: "<"), tag.hasPrefix(value[last...]) {
            return String(value[..<last])
        }
        return value
    }

    func finish() throws -> String {
        if reason == "length" { throw ModelError.generationLimit }
        if expectsTool {
            guard reason == "tool_calls", functionName == "next_step", !arguments.isEmpty,
                text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw ModelError.invalidTool }
            return arguments
        }
        guard reason == "stop" || (done && reason == nil) else { throw ModelError.truncated }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw ModelError.invalidReply }
        return clean
    }
}
