import DiveCore
import SwiftUI

enum ScriptPage: String, CaseIterable {
    case cases = "测试用例"
    case source = "脚本源码"
}

struct ScriptInspector: View {
    @Bindable var desk: Desk
    @State private var selected = 0
    @State private var results: [Int: ScriptExample.Result] = [:]
    @State private var previous = ""
    @State private var evidence = ""
    @State private var proposal = ""
    @State private var manual: ScriptExample.Result?
    private let examples = ScriptExample.examples

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    desk.scriptPage = nil
                } label: {
                    Label("返回防护", systemImage: "chevron.left")
                }.buttonStyle(.link)
                Spacer()
                Picker("查看内置脚本", selection: $desk.scriptPage) {
                    ForEach(ScriptPage.allCases, id: \.self) { page in
                        Text(page.rawValue).tag(Optional(page))
                    }
                }.pickerStyle(.segmented).frame(width: 215).labelsHidden()
            }
            if desk.scriptPage == .source {
                Label("FastScreen.js", systemImage: "chevron.left.forwardslash.chevron.right").font(.headline)
                Text("当前应用实际加载的只读脚本。可选择并复制，窗口内容不会作为代码执行。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: DecisionInput.rules)
                        .font(.system(size: 12, design: .monospaced)).lineSpacing(3)
                        .textSelection(.enabled).fixedSize().padding(12)
                }.frame(maxWidth: .infinity, maxHeight: .infinity).well()
            } else {
                Text("所有输入均为模拟数据。只在本机运行脚本，不读取屏幕、不请求模型、不执行操作。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Picker("选择测试用例", selection: $selected) {
                        ForEach(examples.indices, id: \.self) { i in
                            Text(
                                "\(i+1). \(examples[i].title)"
                                    + (results[i].map { $0.matches ? " · 通过" : " · 不符" } ?? "")
                            ).tag(i)
                        }
                        Divider()
                        Text("自填文字样例").tag(-1)
                    }.labelsHidden()
                    Button("运行全部 \(examples.count) 例") {
                        results = Dictionary(
                            uniqueKeysWithValues: examples.enumerated().map { ($0.offset, $0.element.run()) })
                        if let failed = examples.indices.first(where: { results[$0]?.matches == false }) {
                            selected = failed
                        } else if selected < 0 {
                            selected = 0
                        }
                    }
                }
                if results.count == examples.count {
                    Text("符合预期 \(results.values.filter(\.matches).count) / \(examples.count) · 已分别核对放行和拦截原因")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if examples.indices.contains(selected) {
                            let example = examples[selected]
                            line("模拟指令", example.input.task)
                            if example.input.changesOnly { line("提供给主脑的范围", "仅有变化的部分") }
                            if let previous = example.previous { line("上一次取样", previous) }
                            line("模拟画面文字", example.input.evidence)
                            if let change = example.input.change { line("引擎核对的变化", change.label) }
                            line("模拟主脑提议", example.input.answer)
                            if let action = example.action {
                                line("模拟动作 · 不会投递", "\(action.kind.rawValue)   \(action.target)")
                            }
                            line("预期结果", example.expectedIssue.map { "拦截 · 原因包含“\($0)”" } ?? "放行")
                            Button("运行此例") { results[selected] = example.run() }
                                .buttonStyle(.borderedProminent)
                            outcome(results[selected], compare: true)
                        } else {
                            Text("自填样例只检查取样和提议，不解析任务指令。").font(.callout).foregroundStyle(.secondary)
                            field("上一次取样（可选）", $previous)
                            field("本次取样", $evidence)
                            field("模拟主脑提议", $proposal)
                            let before = previous.trimmingCharacters(in: .whitespacesAndNewlines)
                            let example = ScriptExample(
                                "自填", "", evidence, proposal, previous: before.isEmpty ? nil : previous)
                            if !before.isEmpty {
                                line("引擎核对的变化", example.input.change?.label ?? "未找到可单独比较的变化行，跳过方向判断。")
                            }
                            Button("检查这条提议") {
                                manual = example.run()
                            }.buttonStyle(.borderedProminent)
                                .disabled(
                                    [evidence, proposal].contains {
                                        $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    })
                            outcome(manual, compare: false)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 5)
                }.frame(maxHeight: .infinity)
            }
        }.padding(16)
    }

    private func field(_ name: String, _ binding: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            TextField(name, text: binding, axis: .vertical).lineLimit(1...5)
                .textFieldStyle(.roundedBorder).onChange(of: binding.wrappedValue) { manual = nil }
        }
    }

    private func line(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func outcome(_ result: ScriptExample.Result?, compare: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let result {
                HStack {
                    Text(result.issue == nil ? "实际结果 · 放行" : "实际结果 · 拦截").fontWeight(.semibold)
                    Spacer()
                    if compare {
                        Label(
                            result.matches ? "符合预期" : "与预期不符",
                            systemImage: result.matches ? "checkmark.circle" : "exclamationmark.triangle"
                        )
                        .foregroundStyle(result.matches ? .green : .orange)
                    }
                }
                if let issue = result.issue { Text(issue).foregroundStyle(.orange).textSelection(.enabled) }
                ForEach(result.checks.indices, id: \.self) { i in
                    Text("· \(result.checks[i])").font(.callout).foregroundStyle(.secondary).textSelection(
                        .enabled)
                }
            } else {
                Text("尚未运行 · 运行后在这里查看实际结果和检查依据").font(.callout).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(11).well()
    }
}
