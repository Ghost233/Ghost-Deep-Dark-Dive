import AppKit
import DiveCore

enum ControlGate {
    static func allows(_ target: Target, mode: RunMode, front: pid_t?, windows: [Target]) -> Bool {
        denial(target, mode: mode, front: front, windows: windows) == nil
    }

    static func denial(_ target: Target, mode: RunMode, front: pid_t?, windows: [Target]) -> ActionError? {
        guard mode.acts else { return .denied }
        guard windows.contains(where: { $0.id == target.id && $0.pid == target.pid }) else {
            return .question("当前桌面未找到「\(target.app)」的原窗口。请恢复窗口或重新选择。")
        }
        guard let selected = windows.first(where: { $0.pid == target.pid }), selected.id == target.id else {
            return .question("「\(target.app)」正在使用另一个窗口。请切回所选窗口后重试。")
        }
        guard selected == target else {
            return .question("所选窗口的标题、位置或应用实例已变化。请重新核对窗口后再开始。")
        }
        if !mode.isBackground {
            guard front == target.pid else {
                return .question("按键会发给前台应用。请先切到「\(target.app)」再开始操作。只需接收提醒可用后台观察。")
            }
            guard windows.first == target else {
                return .question("「\(target.app)」的目标窗口被遮挡。请把它移到最前面再开始操作。")
            }
        }
        return nil
    }

    static func validate(_ target: Target, mode: RunMode) throws {
        try Task.checkCancellation()
        guard !Permissions.locked else { throw ActionError.question(CaptureProblem.locked.localizedDescription) }
        guard Permissions.permitsAX(target), CGPreflightListenEventAccess() else { throw ActionError.permission }
        if let problem = denial(
            target, mode: mode, front: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            windows: Target.windows(includingFixture: target.pid))
        {
            throw problem
        }
        try Task.checkCancellation()
    }
}

/// Invoked only with the PID of a fixture that this test process owns.
package func exerciseButton(in target: Target, mode: RunMode) async throws {
    try ControlGate.validate(target, mode: mode)
    let native = NativeInput()
    let buttons = try await native.prepare(target)
    guard buttons.contains("下一页") else { throw ActionError.unsupported }
    try await native.send(
        ActionDecision.parse(#"{"action":"press","target":"下一页","reason":"测试翻页"}"#),
        to: target, mode: mode)
}

/// A changed frame is a reason to re-examine the scene, not proof of task completion.
struct PendingStep {
    let target: String
    let sentAt: TimeInterval
    let before: WindowSnapshot

    func hasEffect(_ after: WindowSnapshot) -> Bool {
        guard after.capturedAt > sentAt, after.localStatus == nil else { return false }
        let direction: Int
        switch target {
        case "下一页", "Next Page": direction = 1
        case "上一页", "Previous Page": direction = -1
        default: direction = 0
        }
        if direction != 0 {
            let pages = Self.pageNumbers(before.text)
            if let page = pages.first {
                return pages.count == 1 && Self.pageNumbers(after.text) == [page + direction]
            }
        }
        if after.updatesOnlyClocks(from: before, instruction: "") { return false }
        return after.text != before.text || after.images != before.images
    }

    private static func pageNumbers(_ text: String) -> Set<Int> {
        let matches = text.matches(of: /第[ \t]*([0-9]{1,8})[ \t]*页|(?i:\bpage)[ \t]+([0-9]{1,8})\b/)
        return Set(
            matches.compactMap { result in
                guard let digits = result.1 ?? result.2 else { return nil }
                return Int(digits)
            })
    }
}

extension Scope {
    /// Observation can span several windows. A proposed action and its proof belong to just one receiver.
    func boundForOperation(_ mode: RunMode, instruction: String, windows: [Target]) throws -> Scope {
        guard mode.acts else { throw ActionError.denied }
        let matched = matches(windows)
        let named = DesktopLayout.mentioned(in: instruction, names: matched.map(\.app))
        let eligible = self == .desktop && !named.isEmpty ? matched.filter { named.contains($0.app) } : matched
        if mode == .background && self == .desktop && Set(eligible.map(\.pid)).count != 1 {
            throw ActionError.question("后台操作需要明确的接收者。请选择一个应用，或在任务中写出唯一的应用名。")
        }
        guard let target = eligible.first else { throw ActionError.question("未在当前桌面找到操作窗口。请打开目标窗口并重新选择。") }
        return .window(target)
    }
}

/// The operation is cancelled on the first Esc. Keep only the keyboard shortcut alive briefly.
@MainActor
final class OperationTakeover {
    enum Signal { case manual, pause, stop }
    private static let interval = 0.6
    private let mode: RunMode
    private let handle: @MainActor (Signal) -> Void
    private var global: Any?
    private var local: Any?
    private var firstEscape: TimeInterval?
    private var expiry: Task<Void, Never>?
    private var cancelled = false

    init(mode: RunMode, handle: @escaping @MainActor (Signal) -> Void) {
        self.mode = mode
        self.handle = handle
    }

    func listen(to pid: pid_t) throws {
        guard mode.acts else { throw ActionError.denied }
        global = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel, .leftMouseDragged]
        ) { [weak self] event in
            guard let self, !self.cancelled,
                event.cgEvent?.getIntegerValueField(.eventSourceUserData) != NativeInput.eventTag
            else { return }
            if event.type == .keyDown, self.keyDown(event.keyCode, at: event.timestamp, repeating: event.isARepeat)
            {
                return
            }
            guard !self.cancelled, self.firstEscape == nil else { return }
            if self.mode == .drive || NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                self.handle(.manual)
            }
        }
        local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if self?.keyDown(event.keyCode, at: event.timestamp, repeating: event.isARepeat) == true { return nil }
            return event
        }
        guard global != nil && local != nil else {
            cancel()
            throw ActionError.permission
        }
    }

    func keyDown(_ code: UInt16, at time: TimeInterval, repeating: Bool) -> Bool {
        guard mode.acts, !cancelled else { return false }
        guard code == 53 else {
            if firstEscape != nil { cancel() }
            return false
        }
        guard !repeating else { return true }
        if let firstEscape {
            guard time > firstEscape else { return true }
            cancel()
            guard time - firstEscape <= Self.interval else { return false }
            handle(.stop)
        } else {
            firstEscape = time
            expiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.interval))
                if !Task.isCancelled { self?.cancel() }
            }
            handle(.pause)
        }
        return true
    }

    func cancel() {
        cancelled = true
        expiry?.cancel()
        expiry = nil
        if let global { NSEvent.removeMonitor(global) }
        if let local { NSEvent.removeMonitor(local) }
        local = nil
        global = nil
    }
}

@MainActor
final class ControlSession {
    let target: Target
    let mode: RunMode
    private let native = NativeInput()
    private var steps = 0
    private var previous = ""
    private var sent: PendingStep?
    var waitingForEffect: Bool { sent != nil }

    init(target: Target, mode: RunMode) throws {
        self.target = target
        self.mode = mode
        try ControlGate.validate(target, mode: mode)
    }

    func received(_ snapshot: WindowSnapshot) throws {
        guard let step = sent else { return }
        if step.hasEffect(snapshot) {
            sent = nil
        } else if snapshot.capturedAt - step.sentAt > 4 {
            throw ActionError.noEffect
        }
    }

    func infer(
        _ job: Analysis, client: ModelClient, valid: @MainActor () -> Bool,
        proposed: @MainActor (Inference) -> Void,
        verify: @MainActor (ActionDecision?, String, Bool) async throws -> Void
    ) async throws -> Inference {
        guard steps < 20 else { throw ActionError.limit }
        try ControlGate.validate(target, mode: mode)
        let buttons = try await native.prepare(target)
        try Task.checkCancellation()
        let extra = previous + "\n本轮可按的唯一按钮：" + buttons.joined(separator: "、")
        let response = try await client.run(job.actionPrompt(application: target.app, lastStep: extra))
        try Task.checkCancellation()
        guard valid(), sent == nil else { throw ActionError.changed }
        proposed(response)
        let decision = try ActionDecision.parse(response.text)
        let text: String
        switch decision.kind {
        case .done:
            guard job.observation.text.contains(decision.target) else { throw ActionError.unverified }
            try await verify(decision, "用户目标已完成。\(decision.reason)\n依据：\(decision.target)", false)
            try Task.checkCancellation()
            guard valid() else { throw ActionError.changed }
            try ControlGate.validate(target, mode: mode)
            throw ActionError.finished("已结束 · \(decision.reason)\n依据：\(decision.target)")
        case .ask, .wait:
            try await verify(nil, decision.reason, false)
            if decision.kind == .ask { throw ActionError.question(decision.reason) }
            text = decision.reason
        case .press, .key:
            guard decision.kind != .press || buttons.contains(decision.target) else {
                throw ActionError.unsupported
            }
            try await verify(
                decision, "\(decision.kind.rawValue) \(decision.target) · \(decision.reason)",
                decision.kind == .press)
            try Task.checkCancellation()
            guard valid(), sent == nil else { throw ActionError.changed }
            try ControlGate.validate(target, mode: mode)
            try await native.send(decision, to: target, mode: mode)
            try Task.checkCancellation()
            steps += 1
            sent = PendingStep(
                target: decision.target, sentAt: ProcessInfo.processInfo.systemUptime,
                before: job.observation)
            previous = "第 \(steps) 步已发送 \(decision.kind.rawValue) \(decision.target)。本轮以新的可见状态为准。"
            text = "已发出 \(decision.target)，正在核对变化。\n" + decision.reason
        }
        return Inference(
            text: text, firstToken: nil, total: response.total, computeDuration: response.computeDuration,
            reasoningTokens: response.reasoningTokens)
    }
}
