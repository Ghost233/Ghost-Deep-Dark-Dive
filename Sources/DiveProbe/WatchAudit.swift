import AppKit
import DiveCore
import DiveMac
import Foundation

/// Explicit local QA only. No desktop contents, window names or model free text go to stdout.
@MainActor
final class WatchAudit {
    private let start = ProcessInfo.processInfo.systemUptime
    private var now: Double { ProcessInfo.processInfo.systemUptime - start }
    private var samples = 0
    private var cancelledSamples = 0
    private var changes = 0
    private var requests = 0
    private var returns = 0
    private var cards = 0
    private var updates = 0
    private var lastCard: UUID?
    private var lastText: String?
    private var repeats = 0
    private var last = [String]()
    private var visible = Set<UUID>()
    private var silent = Set<UUID>()
    private var serial = [UUID: Int]()
    private var previous = [String]()
    private var inFlight = Set<UUID>()
    private var peakRequests = 0
    private var screenCalls = 0
    private var reviewCalls = 0
    private var images = 0
    private var partialReads = 0
    private var axSignals = 0

    private struct Reader: SampleSource {
        let source: ScopeReader
        let audit: WatchAudit
        var updates: AsyncStream<Void>? { source.updates }
        func sample() async throws -> Sample {
            do {
                let value = try await source.sample()
                try await audit.observe(value)
                return value
            } catch {
                if let cause = error as? CaptureProblem { await audit.log("READ-ERROR \(cause)") }
                throw error
            }
        }
        func stop() async { await source.stop() }
    }

    private var resources: String {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return "resources=unknown" }
        let cpu = [usage.ru_utime, usage.ru_stime].reduce(0.0) {
            $0 + Double($1.tv_sec) + Double($1.tv_usec) / 1_000_000
        }
        return String(format: "cpuSeconds=%.2f peakRSS=%ld", cpu, usage.ru_maxrss)
    }

    private func log(_ value: String) {
        print(String(format: "+%.2f ", now) + value)
        fflush(nil)
    }

    func observe(_ value: Sample) throws {
        // The source can finish on its actor just before a stop. Check again on
        // the receiving actor before counting or retaining any of that sample.
        if Task.isCancelled {
            cancelledSamples += 1
            throw CancellationError()
        }
        samples += 1
        let frame = value.observation
        if frame.coverage.contains("部分") { partialReads += 1 }
        let lines = frame.text.components(separatedBy: .newlines)
        guard value.visualChanged || lines != last else { return }
        changes += 1
        if changes == 1 || frame.localStatus != nil || !frame.images.isEmpty {
            log(
                "SAMPLE \(changes) visual=\(value.visualChanged) readMs=\(Int(value.readTime * 1000)) recurring=\(frame.recurringMotion) lines=\(lines.count) chars=\(frame.text.count) partial=\(frame.coverage.contains("部分")) hidden=\(frame.localStatus != nil) images=\(frame.images.count)"
            )
        }
        last = lines
    }

    private func begin(_ job: Analysis) {
        requests += 1
        serial[job.id] = requests
        images += job.observation.images.count
        log(
            "BEGIN \(requests) images=\(job.observation.images.count) rev=\(changes) input=\(job.prompt.input.count) delta=\(job.changes.count) historical=\(job.retrospective) transient=\(job.transientSignals.count)"
        )
    }

    private func returned(_ job: Analysis, result: Inference) {
        returns += 1
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines).replacing(/^@check\n/, with: "")
        let repeated = previous.contains(text)
        if text == "@silent" { silent.insert(job.id) }
        let tokens = Set(zip(text, text.dropFirst()).map { String([$0, $1]) })
        let overlap =
            previous.compactMap { old -> Double? in
                let other = Set(zip(old, old.dropFirst()).map { String([$0, $1]) })
                return Double(tokens.intersection(other).count) / Double(max(1, tokens.union(other).count))
            }.max() ?? 0
        if text != "@silent" { previous = Array((previous + [text]).suffix(20)) }
        func ms(_ time: TimeInterval?) -> String { time.map { String(Int(($0 * 1000).rounded())) } ?? "-" }
        log(
            "REPLY \(serial[job.id] ?? -1) chars=\(text.count) exact=\(repeated) nearest=\(Int(overlap*100)) first=\(ms(result.firstToken)) silent=\(text == "@silent") prefillMs=\(ms(result.prefillDuration)) decodeMs=\(ms(result.decodeDuration)) critical=\(Analysis.needsIndependentCheck(text) || Analysis.declaresCompletion(text))"
        )
    }

    private func inspected(_ record: TurnRecord) {
        let script = ["通过", "未执行", "已关闭"].contains(record.script) ? record.script : "拦截"
        let screen = record.screen?.rawValue ?? (record.errors[.screen] == nil ? "-" : "error")
        let review = record.review?.rawValue ?? (record.errors[.review] == nil ? "-" : "error")
        log(
            "TURN \(serial[record.id] ?? record.number) stage=\(record.stage.rawValue) sample=\(record.sampleRevision) latest=\(record.finalRevision) script=\(script) fast=\(screen) final=\(review) outcome=\(record.outcome.rawValue)"
        )
        if record.outcome != .published {
            serial[record.id] = nil
            silent.remove(record.id)
        }
        visible.remove(record.id)
    }

    private func show(_ notice: Notice) {
        let id = serial[notice.id] ?? 0
        if notice.kind == .streaming {
            if visible.insert(notice.id).inserted { log("PREVIEW \(id)") }
        } else if notice.kind == .summary || notice.kind == .event {
            if silent.remove(notice.id) != nil {
                serial[notice.id] = nil
                log("NOTICE \(id) baseline")
                return
            }
            let merged = lastCard == notice.id
            if merged { updates += 1 } else { cards += 1 }
            if !merged && lastText == notice.body { repeats += 1 }
            lastText = notice.body
            lastCard = notice.id
            serial[notice.id] = nil
            let delay = notice.captureTime.map { Int(notice.time.timeIntervalSince($0) * 1000) } ?? -1
            log(
                "\(merged ? "UPDATE" : "CARD") \(id) kind=\(notice.kind) following=\(notice.following) captureToCardMs=\(delay) length=\(notice.body.count)"
            )
        } else {
            log("NOTICE \(notice.kind)")
        }
    }

    static func interruption(_ message: String) -> String {
        for layer in [DecisionLayer.script, .screen, .review] where message.hasPrefix(layer.rawValue + "拦截") {
            return "\(layer.rawValue)拦截，观察已暂停。请核对本轮判断和依据。"
        }
        return "目标读取中断，未达到观察时长。请检查窗口与权限。"
    }

    func run(_ client: ModelClient, app: String, goal: String, seconds: Int, mode: ReadMode, guarded: Bool)
        async throws -> Bool
    {
        guard let target = Target.uniqueApplication(app, in: Target.windows()) else { throw CaptureProblem.gone }
        log("BOUND instance=\(target.instance != nil) launchDate=\(target.launched != nil) mode=\(mode.rawValue)")
        let source = ScopeReader(.application(target), mode: .follow, reading: mode)
        let monitor = Monitor()
        let token = NotificationCenter.default.addObserver(
            forName: windowContentChanged, object: nil, queue: .main
        ) { [weak self, weak monitor] _ in
            Task { @MainActor in
                self?.axSignals += 1
                monitor?.refreshSoon()
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let report: @MainActor @Sendable (HTTPActivity) -> Void = { [weak self, weak monitor] value in
            guard let self else { return }
            monitor?.received(value)
            if value.phase == .sending {
                self.inFlight.insert(value.id)
                self.peakRequests = max(self.peakRequests, self.inFlight.count)
                if value.layer == .screen { self.screenCalls += 1 }
                if value.layer == .review { self.reviewCalls += 1 }
            } else if !value.running {
                self.inFlight.remove(value.id)
                self.log(
                    "HTTP status=\(value.code ?? 0) ms=\(Int(value.elapsed()*1000)) state=\(value.phase.rawValue) role=\(value.layer?.rawValue ?? "主脑")"
                )
            }
        }
        let http = ModelClient(endpoint: client.endpoint, settings: client.settings, onHTTP: report)
        let judge = ModelClient(
            endpoint: client.endpoint,
            settings: DecisionRoute(address: client.endpoint.base.absoluteString).generation, onHTTP: report)
        func check(_ layer: DecisionLayer) -> Reviewer? {
            guard guarded else { return nil }
            return { input in
                do {
                    let verdict = try await judge.decide(input, api: .chat, layer: layer)
                    await self.log("CHECK role=\(layer.rawValue) verdict=\(verdict.rawValue)")
                    return verdict
                } catch {
                    if !Task.isCancelled {
                        await self.log("CHECK role=\(layer.rawValue) error=\(layer.failureMessage(error))")
                    }
                    throw error
                }
            }
        }
        monitor.show = show
        monitor.onTurn = inspected
        monitor.start(
            Mission(goal, feedback: .continuous), source: Reader(source: source, audit: self),
            scriptEnabled: guarded, imageSource: guarded ? client.endpoint : nil, screen: check(.screen),
            review: check(.review)
        ) {
            job, update in
            await self.begin(job)
            do {
                let result = try await http.run(job.observationPrompt(markFindings: guarded), onText: update)
                await self.returned(job, result: result)
                return result
            } catch {
                if !Task.isCancelled { await self.log("MAIN-ERROR \(ModelError.message(for: error))") }
                throw error
            }
        }
        defer { monitor.stop() }
        var next = 30.0
        while now < Double(seconds), monitor.active {
            try await Task.sleep(for: .milliseconds(200))
            if now >= next {
                log(
                    "TICK samples=\(samples) changes=\(changes) requests=\(requests) replies=\(returns) cards=\(cards) rpm=\(monitor.callsPerMinute) \(resources)"
                )
                next += 30
            }
        }
        log(
            "HEALTH callbacks=\(axSignals) partial=\(partialReads) images=\(images) fast=\(screenCalls) review=\(reviewCalls) peak=\(peakRequests) pending=\(inFlight.count) \(resources)"
        )
        log(
            "END samples=\(samples) changes=\(changes) requests=\(requests) replies=\(returns) cards=\(cards) updates=\(updates) consecutiveDuplicates=\(repeats) active=\(monitor.active) guards=\(guarded)"
        )
        let completed = monitor.active
        if !completed {
            log(Self.interruption(monitor.lastNotice?.body ?? ""))
            let process = NSRunningApplication(processIdentifier: target.pid)
            let current = Target.windows().filter { $0.app == app }
            log(
                "IDENTITY alive=\(process != nil) sameInstance=\(target.instance?.isEqual(process) == true) sameWindow=\(current.contains { $0.id == target.id && $0.pid == target.pid }) sameAppWindows=\(current.count)"
            )
        }
        if completed && cards == 0 {
            log("未收到可发布的反馈，未通过出卡验证。仅在逐轮回看中保留的内容不计为反馈。")
        }
        let beforeStop = (samples, requests, screenCalls, reviewCalls, cards, updates)
        monitor.stop()
        await source.stop()
        try await Task.sleep(for: .milliseconds(400))
        let cleared =
            !monitor.active && monitor.turns.isEmpty && monitor.session.messages.isEmpty
            && monitor.sample == nil && monitor.draft == nil && monitor.lastNotice == nil
        let noNewWork = beforeStop == (samples, requests, screenCalls, reviewCalls, cards, updates)
        log(
            "STOPPED memoryCleared=\(cleared) pending=\(inFlight.count) noNewWork=\(noNewWork) cancelledSamples=\(cancelledSamples)"
        )
        guard cleared, noNewWork, inFlight.isEmpty else { return false }
        return completed && samples > 0 && cards > 0 && peakRequests <= 1
    }
}
