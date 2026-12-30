import DiveCore
import SwiftUI

struct ModelLibraryView: View {
    @Bindable var desk: Desk

    var body: some View {
        if let id = desk.editingProfile, desk.profile(id) != nil {
            ForEach($desk.models.profiles) { $profile in
                if profile.id == id {
                    ProfileEditor(desk: desk, profile: $profile)
                }
            }
        } else {
            HStack {
                Text("模型配置").font(.headline)
                Spacer()
                Button {
                    desk.editingProfile = desk.models.add()
                } label: {
                    Label("新建配置", systemImage: "plus")
                }.disabled(desk.checking)
            }
            Text("在主脑、快筛和复核中选择配置。同一配置共用密钥、授权和生成设置。需要不同参数时，可为同一个模型新建多份配置。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(desk.models.profiles) { profile in
                let roles = desk.models.roles(using: profile.id)
                Button {
                    desk.editingProfile = profile.id
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: profile.api == .chat ? "cpu" : "checkmark.shield").foregroundStyle(
                            Color.dive)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: profile.label).font(.headline)
                            Text(verbatim: profile.model.isEmpty ? "待填写模型名" : profile.model)
                                .lineLimit(1).truncationMode(.middle).help(profile.model)
                            Text(roles.isEmpty ? "未选用" : roles.map(\.label).joined(separator: " · "))
                                .foregroundStyle(.secondary).font(.caption)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }.padding(12).well().contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }
}

private struct ProfileEditor: View {
    @Bindable var desk: Desk
    @Binding var profile: ModelProfile
    @State private var thinkingDraft: String?
    @State private var totalDraft: String?
    @State private var deleting = false

    var body: some View {
        let roles = desk.models.roles(using: profile.id)
        HStack {
            Button {
                desk.editingProfile = nil
            } label: {
                Label("所有配置", systemImage: "chevron.left")
            }.buttonStyle(.link)
            Spacer()
            if roles.isEmpty {
                Button("删除配置", role: .destructive) { deleting = true }
                    .disabled(desk.checking).confirmationDialog(
                        "删除「\(profile.label)」及其保存的密钥？", isPresented: $deleting, titleVisibility: .visible
                    ) {
                        Button("删除配置和密钥", role: .destructive) {
                            let id = profile.id
                            Task { await desk.removeProfile(id) }
                        }
                    }
            } else {
                Text("选用 · " + roles.map(\.label).joined(separator: "、")).font(.caption)
                    .foregroundStyle(.secondary).help("如需删除，请先为这些功能选择其他配置。")
            }
        }
        HStack {
            Text("名称")
            TextField("配置名称", text: $profile.name).textFieldStyle(.roundedBorder)
        }
        Picker(
            "协议",
            selection: Binding(
                get: { profile.api },
                set: { if $0 == .chat || !roles.contains(.main) { profile.api = $0 } }
            )
        ) {
            ForEach(DecisionRoute.API.allCases, id: \.self) { api in
                Text(api.rawValue).tag(api).disabled(api == .jev && roles.contains(.main))
            }
        }.pickerStyle(.segmented)
            .help("主脑使用兼容对话。JEV 仅供快筛与复核判断。")
        ModelConnection(desk: desk, title: "接口与认证", profile: $profile)
        if profile.api == .chat {
            generationOptions
        } else {
            Text("JEV 使用决策接口，不发送对话生成参数。").font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var generationOptions: some View {
        HStack {
            Label("生成设置", systemImage: "slider.horizontal.3").font(.headline)
            Spacer()
            Button("恢复默认") {
                thinkingDraft = nil
                totalDraft = nil
                profile.generation = ModelSettings()
            }.buttonStyle(.link).font(.callout)
        }
        VStack(spacing: 9) {
            row("思考强度") {
                Picker("思考强度", selection: $profile.generation.effort) {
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
                    title: "思考上限", value: $profile.generation.thinkingBudget, minimum: 0,
                    presets: [0, 32, 48, 64, 128, 256, 512, 1024, 2048], draft: $thinkingDraft)
            }
            Divider()
            row("生成总上限") {
                TokenField(
                    title: "生成总上限", value: $profile.generation.maxTokens, minimum: 128,
                    presets: [256, 512, 1024, 2048, 4096], draft: $totalDraft)
            }
        }.padding(11).well()
        Text(budgetHint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var budgetHint: String {
        let model = profile.generation
        switch model.effort {
        case .server: return "跟随接口时不发送思考参数，保留你填写的思考上限。"
        case .none: return "思考已关闭。填写的思考上限会在开启思考后生效。"
        default: return "实际思考上限为 \(model.budget) token。思考计入总量，至少为正文预留 128 token。"
        }
    }

    private func row<Content: View>(_ name: String, @ViewBuilder control: () -> Content) -> some View {
        HStack {
            Text(name)
            Spacer()
            control().labelsHidden().frame(width: 170, alignment: .trailing)
        }.frame(minHeight: 23)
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

private struct APIKeyRow: View {
    let desk: Desk
    let profile: ModelProfile

    var body: some View {
        let base = try? Endpoint(profile.address).base
        let saved = base.map { desk.access.saved(profile.id, base: $0) } ?? false
        let draft = desk.access.draft(profile.id)
        GridRow {
            Text("API 密钥")
            HStack(spacing: 7) {
                SecureField(
                    saved ? "已存入钥匙串，输入可替换" : "可选，免密时留空",
                    text: Binding(
                        get: { desk.access.draft(profile.id) }, set: { desk.editKey(profile.id, value: $0) })
                )
                .accessibilityLabel(profile.label + " API 密钥")
                .help("只填密钥，无需 Bearer 前缀。未保存的密钥仅本次运行有效。")
                if desk.access.saving.contains(profile.id) {
                    ProgressView().controlSize(.small)
                } else if !draft.isEmpty || saved {
                    Button(draft.isEmpty ? "移除" : saved ? "更新" : "存入钥匙串") {
                        Task { await desk.saveKey(profile.id, remove: draft.isEmpty) }
                    }.buttonStyle(.link).font(.callout)
                        .disabled(base == nil || desk.checking)
                }
            }
        }
    }
}

private struct ModelConsent: View {
    let desk: Desk
    let profile: ModelProfile

    var body: some View {
        if !desk.access.draft(profile.id).isEmpty {
            Text("未保存的密钥仅本次运行有效。").font(.caption).foregroundStyle(.secondary)
        }
        if (try? Endpoint(profile.address)) == nil {
            Text("请填写本机接口基址。无效地址不会保存，密钥请填在单独的密钥栏。")
                .font(.caption).foregroundStyle(.orange)
        } else if let target = try? profile.endpoint(), desk.requiresConfirmation(profile) {
            VStack(alignment: .leading, spacing: 5) {
                if target.base.path.isEmpty {
                    Text("请核对基址。若服务提供 /v1，请一并填入。").foregroundStyle(.secondary)
                }
                Toggle(
                    "允许使用此配置的功能发送任务数据",
                    isOn: Binding(
                        get: { desk.confirmed(profile.id) }, set: { desk.confirm(profile.id, allowed: $0) })
                )
                .toggleStyle(.checkbox).font(.callout).disabled(desk.checking)
                if !desk.confirmed(profile.id) {
                    Text("代理可能转发指令、文字和画面。授权会用于选用此配置的所有功能。测试连接无需勾选。")
                        .foregroundStyle(.secondary)
                }
            }.font(.caption).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ModelNameField: View {
    let desk: Desk
    let profile: ModelProfile
    @Binding var model: String
    @State private var names: [String] = []
    @State private var loading = false
    @State private var note = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField(
                    profile.api == .jev ? "本机决策模型名" : "本机对话模型名", text: $model
                )
                .accessibilityLabel(profile.label + "模型名")
                Menu {
                    Button("刷新模型列表") { loading = true }
                    if !names.isEmpty { Divider() }
                    ForEach(names, id: \.self) { name in
                        Button(name) { model = name }
                    }
                } label: {
                    Image(systemName: loading ? "hourglass" : "list.bullet")
                }.menuStyle(.borderlessButton).fixedSize().disabled(loading || desk.checking)
                    .accessibilityLabel(profile.label + "模型列表")
            }
            if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
        .onChange(of: profile.address) { clearList() }
        .onChange(of: profile.api) { clearList() }
        .onChange(of: desk.access.draft(profile.id)) { clearList() }
        .onChange(of: desk.access.saving.contains(profile.id)) { clearList() }
        .task(id: loading) {
            guard loading, desk.profile(profile.id) == profile else { return }
            defer { if !Task.isCancelled { loading = false } }
            do {
                let endpoint = try Endpoint(profile.address)
                let key = try await desk.access.resolve(profile.id, base: endpoint.base)
                try Task.checkCancellation()
                let client = ModelClient(endpoint: endpoint, apiKey: key)
                let list = try await client.decisionModels(api: profile.api)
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
    @Binding var profile: ModelProfile

    var body: some View {
        HStack {
            Label(title, systemImage: "desktopcomputer").font(.headline)
            Spacer()
            Button(desk.checking && desk.access.saving.isEmpty ? "取消测试" : "测试连接") {
                if desk.checking { desk.cancelCheck() } else { desk.checkModel(profile: profile) }
            }.disabled(desk.monitor.active || !desk.access.saving.isEmpty).controlSize(.small)
                .help("只用固定文字检查连接，不读取屏幕。")
        }
        Text(profile.api == .chat ? "测试只发送校验词“\(Desk.testPrompt.input)”，预期原样返回。" : "测试只发送虚构的矛盾样例，预期识别出矛盾。")
            .font(.caption).foregroundStyle(.secondary)
        Grid(alignment: .leading, verticalSpacing: 8) {
            GridRow {
                Text("接口")
                TextField(Endpoint.defaultAddress, text: $profile.address).accessibilityLabel("接口")
            }
            APIKeyRow(desk: desk, profile: profile)
            GridRow {
                Text("模型")
                ModelNameField(desk: desk, profile: profile, model: $profile.model)
            }
        }.textFieldStyle(.roundedBorder)
        ModelConsent(desk: desk, profile: profile)
        if !desk.connection.isEmpty {
            HStack(spacing: 7) {
                if desk.checking { ProgressView().controlSize(.small) }
                Text(desk.connection).font(.callout).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
