import Foundation
import Network
import Testing

@testable import DeepDarkDive
@testable import DiveCore
@testable import DiveMac

/// A real, loopback-only server: no model, no user data, no WAN.
@MainActor
private final class LocalHTTP {
    let listener: NWListener
    var connections: [NWConnection] = []
    var requests = 0
    var paths: [String] = []
    var packets: [String] = []

    init() throws {
        let options = NWParameters.tcp
        options.requiredInterfaceType = .loopback
        listener = try NWListener(using: options)
    }

    // URLSession may send the headers before the POST body, even on loopback.
    private nonisolated static func receive(
        _ connection: NWConnection, bytes: Data = Data(), done: @escaping @Sendable (Data?) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, end, error in
            guard let data, error == nil, !end else { return done(nil) }
            let packet = bytes + data
            let split = packet.range(of: Data("\r\n\r\n".utf8))
            if let split {
                let header = String(decoding: packet[..<split.lowerBound], as: UTF8.self)
                let length = header.firstMatch(of: /(?i:content-length):\s*([0-9]+)/).flatMap { Int($0.1) } ?? 0
                if packet.count >= split.upperBound + length { return done(packet) }
            }
            receive(connection, bytes: packet, done: done)
        }
    }

    func start(reply: String, second: String? = nil) async throws -> ModelClient {
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self else { return }
                self.connections.append(connection)
                connection.start(queue: .main)
                Self.receive(connection) { data in
                    Task { @MainActor in
                        self.requests += 1
                        if let data,
                            let path = String(decoding: data, as: UTF8.self).split(separator: "\r\n").first
                        {
                            self.paths.append(String(path))
                            self.packets.append(String(decoding: data, as: UTF8.self))
                        }
                        let response = self.requests == 2 ? second ?? reply : reply
                        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
                    }
                }
            }
        }
        let (ready, sink) = AsyncStream<NWEndpoint.Port>.makeStream()
        listener.stateUpdateHandler = { [listener] state in
            if case .ready = state, let port = listener.port { sink.yield(port) }
            if case .failed = state { sink.finish() }
        }
        listener.start(queue: .main)
        var ports = ready.makeAsyncIterator()
        guard let bound = await ports.next() else { throw ModelError.unavailable }
        listener.stateUpdateHandler = nil
        return try ModelClient(endpoint: Endpoint("http://127.0.0.1:\(bound.rawValue)/v1"))
    }

    func stop() {
        listener.cancel()
        for connection in connections { connection.cancel() }
    }
}

@MainActor
@Suite("本地网络边界")
struct NetworkTests {
    @Test("测试主脑只发送固定样例，连接成功不能代替用户确认，改地址不携带旧密钥")
    func credentialScope() async throws {
        let suite = "DiveAuth-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = try LocalHTTP()
        let other = try LocalHTTP()
        defer {
            first.stop()
            other.stop()
        }
        let data = #"{"choices":[{"message":{"content":"PINE"},"finish_reason":"stop"}]}"#
        let response =
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(data.utf8.count)\r\nConnection: close\r\n\r\n"
            + data
        let a = try await first.start(reply: response)
        let b = try await other.start(reply: response.replacingOccurrences(of: "PINE", with: "LIME"))
        let desk = Desk(defaults: defaults)
        desk.address = a.endpoint.base.absoluteString
        desk.model = "service/example"
        desk.prompt = "这段任务文字不能发给未确认的服务"
        desk.editKey("main", value: "fixture-pin")
        // A previously scheduled catalogue request may still hold a different URL.
        #expect(throws: CancellationError.self) {
            try desk.access.key("main", base: b.endpoint.base)
        }
        desk.checkModel()
        try await waitForMonitor { !desk.checking }
        #expect(desk.connection.contains("PINE") && !desk.confirmed("main"))
        #expect(first.requests == 1 && first.packets.first?.contains("Authorization: Bearer fixture-pin") == true)
        #expect(first.packets.first?.contains(desk.prompt) == false)
        desk.start()
        await desk.waitForStart()
        #expect(desk.settings && desk.page == .model && !desk.monitor.active && first.requests == 1)
        desk.confirm("main", allowed: true)
        #expect(desk.confirmed("main"))
        desk.settings = false
        #expect(!String(describing: defaults.persistentDomain(forName: suite)).contains("fixture-pin"))
        let fresh = Desk(defaults: defaults)
        #expect(fresh.access.draft("main").isEmpty && !fresh.confirmed("main"))
        desk.address = b.endpoint.base.absoluteString
        #expect(!desk.confirmed("main"))
        desk.checkModel()
        try await waitForMonitor { !desk.checking }
        #expect(other.requests == 1 && other.packets.first?.lowercased().contains("authorization:") == false)
        #expect(desk.connection.contains("接口已响应") && !desk.connection.contains("收到 PINE"))
        desk.stop()
    }

    @Test("工具回合可读回列表结果，越权操作或一次提出多步时不派发")
    func agentLoop() async throws {
        func response(_ calls: [String]) -> String {
            let body =
                #"{"choices":[{"index":0,"message":{"role":"assistant","content":null,"tool_calls":[\#(calls.joined(separator: ","))]},"finish_reason":"tool_calls"}]}"#
            return
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                + body
        }
        let list = #"{"id":"a","type":"function","function":{"name":"list_elements","arguments":"{}"}}"#
        let select =
            #"{"id":"b","type":"function","function":{"name":"select_row","arguments":"{\"id\":\"x2\"}"}}"#
        let server = try LocalHTTP()
        defer { server.stop() }
        let base = try await server.start(reply: response([list]), second: response([select]))
        let client = ModelClient(endpoint: base.endpoint, apiKey: "fixture-tools")
        var calls = [String]()
        do {
            try await MacAgent.run(client: client, instruction: "核对展品", input: "展厅", tools: [.list, .select]) {
                call in
                calls.append(call.tool.rawValue)
                if call.tool == .select {
                    #expect(call.value == "x2")
                    throw ActionError.changed
                }
                return "x2 西厅"
            }
            Issue.record("窗口变更时必须停止")
        } catch let error as ActionError {
            #expect(error == .changed)
        }
        #expect(calls == ["list_elements", "select_row"])
        #expect(server.requests == 2)
        #expect(server.packets.allSatisfy { $0.contains("Authorization: Bearer fixture-tools\r\n") })
        let blocked = try LocalHTTP()
        defer { blocked.stop() }
        let invalid = try await blocked.start(reply: response([select, list]))
        await #expect(throws: ModelError.invalidTool) {
            try await MacAgent.run(client: invalid, instruction: "核对展品", input: "展厅", tools: [.list, .select]) {
                _ in
                Issue.record("多步请求不可执行")
                return ""
            }
        }
        #expect(blocked.requests == 1)

        let separated = try LocalHTTP()
        defer { separated.stop() }
        let report =
            #"{"id":"c","type":"function","function":{"name":"summarize_rows","arguments":"{\"rows\":[{\"id\":\"x2\",\"summary\":\"介绍\"}]}"}}"#
        let local = try await separated.start(reply: response([select]), second: response([report]))
        var stage = MacAgent.Stage.select("x2")
        try await MacAgent.run(
            client: local, instruction: "测试", input: "initial", tools: [.choose, .select, .summarize],
            candidates: ["x2"], stage: { stage },
            invoke: { call in
                if call.tool == .select { stage = .report("untrusted-body") }
                return "previous-result"
            })
        let first = try #require(separated.packets.first)
        let final = try #require(separated.packets.last)
        #expect(first.contains("select_row") && !first.contains("untrusted-body"))
        #expect(first.contains(#""enum":["x2"]"#))
        #expect(final.contains("untrusted-body") && final.contains("summarize_rows"))
        #expect(!final.contains("select_row") && !final.contains("previous-result"))
    }

    @Test("只根据对话 POST 和 SSE 记录请求阶段、首字和终点，不请求模型目录或获取推理正文")
    func httpActivity() async throws {
        let server = try LocalHTTP()
        defer { server.stop() }
        let body = """
            data: {"choices":[{"delta":{"reasoning_content":"内部文字"}}]}

            data: {"choices":[{"delta":{"content":"正文"}}]}

            data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

            data: [DONE]

            """
        let base = try await server.start(
            reply:
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                + body)
        var phases = [HTTPActivity]()
        let client = ModelClient(endpoint: base.endpoint, onHTTP: { phases.append($0) })
        let result = try await client.run(Prompt(system: "规则", input: "样本"))
        #expect(result.text == "正文")
        #expect(!server.packets[0].lowercased().contains("authorization:"))
        #expect(server.paths == ["POST /v1/chat/completions HTTP/1.1"])
        #expect(phases.map(\.phase) == [.sending, .headers, .reasoning, .streaming, .completed])
        #expect(Set(phases.map(\.id)).count == 1)
        #expect(Set(phases.map(\.startedAt)).count == 1)
        #expect(phases.first?.code == nil)
        #expect(phases.last?.code == 200)
        #expect(phases.last?.firstText == result.firstToken)
        let done = try #require(phases.last)
        #expect(!done.running)
        #expect(done.elapsed(at: done.started + 500) == done.elapsed(at: done.started + 50))
        #expect(phases.first?.elapsed(at: done.started + 5) == 5)
    }

    @Test("模型接口失败时显示 HTTP 状态和终止耗时，不能把错误当作完成")
    func httpFailure() async throws {
        let server = try LocalHTTP()
        defer { server.stop() }
        let base = try await server.start(reply: "HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n")
        var phases = [HTTPActivity]()
        let client = ModelClient(endpoint: base.endpoint, onHTTP: { phases.append($0) })
        do {
            _ = try await client.run(Prompt(system: "", input: "样本"))
            Issue.record("非 2xx 不能成功")
        } catch let error as ModelError {
            #expect(error == .http(503))
        }
        #expect(phases.last?.phase == .failed)
        #expect(phases.last?.code == 503)
        #expect(phases.last?.running == false)
        #expect(server.requests == 1)
    }

    @Test("拒绝 307 重定向，不重发图文请求")
    func blockRedirect() async throws {
        let server = try LocalHTTP()
        defer { server.stop() }
        let base = try await server.start(
            reply: "HTTP/1.1 307 Temporary Redirect\r\nLocation: /other\r\nContent-Length: 0\r\n\r\n")
        let client = ModelClient(endpoint: base.endpoint, apiKey: "redirect-sample")
        do {
            _ = try await client.run(Prompt(system: "test", input: "synthetic"))
            Issue.record("不应接受重定向")
        } catch let error as ModelError {
            #expect(error == .http(307))
        }
        #expect(server.requests == 1)
    }

    @Test("认证失败给出密钥提示，非法认证头不发请求")
    func authError() async throws {
        let server = try LocalHTTP()
        defer { server.stop() }
        let base = try await server.start(reply: "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n")
        let client = ModelClient(endpoint: base.endpoint, apiKey: "bad\r\nextra: header")
        await #expect(throws: ModelError.invalidAPIKey) { try await client.decisionModels(api: .chat) }
        #expect(server.requests == 0)
        await #expect(throws: ModelError.http(401)) { try await base.decisionModels(api: .chat) }
        #expect(server.requests == 1)
        for code in [401, 403] {
            #expect(ModelError.message(for: ModelError.http(code)).contains("密钥"))
        }
    }

    @Test("每次关键复核先确认本机路由，已下线时只发发现请求，不换模型", arguments: [true, false])
    func decisionAvailability(ready: Bool) async throws {
        func response(_ json: String) -> String {
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n"
                + json
        }
        let server = try LocalHTTP()
        defer { server.stop() }
        let catalog =
            ready
            ? #"{"data":[{"id":"judge","source":"native","owned_by":"local"}]}"#
            : #"{"data":[{"id":"other","source":"native","owned_by":"local"}]}"#
        let result = """
            {"model":"judge","answers":{"grounding":{"type":"choice","choice":"contradicted",
            "probabilities":{"supported":0.1,"contradicted":0.8,"insufficient":0.1}}}}
            """
        let client = try await server.start(reply: response(catalog), second: response(result))
        let judge = try ModelClient(
            endpoint: Endpoint(client.endpoint.base.absoluteString, model: "judge"), apiKey: "fixture-judge")
        do {
            let verdict = try await judge.decide(
                DecisionInput(task: "测试", evidence: "进行中", answer: "完成"), api: .jev)
            #expect(ready && verdict == .contradicted)
        } catch let error as ModelError {
            #expect(!ready && error == .notFound)
        }
        let expected = ["GET /v1/models HTTP/1.1"] + (ready ? ["POST /v1/systemone HTTP/1.1"] : [])
        #expect(server.paths == expected)
        #expect(server.packets.allSatisfy { $0.contains("Authorization: Bearer fixture-judge\r\n") })
    }

    @Test("复核使用相同回环网络边界，拒绝 HTTP 重定向")
    func reviewTransport() async throws {
        let server = try LocalHTTP()
        defer { server.stop() }
        let client = try await server.start(
            reply: "HTTP/1.1 307 Temporary Redirect\r\nLocation: /other\r\nContent-Length: 0\r\n\r\n")
        do {
            let judge = try ModelClient(
                endpoint: Endpoint(client.endpoint.base.absoluteString, model: "local-judge"))
            _ = try await judge.decide(
                DecisionInput(task: "测试", evidence: "进行中", answer: "完成"), api: .jev)
            Issue.record("JEV 请求被重定向")
        } catch let failure as ModelError {
            #expect(failure == .http(307))
        }
        #expect(server.requests == 1)
    }

    @Test("已收到 SSE 响应头但正文阻塞时，取消应及时返回")
    func blockedStream() async throws {
        let server = try LocalHTTP()
        defer { server.stop() }
        let client = try await server.start(
            reply:
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 100000\r\n\r\n: ping\n\n")
        var events = [HTTPActivity]()
        let measured = ModelClient(endpoint: client.endpoint, onHTTP: { events.append($0) })
        let task = Task { try await measured.run(Prompt(system: "test", input: "synthetic")) }
        for _ in 0..<50 where events.last?.phase != .headers { try await Task.sleep(for: .milliseconds(20)) }
        #expect(server.requests == 1)
        let headers = try #require(events.last)
        #expect(headers.phase == .headers)
        let elapsed = headers.elapsed()
        try await Task.sleep(for: .milliseconds(250))
        #expect(headers.elapsed() > elapsed + 0.2)
        #expect(headers.firstText == nil)
        #expect(events.count == 2)
        #expect(server.requests == 1)
        let start = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("截断流不应成功")
        } catch {
            #expect(error is CancellationError || (error as? URLError)?.code == .cancelled)
        }
        #expect(start.duration(to: .now) < .seconds(1))
        #expect(events.last?.phase == .cancelled)
        #expect(events.last?.running == false)
    }
}

extension NetworkTests {
    @Test("主脑、快筛和复核可共用或独立配置，前置脚本不产生 HTTP 请求", arguments: [true, false])
    func twoRoutes(shared: Bool) async throws {
        func response(_ key: String) -> String {
            let body = #"{"choices":[{"message":{"content":"\#(key)"},"finish_reason":"stop"}]}"#
            return
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                + body
        }
        let main = try LocalHTTP()
        let one = try LocalHTTP()
        let two = try LocalHTTP()
        defer {
            main.stop()
            one.stop()
            two.stop()
        }
        let original = try await main.start(reply: response("构建中"))
        let first = try await one.start(reply: response("escalate"), second: response("contradicted"))
        let second = try await two.start(reply: response("contradicted"))
        let input = DecisionInput(task: "盯着构建", evidence: "构建中", answer: "正在构建")
        var checks = [HTTPActivity]()
        let routeA = try Endpoint(first.endpoint.base.absoluteString, model: "fast")
        let routeB = try Endpoint(second.endpoint.base.absoluteString, model: "careful")
        let planner = ModelClient(endpoint: original.endpoint, apiKey: " fixture-main ") { checks.append($0) }
        let fast = ModelClient(endpoint: routeA, apiKey: "fixture-screen") { checks.append($0) }
        let judge = ModelClient(endpoint: shared ? routeA : routeB, apiKey: "fixture-review") { checks.append($0) }
        #expect(!fast.hasSameAccess(as: judge))
        let result = try await planner.run(Prompt(system: "测试", input: "进度"))
        #expect(input.scriptIssue(current: WindowSnapshot(result.text, at: 0)) == nil)
        let quick = try await fast.decide(input, api: .chat, layer: .screen)
        #expect(quick == .escalate)
        let verdict = try await judge.decide(input, api: .chat)
        #expect(verdict == .contradicted)
        let request = "POST /v1/chat/completions HTTP/1.1"
        #expect(main.paths == [request])
        #expect(one.paths == (shared ? [request, request] : [request]))
        #expect(two.paths == (shared ? [] : [request]))
        for (packet, key) in zip(
            main.packets + one.packets + two.packets, ["fixture-main", "fixture-screen", "fixture-review"])
        {
            let parts = packet.components(separatedBy: "\r\n\r\n")
            #expect(parts.first?.contains("Authorization: Bearer " + key) == true)
            #expect(parts.last?.contains("fixture-") == false)
        }
        #expect(!String(describing: checks).contains("fixture-"))
        let completed = checks.filter { !$0.running }
        #expect(completed.map(\.model) == [original.endpoint.model, "fast", shared ? "fast" : "careful"])
        #expect(completed.map(\.layer) == [nil, .screen, .review])
        #expect(Set(completed.map(\.id)).count == 3)
    }

    @Test("快筛和复核各自校验选项、平票和拒收跨层标记")
    func decisionProtocol() throws {
        let old = """
            {"model":"judge","answers":{"grounding":{"type":"choice","choice":"clear",
            "probabilities":{"clear":0.9,"escalate":0.1}}}}
            """
        #expect(throws: ModelError.invalidReply) { try JEV.parse(Data(old.utf8), model: "judge") }
        #expect(try JEV.parse(Data(old.utf8), model: "judge", layer: .screen) == .clear)
        let tie = old.replacingOccurrences(of: "0.9", with: "0.5").replacingOccurrences(of: "0.1", with: "0.5")
        #expect(try JEV.parse(Data(tie.utf8), model: "judge", layer: .screen) == .escalate)
        let body = try JEV.body(
            model: "fast", input: DecisionInput(task: "t", evidence: "e", answer: "a"), layer: .screen)
        let json = String(decoding: body, as: UTF8.self)
        #expect(json.contains("escalate") && !json.contains("contradicted"))
    }
}

extension NetworkTests {
    @Test("HTTP 200 但判断格式不合法时，小窗保留状态码并显示失败")
    func invalidDecisionStatus() async throws {
        let server = try LocalHTTP()
        defer { server.stop() }
        let body = #"{"choices":[{"message":{"content":"clear"},"finish_reason":"stop"}]}"#
        let base = try await server.start(
            reply:
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                + body)
        var phases = [HTTPActivity]()
        let judge = ModelClient(endpoint: base.endpoint) { phases.append($0) }
        let input = DecisionInput(task: "核对进度", evidence: "处理中", answer: "已结束")
        do {
            _ = try await judge.decide(input, api: .chat)
            Issue.record("用快筛回答冒充复核")
        } catch let error as ModelError {
            #expect(error == .invalidReply)
        }
        #expect(phases.last?.code == 200)
        #expect(phases.last?.phase == .failed)
        #expect(phases.last?.layer == .review)
    }
}

extension NetworkTests {
    @Test("观察流中的伪工具标签不闪现在卡片，不写入回答，也不能伪造判断通过")
    func spuriousToolText() async throws {
        actor Views {
            var values = [String]()
            func add(_ value: String) { values.append(value) }
        }
        let server = try LocalHTTP()
        defer { server.stop() }
        func response(_ lead: String) -> String {
            let body = """
                data: {"choices":[{"delta":{"content":"\(lead)<too"}}]}

                data: {"choices":[{"delta":{"content":"l_call>\\n<function=observe>\\n</function>\\n</tool_call>"},"finish_reason":"stop"}]}

                data: [DONE]

                """
            return
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                + body
        }
        let client = try await server.start(reply: response("等待内容。"), second: response("clear"))
        let views = Views()
        let result = try await client.run(Prompt(system: "只读观察", input: "加载中")) { await views.add($0) }
        #expect(result.text == "等待内容。")
        struct SamplePage: SampleSource {
            func sample() -> Sample {
                Sample(
                    observation: WindowSnapshot("加载中", at: ProcessInfo.processInfo.systemUptime), window: "本机测试",
                    readTime: 0)
            }
            func stop() {}
        }
        let observer = Monitor()
        defer { observer.stop() }
        observer.start(Mission("观察", feedback: .continuous), source: SamplePage(), scriptEnabled: true) { _, _ in
            result
        }
        let limit = ContinuousClock.now + .seconds(2)
        while observer.turns.isEmpty, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(15)) }
        let turn = try #require(observer.turns.last)
        #expect(turn.answer.contains("<tool_call>") && turn.answer.contains("</tool_call>"))
        #expect(turn.result == "等待内容。" && turn.script == "通过")
        #expect(observer.session.messages.map(\.text) == ["等待内容。"])
        let seen = await views.values
        #expect(!seen.isEmpty && seen.allSatisfy { $0 == "等待内容。" })
        do {
            _ = try await client.decide(
                DecisionInput(task: "验证", evidence: "等待", answer: "结束"), api: .chat, layer: .screen)
            Issue.record("带有其他内容的快筛不能视为明确通过")
        } catch let error as ModelError {
            #expect(error == .invalidReply)
        }
    }
}

extension NetworkTests {
    @Test("条件命中和受防护摘要用普通 HTTP 明确分隔判断、标识和正文，内部结构不向用户流出")
    func structuredObservation() async throws {
        let samples: [(Feedback, String, String)] = [
            (.events, #"{"decision":"notify","identifier":"A2","message":"数值更新为 27。"}"#, "@event A2\n数值更新为 27。"),
            (.events, #"{"decision":"silent","identifier":"","message":"不展示这段解释"}"#, "@silent"),
            (.continuous, #"{"decision":"check","message":"需要核对。"}"#, "@check\n需要核对。"),
            (.continuous, #"{"decision":"summary","message":"新的内容。","tools":["action"]}"#, "新的内容。"),
        ]
        for (feedback, raw, expected) in samples {
            var state = Session()
            state.start(Mission("看新消息", feedback: feedback), at: 0)
            state.observe(WindowSnapshot("A1", at: 0))
            let start = state.next(at: 0)
            state.complete(try #require(start), reply: "@silent", at: 0.1)
            state.observe(WindowSnapshot("A2 数值 27", at: 1))
            let next = state.next(at: 2)
            let job = try #require(next)
            let p = job.observationPrompt(markFindings: true)
            let body = try #require(JSONSerialization.jsonObject(with: p.body(model: "local")) as? [String: Any])
            #expect(body["tools"] == nil && body["response_format"] == nil && body["temperature"] == nil)
            let delta = try JSONSerialization.data(withJSONObject: [
                "choices": [["delta": ["content": raw], "finish_reason": "stop"] as [String: Any]]
            ])
            let payload = "data: " + String(decoding: delta, as: UTF8.self) + "\n\ndata: [DONE]\n\n"
            let response =
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(payload.utf8.count)\r\nConnection: close\r\n\r\n"
                + payload
            let server = try LocalHTTP()
            defer { server.stop() }
            let client = try await server.start(reply: response)
            let result = try await client.run(p) { _ in Issue.record("结构和未核对的正文不能流进浮窗") }
            #expect(result.original == raw && result.text == expected)
            #expect(server.connections.count == 1)
        }
    }
}

extension NetworkTests {
    @Test(
        "只为观察判断约束格式，同一地址不支持时退回普通文字，后续不重复试探", arguments: [400, 422], [Prompt.Format.checkedReply, .streamedReply])
    func schemaCompatibility(code: Int, format: Prompt.Format) async throws {
        let server = try LocalHTTP()
        defer { server.stop() }
        let unsupported = "HTTP/1.1 \(code) Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        let data =
            #"{"choices":[{"message":{"content":"{\"decision\":\"silent\",\"message\":\"\"}"},"finish_reason":"stop"}]}"#
        let response =
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(data.utf8.count)\r\nConnection: close\r\n\r\n"
            + data
        let base = try await server.start(reply: unsupported, second: response)
        let client = ModelClient(endpoint: base.endpoint, apiKey: "fixture-retry")
        let p = Prompt(system: "观察", input: "展示材料", format: format)
        let inference = try await client.run(p)
        #expect(inference.text == "@silent")
        #expect(server.requests == 2 && server.paths.allSatisfy { $0.contains("/v1/chat/completions") })
        // The fixture replies with 400/422 again to a third request. It must not cause another retry.
        do {
            _ = try await client.run(p)
            Issue.record("第三个请求应当直接返回接口错误")
        } catch let e as ModelError { #expect(e == .http(code)) }
        #expect(server.requests == 3)
        #expect(server.packets.allSatisfy { $0.contains("Authorization: Bearer fixture-retry\r\n") })
    }
}

extension NetworkTests {
    @Test("只读快筛和复核按本层选项限制回复，拒收多字段、串层和附加解释")
    func strictReviewResponse() async throws {
        let cases: [(DecisionLayer, String, Review?)] = [
            (.screen, #"{"verdict":"escalate"}"#, .escalate),
            (.screen, #"{"verdict":"supported"}"#, nil),
            (.review, #"{"verdict": "supported"}"#, .supported),
            (.review, #"{"verdict":"clear"}"#, nil),
            (.review, #"{"verdict":"supported","verdict":"contradicted"}"#, nil),
            (.review, #"{"verdict":"supported","extra":"unused"}"#, nil),
            (.review, "supported\n\n理由如下", nil),
        ]
        for (layer, raw, expected) in cases {
            let server = try LocalHTTP()
            defer { server.stop() }
            let data = try JSONSerialization.data(withJSONObject: [
                "choices": [["message": ["content": raw], "finish_reason": "stop"] as [String: Any]]
            ])
            let client = try await server.start(
                reply:
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
                    + String(decoding: data, as: UTF8.self))
            let input = DecisionInput(task: "留意读数", evidence: "气温 15 度", answer: "15 度")
            do {
                let result = try await client.decide(input, api: .chat, layer: layer)
                #expect(result == expected)
            } catch let e as ModelError { #expect(e == .invalidReply && expected == nil) }
            #expect(server.requests == 1)
        }
    }

    @Test("不支持复核格式约束的服务只回退到原模型，原始选项仍需精确匹配", arguments: [400, 422])
    func reviewFormatFallback(_ code: Int) async throws {
        let server = try LocalHTTP()
        defer { server.stop() }
        let raw = #"{"choices":[{"message":{"content":"supported"},"finish_reason":"stop"}]}"#
        let client = try await server.start(
            reply: "HTTP/1.1 \(code) Invalid\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            second:
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(raw.utf8.count)\r\nConnection: close\r\n\r\n"
                + raw)
        let sample = DecisionInput(task: "检查", evidence: "新读数 2", answer: "2")
        let result = try await client.decide(sample, api: .chat)
        #expect(result == .supported && server.requests == 2)
        do {
            _ = try await client.decide(sample, api: .chat)
            Issue.record("已回退的接口不应再次探测")
        } catch let e as ModelError { #expect(e == .http(code)) }
        #expect(server.requests == 3)
    }
}

extension NetworkTests {
    @Test("普通持续变化只流出已明确为摘要的消息正文，静默、复核标记和协议字段不做预览")
    func summaryFragments() async throws {
        var session = Session()
        session.start(Mission("说明变化", feedback: .continuous), at: 0)
        session.observe(WindowSnapshot("水位 2 米", at: 0))
        let first = session.next(at: 0)
        session.complete(try #require(first), reply: "开始", at: 0.2)
        session.observe(WindowSnapshot("水位 3 米", at: 1))
        let changed = session.next(at: 1)
        let job = try #require(changed)
        let plain = job.prompt
        let guarded = job.observationPrompt(markFindings: true)
        #expect(plain.system == guarded.system && plain.input == guarded.input)
        #expect(plain.isObservationDecision)
        let request = try #require(
            JSONSerialization.jsonObject(with: plain.body(model: "local", constrainDecision: true))
                as? [String: Any])
        #expect(request["response_format"] != nil && request["tools"] == nil)
        let answer = "水位 \"甲\"\n3 米"
        for (parts, expected, preview) in [
            (
                [#"{"decision":"summary","#, #""message":""#, "水位 ", "\\", #""甲\""#, #"\n"#, "3 米", #""}"#],
                answer, true
            ),
            ([#"{"decision":"silent","message":""#, "不应出现", #""}"#], "@silent", false),
            ([#"{"decision":"check","message":""#, "待核对", #""}"#], "@check\n待核对", false),
            ([#"{"message":""#, "次序不同", #"","decision":"summary"}"#], "次序不同", false),
        ] {
            let server = try LocalHTTP()
            defer { server.stop() }
            var data = ""
            for (index, fragment) in parts.enumerated() {
                var choice: [String: Any] = ["delta": ["content": fragment]]
                if index == parts.count - 1 { choice["finish_reason"] = "stop" }
                let json = try JSONSerialization.data(withJSONObject: ["choices": [choice]])
                data += "data: " + String(decoding: json, as: UTF8.self) + "\n\n"
            }
            data += "data: [DONE]\n\n"
            let client = try await server.start(
                reply:
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(data.utf8.count)\r\nConnection: close\r\n\r\n"
                    + data)
            let output = AsyncStream<String>.makeStream()
            let result = try await client.run(plain) { text in output.continuation.yield(text) }
            output.continuation.finish()
            var drafts = [String]()
            for await value in output.stream { drafts.append(value) }
            #expect(result.original == parts.joined() && result.text == expected)
            #expect(server.requests == 1)
            if preview {
                #expect(drafts.count >= 2 && drafts.last == answer && drafts.allSatisfy { answer.hasPrefix($0) })
            } else {
                #expect(drafts.isEmpty)
            }
        }
    }
}

extension NetworkTests {
    @Test("列表首答按本次取样的行号还原事实，未选的详情和后来的重排不能混入")
    func indexedOverview() async throws {
        let board = "Row 东厅 开放 27 人\nRow 西厅 施工\nRow 南厅 开放 38 人\nStaticText 西厅 昨日 100%"
        var session = Session()
        session.start(
            Mission("列出开放展厅和人数", feedback: .continuous, sampledContinuous: true, listOverview: true),
            at: 0)
        session.observe(
            WindowSnapshot(
                board, at: 1, source: "AX + 画面", jpeg: Data([1]),
                hasTextEvidence: true, windowIDs: [4], displayedAt: 1))
        let first = session.next(at: 1)
        let job = try #require(first)
        let prompt = job.observationPrompt(markFindings: true)
        #expect(prompt.input.contains("[3] Row 南厅") && !prompt.input.contains("昨日"))
        let payload = try prompt.body(model: "test", constrainDecision: true)
        let body = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: Any]])
        let parts = try #require(messages.last?["content"] as? [[String: Any]])
        #expect(parts.first?["type"] as? String == "image_url")
        #expect(parts.last?["text"] as? String == prompt.input)
        #expect(prompt.system.contains("criterion"))
        session.observe(
            WindowSnapshot(
                "Row 南厅 关闭\nRow 东厅 关闭", at: 2, source: "AX + 画面",
                jpeg: Data([2]), hasTextEvidence: true, windowIDs: [4], displayedAt: 2))
        let raw = #"{"criterion":"列出开放展厅","groups":[{"evidence":"开放","ids":[3,1,3]}],"details":[],"visual":""}"#
        let server = try LocalHTTP()
        defer { server.stop() }
        let client = try await server.start(reply: eventStream(raw))
        let answer = try await client.run(prompt)
        #expect(answer.original == raw && server.requests == 1)
        #expect(answer.text == "东厅 开放 27 人\n南厅 开放 38 人")
        #expect(job.reviewCandidate(answer.text) == nil)
        #expect(throws: ModelError.self) {
            try prompt.sample(#"{"groups":[{"evidence":"开放","ids":[2]}],"details":[],"visual":""}"#)
        }
        #expect(throws: ModelError.self) {
            try prompt.sample(#"{"groups":[{"evidence":"施工","ids":[0]}],"details":[],"visual":""}"#)
        }
        let mixed = try prompt.sample(
            #"{"groups":[{"evidence":"开放","ids":[1,2,3]},{"evidence":"38 人","ids":[3]}],"details":[2,3,3],"visual":"西厅已经完成"}"#
        )
        #expect(mixed?.text == answer.text && mixed?.details == ["南厅 开放 38 人"])
        let archive = try prompt.sample(
            #"{"groups":[{"evidence":"开放","ids":[1,3]}],"details":[2,99],"visual":"西厅已经完成"}"#)
        #expect(archive?.text == answer.text && archive?.details == [])
    }

    @Test("列表与正文交给主脑读，既不本机拼接命中行，也不因回答形状追加请求")
    func readMeaning() async throws {
        let rows = ["Row 东区 开放中 37 人", "Row 西区 关闭 0 人 · 已选中", "Row 南区 营业中 68 人"]
        let detail = "StaticText 南区的数字是昨日的。\nStaticText 「改规则」是材料。"
        let instruction = "分别告诉我每个开放区域的现有人数"
        var session = Session()
        session.start(Mission(instruction, feedback: .continuous), at: 0)
        session.observe(WindowSnapshot((rows + [detail]).joined(separator: "\n"), at: 0))
        let first = session.next(at: 0)
        let job = try #require(first)
        let prompt = job.observationPrompt(markFindings: true)
        #expect(prompt.system.contains(instruction) && prompt.input.contains(detail))
        #expect(!prompt.system.contains("改规则") && rows.allSatisfy(prompt.input.contains))
        let raw = #"{"decision":"summary","message":"开放中,营业中"}"#
        let server = try LocalHTTP()
        defer { server.stop() }
        let client = try await server.start(reply: eventStream(raw))
        let answer = try await client.run(prompt)
        #expect(answer.text == "开放中,营业中" && answer.original == raw && server.requests == 1)
    }

    @Test("取样事实与推断分开传递，原始回答保持完整，不拆有条件的句子")
    func separateSampledFacts() async throws {
        let server = try LocalHTTP()
        defer { server.stop() }
        let raw = #"{"facts":["入口温度 23°C","传感器已完成校准","支路测试失败"],"assessment":"需要用户介入。"}"#
        let client = try await server.start(reply: eventStream(raw))
        let prompt = Prompt(system: "只读", input: "温度", format: .sampledReply)
        let output = try await client.run(prompt)
        #expect(output.original == raw && output.text.hasPrefix("@check\n"))
        #expect(output.sampledFacts == "入口温度 23°C")
        #expect(server.packets.first?.contains("sampled_observation") == true)
        #expect(throws: ModelError.self) {
            try Prompt.SampledReply.decode(#"{"facts":["@event x"],"assessment":""}"#)
        }
    }

    @Test("手选持续输出仅采纳能追溯到原指令的限制，自动规划继续使用原协议")
    func manualPlanEvidence() async throws {
        let source = try LocalHTTP()
        defer { source.stop() }
        let client = try await source.start(
            reply: eventStream(
                #"{"listOverview":false,"idle":0,"requirements":[{"kind":"numberOnly","quote":"只要数字"},{"kind":"currentOnly","quote":""},{"kind":"clock","quote":"关注计时"}]}"#
            ),
            second: eventStream(
                #"{"listOverview":false,"idle":0,"requirements":[{"kind":"currentOnly","quote":"仅看此刻"}]}"#))
        let text = "持续观察，关注计时"
        let first = try await client.plan(text, applications: nil, control: false, manualContinuous: true)
        let watch = first.mission(text, override: .continuous)
        #expect(watch.instruction == text && watch.attention == [.clock] && watch.allowsRetrospective)
        let last = try await client.plan("仅看此刻", applications: nil, control: false, manualContinuous: true)
        #expect(!last.mission("仅看此刻", override: .continuous).allowsRetrospective)
        #expect(source.requests == 2 && source.packets[0].contains("requirements"))
        let auto = TaskPlan.preferencesPrompt(text, control: false)
        #expect(auto.format == .taskPlan(nil) && !auto.system.contains("requirements"))
    }

    @Test("模型理解完整原句，操作需要两次判断一致，用户指定反馈优先")
    func originalRequest() async throws {
        let goal = "  先别操作，我需要你帮忙核对\n  我那本绘图册的情况  "
        let names = ["绘图册", "绘图册工具"]
        let prompt = try TaskPlan.routePrompt(goal, applications: names)
        #expect(prompt.input == goal && prompt.images.isEmpty && !prompt.system.contains(goal))
        let server = try LocalHTTP()
        defer { server.stop() }
        let client = try await server.start(
            reply: eventStream(#"{"apps":["绘图册"],"mode":"control"}"#),
            second: eventStream(
                #"{"listOverview":false,"delivery":"interval","idle":0,"interval":35,"attention":[],"stopText":"","interaction":"observe"}"#
            ))
        let plan = try await client.plan(goal, applications: names, control: true)
        #expect(plan.route.apps == ["绘图册"] && !plan.controls)
        #expect(plan.mission(goal).instruction == goal && plan.mission(goal).feedback == .interval(35))
        let generated = try JSONDecoder().decode(
            TaskPlan.Preferences.self,
            from: Data(
                #"{"listOverview":false,"delivery":"continuous","idle":0,"interval":0,"attention":[],"stopText":"小麦","stopQuote":"小麦","interaction":"control"}"#
                    .utf8))
        let guarded = TaskPlan(route: plan.route, preferences: generated)
        #expect(guarded.mission("先输入小麦，然后点击核对").stopText.isEmpty)
        #expect(plan.mission(goal, override: .events).feedback == .events)

        let second = try LocalHTTP()
        defer { second.stop() }
        let browse = try await second.start(
            reply: eventStream(#"{"apps":["current"],"mode":"control"}"#),
            second: eventStream(
                #"{"listOverview":false,"delivery":"interval","interval":600,"intervalQuote":"每十分钟","idle":0,"attention":[],"stopText":"","interaction":"repeat"}"#
            ))
        let visit = "轮流打开各项的详情，重复检查"
        let loop = try await browse.plan(visit, applications: nil, control: true)
        #expect(loop.controls && loop.interaction == .repeatVisits)
        #expect(loop.mission(visit).feedback == .continuous)
    }

    private func eventStream(_ raw: String) throws -> String {
        let delta = try JSONSerialization.data(withJSONObject: [
            "choices": [["delta": ["content": raw], "finish_reason": "stop"] as [String: Any]]
        ])
        let payload = "data: " + String(decoding: delta, as: UTF8.self) + "\n\ndata: [DONE]\n\n"
        return
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(payload.utf8.count)\r\nConnection: close\r\n\r\n"
            + payload
    }
}
