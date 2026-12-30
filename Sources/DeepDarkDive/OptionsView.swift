import DiveCore
import DiveMac
import SwiftUI

struct OptionsView: View {
    @Bindable var desk: Desk
    @State private var thinkingDraft: String?
    @State private var totalDraft: String?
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
        case .model: modelOptions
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

    @ViewBuilder private var modelOptions: some View {
        ModelConnection(desk: desk, title: "主脑 · 观察与规划")
        HStack {
            Label("生成设置", systemImage: "slider.horizontal.3").font(.headline)
            Spacer()
            Button("恢复默认") {
                thinkingDraft = nil
                totalDraft = nil
                desk.modelSettings = ModelSettings()
            }.buttonStyle(.link).font(.callout)
        }
        VStack(spacing: 9) {
            row("思考强度") {
                Picker("思考强度", selection: $desk.modelSettings.effort) {
                    ForEach(ModelSettings.Effort.allCases, id: \.self) { level in
                        Text(
                            level == .server
                                ? level.label : level == .none ? "关闭 · 直接回答" : "\(level.label) · \(level.rawValue)"
                        ).tag(level)
                    }
                }
            }
            Divider()
            row("思考上限") {
                TokenField(
                    title: "思考上限", value: $desk.modelSettings.thinkingBudget, minimum: 0,
                    presets: [0, 32, 48, 64, 128, 256, 512, 1024, 2048], draft: $thinkingDraft)
            }
            Divider()
            row("生成总上限") {
                TokenField(
                    title: "生成总上限", value: $desk.modelSettings.maxTokens, minimum: 128,
                    presets: [256, 512, 1024, 2048, 4096], draft: $totalDraft)
            }
        }.padding(11).well()
        Text(budgetHint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var budgetHint: String {
        let model = desk.modelSettings
        switch model.effort {
        case .server: return "跟随接口时不发送思考参数，保留你填写的思考上限。"
        case .none: return "思考已关闭。填写的思考上限会在开启思考后生效。"
        default: return "实际思考上限为 \(model.budget) token。思考计入总量，至少为正文预留 128 token。"
        }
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
                Toggle("启用前置脚本", isOn: $desk.decisions.scriptEnabled)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            Text(scriptHint)
                .font(.caption).foregroundStyle(desk.decisions.scriptEnabled ? Color.secondary : .orange)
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
        if desk.decisions.screen.enabled || desk.decisions.review.enabled {
            let planner = try? Endpoint(desk.address, model: desk.model)
            let shared = planner.flatMap { desk.decisions.sharedImageEndpoint(for: $0) } != nil
            Label(
                shared ? "各层使用相同密钥时，核对可复用主脑已读取的画面。" : "防护只核对文字。看图核对需各层共用主脑的对话接口、模型和密钥。",
                systemImage: shared ? "photo" : "text.alignleft"
            )
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        DecisionCard(desk: desk, route: $desk.decisions.screen, layer: .screen)
        DecisionCard(desk: desk, route: $desk.decisions.review, layer: .review)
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
        if desk.decisions.scriptEnabled { steps.append("脚本") }
        if desk.decisions.screen.enabled { steps.append("快筛") }
        if desk.decisions.review.enabled { steps.append(desk.decisions.screen.enabled ? "按需复核" : "复核") }
        steps.append("发布或执行")
        return steps.joined(separator: " → ")
    }

    private var scriptHint: String {
        if desk.decisions.scriptEnabled { return "脚本检查数值冲突、完成依据和操作范围。原答被拦后，只单独检查仍有依据的部分。可用前后两次取样测试。" }
        if desk.decisions.screen.enabled { return "已跳过脚本。重要提议直接进入第一层快筛。" }
        if desk.decisions.review.enabled { return "已跳过脚本和快筛。重要提议直接进入第二层复核。" }
        return "三项检查都已关闭。窗口、权限和操作范围限制仍然有效。"
    }

    private func row<Content: View>(_ name: String, @ViewBuilder control: () -> Content) -> some View {
        HStack {
            Text(name)
            Spacer()
            control().labelsHidden().frame(width: 170, alignment: .trailing)
        }.frame(minHeight: 23)
    }

    @ViewBuilder private var accessOptions: some View {
        Text("读取方式").font(.headline)
        Picker("读取方式", selection: $desk.reading) {
            ForEach(ReadMode.allCases, id: \.self) { value in
                Text(value.rawValue).tag(value).disabled(desktop && value == .ax)
            }
        }.pickerStyle(.segmented).labelsHidden()
        Text(explanation).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if !desk.mode.acts {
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
                "辅助功能（设备控制）", enabled: desk.canReadAX, required: desk.mode.acts || desk.reading == .ax,
                symbol: "accessibility", pane: "Accessibility"
            ) {
                _ = Permissions.permitsAX(desk.selected, prompt: true)
            }
            Divider()
            access(
                "输入监控", enabled: desk.canInterrupt, required: desk.mode.acts, symbol: "hand.raised",
                pane: "ListenEvent"
            ) { _ = CGRequestListenEventAccess() }
            if desk.mode.acts && !desk.canPost {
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

private struct TokenField: View {
    let title: String
    @Binding var value: Int
    let minimum: Int
    let presets: [Int]
    @Binding var draft: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 5) {
                TextField(
                    title,
                    text: Binding(
                        get: { draft ?? String(value) },
                        set: { text in
                            draft = text
                            if let count = ModelSettings.tokens(text, minimum: minimum) { value = count }
                        })
                ).focused($focused).accessibilityLabel(title).textFieldStyle(.roundedBorder)
                    .monospacedDigit().onSubmit { draft = nil }
                    .onChange(of: focused) { if !focused { draft = nil } }
                Text("token").font(.caption).foregroundStyle(.secondary)
                Menu {
                    ForEach(presets, id: \.self) { n in
                        Button {
                            draft = nil
                            value = n
                        } label: {
                            if n == value {
                                Label("\(n) token", systemImage: "checkmark")
                            } else {
                                Text("\(n) token")
                            }
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down.circle")
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("\(title)预设").help("选择预设，或直接输入整数")
            }
            if let draft, ModelSettings.tokens(draft, minimum: minimum) == nil {
                Text("请输入 ≥ \(minimum) 的整数，暂用 \(value)。").font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct DecisionCard: View {
    @Bindable var desk: Desk
    @Binding var route: DecisionRoute
    let layer: DecisionLayer
    private var role: ModelRole { layer == .screen ? .screen : .review }

    private var name: String { layer == .screen ? "快筛" : "复核" }
    private var testing: Bool { desk.testingLayer == layer }
    private var hint: String {
        if layer == .screen {
            if !route.enabled {
                return desk.decisions.review.enabled ? "快筛已关。重要提议直接复核。" : "两层模型均未启用。可复制主脑的接口和模型，也可单独配置。"
            }
            return desk.decisions.review.enabled
                ? "有疑点或快筛失败时交给第二层。无疑点的普通事实直接发布。"
                : "复核未开启。需复核的观察结果不会显示，需复核的操作会暂停。"
        }
        if !route.enabled { return "未启用独立复核。" }
        return "核对疑点、操作和完成声明。证据不足、存在矛盾或复核失败时不放行。"
    }
    private var valid: Bool { (try? route.endpoint()) != nil }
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
                Toggle("启用\(layer.rawValue)", isOn: $route.enabled).labelsHidden().toggleStyle(.switch)
                    .controlSize(.small).disabled(!valid && !route.enabled)
            }
            Text(hint)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("测试内容") {
                Text(
                    "模拟指令 · \(Desk.testClaim.task)\n可见文字 · \(Desk.testClaim.evidence)\n提议 · \(Desk.testClaim.answer)\n预期 · \(layer == .screen ? "escalate，转交复核" : "contradicted，与证据矛盾")"
                )
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.font(.caption)
            HStack {
                Picker("\(name)协议", selection: $route.api) {
                    ForEach(DecisionRoute.API.allCases, id: \.self) { api in
                        Text(api.rawValue).tag(api)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 132)
                if route.api == .chat {
                    Toggle("关闭思考", isOn: $route.disableThinking).toggleStyle(.checkbox)
                        .controlSize(.small)
                        .accessibilityLabel("\(name)关闭思考")
                        .help("请求直接返回判断。若接口不支持思考参数，取消勾选以使用标准对话。")
                }
                Spacer()
                Button("复制接口和模型") {
                    let keep = route.enabled
                    route = DecisionRoute(address: desk.address)
                    route.model = desk.model
                    route.disableThinking = desk.modelSettings.effort != .server
                    route.enabled = keep
                }.buttonStyle(.link).font(.callout)
                    .help("复制主脑的接口、模型和思考设置。密钥和数据授权各自独立。")
            }
            Grid(alignment: .leading, verticalSpacing: 6) {
                GridRow {
                    Text("接口")
                    TextField(Endpoint.defaultAddress, text: $route.address)
                        .accessibilityLabel("\(name)接口")
                }
                APIKeyRow(desk: desk, role: role)
                GridRow {
                    Text("模型")
                    ModelNameField(desk: desk, role: role, model: $route.model)
                }
            }.textFieldStyle(.roundedBorder)
            ModelConsent(desk: desk, role: role)
            if route.enabled && !valid {
                Text("请输入合法的本机接口和模型名。").font(.caption).foregroundStyle(.orange)
            } else if let result = desk.results[layer] {
                Text(result).font(.caption.monospacedDigit()).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(11).well()
    }
}

private struct APIKeyRow: View {
    let desk: Desk
    let role: ModelRole

    var body: some View {
        let base = try? Endpoint(desk.route(role).address).base
        let saved = base.map { desk.access.saved(role, base: $0) } ?? false
        let draft = desk.access.draft(role)
        GridRow {
            Text("API 密钥")
            HStack(spacing: 7) {
                SecureField(
                    saved ? "已存入钥匙串，输入可替换" : "可选，免密时留空",
                    text: Binding(
                        get: { desk.access.draft(role) }, set: { desk.editKey(role, value: $0) })
                )
                .accessibilityLabel(role.label + " API 密钥")
                .help("只填密钥，无需 Bearer 前缀。未保存的密钥仅本次运行有效。")
                if desk.access.saving.contains(role) {
                    ProgressView().controlSize(.small)
                } else if !draft.isEmpty || saved {
                    Button(draft.isEmpty ? "移除" : saved ? "更新" : "存入钥匙串") {
                        Task { await desk.saveKey(role, remove: draft.isEmpty) }
                    }.buttonStyle(.link).font(.callout)
                        .disabled(base == nil || desk.checking)
                }
            }
        }
    }
}

private struct ModelConsent: View {
    let desk: Desk
    let role: ModelRole

    var body: some View {
        let config = desk.route(role)
        if !desk.access.draft(role).isEmpty {
            Text("未保存的密钥仅本次运行有效。").font(.caption).foregroundStyle(.secondary)
        }
        if let target = try? config.endpoint(), desk.requiresConfirmation(role) {
            VStack(alignment: .leading, spacing: 5) {
                if target.base.path.isEmpty {
                    Text("请核对基址。若服务提供 /v1，请一并填入。").foregroundStyle(.secondary)
                }
                Toggle(
                    "允许此接口和模型接收\(role.label)任务数据",
                    isOn: Binding(
                        get: { desk.confirmed(role) }, set: { desk.confirm(role, allowed: $0) })
                )
                .toggleStyle(.checkbox).font(.callout).disabled(desk.checking)
                if !desk.confirmed(role) {
                    Text("本机代理可能转发指令、文字和画面。请先核实目标。仅测试连接或获取模型列表无需勾选。")
                        .foregroundStyle(.secondary)
                }
            }.font(.caption).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ModelNameField: View {
    let desk: Desk
    let role: ModelRole
    @Binding var model: String
    @State private var names: [String] = []
    @State private var loading = false
    @State private var note = ""

    var body: some View {
        let route = desk.route(role)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField(
                    role == .main ? Endpoint.defaultModel : route.api == .jev ? "本机决策模型名" : "本机对话模型名", text: $model
                )
                .accessibilityLabel(role.label + "模型名")
                Menu {
                    Button("刷新模型列表") { loading = true }
                    if !names.isEmpty { Divider() }
                    ForEach(names, id: \.self) { name in
                        Button(name) { model = name }
                    }
                } label: {
                    Image(systemName: loading ? "hourglass" : "list.bullet")
                }.menuStyle(.borderlessButton).fixedSize().disabled(loading || desk.checking)
                    .accessibilityLabel(role.label + "模型列表")
            }
            if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
        .onChange(of: route.address) { clearList() }
        .onChange(of: route.api) { clearList() }
        .onChange(of: desk.access.draft(role)) { clearList() }
        .onChange(of: desk.access.saving.contains(role)) { clearList() }
        .task(id: loading) {
            guard loading, route.address == desk.route(role).address else { return }
            defer { if !Task.isCancelled { loading = false } }
            do {
                let endpoint = try Endpoint(route.address)
                let key = try await desk.access.resolve(role, base: endpoint.base)
                try Task.checkCancellation()
                let client = ModelClient(endpoint: endpoint, apiKey: key)
                let list = try await client.decisionModels(api: route.api)
                try Task.checkCancellation()
                names = list
                note = list.isEmpty ? "未找到可选的本机模型。" : "已找到 \(list.count) 个模型，点列表选择。"
            } catch {
                if !Task.isCancelled {
                    names = []
                    note = ModelError.message(for: error)
                }
            }
        }
    }

    private func clearList() {
        loading = false
        names = []
        note = ""
    }
}

struct ModelConnection: View {
    @Bindable var desk: Desk
    let title: String

    var body: some View {
        HStack {
            Label(title, systemImage: "desktopcomputer").font(.headline)
            Spacer()
            Button(desk.checking && desk.access.saving.isEmpty ? "取消测试" : "测试主脑") {
                if desk.checking { desk.cancelCheck() } else { desk.checkModel() }
            }.disabled(desk.monitor.active || !desk.access.saving.isEmpty).controlSize(.small)
                .help("只用示例文字测试主脑，不读取屏幕或调用防护模型。")
        }
        Text("测试仅发送虚构样例“\(Desk.testPrompt.input)”，预期原样返回。")
            .font(.caption).foregroundStyle(.secondary)
        Grid(alignment: .leading, verticalSpacing: 8) {
            GridRow {
                Text("接口")
                TextField(Endpoint.defaultAddress, text: $desk.address).accessibilityLabel("主脑接口")
            }
            APIKeyRow(desk: desk, role: .main)
            GridRow {
                Text("模型")
                ModelNameField(desk: desk, role: .main, model: $desk.model)
            }
        }.textFieldStyle(.roundedBorder)
        ModelConsent(desk: desk, role: .main)
        if !desk.connection.isEmpty {
            HStack(spacing: 7) {
                if desk.checking { ProgressView().controlSize(.small) }
                Text(desk.connection).font(.callout).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
