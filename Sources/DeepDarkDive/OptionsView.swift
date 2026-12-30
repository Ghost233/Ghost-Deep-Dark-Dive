import DiveCore
import DiveMac
import SwiftUI

struct OptionsView: View {
    @Bindable var desk: Desk
    private var desktop: Bool { desk.readsDesktop }

    var body: some View {
        Picker("设置", selection: $desk.page) {
            ForEach(SettingsPage.allCases, id: \.self) { page in
                Text(page.rawValue).tag(page)
            }
        }.pickerStyle(.segmented).labelsHidden()
        if !desk.issue.isEmpty { Text(desk.issue).foregroundStyle(.orange) }
        if desk.monitor.active {
            Text("更改设置会暂停当前任务。").font(.callout).foregroundStyle(.secondary)
        }
        switch desk.page {
        case .brain: brainOptions
        case .model: ModelLibraryView(desk: desk)
        case .defense: defenseOptions
        case .access: accessOptions
        }
        Button {
            desk.refresh()
            desk.issue = ""
            desk.settings = false
        } label: {
            Text("返回任务").frame(maxWidth: .infinity)
        }.controlSize(.large)
    }

    @ViewBuilder private var brainOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("主脑 · 观察与规划", systemImage: "desktopcomputer").font(.headline)
                Spacer()
                Button(desk.checking ? "取消测试" : "测试主脑") {
                    if desk.checking { desk.cancelCheck() } else { desk.checkModel() }
                }.disabled(desk.monitor.active || !desk.access.saving.isEmpty).controlSize(.small)
            }
            ModelPicker(desk: desk, role: .main)
            Text("使用所选模型理解指令、分析画面和提出操作。测试只发送校验词 PINE。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !desk.connection.isEmpty { Text(desk.connection).font(.callout) }
        }.padding(11).well()
        let main = desk.models[.main].id
        if desk.models.roles(using: main).count == 3 {
            Label("快筛和复核已选用同一配置", systemImage: "link")
                .font(.callout).foregroundStyle(.secondary)
        } else {
            Button("让快筛和复核共用此配置") {
                desk.models.select(main, for: .screen)
                desk.models.select(main, for: .review)
            }.disabled(desk.checking || !desk.validModel)
        }
        Text("共用配置会同步接口、密钥、模型、数据授权和生成设置。防护开关保持不变，也可在「任务防护」中分别选用。")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var defenseOptions: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(checkOrder).font(.callout.weight(.medium))
            Text("只读观察中，未通过的内容仅存入逐轮回看，观察继续。操作有风险时暂停并说明原因。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("前置 · 内置脚本", systemImage: "shield.checkered").font(.headline)
                Spacer()
                Toggle("启用前置脚本", isOn: $desk.models.scriptEnabled)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            Text(scriptHint)
                .font(.caption).foregroundStyle(desk.models.scriptEnabled ? Color.secondary : .orange)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 14) {
                Button {
                    desk.scriptPage = .source
                } label: {
                    Label("查看脚本", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                Button {
                    desk.scriptPage = .cases
                } label: {
                    Label("测试用例 · \(ScriptExample.examples.count)", systemImage: "checklist")
                }
            }.buttonStyle(.link)
            Text("用例使用模拟数据，可在运行前查看输入和预期结果。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(11).well()
        if desk.models.screenEnabled || desk.models.reviewEnabled {
            let planner = try? Endpoint(desk.address, model: desk.model)
            let shared = planner.flatMap { desk.models.sharedImageEndpoint(for: $0) } != nil
            Label(
                shared ? "各层使用相同密钥时，核对可复用主脑已读取的画面。" : "防护只核对文字。看图核对需各层共用主脑的对话接口、模型和密钥。",
                systemImage: shared ? "photo" : "text.alignleft"
            )
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        DecisionCard(desk: desk, enabled: $desk.models.screenEnabled, layer: .screen)
        DecisionCard(desk: desk, enabled: $desk.models.reviewEnabled, layer: .review)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Magpie · group/jev", systemImage: "lock.fill")
                Spacer()
                Button("测试固定样例", action: desk.checkGroup).controlSize(.small)
                    .disabled(desk.checking || desk.monitor.active)
            }
            if !desk.connection.isEmpty {
                Text(desk.connection).font(.caption)
            }
            Text("此分组会转到云端。仅可手动测试虚构样例，不接收真实任务或画面。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(11).well()
    }

    private var checkOrder: String {
        var steps = ["主脑提议"]
        if desk.models.scriptEnabled { steps.append("脚本") }
        if desk.models.screenEnabled { steps.append("快筛") }
        if desk.models.reviewEnabled { steps.append(desk.models.screenEnabled ? "按需复核" : "复核") }
        steps.append("发布或执行")
        return steps.joined(separator: " → ")
    }

    private var scriptHint: String {
        if desk.models.scriptEnabled { return "脚本检查数值冲突、完成依据和操作范围。原答被拦后，只单独检查仍有依据的部分。可用前后两次取样测试。" }
        if desk.models.screenEnabled { return "已跳过脚本。重要提议直接进入第一层快筛。" }
        if desk.models.reviewEnabled { return "已跳过脚本和快筛。重要提议直接进入第二层复核。" }
        return "三项检查都已关闭。窗口、权限和操作范围限制仍然有效。"
    }

    @ViewBuilder private var accessOptions: some View {
        Text("读取方式").font(.headline)
        Picker("读取方式", selection: $desk.reading) {
            ForEach(ReadMode.allCases, id: \.self) { value in
                Text(value.rawValue).tag(value).disabled(desktop && value == .ax)
            }
        }.pickerStyle(.segmented).labelsHidden()
        Text(explanation).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if !desk.currentMode.acts {
            VStack(alignment: .leading, spacing: 8) {
                Picker("画面尺寸", selection: $desk.capture.scale) {
                    ForEach(CaptureOptions.Scale.allCases, id: \.self) { scale in
                        Text(scale == .full ? "原始" : "\(scale.rawValue)%").tag(scale)
                    }
                }.pickerStyle(.segmented)
                Picker("画面色彩", selection: $desk.capture.grayscale) {
                    Text("原色").tag(false)
                    Text("黑白").tag(true)
                }.pickerStyle(.segmented)
                Text("默认保留所选范围的全部像素。缩小可能看不清小字，黑白会丢失颜色信息。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(11).well().disabled(desk.reading == .ax)
        }
        HStack {
            Text("系统权限").font(.headline)
            Spacer()
            Button("重新检查") {
                desk.refresh()
                desk.issue = desk.permissionHint ?? ""
            }.buttonStyle(.link)
        }
        VStack(spacing: 9) {
            access(
                "录屏与系统录音", enabled: desk.canReadPixels, required: desk.needsScreen, symbol: "display",
                pane: "ScreenCapture", request: Permissions.requestScreen)
            Divider()
            access(
                "辅助功能（设备控制）", enabled: desk.canReadAX, required: desk.currentMode.acts || desk.reading == .ax,
                symbol: "accessibility", pane: "Accessibility"
            ) {
                _ = Permissions.permitsAX(desk.selected, prompt: true)
            }
            Divider()
            access(
                "输入监控", enabled: desk.canInterrupt, required: desk.currentMode.acts, symbol: "hand.raised",
                pane: "ListenEvent"
            ) { _ = CGRequestListenEventAccess() }
            if desk.currentMode.acts && !desk.canPost {
                Text("键盘和鼠标事件需要系统允许控制电脑。原生控件可通过辅助功能直接操作。")
                    .foregroundStyle(.secondary).font(.caption)
            }
        }.padding(11).well()
        Text("录屏权限只用于看图，不录制系统声音，不使用麦克风。输入监控仅在操作时用于接管。授权后若状态未更新，请退出重开再检查。")
            .font(.caption).foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 7) {
            Toggle(isOn: $desk.experimentalControls) {
                Label("实验性操作", systemImage: "hand.raised.fill").font(.headline)
            }.toggleStyle(.switch).tint(.operation)
            Text("仅本次运行有效。开启后仍需选择操作模式并手动开始。操作可点击、拖动、输入文字和使用系统剪贴板。前台操作可以切换应用。请选择可恢复的测试窗口。")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Text("按 Esc 暂停，连按两次强制终止。关闭开关会停止操作，退出后恢复只读。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(11).well()
    }

    private var explanation: String {
        switch desk.reading {
        case .automatic:
            desktop ? "持续看可见桌面，按需在本机识字。" : "持续看目标画面，辅助功能和本机识字补充文字。"
        case .ax: "仅读取目标应用提供的辅助功能信息，不截图。"
        case .visual: desktop ? "将每个显示器的可见画面交给本地模型，适合图表和布局。" : "将目标窗口的画面和辅助功能文字一起交给本地模型。"
        }
    }

    private func access(
        _ title: String, enabled: Bool, required: Bool, symbol: String, pane: String,
        request: @escaping () -> Void
    ) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            if !required { Text("可选").font(.caption).foregroundStyle(.tertiary) }
            Spacer()
            if enabled {
                Label("已允许", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("申请") {
                    request()
                    desk.refresh()
                }.controlSize(.small)
                Button("打开设置") {
                    if let url = URL(
                        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane)
                    {
                        NSWorkspace.shared.open(url)
                    }
                }.buttonStyle(.link).font(.caption)
            }
        }
    }
}

private struct DecisionCard: View {
    @Bindable var desk: Desk
    @Binding var enabled: Bool
    let layer: DecisionLayer
    private var role: ModelRole { layer == .screen ? .screen : .review }

    private var name: String { layer == .screen ? "快筛" : "复核" }
    private var testing: Bool { desk.testingLayer == layer }
    private var hint: String {
        if layer == .screen {
            if !enabled {
                return desk.models.reviewEnabled ? "快筛已关。重要提议直接复核。" : "两层模型均未启用。可选用同一配置或分别选择。"
            }
            return desk.models.reviewEnabled
                ? "有疑点或快筛失败时交给第二层。无疑点的普通事实直接发布。"
                : "复核未开启。需复核的观察结果不会显示，需复核的操作会暂停。"
        }
        if !enabled { return "未启用独立复核。" }
        return "核对疑点、操作和完成声明。证据不足、存在矛盾或复核失败时不放行。"
    }
    private var valid: Bool { (try? desk.models[role].endpoint()) != nil }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Label(
                    layer == .screen ? "第一层 · 模型快筛" : "第二层 · 模型复核",
                    systemImage: layer == .screen ? "bolt.shield" : "checkmark.shield"
                ).font(.headline)
                Spacer()
                Button(testing ? "取消" : "测试\(name)") {
                    if testing { desk.cancelCheck() } else { desk.checkDecision(layer) }
                }.controlSize(.small)
                    .disabled(!testing && (!valid || desk.monitor.active || desk.checking))
                    .help("单独用虚构样例测试\(name)接口，不读取真实画面。")
                Toggle("启用\(layer.rawValue)", isOn: $enabled).labelsHidden().toggleStyle(.switch)
                    .controlSize(.small).disabled(!valid && !enabled)
            }
            Text(hint)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("测试内容") {
                Text(
                    "模拟指令 · \(Desk.testClaim.task)\n可见文字 · \(Desk.testClaim.evidence)\n提议 · \(Desk.testClaim.answer)\n预期 · \(layer == .screen ? "escalate，转交复核" : "contradicted，与证据矛盾")"
                )
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.font(.caption)
            ModelPicker(desk: desk, role: role)
            if enabled && !valid {
                Text("请输入合法的本机接口和模型名。").font(.caption).foregroundStyle(.orange)
            } else if let result = desk.results[layer] {
                Text(result).font(.caption.monospacedDigit()).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(11).well()
    }
}

private struct ModelPicker: View {
    let desk: Desk
    let role: ModelRole

    var body: some View {
        let profile = desk.models[role]
        HStack {
            Picker(
                "模型",
                selection: Binding(
                    get: { desk.models[role].id },
                    set: { desk.models.select($0, for: role) }
                )
            ) {
                ForEach(desk.models.profiles.filter { role != .main || $0.api == .chat }) { item in
                    Text(verbatim: item.label).tag(item.id)
                }
            }.accessibilityLabel(role.label + "的模型配置").disabled(desk.checking)
            Button("配置") { desk.configure(profile.id) }.buttonStyle(.link)
        }
        Text(verbatim: profile.model.isEmpty ? "请先填写模型名" : profile.model)
            .lineLimit(1).truncationMode(.middle).help(profile.model).font(.caption).foregroundStyle(.secondary)
        if desk.models.enabled(role) && !desk.confirmed(profile.id) {
            Button("检查此配置与数据授权") { desk.configure(profile.id) }.buttonStyle(.link).font(.callout)
        }
    }
}
