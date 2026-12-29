import Foundation

/// A single POST as seen by this client. Carries timing and protocol metadata only.
package struct HTTPActivity: Sendable, Identifiable {
    package enum Phase: String, Sendable {
        case sending = "等待响应"
        case headers = "等待首字"
        case reasoning = "收到思考片段"
        case streaming = "正在输出"
        case tool = "接收动作"
        case completed = "已完成"
        case failed = "请求失败"
        case cancelled = "已取消"
    }

    package let id = UUID()
    package let model: String
    package let layer: DecisionLayer?
    package let startedAt = Date()
    package let started = ProcessInfo.processInfo.systemUptime
    package private(set) var phase: Phase = .sending
    package private(set) var code: Int?
    package private(set) var firstText: TimeInterval?
    package private(set) var finished: TimeInterval?
    package var running: Bool { finished == nil }

    package init(model: String, layer: DecisionLayer? = nil) {
        self.model = model
        self.layer = layer
    }

    package func elapsed(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
        max(0, (finished ?? now) - started)
    }

    package mutating func advance(_ phase: Phase, code: Int? = nil) {
        self.phase = phase
        if let code { self.code = code }
        if phase == .streaming && firstText == nil { firstText = elapsed() }
        if phase == .completed || phase == .failed || phase == .cancelled {
            finished = ProcessInfo.processInfo.systemUptime
        }
    }
}
