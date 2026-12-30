import DiveCore
import Foundation

/// A profile owns its generation settings. Its credential stays in ModelAccess.
struct ModelProfile: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    var address: String
    var model: String
    var api: DecisionRoute.API = .chat
    var generation = ModelSettings()

    var label: String {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? (model.isEmpty ? "未命名配置" : model) : title
    }
    func endpoint() throws -> Endpoint { try Endpoint(address, model: model) }
}

struct ModelLibrary: Codable, Equatable {
    var profiles: [ModelProfile]
    private var choices: [ModelRole: String]
    var scriptEnabled: Bool
    var screenEnabled: Bool
    var reviewEnabled: Bool

    init(defaults: UserDefaults) {
        if let data = defaults.data(forKey: "modelLibrary"),
            let saved = try? JSONDecoder().decode(Self.self, from: data),
            ModelRole.allCases.allSatisfy({ role in
                saved.profiles.contains { $0.id == saved.choices[role] && (role != .main || $0.api == .chat) }
            })
        {
            self = saved
            return
        }
        let saved = defaults.data(forKey: "modelSettings")
        let base = defaults.string(forKey: "address") ?? Endpoint.defaultAddress
        let old = DecisionSettings(
            saved: defaults.data(forKey: "decisionSettings"), previous: saved, address: base)
        let primary = ModelProfile(
            id: ModelRole.main.rawValue, name: "默认模型", address: base,
            model: defaults.string(forKey: "model") ?? Endpoint.defaultModel,
            generation: saved.flatMap { try? JSONDecoder().decode(ModelSettings.self, from: $0) } ?? .init())
        profiles = [primary]
        choices = [.main: primary.id]
        scriptEnabled = old.scriptEnabled
        screenEnabled = old.screen.enabled
        reviewEnabled = old.review.enabled
        // Old IDs are also Keychain account prefixes. Never merge credentials
        // just because two old routes happen to have the same model name.
        let accounts = defaults.stringArray(forKey: "savedModelKeys") ?? []
        for (role, config) in [(ModelRole.screen, old.screen), (.review, old.review)] {
            if config.enabled || !config.model.isEmpty || config.address != base || config.api == .jev
                || accounts.contains(where: { $0.hasPrefix(role.rawValue + " ") })
            {
                profiles.append(
                    ModelProfile(
                        id: role.rawValue, name: role.label + "模型", address: config.address,
                        model: config.model, api: config.api, generation: config.generation))
                choices[role] = role.rawValue
            } else {
                choices[role] = primary.id
            }
        }
    }

    subscript(role: ModelRole) -> ModelProfile {
        get { profiles.first { $0.id == choices[role] }! }
        set {
            guard let i = profiles.firstIndex(where: { $0.id == choices[role] }), profiles[i].id == newValue.id
            else { return }
            profiles[i] = newValue
        }
    }

    func enabled(_ role: ModelRole) -> Bool {
        switch role {
        case .main: true
        case .screen: screenEnabled
        case .review: reviewEnabled
        }
    }

    func roles(using id: String) -> [ModelRole] { ModelRole.allCases.filter { choices[$0] == id } }

    mutating func select(_ id: String, for role: ModelRole) {
        guard let profile = profiles.first(where: { $0.id == id }), role != .main || profile.api == .chat
        else { return }
        choices[role] = id
    }

    mutating func add() -> String {
        let id = UUID().uuidString
        profiles.append(
            ModelProfile(id: id, name: "新配置 \(profiles.count + 1)", address: Endpoint.defaultAddress, model: ""))
        return id
    }

    mutating func remove(_ id: String) {
        guard roles(using: id).isEmpty else { return }
        profiles.removeAll { $0.id == id }
    }

    func sharedImageEndpoint(for main: Endpoint) -> Endpoint? {
        let layers = [ModelRole.screen, .review].filter(enabled)
        guard !layers.isEmpty, layers.allSatisfy({ self[$0].api == .chat && (try? self[$0].endpoint()) == main })
        else { return nil }
        return main
    }
}
