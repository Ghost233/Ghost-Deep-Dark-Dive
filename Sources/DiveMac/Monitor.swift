import DiveCore
import Foundation
import Observation

package struct Notice: Identifiable, Sendable {
    package enum Kind: Sendable { case streaming, summary, event, unchanged, analyzing, waiting, problem }
    package let id: UUID
    package let window: String
    package let kind: Kind
    package let body: String
    package let time: Date
    package let captureTime: Date?
    package let review: Review?
    package let following: Bool

    package init(
        id: UUID = UUID(), window: String, kind: Kind, body: String, captureTime: Date? = nil,
        review: Review? = nil, following: Bool = false
    ) {
        self.id = id
        self.window = window
        self.kind = kind
        self.body = body
        time = Date()
        self.captureTime = captureTime
        self.review = review
        self.following = following
    }
}

/// In-memory diagnostics. Never used as model context or automatically added to notifications.
package struct TurnRecord: Identifiable, Sendable {
    package enum Outcome: String, Sendable {
        case published = "已发布"
        case sent = "已发出操作"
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
    package internal(set) var answer = ""
    package internal(set) var localReading: String?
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
        guard pendingTurn?.id == job.id else { return }
        pendingTurn?.answer = response.original
        pendingTurn?.filtered = response.original != response.text && response.original.contains("<tool_call>")
        pendingTurn?.firstToken = response.firstToken
        pendingTurn?.duration = response.total
        firstToken = response.firstToken
        duration = response.total
        computeDuration = response.computeDuration
    }

    private func finishTurn(_ outcome: TurnRecord.Outcome, result: String = "", expired: Analysis? = nil) {
        guard var turn = pendingTurn else { return }
        pendingTurn = nil
        turn.outcome = outcome
        turn.result = String(result.prefix(4096))
        if outcome == .discarded {
            if let expired {
                let expiry = session.expiryReason(for: expired) + "。本轮原答已过期，未发布，也未传给下一轮。"
                let skipped = turn.scriptChecks.isEmpty && turn.screen == nil && turn.review == nil
                turn.reason = [expiry, skipped ? turn.reason : nil].compactMap { $0 }.joined(separator: "\n")
            } else {
                turn.reason = turn.answer.isEmpty ? "请求已撤销，未收到完整回答" : "请求已撤销，原答未发布。"
            }
        }
        if outcome == .silent, turn.reason == nil {
            turn.reason = "没有需要再次提醒的新内容"
        }
        turns.append(turn)
        onTurn?(turn)
    }

    package private(set) var checkingLayer: DecisionLayer?
    package var reviewing: Bool { checkingLayer != nil }
    /// A withheld reply is a session status, never a notification containing unverified content.
    package var waitingDetail: String? {
        guard active, control == nil, session.status == .observing || session.status == .unchanged,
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
        return ("正在跟进", "内容更新快于分析，正在跟进最新变化。")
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
        client: ModelClient, scriptEnabled: Bool = false, screen: Reviewer? = nil, review: Reviewer? = nil
    ) throws {
        let bound = try scope.boundForOperation(mode, instruction: mission.instruction, windows: Target.windows())
        guard case .window(let target) = bound else { throw ActionError.changed }
        let run = try ControlSession(target: target, mode: mode)
        let source = ScopeReader(bound, mode: mode, reading: reading, instruction: mission.instruction)
        let keys = OperationTakeover(mode: mode) { [weak self] in self?.intervene($0) }
        try keys.listen(to: target.pid)
        start(
            Mission(mission.instruction, feedback: .events), source: source, target: bound.label,
            scriptEnabled: scriptEnabled, screen: screen, review: review
        ) {
            [weak self] job, _ in
            return try await run.infer(
                job, client: client, valid: { self?.session.isCurrent(job) == true },
                proposed: { self?.record($0, for: job) },
                verify: { step, candidate, verifiedButton in
                    guard let self, self.session.isCurrent(job) else { throw ActionError.changed }
                    _ = try await self.verify(
                        job, candidate: candidate, action: step, verifiedButton: verifiedButton,
                        needsReview: step != nil || Analysis.needsCheck(candidate))
                    guard self.session.isCurrent(job) else { throw ActionError.changed }
                })
        }
        control = run
        takeover = keys
    }

    func intervene(_ signal: OperationTakeover.Signal) {
        switch signal {
        case .manual:
            endControl(.interrupted)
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
        if case .finished = reason {
            stop()
            post(.summary, reason.localizedDescription)
        } else {
            pause()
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
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick(infer)
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    /// Same observer and permissions. Cancel the old turn before obtaining fresh evidence.
    package func revise(_ mission: Mission, visibilityChanged: Bool = false) {
        guard active, control == nil else { return }
        finishTurn(.discarded)
        run = UUID()
        request?.cancel()
        request = nil
        readTask?.cancel()
        readTask = nil
        sample = nil
        draft = nil
        checkingLayer = nil
        lastNotice = nil
        clearTiming()
        readAfter = now
        slowReads = 0
        session.revise(mission, at: now, visibilityChanged: visibilityChanged)
        dismiss()
    }

    package func pause() {
        cancelWork()
        session.pause()
    }

    package func stop() {
        cancelWork()
        round = 0
        sequence = 0
        if !keepTurnsAfterStop { clearTurns() }
        boundTarget = ""
        session.stop()
    }

    private func cancelWork(keepShortcut: Bool = false) {
        finishTurn(.discarded)
        run = UUID()
        active = false
        if !keepShortcut {
            takeover?.cancel()
            takeover = nil
        }
        control = nil
        ticker?.cancel()
        readTask?.cancel()
        request?.cancel()
        if let source { Task { await source.stop() } }
        source = nil
        ticker = nil
        readTask = nil
        request = nil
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
        cancelWork()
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
        if readTask == nil, now >= readAfter {
            readStarted = now
            readAfter = now + pollInterval
            readTask = Task { [weak self, run] in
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
                    do { try self.control?.received(sample.observation) } catch {
                        self.endControl(.noEffect)
                        return
                    }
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
                    if first, self.session.mission?.feedback == .continuous,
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

    private func analyze(_ infer: @escaping Infer) {
        if control?.waitingForEffect == true && sample?.observation.localStatus == nil { return }
        let oldCheck = session.lastCheck
        guard let job = session.next(at: now) else {
            if session.lastCheck != oldCheck {
                switch session.status {
                case .unchanged:
                    if let local = sample?.observation.localStatus {
                        post(.waiting, local)
                    } else {
                        post(.unchanged, "无变化")
                    }
                case .analyzing: post(.analyzing, checkingLayer.map { "\($0.rawValue)正在检查提议…" } ?? "正在分析最新变化…")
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
        let localReading = control == nil ? job.confirmedItemChange : nil
        calls.removeAll { now - $0 >= 60 }
        if localReading == nil { calls.append(now) }
        sequence += 1
        pendingTurn = TurnRecord(
            id: job.id, number: sequence, sessionID: sessionID,
            target: boundTarget.isEmpty ? targetName : boundTarget)
        pendingTurn?.localReading = localReading
        if !scriptEnabled { pendingTurn?.script = "已关闭" }
        pendingTurn?.textRecovery = job.textRecovery
        pendingTurn?.pastSignal = job.pastSignal
        pendingTurn?.retrospective = job.retrospective
        pendingTurn?.screenEnabled = screener != nil
        pendingTurn?.reviewEnabled = reviewer != nil
        let window = targetName
        request = Task { [weak self, run] in
            guard let self else { return }
            defer {
                // Don't wait for another poll after a slow response. The newest read wins.
                if self.run == run, self.active, self.readTask == nil, let sample = self.sample,
                    job.mission.feedback == .continuous, self.now - sample.observation.capturedAt <= 1.5
                {
                    self.analyze(infer)
                }
            }
            do {
                try Task.checkCancellation()
                let reply: String
                let reasoningTokens: Int?
                if let localReading {
                    reply = localReading
                    reasoningTokens = nil
                } else {
                    let response = try await infer(job) { [weak self] text in
                        await self?.update(job, window: window, generation: run, text: text)
                    }
                    try Task.checkCancellation()
                    if self.control == nil { self.record(response, for: job) }
                    reply = response.text
                    reasoningTokens = response.reasoningTokens
                }
                if self.control == nil {
                    try await self.finishPendingRead()
                    guard self.slowReads == 0 else {
                        self.discard(job)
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
                guard let checked = try await self.checkReply(reply, for: job), self.slowReads == 0 else {
                    self.discard(job)
                    return
                }
                try Task.checkCancellation()
                if localReading != nil {
                    self.pendingTurn?.reason = "本机核对了同一项的新旧读数。只有一个数值改变，未调用主脑。"
                }
                let previous = self.session.messages.last?.id
                if job.retrospective && !self.session.requiresHistoricalLabel(job) {
                    self.pendingTurn?.retrospective = false
                    self.pendingTurn?.revalidated = self.session.hasNewerObservation
                }
                let following = self.session.hasNewerObservation && job.mission.feedback == .continuous
                self.session.complete(
                    job, reply: checked.text, at: self.now, review: checked.verdict,
                    reasoningTokens: reasoningTokens)
                guard run == self.run else { return }
                let wasStreaming = self.draft != nil
                self.draft = nil
                let message = self.session.messages.last.flatMap { $0.id == previous ? nil : $0 }
                // A repeated description can suppress a card, never the record of a delivered input.
                if self.control?.waitingForEffect == true {
                    self.finishTurn(.sent, result: reply)
                } else if let message {
                    self.finishTurn(.published, result: message.text)
                } else {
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
                        review: message.review, id: job.id, window: window, following: following)
                } else if wasStreaming || self.lastNotice?.kind == .problem {
                    self.lastNotice = nil
                    self.dismiss()
                }
            } catch let stop as ProtectionStop {
                guard run == self.run else {
                    self.session.discard(job)
                    return
                }
                let pausing = self.control != nil || stop.kind != .claim
                if !pausing && !self.session.isCurrent(job) {
                    self.discard(job)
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
                    case .problem, .analyzing, .waiting, .unchanged:
                        self.lastNotice = nil
                        self.dismiss()
                    default: break
                    }
                    self.finishTurn(.blocked, result: message)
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
                let detail = ModelError.message(for: error) + " 稍后自动重试。"
                self.session.fail(job, reason: detail, at: self.now)
                guard run == self.run else { return }
                if case .invalidObservation(let raw) = error as? ModelError, self.pendingTurn?.id == job.id {
                    self.pendingTurn?.answer = raw
                }
                if let action = error as? ActionError {
                    if case .finished = action {
                        self.finishTurn(.published, result: action.localizedDescription)
                    } else {
                        self.finishTurn(.blocked, result: action.localizedDescription)
                    }
                } else {
                    self.finishTurn(.failed, result: ModelError.message(for: error))
                }
                let hadDraft = self.draft != nil
                self.draft = nil
                if self.control != nil {
                    self.endControl(
                        (error as? ActionError) ?? .question("操作已暂停。" + ModelError.message(for: error)))
                    return
                }
                if hadDraft || self.lastNotice?.body != detail {
                    self.post(.problem, detail)
                }
            }
        }
    }

    private func discard(_ job: Analysis) {
        finishTurn(.discarded, expired: job)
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
    private func checkReply(_ reply: String, for job: Analysis) async throws -> (text: String, verdict: Review?)? {
        guard control == nil, let proposal = job.proposal(reply) else { return (reply, nil) }
        let body = proposal.text
        guard !session.requiresLiveEvidence(job, for: body) else { return nil }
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

        if session.isCurrent(job), let remaining = job.newFacts(in: body) {
            return try await checkPart(remaining, reason: "部分内容已报告且持续可见，仅核对新增内容。")
        }
        guard guarded else { return (reply, nil) }
        if !session.isCurrent(job) {
            let visible = session.directFacts(in: body, for: job)
            if let visible, visible != body { return try await checkPart(visible, reason: changed) }
            if proposal.needsReview && visible == nil { return nil }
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
            let literal = session.directFacts(in: body, for: job)
            let mayRecheck = session.isCurrent(job) && reviewer != nil
            guard let kept = literal ?? (mayRecheck ? job.reviewableCount(in: body) : nil), kept != body
            else { throw stop }
            return try await checkPart(
                kept, reason: "\(stop.layer.rawValue)未放行原答。\(stop.reason)。",
                requireReview: secondOpinion || literal == nil)
        }
        try Task.checkCancellation()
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
        needsReview: Bool = true, requireReview: Bool = false
    ) async throws -> Review? {
        guard let candidate else { return nil }
        guard guarded else { return nil }
        let kind: DecisionInput.Kind = action == nil ? .claim : action?.kind == .done ? .completion : .action
        let snapshot = action == nil ? job.observation : sample?.observation
        guard let snapshot else { throw ActionError.changed }
        let evidence = (action == nil ? job.evidence : snapshot.text).trimmingCharacters(
            in: .whitespacesAndNewlines)
        let input = DecisionInput(
            task: job.mission.instruction, evidence: evidence, answer: candidate, kind: kind,
            changesOnly: job.mission.feedback == .continuous && !job.initial && !job.changes.isEmpty,
            history: job.followUpHistory,
            visual: control == nil && session.isCurrent(job)
                ? DecisionInput.SharedImages(job: job, source: imageSource) : nil,
            change: action == nil ? job.singleChange : nil)
        reviewDuration = nil
        try Task.checkCancellation()
        if scriptEnabled {
            let start = now
            let (warning, checks) = input.checkScript(
                current: snapshot, action: action, verifiedButton: verifiedButton,
                continuous: job.mission.feedback == .continuous)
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
            guard current(job, claim: candidate) else { return nil }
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
            reason = "原答未通过，单独复核可核对的部分"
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
                task: input.task, evidence: job.reviewEvidence, answer: candidate, history: job.followUpHistory,
                visual: session.isCurrent(job) ? input.visual : nil) : input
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
            throw ProtectionStop(layer: .review, reason: reason, kind: kind)
        }
        return verdict
    }

    private func consult(_ layer: DecisionLayer, _ judge: Reviewer, _ input: DecisionInput) async throws -> Review
    {
        try Task.checkCancellation()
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
        id: UUID = UUID(), window: String? = nil, following: Bool = false
    ) {
        let stamp = capturedAt ?? sample?.observation.capturedAt
        let notice = Notice(
            id: id, window: window ?? targetName, kind: kind, body: body,
            captureTime: stamp.map { Date(timeIntervalSinceNow: $0 - now) }, review: review, following: following)
        lastNotice = notice
        show(notice)
    }
}
