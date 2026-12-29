import DiveCore
import DiveMac
import SwiftUI

enum ReplyMode: String, CaseIterable {
    case automatic = "跟随提示词"
    case continuous = "持续输出"
    case events = "仅命中时提醒"
}

enum SettingsPage: String, CaseIterable {
    case model = "主脑"
    case defense = "任务防护"
    case access = "读取与权限"
}

@MainActor @Observable
final class Desk {
    let monitor = Monitor(keepTurnsAfterStop: true)
    var targets: [Target] = []
    private var openingTask: Task<Void, Never>?
    private(set) var openingText = ""
    private(set) var candidates: [ApplicationChoice] = []
    private(set) var idleStatus = "待命"
    var opening: Bool { !openingText.isEmpty }
    var scope: Scope = .desktop {
        didSet {
            if oldValue != scope {
                keepControl = false
                editing()
            }
        }
    }
    // Consent is scoped to this process. Returning to observation also cancels any pending action.
    var experimentalControls = false {
        didSet {
            if !experimentalControls && mode.acts { mode = mode.isBackground ? .follow : .watch }
        }
    }
    var availableModes: [RunMode] { RunMode.allCases.filter { experimentalControls || !$0.acts } }
    private var selectedMode: RunMode = .watch
    var mode: RunMode {
        get { selectedMode }
        set {
            guard newValue != selectedMode, availableModes.contains(newValue) else { return }
            selectedMode = newValue
            stop()
        }
    }
    var selected: Target? { scope.target }
    var prompt = "" {
        didSet {
            guard oldValue != prompt else { return }
            keepControl = false
            if monitor.session.mission?.instruction != prompt {
                if monitor.session.status == .paused { stop() } else { editing() }
            }
            if !prompt.isEmpty && reading == .automatic && canReadPixels { VisionReader.prepare() }
        }
    }
    var followUp = ""
    var replyMode = ReplyMode.automatic { didSet { if oldValue != replyMode { editing() } } }
    var reading = ReadMode.automatic { didSet { if oldValue != reading { editing() } } }
    var settings = false {
        didSet {
            if oldValue && !settings {
                scriptPage = nil
                cancelCheck()
                save()
            }
        }
    }
    var page = SettingsPage.model {
        didSet {
            if oldValue != page {
                cancelCheck()
                connection = ""
                issue = ""
            }
        }
    }
    var modelSettings: ModelSettings {
        didSet {
            guard modelSettings != oldValue else { return }
            editing()
            cancelCheck()
            connection = ""
        }
    }
    var address: String {
        didSet {
            if oldValue != address {
                editing()
                cancelCheck()
                connection = ""
            }
        }
    }
    var model: String {
        didSet {
            if oldValue != model {
                editing()
                cancelCheck()
                connection = ""
            }
        }
    }
    var connection = ""
    var decisions: DecisionSettings {
        didSet {
            guard decisions != oldValue else { return }
            editing()
            cancelCheck()
            if decisions.screen != oldValue.screen { results[.screen] = nil }
            if decisions.review != oldValue.review { results[.review] = nil }
        }
    }
    var results = [DecisionLayer: String]()
    private(set) var testingLayer: DecisionLayer?
    private var checkTask: Task<Void, Never>?
    var checking: Bool { checkTask != nil }
    var issue = ""
    var canReadAX = false
    var canReadPixels = false
    var canInterrupt = false
    var canPost = false
    var scriptPage: ScriptPage?
    var showsTurns = false
    var showsModel = true
    var showLive: () -> Void = {}
    var resetPosition: () -> Void = {}
    var didStart: () -> Void = {}
    var hide: () -> Void = {}
    var reveal: () -> Void = {}
    var quit: () -> Void = {}

    private let defaults: UserDefaults
    var showsWelcome = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.data(forKey: "modelSettings")
        let base = defaults.string(forKey: "address") ?? Endpoint.defaultAddress
        address = base
        model = defaults.string(forKey: "model") ?? Endpoint.defaultModel
        modelSettings = saved.flatMap { try? JSONDecoder().decode(ModelSettings.self, from: $0) } ?? .init()
        decisions = DecisionSettings(
            saved: defaults.data(forKey: "decisionSettings"), previous: saved, address: base)
    }

    func showWelcomeIfNeeded() {
        showsWelcome = !defaults.bool(forKey: "welcomeCompleted")
    }

    var validModel: Bool { (try? Endpoint(address, model: model)) != nil }

    func finishWelcome(openPermissions: Bool) {
        guard showsWelcome, validModel else { return }
        cancelCheck()
        save()
        defaults.set(true, forKey: "welcomeCompleted")
        showsWelcome = false
        if openPermissions {
            page = .access
            settings = true
        }
        reveal()
    }

    func openTask() {
        settings = false
        showsTurns = false
        reveal()
    }

    var feedback: Feedback {
        switch replyMode {
        case .automatic: Feedback.suggested(prompt)
        case .continuous: .continuous
        case .events: .events
        }
    }

    var deliveryHint: String {
        switch replyMode {
        case .automatic: "本次按「\(feedback.label)」反馈"
        case .continuous: "有新内容时更新"
        case .events: "只提醒新事件"
        }
    }

    var canFollowUp: Bool {
        monitor.active && !mode.acts && !followUp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func sendFollowUp() {
        guard canFollowUp, !Permissions.locked, let current = monitor.session.mission else { return }
        let note = followUp.trimmingCharacters(in: .whitespacesAndNewlines)
        let goal = current.instruction + "\n" + note
        let next = replyMode == .automatic ? Feedback.detected(in: note) ?? current.feedback : current.feedback
        monitor.revise(Mission(goal, feedback: next))
        prompt = goal
        followUp = ""
        issue = ""
        didStart()
    }

    // Only the user's own text may suggest a safer start. The button names the switch before it happens.
    var keepControl = false
    var openRequest: ApplicationRequest? {
        scope == .desktop && mode.acts ? ApplicationRequest(prompt) : nil
    }

    var startMode: RunMode {
        guard mode.acts, !keepControl else { return mode }
        if let opening = openRequest {
            guard !opening.task.isEmpty, !ApplicationRequest.requestsInput(opening.task) else { return mode }
            return mode.isBackground ? .follow : .watch
        }
        let request = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            request.contains(
                /^(?:(?:请)?(?:帮我)?(?:持续|一直|只|仅)?(?:观察|盯着|留意|监控|关注|查看|看看|看一下)|(?i:(?:please )?(?:watch|monitor|check|keep an eye on)\b))/
            ), !ApplicationRequest.requestsInput(request)
        else { return mode }
        return mode.isBackground ? .follow : .watch
    }

    func useStartMode() {
        mode = startMode
    }

    var hint: String {
        if let request = openRequest {
            guard request.validName else { return "请用应用名称，不能打开网址或文件路径。" }
            let first =
                mode.isBackground
                ? "在后台连接「\(request.name)」，不会切换前台或启动新应用。"
                : "将切到「\(request.name)」，未运行时会打开本机已安装的应用。"
            if request.task.isEmpty { return first + "没有后续要求，不读取内容。" }
            return first + (startMode.acts ? "随后只向确认的窗口发送操作。" : "随后只读观察，看不全时继续等待。")
        }
        if startMode != mode {
            let scopeHint = scope == .desktop ? "如只看一个应用，请从「整个桌面」选中它。" : ""
            return "这条指令像是持续观察。切换后只回文字，提醒后会继续观察。" + scopeHint
        }
        return switch (scope, mode) {
        case (.desktop, .watch): "查看所有显示器当前可见的内容。被遮挡的任务请用后台观察。"
        case (.desktop, .follow): "按任务中的应用名读取被遮挡的窗口。没有匹配时会读取当前空间前 8 个窗口。"
        case (_, .watch): "仅在目标位于前台时读取。切到别的应用后等待，切回来自动继续。"
        case (_, .follow): "其他应用可以留在前台。目标被遮挡时继续读取，不会把它切到前台。"
        case (_, .drive): "目标窗口必须在最前面。移动鼠标或打字会暂停操作。"
        case (_, .background): "只向指定目标发送方向键或按导航按钮，操作该应用时自动暂停。"
        }
    }

    var applications: [Target] {
        var seen: Set<pid_t> = []
        return targets.filter { seen.insert($0.pid).inserted }
    }

    var readsDesktop: Bool { scope == .desktop && openRequest == nil && !mode.isBackground }
    var needsScreen: Bool { reading == .visual || readsDesktop }

    var permissionHint: String? {
        if let request = openRequest {
            if !request.validName { return "请填写要打开的应用名称。" }
            if request.task.isEmpty { return nil }
        }
        if readsDesktop && reading == .ax {
            return "仅 AX 需要指定应用。要看整个桌面，请选择自动或图文。"
        }
        if needsScreen && !canReadPixels { return "需要屏幕录制权限，才能查看当前画面。" }
        if (reading == .ax || startMode.acts) && !canReadAX { return "请先允许辅助功能，以便核对窗口和控件。" }
        if startMode.acts && !canInterrupt { return "需要输入监控权限，确保你能随时接管。" }
        if !canReadAX && !canReadPixels { return "请先启用辅助功能或屏幕录制。" }
        return nil
    }

    var actionTitle: String {
        if let request = openRequest {
            let verb = mode.isBackground ? "连接" : "打开"
            if request.task.isEmpty { return verb + "应用" }
            return verb + (startMode.acts ? "并操作（实验性）" : "并开始只读观察")
        }
        if monitor.session.status == .paused {
            return mode.acts ? "继续" + mode.rawValue + "（实验性）" : "继续观察"
        }
        if startMode != mode { return "改用" + startMode.rawValue + "并开始" }
        if mode.acts { return "开始" + mode.rawValue + "（实验性）" }
        return "开始观察"
    }

    var targetLabel: String { monitor.sample?.window ?? scope.label }
    var ready: Bool {
        !opening && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && openRequest?.validName != false
    }

    var status: (String, Color) {
        if opening { return (candidates.isEmpty ? "启动中" : "待选择", .orange) }
        return switch monitor.session.status {
        case .stopped:
            (monitor.lastNotice != nil ? "已结束" : idleStatus, idleStatus == "未启动" ? .orange : .secondary)
        case .paused: ("已暂停", .orange)
        case .waiting: (monitor.catchUpStatus?.label ?? (reading == .automatic ? "准备识别" : "正在读取"), .orange)
        case .analyzing:
            if monitor.reviewing {
                (monitor.checkingLayer == .screen ? "正在快筛" : "正在复核", .dive)
            } else if monitor.draft != nil {
                ("正在输出", .dive)
            } else if let status = monitor.catchUpStatus {
                (status.label, .dive)
            } else if monitor.sample?.observation.images.isEmpty == false {
                ("正在读图", .dive)
            } else {
                ("正在分析", .dive)
            }
        case .observing, .unchanged:
            if monitor.waitingDetail != nil {
                ("等待新内容", .orange)
            } else if monitor.sample?.observation.localStatus != nil || monitor.lastNotice?.kind == .waiting {
                ("等待目标", .orange)
            } else {
                (mode.acts ? "实验操作中" : "观察中", mode.acts ? .operation : .green)
            }
        case .offline: ("模型暂不可用", .orange)
        case .unreadable: ("读取暂停", .red)
        }
    }

    func refresh() {
        canReadAX = Permissions.permitsAX(selected)
        canReadPixels = Permissions.screen
        canInterrupt = Permissions.inputMonitoring
        canPost = Permissions.keyboard
        targets = Target.windows()
    }

    func select(_ scope: Scope) {
        guard scope != self.scope else { return }
        monitor.stop()
        showsTurns = false
        followUp = ""
        self.scope = scope
        canReadAX = Permissions.permitsAX(selected)
        issue = ""
    }

    private func editing() {
        cancelOpening()
        idleStatus = "待命"
        issue = ""
        if monitor.active { monitor.pause() }
    }

    func cancelCheck() {
        if let testingLayer { results[testingLayer] = nil }
        testingLayer = nil
        if checking { connection = "" }
        checkTask?.cancel()
        checkTask = nil
    }

    static let testClaim = DecisionInput(task: "核对连接状态", evidence: "连接状态：已断开", answer: "当前已连接。")
    static let testPrompt = Prompt(system: "仅返回给定的校验词。", input: "PINE")

    func checkDecision(_ layer: DecisionLayer) {
        guard layer != .script, !monitor.active, !checking else { return }
        testingLayer = layer
        results[layer] = "正在测试虚构的矛盾样例…"
        checkTask = Task {
            defer {
                if !Task.isCancelled {
                    checkTask = nil
                    testingLayer = nil
                }
            }
            do {
                let start = ProcessInfo.processInfo.systemUptime
                let verdict = try await judge(layer)(Self.testClaim)
                try Task.checkCancellation()
                let time = String(format: "%.2f 秒", ProcessInfo.processInfo.systemUptime - start)
                let expected: Review = layer == .screen ? .escalate : .contradicted
                let pass = layer == .screen ? "样例通过 · 已标记疑点" : "样例通过 · 已识别矛盾"
                results[layer] = (verdict == expected ? pass : "未通过 · " + verdict.label) + " · " + time
            } catch {
                if !Task.isCancelled { results[layer] = layer.failureMessage(error) }
            }
        }
    }

    func checkGroup() {
        guard !monitor.active, !checking else { return }
        connection = "正在用固定样例测试 Magpie…"
        checkTask = Task {
            defer { if !Task.isCancelled { checkTask = nil } }
            do {
                let result = try await ModelClient.testMagpieSample()
                try Task.checkCancellation()
                connection = result == .contradicted ? "Magpie 已识别样例中的矛盾。" : "分组已响应，样例未通过。"
            } catch {
                if !Task.isCancelled { connection = "分组测试失败，请检查 Magpie 和 group/jev。" }
            }
        }
    }

    func checkModel() {
        guard !monitor.active, !checking else { return }
        connection = "正在测试一条示例任务…"
        checkTask = Task {
            defer { if !Task.isCancelled { checkTask = nil } }
            do {
                try Task.checkCancellation()
                let endpoint = try Endpoint(address, model: model)
                let client = ModelClient(endpoint: endpoint, settings: modelSettings)
                let response = try await client.run(Self.testPrompt)
                try Task.checkCancellation()
                guard response.text.trimmingCharacters(in: .whitespacesAndNewlines) == Self.testPrompt.input else {
                    throw ModelError.invalidReply
                }
                let first = response.firstToken.map { String(format: "首字 %.2f 秒", $0) } ?? "已收到回答"
                connection =
                    "收到 " + response.text + " · " + first + " · "
                    + (response.reasoningTokens.map { "思考 \($0) token" } ?? "未返回思考用量")
                if !Task.isCancelled { save() }
            } catch {
                if !Task.isCancelled { connection = ModelError.message(for: error) }
            }
        }
    }

    private func save() {
        #if DEBUG
        if CommandLine.arguments.contains("--render-previews") { return }
        #endif
        if let data = try? JSONEncoder().encode(decisions) {
            defaults.set(data, forKey: "decisionSettings")
        }
        if let data = try? JSONEncoder().encode(modelSettings) {
            defaults.set(data, forKey: "modelSettings")
        }
        guard validModel else { return }
        defaults.set(address, forKey: "address")
        defaults.set(model, forKey: "model")
    }

    private func judge(_ layer: DecisionLayer) throws -> Reviewer {
        let route = layer == .screen ? decisions.screen : decisions.review
        let client = try ModelClient(endpoint: route.endpoint(), settings: route.generation) { [weak monitor] in
            monitor?.received($0)
        }
        return { input in try await client.decide(input, api: route.api, layer: layer) }
    }

    func cancelOpening() {
        openingTask?.cancel()
        openingTask = nil
        openingText = ""
        candidates = []
    }

    func start() {
        guard !showsWelcome, ready, !checking, !monitor.active, availableModes.contains(mode) else { return }
        if let request = openRequest {
            open(request)
            return
        }
        useStartMode()
        startSession(prompt)
    }

    func choose(_ choice: ApplicationChoice) {
        guard let request = openRequest, let selected = candidates.first(where: { $0.id == choice.id }) else {
            return
        }
        open(request, choice: selected)
    }

    private func open(_ request: ApplicationRequest, choice: ApplicationChoice? = nil) {
        guard experimentalControls, mode.acts else { return }
        monitor.stop()
        cancelOpening()
        guard !Permissions.locked else {
            idleStatus = "未启动"
            issue = CaptureProblem.locked.localizedDescription
            return
        }
        issue = ""
        let front = !mode.isBackground
        let next = startMode
        openingText = "正在查找「\(request.name)」…"
        openingTask = Task {
            do {
                let selected: ApplicationChoice
                if let choice {
                    selected = choice
                } else {
                    let matches = try await request.candidates(front: front)
                    try Task.checkCancellation()
                    guard matches.count == 1, let only = matches.first else {
                        candidates = matches
                        openingText = "找到多个「\(request.name)」，请选择本次要使用的应用。"
                        openingTask = nil
                        return
                    }
                    selected = only
                }
                openingText = front ? "正在打开「\(request.name)」…" : "正在连接「\(request.name)」…"
                let target = try await selected.connect(for: next, needsWindow: !request.task.isEmpty)
                try Task.checkCancellation()
                openingTask = nil
                openingText = ""
                guard let target else {
                    idleStatus = front ? "已打开" : "已连接"
                    return
                }
                scope = .application(target)
                mode = next
                prompt = request.task
                startSession(request.task)
            } catch {
                guard !Task.isCancelled else { return }
                openingTask = nil
                openingText = ""
                idleStatus = "未启动"
                issue = error.localizedDescription
            }
        }
    }

    private func startSession(_ instruction: String) {
        idleStatus = "未启动"
        do {
            let endpoint = try Endpoint(address, model: model)
            guard !Permissions.locked else { throw CaptureProblem.locked }
            refresh()
            if let permissionHint {
                page = .access
                issue = permissionHint
                settings = true
                return
            }
            issue = ""
            save()
            let client = ModelClient(endpoint: endpoint, settings: modelSettings) { [weak monitor] event in
                monitor?.received(event)
            }
            let mission = Mission(instruction.trimmingCharacters(in: .whitespacesAndNewlines), feedback: feedback)
            let scriptEnabled = decisions.scriptEnabled
            let screener: Reviewer?
            let reviewer: Reviewer?
            do {
                screener = decisions.screen.enabled ? try judge(.screen) : nil
                reviewer = decisions.review.enabled ? try judge(.review) : nil
            } catch {
                page = .defense
                let layer = decisions.screen.enabled && (try? decisions.screen.endpoint()) == nil ? "快筛" : "复核"
                issue = "请补全\(layer)接口和模型名，或关闭该层。"
                settings = true
                return
            }
            if mode.acts {
                try monitor.startControl(
                    mission, scope: scope, mode: mode, reading: reading, client: client,
                    scriptEnabled: scriptEnabled, screen: screener, review: reviewer)
            } else {
                let source = ScopeReader(scope, mode: mode, reading: reading, instruction: instruction)
                monitor.start(
                    mission, source: source, target: scope.label,
                    resume: monitor.session.status == .paused, scriptEnabled: scriptEnabled,
                    imageSource: decisions.sharedImageEndpoint(for: endpoint), screen: screener,
                    review: reviewer
                ) { job, update in
                    let prompt = job.observationPrompt(
                        markFindings: scriptEnabled || screener != nil || reviewer != nil)
                    #if DEBUG
                    if CommandLine.arguments.contains("--check-observation") {
                        print(
                            "request chars", prompt.input.count, "changes", job.changes.count, "evidence",
                            job.evidence.count)
                    }
                    #endif
                    return try await client.run(prompt, onText: update)
                }
            }
            didStart()
        } catch {
            page = error is ModelError ? .model : .access
            issue = error.localizedDescription
            settings = error is ModelError || (error as? ActionError) == .permission
        }
    }

    func stop() {
        idleStatus = opening || monitor.active || monitor.session.status == .paused ? "已停止" : "待命"
        cancelOpening()
        keepControl = false
        monitor.stop()
        showsTurns = false
        followUp = ""
        issue = ""
    }
}
