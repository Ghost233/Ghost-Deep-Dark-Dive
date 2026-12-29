import Foundation

package enum ModelError: Error, LocalizedError, Equatable {
    case invalidEndpoint, unavailable, timeout, notFound, invalidReply, truncated, invalidTool, generationLimit
    case http(Int)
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
            parts.port != 3425, (1...65535).contains(parts.port ?? 80)
        else { throw ModelError.invalidEndpoint }
        if host == "localhost" { parts.host = "127.0.0.1" }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        guard let url = parts.url else { throw ModelError.invalidEndpoint }
        self.base = url
        self.model = name
    }
}
