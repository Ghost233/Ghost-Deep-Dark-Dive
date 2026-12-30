import DiveCore
import DiveMac
import SwiftUI

enum ReplyMode: String, CaseIterable {
    case automatic = "跟随提示词"
    case continuous = "持续输出"
    case events = "仅命中时提醒"
}

enum SettingsPage: String, CaseIterable {
    case brain = "主脑"
    case model = "模型配置"
    case defense = "任务防护"
    case access = "读取与权限"
}

@MainActor @Observable
final class Desk {
    let monitor = Monitor(keepTurnsAfterStop: true)
    var targets: [Target] = []
    private var openingTask: Task<Void, Never>?
    private(set) var planningHTTP: HTTPActivity?
    private var pendingPlan: TaskPlan?
    private var activeApplications: [Target] = []
    private(set) var openingText = ""
    private(set) var candidates: [ApplicationChoice] = []
    private(set) var idleStatus = "待命"
    var opening: Bool { !openingText.isEmpty }
    private var revisingTask = false

    var showRunningTask: Bool {
        (opening && revisingTask) || awaitingInstruction || (monitor.active && !monitor.session.messages.isEmpty)
    }

    var pendingStatus: String? {
        if opening { return candidates.isEmpty ? openingText : nil }
        guard monitor.confirmation == nil, monitor.active, monitor.session.status == .analyzing,
            !monitor.reviewing,
            monitor.draft == nil, monitor.session.partial.isEmpty
        else { return nil }
        if let http = monitor.http, !http.running || http.layer != nil { return nil }
        return "主脑思考中"
    }

    var scope: Scope = .desktop {
        didSet {
            if oldValue != scope {
                activeApplications = []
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
    // Keep the user's selection as the ceiling for future instructions. Each
    // plan can use less authority without rewriting the selection.
    private var readingMode: RunMode { mode.isBackground ? .follow : .watch }
    var currentMode: RunMode {
        monitor.active && monitor.operationWindow == nil ? readingMode : mode
    }
    var readingInControlMode: Bool { mode.acts && !currentMode.acts }
    var awaitingInstruction: Bool {
        mode.acts && !monitor.active && monitor.session.status == .paused && monitor.lastNotice?.kind == .summary
    }
    var canEditSession: Bool { monitor.active || awaitingInstruction }
    var modeLabel: String {
        if readingInControlMode { return mode.rawValue + " · 本轮只读" }
        return mode.acts ? mode.rawValue + "（实验性）" : mode.rawValue
    }
    var selected: Target? { scope.target }
    var prompt = "" {
        didSet {
            guard oldValue != prompt else { return }
            if monitor.session.mission?.instruction != prompt {
                if monitor.session.status == .paused { stop() } else { editing() }
            }
            if !prompt.isEmpty && reading == .automatic && canReadPixels { VisionReader.prepare() }
        }
    }
    var followUp = ""
    var replyMode = ReplyMode.automatic { didSet { if oldValue != replyMode { editing() } } }
    var reading = ReadMode.automatic { didSet { if oldValue != reading { editing() } } }
    var capture = CaptureOptions() { didSet { if oldValue != capture { editing() } } }
    var settings = false {
        didSet {
            if oldValue && !settings {
                scriptPage = nil
                cancelCheck()
                save()
            }
        }
    }
    var page = SettingsPage.brain {
        didSet {
            if oldValue != page {
                cancelCheck()
                if page != .model { editingProfile = nil }
                connection = ""
                issue = ""
            }
        }
    }
    var models: ModelLibrary {
        didSet {
            guard models != oldValue else { return }
            for item in models.profiles {
                guard let old = oldValue.profiles.first(where: { $0.id == item.id }) else { continue }
                if item.address != old.address {
                    access.edit(item.id, value: "")
                } else if item.model != old.model || item.api != old.api {
                    access.revoke(item.id)
                }
            }
            editing()
            cancelCheck()
            results = [:]
            connection = ""
        }
    }
    var editingProfile: String? {
        didSet {
            guard editingProfile != oldValue else { return }
            cancelCheck()
            connection = ""
            issue = ""
        }
    }
    var address: String {
        get { models[.main].address }
        set { models[.main].address = newValue }
    }
    var model: String {
        get { models[.main].model }
        set { models[.main].model = newValue }
    }
    var modelSettings: ModelSettings {
        get { models[.main].generation }
        set { models[.main].generation = newValue }
    }
    var connection = ""
    var results = [DecisionLayer: String]()
    private(set) var testingLayer: DecisionLayer?
    private var checkTask: Task<Void, Never>?
    var checking: Bool { checkTask != nil || !access.saving.isEmpty }
    var issue = ""
    var canReadAX = false
    var canReadPixels = false
    var canInterrupt = false
    var canPost = false
    var scriptPage: ScriptPage?
    var showsTurns = false
    var showsModel = true
    var showLive: () -> Void = {}
    var editLive: (Bool) -> Void = { _ in }
    var resetPosition: () -> Void = {}
    var hide: () -> Void = {}
    var reveal: () -> Void = {}
    var quit: () -> Void = {}

    private let defaults: UserDefaults
    let access: ModelAccess
    var showsWelcome = false

    init(defaults: UserDefaults = .standard, keychain: ModelKeychain = ModelKeychain()) {
        self.defaults = defaults
        access = ModelAccess(defaults: defaults, keychain: keychain)
        capture =
            defaults.data(forKey: "captureOptions")
            .flatMap { try? JSONDecoder().decode(CaptureOptions.self, from: $0) } ?? .init()
        models = ModelLibrary(defaults: defaults)
    }

    func showWelcomeIfNeeded() {
        showsWelcome = !defaults.bool(forKey: "welcomeCompleted")
    }

    var validModel: Bool { (try? Endpoint(address, model: model)) != nil }

    func profile(_ id: String) -> ModelProfile? {
        models.profiles.first { $0.id == id }
    }

    func configure(_ id: String) {
        editingProfile = id
        page = .model
        settings = true
    }

    func requiresConfirmation(_ config: ModelProfile) -> Bool {
        guard let endpoint = try? config.endpoint() else { return false }
        return config.api != .chat || endpoint != (try? Endpoint())
    }

    func confirmed(_ id: String) -> Bool {
        guard let config = profile(id), let endpoint = try? config.endpoint() else { return false }
        return !requiresConfirmation(config) || access.approved(id, endpoint: endpoint, api: config.api)
    }

    func confirm(_ id: String, allowed: Bool) {
        guard let config = profile(id), let endpoint = try? config.endpoint() else { return }
        editing()
        cancelCheck()
        access.approve(id, endpoint: allowed ? endpoint : nil, api: config.api)
    }

    func editKey(_ id: String, value: String) {
        guard let config = profile(id), access.draft(id) != value else { return }
        editing()
        cancelCheck()
        connection = ""
        results = [:]
        access.edit(id, value: value, base: try? Endpoint(config.address).base)
    }

    func saveKey(_ id: String, remove: Bool) async {
        guard let address = profile(id)?.address, let base = try? Endpoint(address).base else { return }
        let draft = access.draft(id)
        editing()
        cancelCheck()
        do {
            try await access.save(id, base: base, remove: remove)
            guard profile(id)?.address == address, draft == access.draft(id) else { return }
            if remove { access.revoke(id) }
            access.clearDraft(id)
            connection = ""
            results = [:]
            save()
        } catch {
            issue = ModelError.message(for: error)
        }
    }

    func removeProfile(_ id: String) async {
        guard !checking, models.roles(using: id).isEmpty else { return }
        do {
            try await access.forget(id)
            models.remove(id)
            editingProfile = nil
            save()
        } catch {
            issue = ModelError.message(for: error)
        }
    }

    // Check every enabled destination before planning, warming a capture or
    // opening a target. Synthetic tests and catalogue requests carry no task.
    private func authorizedConnections() -> [(ModelRole, Endpoint)]? {
        var destinations: [(ModelRole, Endpoint)] = []
        for role in ModelRole.allCases {
            let config = models[role]
            guard models.enabled(role) else { continue }
            guard let endpoint = try? config.endpoint(), confirmed(config.id) else {
                let reason =
                    (try? config.endpoint()) == nil
                    ? "请检查\(role.label)的本机接口和模型名。"
                    : "请先确认\(role.label)的接口和模型可以接收任务内容。"
                showConnectionIssue(role, reason)
                return nil
            }
            destinations.append((role, endpoint))
        }
        return destinations
    }

    private func showConnectionIssue(_ role: ModelRole, _ message: String) {
        configure(models[role].id)
        idleStatus = "未启动"
        issue = message
        reveal()
    }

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

    var feedback: Feedback? {
        switch replyMode {
        case .automatic: nil
        case .continuous: .continuous
        case .events: .events
        }
    }

    var deliveryHint: String {
        switch replyMode {
        case .automatic: "开始后由主脑判断"
        case .continuous: "有新内容时更新"
        case .events: "只提醒新事件"
        }
    }

    var canFollowUp: Bool {
        canEditSession && !opening && monitor.confirmation == nil
            && !followUp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func sendFollowUp() {
        guard canFollowUp, !Permissions.locked, let current = monitor.session.mission else { return }
        let goal = current.instruction + "\n" + followUp
        monitor.beginRevision()
        plan(goal, revising: true)
    }

    var hint: String {
        switch (scope, mode) {
        case (.desktop, .watch): "主脑根据要求确定范围。没有指定目标时，只看桌面可见内容。"
        case (.desktop, .follow): "整个桌面只看可见画面。要看被遮挡的内容，请指定应用或窗口。"
        case (.desktop, .drive): "明确要求打开应用时可启动或切换。只需查看时只读，可继续输入指令。"
        case (.desktop, .background): "只连接运行中的应用，不切到前台。先按指令读取，明确要求操作后再动手。"
        case (_, .watch): "仅在目标位于前台时读取。切到别的应用后等待，切回来自动继续。"
        case (_, .follow): "其他应用可以留在前台。目标被遮挡时继续读取，不会把它切到前台。"
        case (_, .drive): "可随时补充指令。操作时目标窗口须在最前面，移动鼠标或打字可接管。"
        case (_, .background): "可先读后操作。仅在目标处于后台时操作，切回目标应用即暂停。"
        }
    }

    var applications: [Target] {
        var seen: Set<pid_t> = []
        return targets.filter { seen.insert($0.pid).inserted }
    }

    private func readsDesktop(in mode: RunMode) -> Bool {
        scope == .desktop && (!mode.isBackground || (!mode.acts && activeApplications.isEmpty))
    }
    var readsDesktop: Bool { readsDesktop(in: currentMode) }
    var needsScreen: Bool { reading == .visual || (readsDesktop && !currentMode.acts) }

    var permissionHint: String? { permissionHint(for: currentMode) }

    private func permissionHint(for mode: RunMode) -> String? {
        let readsDesktop = readsDesktop(in: mode)
        if readsDesktop && !mode.acts && reading == .ax {
            return "仅 AX 需要指定应用。要看整个桌面，请选择自动或图文。"
        }
        if (reading == .visual || (readsDesktop && !mode.acts)) && !canReadPixels {
            return "需要屏幕录制权限，才能查看当前画面。"
        }
        if (reading == .ax || mode.acts) && !canReadAX { return "请先允许辅助功能，以便核对窗口和控件。" }
        if mode.acts && !canInterrupt { return "需要输入监控权限，确保你能随时接管。" }
        if !canReadAX && !canReadPixels { return "请先启用辅助功能或屏幕录制。" }
        return nil
    }

    var actionTitle: String {
        if monitor.session.status == .paused {
            return mode.acts ? "继续" + mode.rawValue + "（实验性）" : "继续观察"
        }
        if mode.acts { return "开始" + mode.rawValue + "（实验性）" }
        return "开始观察"
    }

    var targetLabel: String {
        monitor.operationWindow ?? monitor.sample?.window
            ?? (activeApplications.isEmpty ? scope.label : activeApplications.map(\.app).joined(separator: "、"))
    }
    var ready: Bool {
        !opening && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var status: (String, Color) {
        if monitor.confirmation != nil { return ("待确认", .orange) }
        if opening { return (candidates.isEmpty ? "启动中" : "待选择", .orange) }
        if awaitingInstruction { return ("等待指令", .secondary) }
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
                (currentMode.acts ? "实验操作中" : "观察中", currentMode.acts ? .operation : .green)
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
        monitor.stop(reason: "已切换观察目标，旧目标的回答已撤销。")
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
                let role: ModelRole = layer == .screen ? .screen : .review
                let config = models[role]
                let endpoint = try config.endpoint()
                let key = try await access.resolve(config.id, base: endpoint.base)
                try Task.checkCancellation()
                let client = ModelClient(endpoint: endpoint, settings: config.generation, apiKey: key)
                let verdict = try await client.decide(Self.testClaim, api: config.api, layer: layer)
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

    func checkModel(profile: ModelProfile? = nil) {
        guard !monitor.active, !checking else { return }
        let config = profile ?? models[.main]
        connection = "正在测试一条示例任务…"
        checkTask = Task {
            defer { if !Task.isCancelled { checkTask = nil } }
            do {
                try Task.checkCancellation()
                let endpoint = try config.endpoint()
                let key = try await access.resolve(config.id, base: endpoint.base)
                try Task.checkCancellation()
                let client = ModelClient(endpoint: endpoint, settings: config.generation, apiKey: key)
                if config.api == .jev {
                    let verdict = try await client.decide(Self.testClaim, api: .jev)
                    try Task.checkCancellation()
                    connection = verdict == .contradicted ? "样例通过 · 已识别矛盾" : "接口已响应，样例未通过。"
                    return
                }
                let response = try await client.run(Self.testPrompt)
                try Task.checkCancellation()
                guard response.text.trimmingCharacters(in: .whitespacesAndNewlines) == Self.testPrompt.input else {
                    connection = "接口已响应，但模型未原样返回校验词 \(Self.testPrompt.input)。"
                    return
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
        // A pasted URL can contain credentials in userinfo or a query. Never
        // save an invalid address, and don't substitute another destination.
        var saved = models
        for i in saved.profiles.indices where (try? Endpoint(saved.profiles[i].address)) == nil {
            saved.profiles[i].address = ""
        }
        if let data = try? JSONEncoder().encode(saved) {
            defaults.set(data, forKey: "modelLibrary")
        }
        if let data = try? JSONEncoder().encode(capture) {
            defaults.set(data, forKey: "captureOptions")
        }
    }

    func cancelOpening() {
        if opening && revisingTask && monitor.active { monitor.pause() }
        openingTask?.cancel()
        planningHTTP = nil
        openingTask = nil
        pendingPlan = nil
        openingText = ""
        candidates = []
    }

    func start() {
        guard !showsWelcome, ready, !checking, !monitor.active, availableModes.contains(mode) else { return }
        plan(prompt, revising: false)
    }

    func waitForStart() async {
        await openingTask?.value
    }

    private func plan(_ instruction: String, revising: Bool) {
        guard let destinations = authorizedConnections() else { return }
        let desktop = scope == .desktop && !revising
        let front = desktop ? Target.windows().first : nil
        beginOpening("主脑思考中", revising: revising) {
            await self.monitor.finishCancelledRequest()
            try Task.checkCancellation()
            for (role, target) in destinations {
                do {
                    _ = try await self.access.resolve(self.models[role].id, base: target.base)
                } catch {
                    try Task.checkCancellation()
                    self.showConnectionIssue(role, role.label + " · " + ModelError.message(for: error))
                    return
                }
                try Task.checkCancellation()
            }
            let endpoint = try Endpoint(self.address, model: self.model)
            let client = try ModelClient(
                endpoint: endpoint, settings: self.modelSettings,
                apiKey: self.access.key(self.models[.main].id, base: endpoint.base)
            ) { event in
                if !Task.isCancelled, self.opening { self.planningHTTP = event }
            }
            // Only a scope explicitly selected before Start can be opened during planning.
            let prepared =
                !revising && self.selected != nil && !self.mode.acts && self.reading != .ax && Permissions.screen
                ? ScopeReader(self.scope, mode: self.mode, reading: self.reading, options: self.capture) : nil
            var adopted = false
            defer {
                if let prepared, !adopted { Task { await prepared.stop() } }
            }
            async let warm: Void? = prepared?.prepare()
            let catalog =
                desktop ? try await ApplicationCatalog.snapshot(includeInstalled: self.mode == .drive) : nil
            try Task.checkCancellation()
            let plan = try await client.plan(
                instruction, applications: catalog?.names, control: self.mode.acts,
                manualContinuous: self.replyMode == .continuous)
            _ = try await warm
            try Task.checkCancellation()
            guard !Permissions.locked else { throw CaptureProblem.locked }
            if revising {
                guard self.monitor.session.status == .paused else { return }
                if self.monitor.active && !(self.mode.acts && plan.controls) {
                    self.monitor.revise(plan.mission(instruction, override: self.feedback))
                    self.prompt = instruction
                    self.followUp = ""
                } else {
                    if self.monitor.active { self.monitor.pause() }
                    self.beginSession(
                        plan, instruction: instruction, scope: self.scope, applications: self.activeApplications)
                }
                return
            }
            guard let catalog else {
                self.beginSession(
                    plan, instruction: instruction, scope: self.scope, applications: self.activeApplications,
                    prepared: prepared)
                adopted = self.monitor.active
                return
            }
            let route = plan.route
            if route.apps == ["desktop"] {
                if plan.controls, self.mode == .drive, let front, front == Target.windows().first {
                    self.beginSession(plan, instruction: instruction, scope: .window(front))
                    return
                }
                guard !route.controls, !route.opens else { throw ActionError.question("请先确认要操作的应用或窗口。") }
                self.beginSession(plan, instruction: instruction, scope: .desktop)
                return
            }
            if route.apps == ["current"] {
                guard let front, front == Target.windows().first else { throw ActionError.changed }
                self.beginSession(plan, instruction: instruction, scope: .window(front))
                return
            }
            let activate = self.mode == .drive && route.opens
            if route.apps.count > 1 && self.mode == .drive && plan.controls, let first = route.apps.first {
                let choices = try catalog.choices(for: first, allowLaunch: activate)
                guard choices.count == 1, let choice = choices.first else { throw ActionError.changed }
                try await self.connect(choice, plan: plan)
                return
            }
            if route.apps.count > 1 && (activate || plan.controls || route.mode == .openOnly) {
                throw ActionError.question("后台操作只连接一个应用。跨应用操作请使用前台操作。")
            }
            var targets: [Target] = []
            for name in route.apps {
                let matches = try catalog.choices(for: name, allowLaunch: activate)
                guard matches.count == 1, let only = matches.first else {
                    guard route.apps.count == 1 else { throw ActionError.question("存在同名应用，请先选择要看的应用。") }
                    self.pendingPlan = plan
                    self.candidates = matches
                    self.openingText = "找到多个「\(name)」，请选择本次要使用的应用。"
                    return
                }
                if route.apps.count == 1 {
                    try await self.connect(only, plan: plan)
                    return
                }
                guard let target = try await only.connect(for: self.mode, activate: false, needsWindow: true)
                else {
                    throw CaptureProblem.gone
                }
                targets.append(target)
            }
            try Task.checkCancellation()
            self.beginSession(plan, instruction: instruction, scope: .desktop, applications: targets)
        }
    }

    private func beginOpening(
        _ text: String, revising: Bool = false, work: @escaping @MainActor () async throws -> Void
    ) {
        cancelOpening()
        issue = ""
        revisingTask = revising
        openingText = text
        openingTask = Task {
            do {
                guard !Permissions.locked else { throw CaptureProblem.locked }
                try await work()
            } catch {
                guard !Task.isCancelled else { return }
                if revising && monitor.active { monitor.pause() }
                idleStatus = "未启动"
                issue =
                    error is ModelError || error is URLError
                    ? "主脑未能完成任务规划。" + ModelError.message(for: error) : error.localizedDescription
            }
            if !Task.isCancelled {
                openingTask = nil
                if candidates.isEmpty { openingText = "" }
            }
        }
    }

    func choose(_ choice: ApplicationChoice) {
        guard let plan = pendingPlan, let selected = candidates.first(where: { $0.id == choice.id }) else {
            return
        }
        beginOpening("正在确认目标…") { try await self.connect(selected, plan: plan) }
    }

    private func connect(_ choice: ApplicationChoice, plan: TaskPlan) async throws {
        let activate = mode == .drive && plan.route.opens
        let name = plan.route.apps[0]
        openingText = activate ? "正在打开「\(name)」…" : "正在连接「\(name)」…"
        if plan.route.mode == .openOnly && !mode.acts {
            throw ActionError.question("观察模式不会打开应用。")
        }
        let target = try await choice.connect(
            for: mode, activate: activate, needsWindow: plan.route.mode != .openOnly)
        try Task.checkCancellation()
        guard let target else {
            idleStatus = activate ? "已打开" : "已连接"
            return
        }
        if mode == .watch {
            beginSession(plan, instruction: prompt, scope: .desktop, applications: [target])
        } else {
            beginSession(plan, instruction: prompt, scope: .application(target))
        }
    }

    private func beginSession(
        _ plan: TaskPlan, instruction: String, scope: Scope, applications: [Target] = [],
        prepared: ScopeReader? = nil
    ) {
        guard !Task.isCancelled else { return }
        openingTask = nil
        openingText = ""
        self.scope = scope
        activeApplications = applications
        startSession(plan.mission(instruction, override: feedback), plan: plan, prepared: prepared)
        if monitor.active {
            prompt = instruction
            followUp = ""
        }
    }

    private func startSession(_ mission: Mission, plan: TaskPlan, prepared: ScopeReader?) {
        idleStatus = "未启动"
        let mode = plan.controls ? self.mode : readingMode
        do {
            let endpoint = try Endpoint(address, model: model)
            guard !Permissions.locked else { throw CaptureProblem.locked }
            refresh()
            if let permissionHint = permissionHint(for: mode) {
                page = .access
                issue = permissionHint
                settings = true
                return
            }
            issue = ""
            save()
            let client = try ModelClient(
                endpoint: endpoint, settings: modelSettings,
                apiKey: access.key(models[.main].id, base: endpoint.base)
            ) { [weak monitor] event in
                monitor?.received(event)
            }
            let scriptEnabled = models.scriptEnabled
            var imageSource = models.sharedImageEndpoint(for: endpoint)
            func judge(_ layer: DecisionLayer) throws -> Reviewer {
                let role: ModelRole = layer == .screen ? .screen : .review
                let config = models[role]
                let destination = try config.endpoint()
                let decision = try ModelClient(
                    endpoint: destination, settings: config.generation,
                    apiKey: access.key(config.id, base: destination.base)
                ) { [weak monitor] in monitor?.received($0) }
                if !client.hasSameAccess(as: decision) { imageSource = nil }
                return { input in try await decision.decide(input, api: config.api, layer: layer) }
            }
            let screener: Reviewer?
            let reviewer: Reviewer?
            do {
                screener = models.screenEnabled ? try judge(.screen) : nil
                reviewer = models.reviewEnabled ? try judge(.review) : nil
            } catch {
                let role: ModelRole =
                    models.screenEnabled && (try? models[.screen].endpoint()) == nil ? .screen : .review
                configure(models[role].id)
                issue = "请补全\(role.label)接口和模型名，或关闭该层。"
                settings = true
                return
            }
            if mode.acts {
                try monitor.startControl(
                    mission, scope: scope, mode: mode, reading: reading, client: client,
                    scriptEnabled: scriptEnabled, screen: screener, review: reviewer,
                    interaction: plan.interaction, imageSource: imageSource,
                    amendment: revisingTask ? followUp : nil)
            } else {
                let source =
                    prepared
                    ?? ScopeReader(
                        scope, mode: mode, reading: reading, applications: activeApplications,
                        listOverview: plan.preferences.listOverview, options: capture)
                monitor.start(
                    mission, source: source, target: scope.label,
                    resume: monitor.session.status == .paused, scriptEnabled: scriptEnabled,
                    imageSource: imageSource, screen: screener,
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
        } catch {
            page = error is ModelError ? .model : .access
            issue = error.localizedDescription
            settings = error is ModelError || (error as? ActionError) == .permission
        }
    }

    func stop() {
        idleStatus = opening || monitor.active || monitor.session.status == .paused ? "已停止" : "待命"
        cancelOpening()
        activeApplications = []
        monitor.stop()
        showsTurns = false
        followUp = ""
        issue = ""
    }
}
