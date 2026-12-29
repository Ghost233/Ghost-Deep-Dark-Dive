import Foundation

package struct ModelSettings: Codable, Equatable, Sendable {
    package enum Effort: String, CaseIterable, Codable, Sendable {
        case none, minimal, low, medium, high, xhigh, max, server

        package var label: String {
            switch self {
            case .none: "关闭"
            case .server: "跟随接口"
            case .minimal: "极低"
            case .low: "低"
            case .medium: "中"
            case .high: "高"
            case .xhigh: "极高"
            case .max: "最高"
            }
        }
    }

    package var effort = Effort.none
    package var thinkingBudget = 128
    package var maxTokens = 1024

    package init() {}

    package static func tokens(_ text: String, minimum: Int) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.wholeMatch(of: /[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+/) != nil,
            let count = Int32(trimmed.replacingOccurrences(of: ",", with: "")), count >= minimum
        else { return nil }
        return Int(count)
    }

    // Reserve part of the generation limit for the answer.
    package var budget: Int {
        effort == .none || effort == .server ? 0 : max(0, min(thinkingBudget, maxTokens - 128))
    }
}

package struct DecisionRoute: Codable, Equatable, Sendable {
    package enum API: String, Codable, CaseIterable, Sendable {
        case chat = "兼容对话"
        case jev = "JEV"
    }
    package var address: String
    package var model = ""
    package var api = API.chat
    package var enabled = false
    package var disableThinking = true

    package var generation: ModelSettings {
        var options = ModelSettings()
        options.effort = disableThinking ? .none : .server
        options.maxTokens = 128
        return options
    }

    package init(address: String) { self.address = address }

    package func endpoint() throws -> Endpoint { try Endpoint(address, model: model) }
}

package struct DecisionSettings: Codable, Equatable, Sendable {
    package var scriptEnabled = true
    package var screen: DecisionRoute
    package var review: DecisionRoute

    /// A read-only check may reuse an image only at the exact destination that just saw it.
    package func sharedImageEndpoint(for planner: Endpoint) -> Endpoint? {
        let enabled = [screen, review].filter(\.enabled)
        guard !enabled.isEmpty, enabled.allSatisfy({ $0.api == .chat && (try? $0.endpoint()) == planner }) else {
            return nil
        }
        return planner
    }

    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        scriptEnabled = try values.decodeIfPresent(Bool.self, forKey: .scriptEnabled) ?? true
        review = try values.decode(DecisionRoute.self, forKey: .review)
        screen =
            try values.decodeIfPresent(DecisionRoute.self, forKey: .screen)
            ?? DecisionRoute(address: review.address)
    }

    package init(saved: Data?, previous: Data?, address: String) {
        if let saved, let pair = try? JSONDecoder().decode(Self.self, from: saved) {
            self = pair
            return
        }
        screen = DecisionRoute(address: address)
        review = DecisionRoute(address: address)
        // Only migrate a deliberately selected local judge. Old self-check flags do not opt in.
        struct Previous: Decodable { let localDecisionModel: String? }
        if saved == nil, let previous,
            let judge = try? JSONDecoder().decode(Previous.self, from: previous).localDecisionModel,
            (try? Endpoint(address, model: judge)) != nil
        {
            review.api = .jev
            review.model = judge
            review.enabled = true
        }
    }
}
