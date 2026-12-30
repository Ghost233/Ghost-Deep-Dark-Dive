import Foundation
import os

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

package struct Inference: Sendable {
    package let text: String
    /// Completed assistant content before display filtering. Reasoning deltas are never included.
    package let original: String
    package let firstToken: TimeInterval?
    package let total: TimeInterval
    package let computeDuration: TimeInterval?
    package let prefillDuration: TimeInterval?
    package let decodeDuration: TimeInterval?
    package let reasoningTokens: Int?
    /// nil for unstructured replies. An empty string means there was no separable fact.
    package let sampledFacts: String?
    package let detailSubjects: [String]

    package init(
        text: String, firstToken: TimeInterval?, total: TimeInterval, computeDuration: TimeInterval? = nil,
        reasoningTokens: Int? = nil, original: String? = nil,
        prefillDuration: TimeInterval? = nil, decodeDuration: TimeInterval? = nil, sampledFacts: String? = nil,
        detailSubjects: [String] = []
    ) {
        self.text = text
        self.original = original ?? text
        self.sampledFacts = sampledFacts
        self.detailSubjects = detailSubjects
        self.firstToken = firstToken
        self.total = total
        self.computeDuration = computeDuration
        self.prefillDuration = prefillDuration
        self.decodeDuration = decodeDuration
        self.reasoningTokens = reasoningTokens
    }
}

package struct ModelClient: Sendable {
    package let endpoint: Endpoint
    package let settings: ModelSettings

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0,
            "ProxyAutoDiscoveryEnable": 0, "ExceptionsList": ["127.0.0.1", "::1"],
        ]
        // A local model can be queued or reasoning without producing any bytes. Cancellation,
        // loss of the connection and an invalidated observation remain explicit exit paths.
        config.timeoutIntervalForResource = .infinity
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    private let acceptsSchema = OSAllocatedUnfairLock(initialState: true)
    private let apiKey: String
    private let onHTTP: (@MainActor @Sendable (HTTPActivity) -> Void)?

    package init(
        endpoint: Endpoint, settings: ModelSettings = ModelSettings(), apiKey: String = "",
        onHTTP: (@MainActor @Sendable (HTTPActivity) -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.settings = settings
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.onHTTP = onHTTP
    }

    package static func validateAPIKey(_ value: String) throws {
        guard !value.isEmpty, value.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ModelError.invalidAPIKey
        }
    }

    // Only requests constructed by this client receive its credential. The SDK's
    // headers and the standalone fixed group sample are never used as a source.
    private func authenticated(_ request: URLRequest) throws -> URLRequest {
        guard !apiKey.isEmpty else { return request }
        try Self.validateAPIKey(apiKey)
        var result = request
        result.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
        return result
    }

    package func hasSameAccess(as other: ModelClient) -> Bool {
        endpoint == other.endpoint && apiKey == other.apiKey
    }

    private func post<Value>(
        _ request: URLRequest, model: String, layer: DecisionLayer? = nil,
        receive: (URLSession.AsyncBytes, inout HTTPActivity) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        var activity = HTTPActivity(model: model, layer: layer)
        await onHTTP?(activity)
        do {
            try Task.checkCancellation()
            let (bytes, response) = try await Self.session.bytes(for: authenticated(request))
            defer { bytes.task.cancel() }
            activity.advance(.headers, code: (response as? HTTPURLResponse)?.statusCode)
            try validate(response)
            await onHTTP?(activity)
            let result = try await receive(bytes, &activity)
            try Task.checkCancellation()
            activity.advance(.completed)
            await onHTTP?(activity)
            return result
        } catch {
            activity.advance(Task.isCancelled || error is CancellationError ? .cancelled : .failed)
            await onHTTP?(activity)
            throw error
        }
    }

    // Buffer one complete tool proposal before the SDK can dispatch any part of it.
    package func toolResponse(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = endpoint.base.appending(path: "chat/completions")
        guard request.url == url, request.httpMethod == "POST", let body = request.httpBody
        else { throw ModelError.invalidEndpoint }
        var local = URLRequest(url: url, timeoutInterval: 60)
        local.httpMethod = "POST"
        local.setValue("application/json", forHTTPHeaderField: "Content-Type")
        local.httpBody = body
        return try await post(local, model: endpoint.model) { bytes, activity in
            guard let response = bytes.task.response else { throw ModelError.unavailable }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 1_048_576 else { throw ModelError.invalidReply }
                data.append(byte)
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let choices = json["choices"] as? [[String: Any]], choices.count == 1,
                let choice = choices.first
            else { throw ModelError.invalidReply }
            if choice["finish_reason"] as? String == "length" { throw ModelError.generationLimit }
            guard choice["finish_reason"] as? String == "tool_calls",
                let message = choice["message"] as? [String: Any],
                let calls = message["tool_calls"] as? [[String: Any]], calls.count == 1
            else { throw ModelError.invalidTool }
            activity.advance(.tool)
            await onHTTP?(activity)
            return (data, response)
        }
    }

    private func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw ModelError.unavailable }
        guard http.statusCode == 200 else { throw ModelError.http(http.statusCode) }
    }

    private struct Catalog: Decodable {
        struct Item: Decodable {
            let id: String
            let source: String?
            let ownedBy: String?
            let textGeneration: Bool?

            enum CodingKeys: String, CodingKey {
                case id, source
                case ownedBy = "owned_by"
                case textGeneration = "text_generation"
            }
        }
        let data: [Item]
    }

    private func models() async throws -> Data {
        let request = URLRequest(url: endpoint.base.appending(path: "models"), timeoutInterval: 5)
        let (bytes, response) = try await Self.session.data(for: authenticated(request))
        try validate(response)
        return bytes
    }

    static func decisionNames(in data: Data, api: DecisionRoute.API = .jev) throws -> [String] {
        guard let models = try? JSONDecoder().decode(Catalog.self, from: data) else {
            throw ModelError.invalidReply
        }
        // A judge can live on its own port. Check that service's own directory, not the planner's.
        let owners = Set(
            models.data.lazy.filter {
                $0.source == "native" && $0.textGeneration == true
            }.compactMap(\.ownedBy)
        ).union(["local", "localhost"]).subtracting(["", "unknown"])
        let names = models.data.filter {
            guard !$0.id.isEmpty, !$0.id.lowercased().hasPrefix("group/") else { return false }
            if api == .chat {
                return $0.textGeneration != false && ($0.source == nil || $0.source == "native")
                    && ($0.textGeneration == true || $0.source == nil)
            }
            return owners.contains($0.ownedBy ?? "") && ($0.source == "native" || $0.source == "council")
                && $0.textGeneration != true
        }.map(\.id)
        return Set(names).sorted()
    }

    package func decisionModels(api: DecisionRoute.API = .jev) async throws -> [String] {
        try await Self.decisionNames(in: models(), api: api)
    }

    package func decide(_ input: DecisionInput, api: DecisionRoute.API, layer: DecisionLayer = .review)
        async throws
        -> Review
    {
        try Task.checkCancellation()
        guard layer != .script else { throw ModelError.invalidReply }
        if let visual = input.visual, api != .chat || visual.source != endpoint {
            throw ModelError.invalidEndpoint
        }
        if api == .chat {
            return try await withSchemaFallback(true) { constrained in
                let prompt = try input.prompt(layer: layer, structured: constrained)
                return try await chat(prompt, layer: layer) { response in
                    // Some servers ignore response_format. Accept a single exact bare token too.
                    if constrained,
                        let verdict = response.text.wholeMatch(of: /\{\s*"verdict"\s*:\s*"([a-z]+)"\s*\}/)
                    {
                        return try Review.parse(String(verdict.1), layer: layer)
                    }
                    return try Review.parse(response.text, layer: layer)
                }
            }
        }
        let name = endpoint.model
        guard try await decisionModels().contains(name) else { throw ModelError.notFound }
        var request = URLRequest(url: endpoint.base.appending(path: "systemone"), timeoutInterval: .infinity)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JEV.body(model: name, input: input, layer: layer)
        return try await post(request, model: name, layer: layer) { bytes, _ in
            var data = Data()
            for try await byte in bytes {
                guard data.count < 1_048_576 else { throw ModelError.invalidReply }
                data.append(byte)
            }
            return try JEV.parse(data, model: name, layer: layer)
        }
    }

    // Magpie can route to external providers. This path accepts no task, prompt, window or model input.
    static func magpieSample() throws -> URLRequest {
        let url = URL(string: "http://127.0.0.1:3425/v1/systemone")!
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JEV.body(
            model: "group/jev",
            input: DecisionInput(
                task: "Check the sample.",
                evidence: "Sample A is running.", answer: "Sample A is finished."))
        return request
    }

    package static func testMagpieSample() async throws -> Review {
        let (data, response) = try await session.data(for: magpieSample())
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw ModelError.unavailable }
        // A group returns the resolved provider model name, not the requested group ID.
        return try JEV.parse(data, model: nil)
    }

    package func run(
        _ prompt: Prompt, onText: @Sendable (String) async -> Void = { _ in }
    ) async throws -> Inference {
        try await withSchemaFallback(prompt.supportsSchema) { constrained in
            try await chat(prompt, layer: nil, constrainDecision: constrained, onText: onText) { $0 }
        }
    }

    private func withSchemaFallback<Value>(_ eligible: Bool, send: (Bool) async throws -> Value) async throws
        -> Value
    {
        let constrained = eligible && acceptsSchema.withLock { $0 }
        do {
            return try await send(constrained)
        } catch let error as ModelError where constrained && (error == .http(400) || error == .http(422)) {
            // Some compatible endpoints accept ordinary chat only. Never change model or destination.
            try Task.checkCancellation()
            acceptsSchema.withLock { $0 = false }
            return try await send(false)
        }
    }

    private func chat<Value>(
        _ prompt: Prompt, layer: DecisionLayer?, constrainDecision: Bool = false,
        onText: @Sendable (String) async -> Void = { _ in },
        finish: (Inference) throws -> Value
    ) async throws -> Value {
        var request = URLRequest(
            url: endpoint.base.appending(path: "chat/completions"), timeoutInterval: .infinity)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try prompt.body(
            model: endpoint.model, settings: settings, constrainDecision: constrainDecision)
        return try await post(request, model: endpoint.model, layer: layer) { bytes, activity in
            var stream = ChatStream(expectsTool: prompt.format == .tool || prompt.format == .action)
            let observing = layer == nil && prompt.format == .text
            var count = 0
            for try await line in bytes.lines {
                try Task.checkCancellation()
                try stream.accept(line)
                if stream.phase != activity.phase {
                    activity.advance(stream.phase)
                    await onHTTP?(activity)
                }
                if layer == nil, stream.text.utf8.count != count {
                    count = stream.text.utf8.count
                    let body = prompt.observationPreview(stream.text)
                    if !body.isEmpty { await onText(body) }
                }
                if stream.done { break }
            }
            try Task.checkCancellation()
            let raw = try stream.finish()
            let sampled = try prompt.sample(raw)
            let body =
                try sampled?.text
                ?? (observing ? ChatStream.observationText(raw, streaming: false) : prompt.decodeObservation(raw))
            guard !body.isEmpty else { throw ModelError.invalidReply }
            return try finish(
                Inference(
                    text: body, firstToken: activity.firstText, total: activity.elapsed(),
                    computeDuration: stream.computeDuration, reasoningTokens: stream.reasoningTokens,
                    original: raw,
                    prefillDuration: stream.prefillDuration, decodeDuration: stream.decodeDuration,
                    sampledFacts: sampled?.facts, detailSubjects: sampled?.details ?? []
                ))
        }
    }
}
