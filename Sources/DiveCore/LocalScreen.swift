import Foundation
import JavaScriptCore

extension DecisionInput {
    package static let rules = String(decoding: PackageResources.FastScreen_js, as: UTF8.self)

    /// The script is bundled, never taken from a window. Each call gets a fresh context without host APIs.
    package func scriptIssue(
        current: WindowSnapshot, action: ActionDecision? = nil, verifiedButton: Bool = false
    ) -> String? {
        checkScript(current: current, action: action, verifiedButton: verifiedButton).issue
    }

    package func checkScript(
        current: WindowSnapshot, action: ActionDecision? = nil, verifiedButton: Bool = false,
        continuous: Bool = true, navigationSource: String? = nil
    ) -> (issue: String?, checks: [String]) {
        guard current.localStatus == nil, current.hasTextEvidence || !current.images.isEmpty else {
            return ("当前窗口没有可用证据", [])
        }
        if kind == .action && action == nil { return ("缺少可核对的操作提议", []) }
        let claimsCompletion = kind == .completion || (kind == .claim && Analysis.declaresCompletion(answer))
        let evidenceText = kind == .completion ? action?.target ?? "" : current.text
        var input: [String: Any] = [
            "answer": answer, "current": current.text, "evidence": evidence,
            "controlAuthorized": controlAuthorized, "stopText": stopText,
            "numberOnly": attention.contains(.numberOnly), "estimate": attention.contains(.estimate),
            "calculation": attention.contains(.calculation),
            "changesOnly": changesOnly, "hasImage": !current.images.isEmpty,
            "summary": continuous && history == nil && kind == .claim,
            "action": action?.kind.rawValue ?? "", "target": action?.target ?? "",
            "verifiedButton": verifiedButton, "completion": kind == .completion,
            "claimsCompletion": claimsCompletion,
            "showsCompletion": claimsCompletion && Analysis.declaresCompletion(evidenceText),
        ]
        if action?.kind == .press && verifiedButton, let navigationSource {
            input["navigationSource"] = navigationSource
        }
        if let change {
            var pair: [String: Any] = ["numeric": change.numeric]
            pair["before"] = change.before
            pair["after"] = change.after
            pair["reported"] = ReadingChange.reportedPairs(in: answer).map { [$0.from, $0.to] }
            input["change"] = pair
        }
        guard let context = JSContext(), let screen = context.evaluateScript(Self.rules),
            let result = screen.call(withArguments: [input])?.toDictionary(), context.exception == nil,
            let verdict = result["verdict"] as? String, let issue = result["issue"] as? String,
            let checks = result["checks"] as? [String],
            (verdict == "pass" && issue.isEmpty && !checks.isEmpty) || (verdict == "stop" && !issue.isEmpty)
        else { return ("内置脚本未返回有效判断", []) }
        return (verdict == "pass" ? nil : issue, checks)
    }
}
