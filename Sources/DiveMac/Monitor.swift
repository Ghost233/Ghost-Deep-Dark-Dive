import DiveCore
import Foundation
import Observation

package struct Notice: Identifiable, Sendable {
    package enum Kind: Sendable { case streaming, summary, event, unchanged, waiting, problem }
    package let id: UUID
    package let window: String
    package let kind: Kind
    package let body: String
    package let time: Date
    package let captureTime: Date?
    package let review: Review?
    package let following: Bool
    package let separateSampleLabel: Bool

    package init(
        id: UUID = UUID(), window: String, kind: Kind, body: String, captureTime: Date? = nil,
        review: Review? = nil, following: Bool = false, separateSampleLabel: Bool = false
    ) {
        self.id = id
        self.window = window
        self.kind = kind
        self.body = body
        time = Date()
        self.captureTime = captureTime
        self.review = review
        self.following = following
        self.separateSampleLabel = separateSampleLabel
    }
}

/// In-memory diagnostics. Never used as model context or automatically added to notifications.
package struct TurnRecord: Identifiable, Sendable {
    package enum Stage: String, Sendable {
        case model = "主脑生成"
        case sample = "取样核对"
        case proposal = "提议核对"
        case script = "内置脚本"
        case screen = "模型快筛"
        case review = "模型复核"
        case publish = "发布前核对"
    }

    package enum Outcome: String, Sendable {
        case published = "已发布"
        case sent = "已发出操作"
        case read = "已读取"
        case silent = "无需提醒"
        case discarded = "已过期"
        case blocked = "已拦截"
        case failed = "请求失败"
    }
    package let id: UUID
    package let number: Int
    package let sessionID: UUID
    package let target: String
    package let time = Date()
    package let sampledAt: Date
    package let sampleRevision: Int
    package internal(set) var finalRevision = 0
    package internal(set) var stage: Stage = .model
    package internal(set) var answer = ""
    package internal(set) var script = "未执行"
    package internal(set) var scriptChecks = [String]()
    package internal(set) var earlierCheck: String?
    package internal(set) var revalidated = false
    package internal(set) var textRecovery = false
    package internal(set) var pastSignal = false
    package internal(set) var retrospective = false
    package internal(set) var filtered = false
    package internal(set) var mainModel = ""
    package internal(set) var models = [DecisionLayer: String]()
    package internal(set) var imageChecks = Set<DecisionLayer>()
    package internal(set) var screen: Review?
    package internal(set) var screenEnabled = false
    package internal(set) var reviewEnabled = false
    package internal(set) var review: Review?
    package internal(set) var errors = [DecisionLayer: String]()
    package internal(set) var durations = [DecisionLayer: TimeInterval]()
    package internal(set) var outcome: Outcome = .silent
    package internal(set) var reason: String?
    package internal(set) var result = ""
    package internal(set) var firstToken: TimeInterval?
    package internal(set) var duration: TimeInterval?

    mutating func narrow(to kept: String, because reason: String) {
        var notes = [reason]
        if script != "未执行" && !reason.contains(script) { notes.append("脚本 · " + script) }
        notes += scriptChecks
        for (layer, decision) in [(DecisionLayer.screen, screen), (.review, review)] {
            guard let detail = errors[layer] ?? decision?.rawValue else { continue }
            let latency = durations[layer].map { String(format: "%.2f s", $0) }
            let image = imageChecks.contains(layer) ? "含画面" : nil
            notes.append(
                [layer.rawValue, models[layer], image, detail, latency].compactMap { $0 }.joined(separator: " · "))
        }
        notes.append("\n单独核对的内容\n" + kept)
        earlierCheck = notes.joined(separator: "\n")
        scriptChecks.removeAll()
        models.removeAll()
        durations.removeAll()
        errors.removeAll()
        imageChecks.removeAll()
        screen = nil
        review = nil
    }
}

package typealias Reviewer =
    @Sendable (DecisionInput) async throws -> Review

struct ProtectionStop: Error {
    let layer: DecisionLayer
    let reason: String
    let kind: DecisionInput.Kind
    var unconfirmedRow = false

    func message(pausing: Bool) -> String {
        let effect =
            switch kind {
            case .claim: "未发布结论"
            case .action: "未发送操作"
            case .completion: "未确认任务完成"
            }
        let next = layer == .script ? "未调用快筛和复核，" : ""
        let detail = reason.hasSuffix("。") ? reason : reason + "。"
        if !pausing {
            let skipped = layer == .script ? "未调用快筛和复核。" : ""
            return "\(layer.rawValue) · 本条未显示，继续观察\n\(detail)\(skipped)"
        }
        return "\(layer.rawValue)拦截 · 已暂停\n\(detail)\n\(next)\(effect)。请核对后再继续。"
    }
}

package typealias Infer =
    @Sendable (Analysis, @escaping @Sendable (String) async -> Void) async throws -> Inference

@Observable @MainActor
package final class Monitor {
    package private(set) var session = Session()
    package private(set) var sample: Sample?
    package private(set) var active = false
    package private(set) var http: HTTPActivity?
    package private(set) var round = 0
    package private(set) var firstToken: TimeInterval?
    package private(set) var duration: TimeInterval?
    package private(set) var computeDuration: TimeInterval?
    package private(set) var lastNotice: Notice?
    /// Only the primary response that reached the card, never a later review or silent turn.
    package private(set) var lastAnswer:
        (id: UUID, at: TimeInterval, prefill: TimeInterval?, decode: TimeInterval?)?
    package private(set) var draft: Notice?
    package var show: (Notice) -> Void = { _ in }
    package var dismiss: () -> Void = {}

    package private(set) var turns = [TurnRecord]()
    package var onTurn: ((TurnRecord) -> Void)?
    private var pendingTurn: TurnRecord?
    private var sequence = 0
    private var sessionID = UUID()
    private var boundTarget = ""
    private let keepTurnsAfterStop: Bool

    package func clearTurns() { turns.removeAll() }

    private func record(_ response: Inference, for job: Analysis) {
        guard pendingTurn?.id == job.id || (control != nil && session.isCurrent(job)) else { return }
        pendingTurn?.answer = response.original
        pendingTurn?.filtered = response.original != response.text && response.original.contains("<tool_call>")
        pendingTurn?.firstToken = response.firstToken
        pendingTurn?.duration = response.total
        firstToken = response.firstToken
        duration = response.total
        computeDuration = response.computeDuration
    }

    private func finishTurn(
        _ outcome: TurnRecord.Outcome, result: String = "", expired: Analysis? = nil, reason: String? = nil
    ) {
        guard var turn = pendingTurn else { return }
        pendingTurn = nil
        turn.outcome = outcome
        turn.finalRevision = session.revision
        turn.result = String(result.prefix(4096))
        if outcome == .discarded {
            if let expired, turn.sampleRevision != turn.finalRevision {
                let change = session.expiryReason(for: expired)
                let cause = reason ?? turn.reason
                turn.reason = [change, cause].compactMap { $0 }.joined(separator: "。")
            } else {
                turn.reason = reason ?? turn.reason ?? "请求已撤销，未发布本轮回答。"
            }
        }
        if outcome == .silent, turn.reason == nil {
            turn.reason = "没有需要再次提醒的新内容"
        }
        if outcome == .failed {
            turn.reason = result
        }
        turns.append(turn)
        onTurn?(turn)
    }

    package private(set) var toolProgress: String?
    package private(set) var confirmation: String?
    package private(set) var operationWindow: String?
    private var approval: CheckedContinuation<Bool, Never>?

    package func confirm(_ allowed: Bool) {
        confirmation = nil
        takeover?.confirming = false
        let pending = approval
        approval = nil
        pending?.resume(returning: allowed)
    }

    private func requestApproval(_ detail: String) async throws {
        guard active, control != nil, approval == nil else { throw ActionError.changed }
        confirmation = detail
        takeover?.confirming = true
        let allowed = await withCheckedContinuation { approval = $0 }
        try Task.checkCancellation()
        guard allowed else { throw ActionError.question("你已拒绝这一步，未执行。") }
    }
    package private(set) var checkingLayer: DecisionLayer?
    package var reviewing: Bool { checkingLayer != nil }
    package var firstAnswerStatus: String? {
        guard active, control == nil, lastAnswer == nil, let turn = turns.last, turn.sessionID == sessionID,
            turn.duration != nil
        else { return nil }
        let detail: String
        switch turn.outcome {
        case .discarded: detail = "画面已更新，未显示旧回答"
        case .blocked: detail = "未通过检查，可在逐轮回看中查看"
        case .silent, .published: detail = "暂无新提醒"
        default: return nil
        }
        return "第 \(turn.number) 轮已返回 · \(detail)"
    }

    /// A withheld reply is a session status, never a notification containing unverified content.
    package var waitingDetail: String? {
        guard active, control == nil, session.status == .observing || session.status == .unchanged,
            lastNotice?.kind != .summary, lastNotice?.kind != .event,
            let turn = turns.last, turn.sessionID == sessionID, turn.outcome == .blocked
        else { return nil }
        let reason = turn.errors.isEmpty ? "本轮结果未通过检查" : "本轮检查未完成"
        return "观察仍在进行。\(reason)，等待新的可读内容。可在逐轮回看里查看原因。"
    }

    package var catchUpStatus: (label: String, detail: String)? {
        guard active, control == nil, session.mission?.feedback == .continuous,
            session.status == .waiting || session.status == .analyzing
        else { return nil }
        if pendingTurn?.pastSignal == true {
            return ("核对提示", "单独核对此前短暂出现的提示，仍在读取最新内容。")
        }
        if pendingTurn?.retrospective == true {
            if turns.last?.sessionID != sessionID || turns.last?.outcome != .discarded {
                return session.hasNewerObservation
                    ? ("正在分析", "这次回答会标明取样时间，随后继续处理新画面。") : nil
            }
            return ("取样回顾", "内容持续更新，正在汇总这一段已读到的变化。")
        }
        if pendingTurn?.textRecovery == true {
            return ("核对文字", "画面仍在变化，先核对最新文字，再看新图。")
        }
        guard turns.count >= 2,
            turns.suffix(2).allSatisfy({
                $0.sessionID == sessionID && $0.outcome == .discarded && !$0.answer.isEmpty
            })
        else { return nil }
        return ("重新读取中", "前两次取样未能使用，详情可在「逐轮回看」查看。")
    }
    private var scriptEnabled = false
    private var imageSource: Endpoint?
    package private(set) var reviewDuration: TimeInterval?
    private var screener: Reviewer?
    private var reviewer: Reviewer?
    private var guarded: Bool { scriptEnabled || screener != nil || reviewer != nil }
    private var reviewCalls: [TimeInterval] = []
    private var calls: [TimeInterval] = []
    private var run = UUID()
    private var ticker: Task<Void, Never>?
    private var frameListener: Task<Void, Never>?
    private var framePending = false
    private var pendingResult: CheckedContinuation<Void, Never>?
    private var readTask: Task<Void, Never>? {
        didSet {
            // Retiring a read on pause or retarget must also release the result waiting
            // for it, even if the native capture does not respond to cancellation.
            if readTask == nil {
                pendingResult?.resume()
                pendingResult = nil
            }
        }
    }
    private var request: Task<Void, Never>?
    private var source: (any SampleSource)?
    private var control: ControlSession?
    private var takeover: OperationTakeover?
    private let pollInterval: TimeInterval = 1
    private var readAfter: TimeInterval = 0
    private var readStarted: TimeInterval = 0
    private var slowReads = 0
    private var targetName = ""
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    package init(keepTurnsAfterStop: Bool = false) {
        self.keepTurnsAfterStop = keepTurnsAfterStop
    }

    package func received(_ event: HTTPActivity) {
        guard active, !Task.isCancelled else { return }
        if event.phase == .sending {
            guard http?.id != event.id else { return }
            // Dispatch counted the first request. Count additional HTTP attempts in the same turn.
            if let layer = event.layer {
                if pendingTurn?.models[layer] != nil { reviewCalls.append(now) }
                pendingTurn?.models[layer] = event.model
            } else {
                if pendingTurn?.mainModel.isEmpty == false { calls.append(now) }
                round += 1
                pendingTurn?.mainModel = event.model
            }
        } else if http?.id != event.id {
            return
        }
        http = event
    }

    package func startControl(
        _ mission: Mission, scope: Scope, mode: RunMode, reading: ReadMode,
        client: ModelClient, scriptEnabled: Bool = false, screen: Reviewer? = nil, review: Reviewer? = nil,
        interaction: TaskPlan.Preferences.Interaction = .control, imageSource: Endpoint? = nil,
        amendment: String? = nil
    ) throws {
        let bound = try scope.boundForOperation(mode, windows: Target.windows())
        guard case .window(let target) = bound else { throw ActionError.changed }
        let instruction: String
        if let amendment, let earlier = session.mission?.instruction {
            instruction = """
                先前任务（仅供理解上下文，保留未被更改的限制，不重放之前的动作）
                \(earlier)
                本轮追加指令（本轮操作以此为准）
                \(amendment)
                """
        } else {
            instruction = mission.instruction
        }
        let run = try ControlSession(
            target: target, mode: mode, interaction: interaction, feedback: mission.feedback,
            reading: reading, instruction: instruction)
        let source = ScopeReader(bound, mode: mode, reading: reading)
        let keys = OperationTakeover(mode: mode) { [weak self] in self?.intervene($0) }
        try keys.listen(to: target.pid)
        start(
            Mission(
                mission.instruction, feedback: .events, attention: mission.attention, stopText: mission.stopText),
            source: source, target: bound.label, resume: session.status == .paused,
            scriptEnabled: scriptEnabled, imageSource: imageSource, screen: screen, review: review
        ) {
            [weak self] job, _ in
            return try await run.infer(
                job, client: client,
                valid: { [weak self] in self?.control === run && self?.session.isCurrent(job) == true },
                proposed: { [weak self] in self?.record($0, for: job) },
                recorded: { [weak self] outcome, message, continuing in
                    guard let self, self.control === run, self.session.isCurrent(job) else { return }
                    self.toolProgress = message
                    self.finishTurn(outcome, result: message)
                    if continuing { self.beginTurn(job) }
                },
                verify: { [weak self] step, candidate, verifiedButton, evidence, focus in
                    guard let self, self.session.isCurrent(job) else { throw ActionError.changed }
                    _ = try await self.verify(
                        job, candidate: candidate, action: step, verifiedButton: verifiedButton,
                        controlAuthorized: self.control != nil,
                        needsReview: step != nil || Analysis.needsCheck(candidate), controlEvidence: evidence,
                        focusedEvidence: focus)
                    guard self.session.isCurrent(job) else { throw ActionError.changed }
                })
        }
        control = run
        operationWindow = target.label
        run.approve = { [weak self] message in
            guard let self else { throw ActionError.changed }
            try await self.requestApproval(message)
        }
        run.changedWindow = { [weak self, weak run] target in
            guard let self, let run, self.control === run else { return }
            self.operationWindow = target.label
            self.boundTarget = target.label
            self.targetName = target.label
            guard self.sample?.observation.windowIDs != [target.id] else { return }
            if let old = self.source { Task { await old.stop() } }
            self.source = ScopeReader(.window(target), mode: mode, reading: reading)
            self.sample = nil
        }
        if interaction.browses {
            toolProgress = run.polling ? "将轮询符合条件的条目，正在读取列表" : "本次只核对一遍，正在读取列表"
        }
        takeover = keys
    }

    func intervene(_ signal: OperationTakeover.Signal) {
        switch signal {
        case .manual:
            endControl(.interrupted)
        case .activated:
            endControl(.question("目标应用已回到前台，后台操作已暂停。不会继续切换条目。"))
        case .pause:
            guard active else { return }
            cancelWork(keepShortcut: true)
            session.pause()
            post(.problem, "按下 Esc，操作已暂停。连续按两次 Esc 可强制终止。")
        case .stop:
            guard session.status == .paused else { return }
            stop()
            post(.summary, "已强制终止操作。")
        }
    }

    private func endControl(_ reason: ActionError) {
        guard control != nil else { return }
        pause()
        if case .finished = reason {
            post(.summary, reason.localizedDescription)
        } else {
            switch reason {
            case .question, .interrupted: post(.problem, reason.localizedDescription)
            default: post(.problem, "本机操作保护 · " + reason.localizedDescription + "\n任务已暂停，请核对后再继续。")
            }
        }
    }

    package var reviewCallsPerMinute: Int { reviewCalls.filter { now - $0 < 60 }.count }
    package var callsPerMinute: Int { calls.filter { now - $0 < 60 }.count + reviewCallsPerMinute }

    package func start(
        _ mission: Mission, source: any SampleSource,
        target: String = "", resume: Bool = false, scriptEnabled: Bool = false, imageSource: Endpoint? = nil,
        screen: Reviewer? = nil,
        review: Reviewer? = nil,
        infer: @escaping Infer
    ) {
        if resume && session.status == .paused {
            lastNotice = nil
            dismiss()
            session.revise(mission, at: now)
        } else {
            stop()
            session.start(mission, at: now)
            sessionID = UUID()
        }
        boundTarget = target
        targetName = target
        self.scriptEnabled = scriptEnabled
        self.imageSource = imageSource
        screener = screen
        reviewer = review
        self.source = source
        active = true
        readAfter = now
        slowReads = 0
        if let updates = source.updates {
            frameListener = Task { [weak self] in
                for await _ in updates {
                    guard let self, !Task.isCancelled, self.active else { return }
                    self.framePending = true
                    self.tick(infer)
                }
            }
        }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick(infer)
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    /// Observation can keep its capture stream. Retire the entire tool loop
    /// before re-planning, including any pending confirmation and held input.
    package func beginRevision() {
        guard active else { return }
        if control == nil {
            retireTurn("已提交新指令，旧指令的回答已撤销。")
        } else {
            cancelWork(reason: "已提交新指令，旧操作已停止。")
        }
        session.pause()
    }

    private func retireTurn(_ reason: String) {
        finishTurn(.discarded, reason: reason)
        run = UUID()
        request?.cancel()
        readTask?.cancel()
        readTask = nil
        sample = nil
        draft = nil
        checkingLayer = nil
        clearTiming()
    }

    /// Same observer and permissions. Cancel the old turn before obtaining fresh evidence.
    package func revise(_ mission: Mission, visibilityChanged: Bool = false) {
        guard active, control == nil else { return }
        if session.status != .paused {
            retireTurn(visibilityChanged ? "目标可读状态发生变化，重新取样。" : "观察指令已更改。")
        }
        lastNotice = nil
        readAfter = now
        slowReads = 0
        session.revise(mission, at: now, visibilityChanged: visibilityChanged)
        dismiss()
    }

    package func pause() {
        cancelWork(reason: "会话已暂停，撤销未发布的回答。")
        session.pause()
    }

    package func stop(reason: String = "会话已停止，撤销未发布的回答。") {
        cancelWork(reason: reason)
        lastAnswer = nil
        round = 0
        sequence = 0
        if !keepTurnsAfterStop { clearTurns() }
        boundTarget = ""
        session.stop()
    }

    /// Planning uses the same local model slot as the observation it interrupts.
    package func finishCancelledRequest() async {
        if request?.isCancelled == true { await request?.value }
    }

    private func cancelWork(keepShortcut: Bool = false, reason: String = "操作已暂停。") {
        finishTurn(.discarded, reason: reason)
        run = UUID()
        active = false
        if !keepShortcut {
            takeover?.cancel()
            takeover = nil
        }
        control?.cancel()
        confirm(false)
        control = nil
        operationWindow = nil
        toolProgress = nil
        ticker?.cancel()
        frameListener?.cancel()
        frameListener = nil
        framePending = false
        readTask?.cancel()
        request?.cancel()
        if let source { Task { await source.stop() } }
        source = nil
        ticker = nil
        readTask = nil
        sample = nil
        calls.removeAll()
        reviewCalls.removeAll()
        scriptEnabled = false
        imageSource = nil
        screener = nil
        reviewer = nil
        draft = nil
        checkingLayer = nil
        lastNotice = nil
        clearTiming()
        dismiss()
    }

    package func unavailable(_ reason: String, notify: Bool = true) {
        guard active else { return }
        cancelWork(reason: reason)
        if !keepTurnsAfterStop { clearTurns() }
        boundTarget = ""
        session.unavailable(reason)
        if notify { post(.problem, reason) }
    }

    private func clearTiming() {
        http = nil
        firstToken = nil
        duration = nil
        computeDuration = nil
        reviewDuration = nil
    }

    package func refreshSoon() {
        guard active else { return }
        readAfter = min(readAfter, max(now, readStarted + 0.35))
    }

    private func tick(_ infer: @escaping Infer) {
        guard active, let source else { return }
        if session.status == .paused { return }
        // During a tool loop native reads belong to the agent. Its own navigation changes the view.
        if control?.ownsCapture == true {
            if Permissions.locked { unavailable(CaptureProblem.locked.localizedDescription) }
            return
        }
        // Vision can spend several seconds loading its language models on first use.
        if readTask != nil, now - readStarted > 2 {
            if sample?.observation.localStatus != nil, let mission = session.mission {
                // A previously hidden target can now be going through its first OCR load.
                session.revise(mission, at: now, visibilityChanged: true)
                sample = nil
                lastNotice = nil
            }
            if sample == nil, lastNotice == nil {
                post(.waiting, "正在读取当前画面，准备好会自动显示结果。你可以随时暂停。")
            }
        }
        if readTask != nil, now - readStarted > (sample == nil ? 65 : 6) {
            unavailable("读取超时，已暂停。请检查目标窗口和读取权限后重试。")
            return
        }
        if readTask == nil, framePending || now >= readAfter {
            framePending = false
            readStarted = now
            readAfter = now + pollInterval
            readTask = Task { [weak self, run] in
                defer {
                    // A final frame may have arrived while the previous sample was being prepared.
                    if let self, self.run == run, self.framePending { self.tick(infer) }
                }
                do {
                    let sample = try await source.sample()
                    guard let self, self.run == run else { return }
                    self.readTask = nil
                    if self.now - sample.observation.capturedAt > 3 {
                        self.slowReads += 1
                        if self.slowReads >= 2 { self.unavailable("画面连续读取过慢，已暂停。请重试或缩小观察范围。") }
                        self.readAfter = self.now
                        return
                    }
                    self.slowReads = 0
                    if self.control == nil, let old = self.sample,
                        old.observation.localStatus != sample.observation.localStatus,
                        let mission = self.session.mission
                    {
                        self.revise(mission, visibilityChanged: true)
                    }
                    if let old = self.sample, sample.readTime < 0.3,
                        sample.visualChanged || old.observation.text != sample.observation.text
                    {
                        self.refreshSoon()
                    }
                    self.targetName = sample.window
                    let first = self.sample == nil
                    self.sample = sample
                    // If first capture already took a poll interval, AX may now have text.
                    // Use the next sample once, even if it's still image-only.
                    if first, self.frameListener == nil, self.session.mission?.feedback == .continuous,
                        sample.readTime >= self.pollInterval, sample.observation.jpeg != nil,
                        !sample.observation.hasTextEvidence
                    {
                        self.readAfter = self.now
                        return
                    }
                    self.session.observe(sample.observation)
                    self.analyze(infer)
                } catch {
                    guard let self, self.run == run else { return }
                    self.unavailable((error as? CaptureProblem ?? .failed).localizedDescription)
                }
            }
        }
        if readTask == nil, let sample, now - sample.observation.capturedAt <= 1.5 { analyze(infer) }
    }

    private func beginTurn(_ job: Analysis) {
        calls.removeAll { now - $0 >= 60 }
        calls.append(now)
        sequence += 1
        pendingTurn = TurnRecord(
            id: control == nil ? job.id : UUID(), number: sequence, sessionID: sessionID,
            target: boundTarget.isEmpty ? targetName : boundTarget,
            sampledAt: Date(timeIntervalSinceNow: job.observation.capturedAt - now), sampleRevision: job.revision)
        if !scriptEnabled { pendingTurn?.script = "已关闭" }
        pendingTurn?.textRecovery = job.textRecovery
        pendingTurn?.pastSignal = job.pastSignal
        pendingTurn?.retrospective = job.retrospective
        pendingTurn?.screenEnabled = screener != nil
        pendingTurn?.reviewEnabled = reviewer != nil
    }

    private func analyze(_ infer: @escaping Infer) {
        if let deadline = control?.revisitAt, now < deadline { return }
        let oldCheck = session.lastCheck
        let visual =
            frameListener != nil && sample?.visualChanged == true && sample?.observation.recurringMotion != true
        guard let job = session.next(at: now, revisit: control?.revisitAt != nil, liveFrame: visual) else {
            if session.lastCheck != oldCheck {
                switch session.status {
                case .unchanged:
                    if let local = sample?.observation.localStatus {
                        post(.waiting, local)
                    } else {
                        post(.unchanged, "无变化")
                    }
                default: break
                }
            }
            return
        }
        if let local = job.observation.localStatus {
            if control != nil {
                session.fail(job, reason: local, at: now)
                endControl(.question(local))
                return
            }
            session.complete(job, reply: local, at: now)
            clearTiming()
            post(.waiting, local, capturedAt: job.observation.capturedAt)
            return
        }
        clearTiming()
        if control == nil, let reminder = session.localReminder(for: job, at: now) {
            post(.event, reminder, capturedAt: job.observation.capturedAt, id: job.id)
            return
        }
        beginTurn(job)
        let window = targetName
        request = Task { [weak self, run] in
            guard let self else { return }
            defer {
                // Don't wait for another poll after a slow response. The newest read wins.
                if self.run == run, self.active, self.readTask == nil, let sample = self.sample,
                    job.mission.feedback == .continuous || self.frameListener != nil
                {
                    let fresh = self.now - sample.observation.capturedAt <= 1.5
                    if self.framePending || (!fresh && self.session.pendingLatest) {
                        self.readAfter = self.now
                        self.tick(infer)
                    } else if fresh {
                        self.analyze(infer)
                    }
                }
            }
            do {
                try Task.checkCancellation()
                let response = try await infer(job) { [weak self] text in
                    await self?.update(job, window: window, generation: run, text: text)
                }
                try Task.checkCancellation()
                if self.control == nil {
                    self.record(response, for: job)
                    self.pendingTurn?.stage = .sample
                } else {
                    self.toolProgress = self.control?.revisitAt.map { deadline in
                        let date = Date(timeIntervalSinceNow: deadline - self.now)
                        let status = response.text == "@silent" ? self.control?.coverage ?? "本次读回的内容无变化。" : ""
                        return status + "预计 " + date.formatted(date: .omitted, time: .standard) + " 再次检查"
                    }
                }
                let reply = response.text
                let reasoningTokens = response.reasoningTokens
                if self.control == nil {
                    try await self.finishPendingRead()
                    guard self.slowReads == 0 else {
                        self.discard(job, reason: "最新取样读取过慢，无法确认当前画面。")
                        return
                    }
                }
                if job.pastSignal, reply != "@silent", !job.copiedPastSignal(reply) {
                    guard self.session.isCurrent(job) else {
                        self.discard(job)
                        return
                    }
                    self.session.complete(job, reply: nil, at: self.now)
                    self.pendingTurn?.reason = "提议与此前实际取样不一致"
                    self.finishTurn(.blocked, result: "主脑未准确引用此前的提示。本条未显示，继续观察。")
                    return
                }
                if self.control == nil { self.pendingTurn?.stage = .proposal }
                let proposal = try await self.checkReply(response, for: job)
                try Task.checkCancellation()
                guard self.run == run else { return }
                guard let checked = proposal, self.slowReads == 0 else {
                    self.discard(job, reason: self.slowReads == 0 ? nil : "最新取样读取过慢，无法确认当前画面。")
                    return
                }
                if self.control == nil { self.pendingTurn?.stage = .publish }
                let previous = self.session.messages.last?.id
                if job.reportsSample {
                    self.pendingTurn?.retrospective = self.session.requiresHistoricalLabel(job)
                } else if job.retrospective && !self.session.requiresHistoricalLabel(job) {
                    self.pendingTurn?.retrospective = false
                    self.pendingTurn?.revalidated = self.session.hasNewerObservation
                }
                let following = self.session.hasNewerObservation && job.mission.feedback == .continuous
                self.session.complete(
                    job, reply: checked.text, at: self.now, review: checked.verdict,
                    reasoningTokens: reasoningTokens,
                    detailSubjects: checked.text == response.text ? response.detailSubjects : [])
                guard run == self.run else { return }
                let wasStreaming = self.draft != nil
                self.draft = nil
                let message = self.session.messages.last.flatMap { $0.id == previous ? nil : $0 }
                if let message {
                    if self.control == nil, response.text != "@silent" {
                        self.lastAnswer = (job.id, message.at, response.prefillDuration, response.decodeDuration)
                    }
                    self.finishTurn(.published, result: message.text)
                } else {
                    // The screening rationale cannot explain a later suppression at publication.
                    self.pendingTurn?.reason = nil
                    if reply.trimmingCharacters(in: .whitespacesAndNewlines) == "@silent" {
                        self.pendingTurn?.reason = "主脑选择静默，没有待检查的提议"
                    } else if job.mission.feedback == .events && reply.hasPrefix("@event ") {
                        self.pendingTurn?.reason = job.withheldEventReason(reply)
                    } else if job.repeatsFeedback(reply) {
                        self.pendingTurn?.reason = "已报告过相同内容，未发现新的对应变化，本轮不重复显示"
                    } else if reply == job.recent.last {
                        self.pendingTurn?.reason = "与上次反馈相同，本轮不重复显示"
                    }
                    self.finishTurn(self.session.status == .waiting ? .discarded : .silent, expired: job)
                }
                if let message {
                    let event = job.mission.feedback == .events && !job.initial
                    self.post(
                        event ? .event : .summary, message.text, capturedAt: message.capturedAt,
                        review: message.review, id: job.id, window: window, following: following,
                        separateSampleLabel: message.separateSampleLabel)
                } else if wasStreaming || self.lastNotice?.kind == .problem {
                    self.lastNotice = nil
                    self.dismiss()
                }
            } catch let stop as ProtectionStop {
                guard run == self.run else {
                    self.session.discard(job)
                    return
                }
                let pausing = stop.kind != .claim || (self.control != nil && self.control?.polling != true)
                if !pausing && !self.session.isCurrent(job) {
                    self.discard(job, reason: "\(stop.layer.rawValue)未放行，\(stop.reason)")
                    return
                }
                let message = stop.message(pausing: pausing)
                self.pendingTurn?.reason = stop.reason
                if pausing {
                    self.session.discard(job)
                    self.finishTurn(.blocked, result: message)
                    self.pause()
                    self.post(.problem, message, capturedAt: job.observation.capturedAt, window: window)
                } else {
                    self.session.complete(job, reply: nil, at: self.now)
                    self.draft = nil
                    switch self.lastNotice?.kind {
                    case .problem, .waiting, .unchanged:
                        self.lastNotice = nil
                        self.dismiss()
                    default: break
                    }
                    self.finishTurn(.blocked, result: message)
                    if self.control?.polling == true {
                        self.toolProgress = "汇总未通过检查，详情见逐轮回看。等待下次轮询。"
                    }
                }
            } catch {
                if run == self.run, self.control == nil, error as? ModelError == .generationLimit {
                    guard self.session.isCurrent(job) else {
                        self.discard(job)
                        return
                    }
                    self.session.complete(job, reply: nil, at: self.now)
                    self.draft = nil
                    let detail = ModelError.message(for: error) + " 继续观察，等待新变化。"
                    self.finishTurn(.failed, result: detail)
                    self.post(.problem, detail)
                    return
                }
                if run == self.run, self.control != nil, let action = error as? ActionError,
                    case .finished = action
                {
                    // A verified finish retires tools and input listeners but leaves
                    // the conversation available for a new, explicit instruction.
                    self.session.complete(job, reply: action.localizedDescription, at: self.now)
                    self.finishTurn(.published, result: action.localizedDescription)
                    self.endControl(action)
                    return
                }
                let failure = (error as? CaptureProblem)?.localizedDescription ?? ModelError.message(for: error)
                let detail = failure + " 稍后自动重试。"
                self.session.fail(job, reason: detail, at: self.now)
                guard run == self.run else { return }
                if case .invalidObservation(let raw) = error as? ModelError, self.pendingTurn?.id == job.id {
                    self.pendingTurn?.answer = raw
                }
                if let action = error as? ActionError {
                    self.finishTurn(.blocked, result: action.localizedDescription)
                } else {
                    self.finishTurn(.failed, result: failure)
                }
                let hadDraft = self.draft != nil
                self.draft = nil
                if self.control != nil {
                    self.endControl(
                        (error as? ActionError) ?? .question("操作已暂停。" + failure))
                    return
                }
                if hadDraft || self.lastNotice?.body != detail {
                    self.post(.problem, detail)
                }
            }
        }
    }

    private func discard(_ job: Analysis, reason: String? = nil) {
        finishTurn(.discarded, expired: job, reason: reason)
        session.discard(job)
        draft = nil
        dismiss()
    }

    // A capture may have started before the HTTP response. Join this read only, without
    // starting another one or chasing the next frame on a continuously changing display.
    private func finishPendingRead() async throws {
        guard control == nil, readTask != nil else { return }
        await withCheckedContinuation { pendingResult = $0 }
        try Task.checkCancellation()
    }

    private func current(_ job: Analysis, claim: String) -> Bool {
        slowReads == 0 && !session.requiresLiveEvidence(job, for: claim)
            && (session.isCurrent(job) || (control == nil && session.directFacts(in: claim, for: job) == claim))
    }

    /// A refused proposal never advances. At most one independently grounded subset can start again.
    private func checkReply(_ response: Inference, for job: Analysis) async throws -> (
        text: String, verdict: Review?
    )? {
        let reply = response.text
        guard !job.reportsSample || session.isCurrent(job) else { return nil }
        guard control == nil, let proposal = job.proposal(reply) else { return (reply, nil) }
        let body = proposal.text
        let changed = "画面已更新，部分原文仍可独立核对。"

        func checkPart(_ kept: String, reason: String, requireReview: Bool = false) async throws
            -> (text: String, verdict: Review?)?
        {
            try Task.checkCancellation()
            pendingTurn?.narrow(to: kept, because: reason)
            let verdict = try await verify(
                job, candidate: kept, needsReview: proposal.needsReview || requireReview,
                requireReview: requireReview || Analysis.assertsCause(body))
            try Task.checkCancellation()
            guard current(job, claim: kept) else { return nil }
            pendingTurn?.revalidated = !session.isCurrent(job)
            return (kept, verdict)
        }

        var needsSeparation: Bool {
            guard !job.reportsSample, session.requiresHistoricalLabel(job), let facts = response.sampledFacts
            else {
                return false
            }
            return facts != body
        }
        func checkSample() async throws -> (text: String, verdict: Review?)? {
            guard session.isCurrent(job), let facts = response.sampledFacts, !facts.isEmpty,
                !session.requiresLiveEvidence(job, for: facts)
            else {
                pendingTurn?.reason = "判断需要最新依据，没有可独立核对的取样事实。"
                return nil
            }
            let literal = session.directFacts(in: facts, for: job) == facts
            guard literal || reviewer != nil else {
                pendingTurn?.reason = "取样事实不能由原文独立确认，且未开启复核。"
                return nil
            }
            return try await checkPart(
                facts, reason: "画面已更新。去掉需要最新证据的判断，按原取样单独核对事实。", requireReview: !literal)
        }
        if needsSeparation { return try await checkSample() }
        if session.requiresLiveEvidence(job, for: body) {
            guard let kept = session.directFacts(in: body, for: job), kept != body else {
                pendingTurn?.reason = "结论需要最新依据，未找到能单独确认的事实。"
                return nil
            }
            return try await checkPart(kept, reason: "当前判断已过期，仅核对持续可见的原文。")
        }
        if session.isCurrent(job), let remaining = job.newFacts(in: body) {
            return try await checkPart(remaining, reason: "部分内容已报告且持续可见，仅核对新增内容。")
        }
        guard guarded else { return (reply, nil) }
        if !session.isCurrent(job) {
            let visible = session.directFacts(in: body, for: job)
            if let visible, visible != body { return try await checkPart(visible, reason: changed) }
            if proposal.needsReview && visible == nil {
                pendingTurn?.reason = "需要复核的提议已失去对应依据，未发送给防护模型。"
                return nil
            }
        }
        let verdict: Review?
        do {
            verdict = try await verify(job, candidate: body, needsReview: proposal.needsReview)
        } catch let stop as ProtectionStop {
            let secondOpinion =
                stop.layer == .review
                && (pendingTurn?.review == .insufficient || pendingTurn?.review == .contradicted)
            guard (stop.layer == .script && pendingTurn?.scriptChecks.isEmpty == false) || secondOpinion
            else { throw stop }
            if needsSeparation { return try await checkSample() }
            if secondOpinion, session.isCurrent(job), let facts = response.sampledFacts,
                !facts.isEmpty, facts != body
            {
                return try await checkPart(
                    facts, reason: "原答未通过复核。去掉附加判断，单独核实取样事实。", requireReview: true)
            }
            let literal = session.directFacts(in: body, for: job)
            let mayRecheck = session.isCurrent(job) && reviewer != nil
            guard let kept = literal ?? (mayRecheck ? job.reviewableCount(in: body) : nil), kept != body
            else { throw stop }
            return try await checkPart(
                kept, reason: "\(stop.layer.rawValue)未放行原答。\(stop.reason)。",
                requireReview: secondOpinion || literal == nil)
        }
        try Task.checkCancellation()
        if needsSeparation { return try await checkSample() }
        if session.requiresLiveEvidence(job, for: body) {
            pendingTurn?.reason = "核对期间取样有变化，原判断缺少最新依据。"
            return nil
        }
        if !session.isCurrent(job) {
            if session.preservesEdit(reply, for: job) {
                pendingTurn?.revalidated = true
            } else if let visible = session.directFacts(in: body, for: job) {
                if visible != body { return try await checkPart(visible, reason: changed) }
                pendingTurn?.revalidated = true
            } else if proposal.needsReview {
                return nil
            }
        }
        return (reply, verdict)
    }

    func verify(
        _ job: Analysis, candidate: String?, action: ActionDecision? = nil, verifiedButton: Bool = false,
        controlAuthorized: Bool = false, needsReview: Bool = true, requireReview: Bool = false,
        controlEvidence: WindowSnapshot? = nil, focusedEvidence: ControlSession.Focus? = nil
    ) async throws -> Review? {
        guard let candidate else { return nil }
        guard guarded else { return nil }
        let kind: DecisionInput.Kind = action == nil ? .claim : action?.kind == .done ? .completion : .action
        let snapshot = controlEvidence ?? (action == nil ? job.observation : sample?.observation)
        guard let snapshot else { throw ActionError.changed }
        let material: String
        if let focusedEvidence {
            material = focusedEvidence.label
        } else if action != nil || controlEvidence != nil {
            material = snapshot.text
        } else {
            material = job.checksOverview ? job.reviewEvidence : job.evidence
        }
        let evidence = material.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = DecisionInput(
            task: control?.instruction ?? job.mission.instruction, evidence: evidence, answer: candidate,
            kind: kind,
            changesOnly: job.mission.feedback == .continuous && !job.initial && !job.changes.isEmpty,
            history: job.followUpHistory, reported: job.reported,
            visual: !session.isCurrent(job)
                ? nil
                : control == nil
                    ? DecisionInput.SharedImages(job: job, source: imageSource)
                    : DecisionInput.SharedImages(window: controlEvidence, source: imageSource),
            change: action == nil ? job.singleChange : nil,
            attention: job.mission.attention, stopText: job.mission.stopText, controlAuthorized: controlAuthorized,
            selectionProof: focusedEvidence?.proof, checksOverview: job.checksOverview)
        reviewDuration = nil
        try Task.checkCancellation()
        if scriptEnabled {
            pendingTurn?.stage = .script
            let start = now
            let (warning, checks) = input.checkScript(
                current: snapshot, action: action, verifiedButton: verifiedButton,
                continuous: job.mission.feedback == .continuous, navigationSource: focusedEvidence?.source)
            pendingTurn?.scriptChecks = checks
            pendingTurn?.durations[.script] = now - start
            pendingTurn?.script = warning ?? "通过"
            if let warning { throw ProtectionStop(layer: .script, reason: warning, kind: kind) }
        }
        guard needsReview else {
            pendingTurn?.reason = "普通反馈，无需调用防护模型"
            return nil
        }
        guard screener != nil || reviewer != nil else { return .screened }
        guard (snapshot.hasTextEvidence && !evidence.isEmpty) || input.visual != nil else {
            throw ProtectionStop(
                layer: screener == nil ? .review : .screen, reason: Review.visualOnly.label, kind: kind)
        }
        let started = now
        let generation = run
        reviewCalls.removeAll { started - $0 >= 60 }
        defer {
            if run == generation {
                checkingLayer = nil
                reviewDuration = now - started
            }
        }
        let completion = kind == .completion || (kind == .claim && Analysis.declaresCompletion(candidate))
        let needsEvidence =
            kind == .claim && (Analysis.needsIndependentCheck(candidate) || !job.transientSignals.isEmpty)
        if let screener {
            // A fast result can only clear a read-only claim. An error is never permission.
            let quick: Review
            do {
                quick = try await consult(.screen, screener, input)
            } catch {
                try Task.checkCancellation()
                guard reviewer != nil else { throw error }
                quick = .escalate
            }
            try await finishPendingRead()
            guard current(job, claim: candidate) else {
                pendingTurn?.reason = "快筛返回时，原提议已无法用最新内容确认。"
                return nil
            }
            if quick == .clear, kind == .claim, !completion, !needsEvidence, !requireReview {
                pendingTurn?.reason = "快筛无疑点，已按只读事实放行"
                return .clear
            }
        }
        guard let reviewer else {
            let reason =
                completion || kind == .action
                ? "操作和完成声明需要第二层复核"
                : needsEvidence ? "本轮提议需要独立核实依据" : Review.escalate.label
            throw ProtectionStop(layer: .screen, reason: reason + "，但复核未开启", kind: kind)
        }
        let reason: String
        if requireReview {
            reason = "单独复核可保留的事实"
        } else if completion {
            reason = "完成声明需要独立复核"
        } else if kind == .action {
            reason = "执行前需要独立复核"
        } else if Analysis.assertsCause(candidate) {
            reason = "需核对原因和现象之间是否有直接依据"
        } else if needsEvidence {
            reason = !job.transientSignals.isEmpty ? "短暂出现的内容需要核对发生时点" : "核对重复数值的归属或介入依据"
        } else if screener == nil {
            reason = "直接复核重要提议"
        } else if pendingTurn?.errors[.screen] != nil {
            reason = "快筛失败，转交复核"
        } else {
            reason = "快筛有疑点，转交复核"
        }
        pendingTurn?.reason = reason
        let finalInput =
            kind == .claim
            ? DecisionInput(
                task: input.task, evidence: controlEvidence?.text ?? job.reviewEvidence, answer: candidate,
                history: job.followUpHistory, reported: job.reported,
                visual: session.isCurrent(job) ? input.visual : nil, checksOverview: job.checksOverview) : input
        let verdict = try await consult(.review, reviewer, finalInput)
        try await finishPendingRead()
        guard verdict == .supported else {
            let subject =
                completion
                ? "完成声明" : kind == .action ? "拟执行的操作" : job.mission.feedback == .events ? "事件提醒" : "本轮结论"
            let reason =
                switch verdict {
                case .contradicted: "\(subject)与当前证据矛盾"
                case .insufficient: "当前证据不足，无法核实\(subject)"
                default: "复核未返回有效判断"
                }
            throw ProtectionStop(
                layer: .review, reason: reason, kind: kind,
                // This reviewer saw only a row and its quote. It denied membership, not an action already sent.
                unconfirmedRow: focusedEvidence?.proof != nil
                    && (verdict == .insufficient || verdict == .contradicted))
        }
        return verdict
    }

    private func consult(_ layer: DecisionLayer, _ judge: Reviewer, _ input: DecisionInput) async throws -> Review
    {
        try Task.checkCancellation()
        pendingTurn?.stage = layer == .screen ? .screen : .review
        checkingLayer = layer
        if input.visual != nil { pendingTurn?.imageChecks.insert(layer) }
        let start = now
        reviewCalls.append(start)
        do {
            let answer = try await judge(input)
            try Task.checkCancellation()
            pendingTurn?.durations[layer] = now - start
            if layer == .screen { pendingTurn?.screen = answer } else { pendingTurn?.review = answer }
            return answer
        } catch {
            try Task.checkCancellation()
            pendingTurn?.durations[layer] = now - start
            pendingTurn?.errors[layer] = layer.failureMessage(error)
            throw ProtectionStop(layer: layer, reason: layer.failureMessage(error), kind: input.kind)
        }
    }

    private func update(_ job: Analysis, window: String, generation: UUID, text: String) {
        guard active, run == generation, !Task.isCancelled else { return }
        // A partial response may later become a rejected claim. Only expose checked text.
        guard !guarded else { return }
        session.stream(job, text: text)
        guard job.mission.feedback == .continuous, !session.partial.isEmpty, session.partial != draft?.body
        else { return }
        let notice = Notice(
            id: job.id, window: window, kind: .streaming, body: session.partial,
            captureTime: draft?.captureTime ?? Date(timeIntervalSinceNow: job.observation.capturedAt - now),
            following: session.hasNewerObservation)
        draft = notice
        show(notice)
    }

    private func post(
        _ kind: Notice.Kind, _ body: String, capturedAt: TimeInterval? = nil, review: Review? = nil,
        id: UUID = UUID(), window: String? = nil, following: Bool = false, separateSampleLabel: Bool = false
    ) {
        let stamp = capturedAt ?? sample?.observation.capturedAt
        let notice = Notice(
            id: id, window: window ?? targetName, kind: kind, body: body,
            captureTime: stamp.map { Date(timeIntervalSinceNow: $0 - now) }, review: review, following: following,
            separateSampleLabel: separateSampleLabel)
        lastNotice = notice
        show(notice)
    }
}
