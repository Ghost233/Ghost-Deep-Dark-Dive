import DiveCore
import Foundation
import Observation
import Security

enum ModelRole: String, CaseIterable, Codable {
    case main, screen, review

    var label: String {
        switch self {
        case .main: "主脑"
        case .screen: "快筛"
        case .review: "复核"
        }
    }
}

// Keychain operations can wait for the login keychain to unlock. Never perform
// them from view rendering or from the screen capture callback.
actor ModelKeychain {
    private let service: String

    init(service: String = "com.ghost233.DeepDarkDive.model-key") {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func read(_ account: String) throws -> String {
        var attributes = query(account)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(attributes as CFDictionary, &result) == errSecSuccess,
            let data = result as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty
        else { throw ModelError.keychain }
        return key
    }

    func write(_ key: String?, account: String) throws {
        let match = query(account)
        guard let key else {
            let status = SecItemDelete(match as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw ModelError.keychain }
            return
        }
        let value = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(match as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(match.merging(value) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ModelError.keychain }
    }
}

/// The credential is scoped to one profile and base URL. Consent also covers the
/// selected protocol and model. Neither a test nor a copied URL grants consent.
@MainActor @Observable
final class ModelAccess {
    private let defaults: UserDefaults
    private let keychain: ModelKeychain
    private var approvals: [String: [String]]
    private var remembered: Set<String>
    private var drafts: [String: (base: URL?, value: String)] = [:]
    private var loaded: [String: String] = [:]
    private(set) var saving: Set<String> = []

    init(defaults: UserDefaults, keychain: ModelKeychain = ModelKeychain()) {
        self.defaults = defaults
        self.keychain = keychain
        approvals = defaults.dictionary(forKey: "modelApprovals") as? [String: [String]] ?? [:]
        remembered = Set(defaults.stringArray(forKey: "savedModelKeys") ?? [])
    }

    func approved(_ profile: String, endpoint: Endpoint, api: DecisionRoute.API) -> Bool {
        approvals[profile] == [endpoint.base.absoluteString, endpoint.model, api.rawValue]
    }

    func approve(_ profile: String, endpoint: Endpoint?, api: DecisionRoute.API = .chat) {
        approvals[profile] = endpoint.map { [$0.base.absoluteString, $0.model, api.rawValue] }
        persistApprovals()
    }

    private func persistApprovals() {
        // An ephemeral key may select a different upstream account than an
        // anonymous request. Its consent must not survive the key.
        var persistent = approvals
        for profile in drafts.keys { persistent[profile] = nil }
        defaults.set(persistent, forKey: "modelApprovals")
    }

    func draft(_ profile: String) -> String { drafts[profile]?.value ?? "" }

    func clearDraft(_ profile: String) {
        drafts[profile] = nil
        persistApprovals()
    }

    func revoke(_ profile: String) {
        if approvals[profile] != nil { approve(profile, endpoint: nil) }
    }

    func edit(_ profile: String, value: String, base: URL? = nil) {
        drafts[profile] = value.isEmpty ? nil : (base, value)
        revoke(profile)
    }

    private func account(_ profile: String, _ base: URL) -> String {
        profile + " " + base.absoluteString
    }

    func saved(_ profile: String, base: URL) -> Bool {
        remembered.contains(account(profile, base))
    }

    func save(_ profile: String, base: URL, remove: Bool) async throws {
        guard saving.insert(profile).inserted else { return }
        defer { saving.remove(profile) }
        let id = account(profile, base)
        let value = draft(profile).trimmingCharacters(in: .whitespacesAndNewlines)
        if !remove {
            guard drafts[profile]?.base == base else { throw CancellationError() }
            try ModelClient.validateAPIKey(value)
        }
        try await keychain.write(remove ? nil : value, account: id)
        if remove { remembered.remove(id) } else { remembered.insert(id) }
        defaults.set(remembered.sorted(), forKey: "savedModelKeys")
        loaded[id] = remove ? nil : value
    }

    func forget(_ profile: String) async throws {
        guard saving.insert(profile).inserted else { return }
        defer { saving.remove(profile) }
        for id in remembered.filter({ $0.hasPrefix(profile + " ") }) {
            try await keychain.write(nil, account: id)
            loaded[id] = nil
            remembered.remove(id)
            defaults.set(remembered.sorted(), forKey: "savedModelKeys")
        }
        edit(profile, value: "")
    }

    func resolve(_ profile: String, base: URL) async throws -> String {
        let id = account(profile, base)
        if draft(profile).isEmpty, remembered.contains(id), loaded[id] == nil {
            let key = try await keychain.read(id)
            try Task.checkCancellation()
            loaded[id] = key
        }
        return try key(profile, base: base)
    }

    func key(_ profile: String, base: URL) throws -> String {
        let value = draft(profile).trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty {
            guard drafts[profile]?.base == base else { throw CancellationError() }
            try ModelClient.validateAPIKey(value)
            return value
        }
        let id = account(profile, base)
        guard remembered.contains(id) else { return "" }
        guard let key = loaded[id] else { throw ModelError.keychain }
        return key
    }
}
