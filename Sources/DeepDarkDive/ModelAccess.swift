import DiveCore
import Foundation
import Observation
import Security

enum ModelRole: String, CaseIterable {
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

/// The credential is scoped to one role and base URL. Consent also covers the
/// selected protocol and model. Neither a test nor a copied URL grants consent.
@MainActor @Observable
final class ModelAccess {
    private let defaults: UserDefaults
    private let keychain: ModelKeychain
    private var approvals: [String: [String]]
    private var remembered: Set<String>
    private var drafts: [ModelRole: (base: URL?, value: String)] = [:]
    private var loaded: [String: String] = [:]
    private(set) var saving: Set<ModelRole> = []

    init(defaults: UserDefaults, keychain: ModelKeychain = ModelKeychain()) {
        self.defaults = defaults
        self.keychain = keychain
        approvals = defaults.dictionary(forKey: "modelApprovals") as? [String: [String]] ?? [:]
        remembered = Set(defaults.stringArray(forKey: "savedModelKeys") ?? [])
    }

    func approved(_ role: ModelRole, endpoint: Endpoint, api: DecisionRoute.API) -> Bool {
        approvals[role.rawValue] == [endpoint.base.absoluteString, endpoint.model, api.rawValue]
    }

    func approve(_ role: ModelRole, endpoint: Endpoint?, api: DecisionRoute.API = .chat) {
        approvals[role.rawValue] = endpoint.map { [$0.base.absoluteString, $0.model, api.rawValue] }
        persistApprovals()
    }

    private func persistApprovals() {
        // An ephemeral key may select a different upstream account than an
        // anonymous request. Its consent must not survive the key.
        var persistent = approvals
        for role in drafts.keys { persistent[role.rawValue] = nil }
        defaults.set(persistent, forKey: "modelApprovals")
    }

    func draft(_ role: ModelRole) -> String { drafts[role]?.value ?? "" }

    func clearDraft(_ role: ModelRole) {
        drafts[role] = nil
        persistApprovals()
    }

    func revoke(_ role: ModelRole) {
        if approvals[role.rawValue] != nil { approve(role, endpoint: nil) }
    }

    func edit(_ role: ModelRole, value: String, base: URL? = nil) {
        drafts[role] = value.isEmpty ? nil : (base, value)
        revoke(role)
    }

    private func account(_ role: ModelRole, _ base: URL) -> String {
        role.rawValue + " " + base.absoluteString
    }

    func saved(_ role: ModelRole, base: URL) -> Bool {
        remembered.contains(account(role, base))
    }

    func save(_ role: ModelRole, base: URL, remove: Bool) async throws {
        guard saving.insert(role).inserted else { return }
        defer { saving.remove(role) }
        let id = account(role, base)
        let value = draft(role).trimmingCharacters(in: .whitespacesAndNewlines)
        if !remove {
            guard drafts[role]?.base == base else { throw CancellationError() }
            try ModelClient.validateAPIKey(value)
        }
        try await keychain.write(remove ? nil : value, account: id)
        if remove { remembered.remove(id) } else { remembered.insert(id) }
        defaults.set(remembered.sorted(), forKey: "savedModelKeys")
        loaded[id] = remove ? nil : value
    }

    func resolve(_ role: ModelRole, base: URL) async throws -> String {
        let id = account(role, base)
        if draft(role).isEmpty, remembered.contains(id), loaded[id] == nil {
            let key = try await keychain.read(id)
            try Task.checkCancellation()
            loaded[id] = key
        }
        return try key(role, base: base)
    }

    func key(_ role: ModelRole, base: URL) throws -> String {
        let value = draft(role).trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty {
            guard drafts[role]?.base == base else { throw CancellationError() }
            try ModelClient.validateAPIKey(value)
            return value
        }
        let id = account(role, base)
        guard remembered.contains(id) else { return "" }
        guard let key = loaded[id] else { throw ModelError.keychain }
        return key
    }
}
