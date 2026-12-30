import Foundation

package enum ModelError: Error, LocalizedError, Equatable {
    case invalidEndpoint, unavailable, timeout, notFound, invalidReply, truncated, invalidTool, generationLimit
    case http(Int)
    case invalidAPIKey, keychain, serviceError
    case invalidObservation(String)

    package static func message(for error: Error) -> String {
        let failure = (error as? URLError)?.code == .timedOut ? .timeout : (error as? ModelError ?? .unavailable)
        return failure.localizedDescription
    }

    package var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "请输入本机 HTTP 接口和模型名。仅允许回环地址，不允许外部分组。"
        case .unavailable: "无法连接本地模型，请检查接口地址、端口和服务状态。"
        case .timeout: "本地模型响应超时。"
        case .notFound: "接口未列出这个模型，请检查名称和运行状态。"
        case .invalidReply: "未收到可用的模型回复。"
        case .invalidObservation: "本轮判断格式无法识别，未发布。原答可在逐轮回看中查看。"
        case .truncated: "回复中途断开，未采纳不完整的内容。"
        case .generationLimit: "已达到生成上限。请调低思考预算或提高生成上限。"
        case .invalidTool: "无法验证这一步操作，已拦截。"
        case .invalidAPIKey: "请只填写 API 密钥，去掉 Bearer 前缀、空格和换行。"
        case .keychain: "无法访问已存的 API 密钥。请检查登录钥匙串，或重新填写密钥。"
        case .serviceError: "接口已响应，但回复中包含服务错误。请检查代理和上游模型的运行状态。"
        case .http(401): "HTTP 401 · 认证失败，请检查此接口的 API 密钥。"
        case .http(403): "HTTP 403 · 拒绝访问，请检查 API 密钥和模型权限。"
        case .http(404): "HTTP 404 · 请核对模型名和完整接口基址，包括服务要求的路径（如 /v1）。"
        case .http(503): "HTTP 503 · 模型服务暂不可用，请检查所选模型是否已就绪。"
        case .http(let code): "本地接口返回 HTTP \(code)，请检查模型与输入格式。"
        }
    }
}

package struct Endpoint: Equatable, Sendable {
    package static let defaultAddress = "http://127.0.0.1:54841/v1"
    package static let defaultModel = "summarymodel"
    package let base: URL
    package let model: String

    package init(_ address: String = defaultAddress, model: String = defaultModel) throws {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.lowercased().hasPrefix("group/"),
            var parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
            let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
            let host = parts.host?.lowercased(), ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host),
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
            (1...65535).contains(parts.port ?? 80)
        else { throw ModelError.invalidEndpoint }
        if host == "localhost" { parts.host = "127.0.0.1" }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        guard let url = parts.url else { throw ModelError.invalidEndpoint }
        self.base = url
        self.model = name
    }
}
