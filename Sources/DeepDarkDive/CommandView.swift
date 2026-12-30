import DiveCore
import DiveMac
import SwiftUI

extension Color {
    static let dive = Color(red: 0.13, green: 0.47, blue: 0.95)
    static let inset = Color.primary.opacity(0.055)
    static let operation = Color(red: 0.84, green: 0.31, blue: 0.04)
}

struct DiveMark: View {
    var size: CGFloat = 24
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [.cyan, .dive, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .overlay {
                Image(systemName: "chevron.down.2").font(.system(size: size * 0.55, weight: .bold))
                    .foregroundStyle(.white)
            }.frame(width: size, height: size)
    }
}

extension View {
    func pane(corner: CGFloat = 19) -> some View {
        self.background(
            Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: corner, style: .continuous)
        )
        .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(.primary.opacity(0.11)))
        .tint(.dive)
    }

    func well() -> some View {
        self.background(Color.inset, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

struct IconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @State private var hovering = false
    init(_ symbol: String, _ label: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .frame(width: 25, height: 25).contentShape(Rectangle())
                .background(hovering ? Color.primary.opacity(0.1) : .clear, in: Circle())
        }.buttonStyle(.plain).onHover { hovering = $0 }.accessibilityLabel(label).help(label)
    }
}

struct ModePicker: View {
    @Bindable var desk: Desk
    var body: some View {
        HStack(spacing: 2) {
            ForEach(desk.availableModes, id: \.self) { value in
                let selected = desk.mode == value
                Button {
                    desk.mode = value
                    desk.refresh()
                } label: {
                    Text(value.rawValue).font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? (value.acts ? Color.operation : Color.dive) : .primary)
                        .frame(maxWidth: .infinity, minHeight: 29)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor))
                                    .shadow(color: .black.opacity(0.1), radius: 1.5, y: 1)
                            }
                        }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(3).well()
    }
}

struct CommandView: View {
    @Bindable var desk: Desk
    @FocusState private var typing: Bool
    @State private var metricsVisible = false

    private var tint: Color { desk.mode.acts ? .operation : .dive }

    var body: some View {
        if desk.showsWelcome {
            WelcomeView(desk: desk)
        } else {
            taskPanel
        }
    }

    private var taskPanel: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if desk.settings && desk.scriptPage != nil {
                ScriptInspector(desk: desk)
            } else if desk.settings {
                ScrollView {
                    VStack(alignment: .leading, spacing: 13) { OptionsView(desk: desk) }.padding(16)
                }
            } else if desk.showsTurns && !desk.monitor.turns.isEmpty {
                TurnHistory(desk: desk)
                Divider()
                actions.padding(14)
            } else if desk.showRunningTask {
                runningTask
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 13) {
                        Group {
                            composer
                            targetPicker
                            VStack(alignment: .leading, spacing: 7) {
                                ModePicker(desk: desk)
                                Text(desk.hint).font(.callout).foregroundStyle(.secondary).lineSpacing(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            delivery
                        }.disabled(desk.opening || desk.monitor.active)
                        if !desk.candidates.isEmpty { applicationChoices }
                        if !desk.issue.isEmpty { Text(desk.issue).foregroundStyle(.orange) }
                        if let hint = desk.permissionHint {
                            Button {
                                desk.page = .access
                                desk.settings = true
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "lock.circle.fill").foregroundStyle(.orange)
                                    Text(hint).font(.callout)
                                    Spacer()
                                    Text("设置").foregroundStyle(Color.dive)
                                }
                            }.buttonStyle(.plain)
                        }
                        if desk.monitor.session.status != .stopped || desk.monitor.lastNotice != nil {
                            if desk.pendingStatus == nil || desk.monitor.lastNotice != nil
                                || desk.monitor.toolProgress != nil || !desk.monitor.session.messages.isEmpty
                                || metricsVisible
                            {
                                history
                            }
                        }
                    }.padding(16)
                }
                Divider()
                actions.padding(.horizontal, 16).padding(.vertical, 12)
            }
            Divider()
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .pane()
        .onChange(of: desk.monitor.turns.isEmpty) { if desk.monitor.turns.isEmpty { desk.showsTurns = false } }
        .onExitCommand { if desk.opening { desk.cancelOpening() } else { desk.hide() } }
    }

    private var applicationChoices: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(desk.openingText).font(.headline)
            ForEach(desk.candidates) { app in
                Button {
                    desk.choose(app)
                } label: {
                    Text(verbatim: app.detail).frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true).padding(10).well()
                }.buttonStyle(.plain)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            HStack(spacing: 7) {
                DiveMark(size: 22)
                Text("Deep Dark Dive").font(.system(size: 15, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 4)
                StatusIndicator(desk: desk)
            }.overlay(PanelHandle()).help("拖动标题栏移动窗口，拖动边缘或四角调整大小")
            Button(action: desk.showLive) { Label("实时", systemImage: "rectangle.inset.filled") }
                .buttonStyle(.borderless).fixedSize().help("切换到半透明实时浮窗")
                .accessibilityLabel("切换到实时浮窗")
            IconButton(desk.settings ? "chevron.left" : "gearshape", desk.settings ? "返回任务" : "设置") {
                desk.refresh()
                if !desk.settings { desk.page = desk.permissionHint == nil ? .brain : .access }
                desk.settings.toggle()
            }
            .disabled(desk.opening)
            IconButton("xmark", "收起面板，任务继续运行", action: desk.hide)
        }.padding(.horizontal, 15).frame(height: 51)
    }

    private var targetPicker: some View {
        HStack(spacing: 9) {
            Menu {
                Button {
                    desk.select(.desktop)
                } label: {
                    Label("整个桌面", systemImage: desk.scope == .desktop ? "checkmark" : "display.2")
                }
                if !desk.applications.isEmpty {
                    Section("指定应用") {
                        ForEach(desk.applications) { app in
                            Button {
                                desk.select(.application(app))
                                typing = true
                            } label: {
                                if case .application(let target) = desk.scope, target.pid == app.pid {
                                    Label(app.app, systemImage: "checkmark")
                                } else {
                                    Text(app.app)
                                }
                            }
                        }
                    }
                    Menu("只看一个窗口") {
                        ForEach(desk.targets) { target in
                            Button(target.label) { desk.select(.window(target)) }
                        }
                    }
                }
                Divider()
                Button("重置当前窗口位置和大小", action: desk.resetPosition)
                Button("刷新应用列表", action: desk.refresh)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: desk.scope == .desktop ? "display" : "macwindow")
                    Text(desk.targetLabel).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Spacer()
                }.contentShape(Rectangle())
            }.menuStyle(.borderlessButton).menuIndicator(.visible)
                .accessibilityLabel("范围，\(desk.targetLabel)")
            IconButton("arrow.clockwise", "刷新应用与权限", action: desk.refresh)
        }.padding(.leading, 11).padding(.trailing, 6).frame(height: 37).well()
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topLeading) {
                if desk.prompt.isEmpty {
                    Text(desk.mode.acts ? "描述目标、允许的操作和停止条件…" : "粘贴提示词，或告诉我你想关注什么…")
                        .foregroundStyle(.secondary).padding(.leading, 5).padding(.top, 1).allowsHitTesting(false)
                }
                TextEditor(text: $desk.prompt).scrollContentBackground(.hidden)
                    .focused($typing).accessibilityLabel("任务提示词").onAppear { typing = true }
            }.font(.system(size: 14)).frame(height: 72)
            HStack {
                Button {
                    if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                        desk.prompt += (desk.prompt.isEmpty ? "" : "\n") + text
                        typing = true
                    } else {
                        desk.issue = "剪贴板里没有可粘贴的文字。"
                    }
                } label: {
                    Label("粘贴提示词", systemImage: "doc.on.clipboard")
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                Text("\(desk.prompt.count) 字").monospacedDigit().foregroundStyle(.tertiary)
            }.font(.caption).padding(.horizontal, 5)
        }.padding(9).well()
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(typing ? tint.opacity(0.7) : .clear))
    }

    private var delivery: some View {
        HStack(spacing: 6) {
            if desk.readingInControlMode {
                Label("本轮只读", systemImage: "eye")
                Spacer()
                Text(desk.monitor.session.mission?.feedback.label ?? desk.deliveryHint)
                    .font(.callout).foregroundStyle(.secondary)
            } else if desk.mode.acts {
                Image(systemName: "hand.raised.fill").foregroundStyle(tint)
                Text("每轮最多 20 步 · Esc 暂停，连按两次强制终止").font(.callout)
                Spacer()
            } else {
                Image(systemName: desk.feedback == .events ? "bell" : "text.bubble")
                    .foregroundStyle(.secondary)
                Menu {
                    Picker("反馈方式", selection: $desk.replyMode) {
                        ForEach(ReplyMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.inline)
                } label: {
                    Text(desk.replyMode.rawValue)
                }.menuStyle(.borderlessButton).fixedSize()
                    .accessibilityLabel("反馈方式，\(desk.replyMode.rawValue)")
                    .help("默认持续观察，有新信息时显示反馈。可以改为只在命中时提醒。")
                Spacer()
                Text(
                    desk.monitor.active
                        ? desk.monitor.session.mission?.feedback.label ?? desk.deliveryHint : desk.deliveryHint
                )
                .font(.callout).foregroundStyle(.secondary)
            }
        }.frame(height: 20)
    }

    private var runningTask: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: desk.scope == .desktop ? "display" : "macwindow")
                        .foregroundStyle(tint)
                    Text(desk.targetLabel).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(desk.modeLabel)
                        .font(.caption).foregroundStyle(tint)
                    IconButton("pencil", "暂停并修改任务或范围") { desk.monitor.pause() }
                }
                Text(desk.prompt).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(desk.prompt)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            ScrollView {
                history.padding(.horizontal, 16).padding(.vertical, 12)
            }.frame(maxHeight: .infinity)
            Divider()
            actions.padding(14)
        }
    }

    private var instructionField: some View {
        HStack(spacing: 8) {
            TextField("补充要求或追问…", text: $desk.followUp)
                .textFieldStyle(.plain).focused($typing).onSubmit(desk.sendFollowUp)
                .accessibilityLabel("补充要求或追问")
            Button(action: desk.sendFollowUp) {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 23))
                    .foregroundStyle(desk.canFollowUp ? Color.dive : .secondary)
            }.disabled(!desk.canFollowUp).buttonStyle(.plain).accessibilityLabel("发送补充要求")
                .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(.horizontal, 11).frame(height: 41).well()
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(typing ? tint.opacity(0.6) : .clear))
    }

    private var actions: some View {
        VStack(spacing: 8) {
            if desk.canEditSession && !desk.opening && !desk.showsTurns {
                if let message = desk.monitor.confirmation {
                    ActionConfirmation(monitor: desk.monitor, message: message)
                } else {
                    if desk.awaitingInstruction {
                        Text("本轮完成，已停止操作。可以继续输入指令。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if desk.readingInControlMode {
                        Text("当前指令只需读取。本轮不操作，可继续输入新指令。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if desk.currentMode.acts {
                        Text("Esc 暂停 · 连按两次 Esc 强制终止").font(.caption).foregroundStyle(.secondary)
                    }
                    instructionField
                }
            }
            if let label = desk.pendingStatus { PendingLine(label: label) }
            HStack(spacing: 8) {
                if desk.opening {
                    Button(action: desk.cancelOpening) {
                        Label("取消启动", systemImage: "stop.fill").frame(maxWidth: .infinity, minHeight: 32).well()
                    }.buttonStyle(.plain)
                } else if desk.monitor.active {
                    Button {
                        desk.monitor.pause()
                    } label: {
                        Label("暂停", systemImage: "pause.fill").frame(maxWidth: .infinity, minHeight: 32).well()
                    }.buttonStyle(.plain)
                } else if !desk.awaitingInstruction {
                    Button(action: desk.start) {
                        HStack {
                            Spacer()
                            Label(desk.actionTitle, systemImage: desk.mode.acts ? "hand.tap.fill" : "play.fill")
                                .font(.system(size: 14, weight: .semibold))
                            Spacer()
                        }.overlay(alignment: .trailing) {
                            Text("⌘ ↩").font(.caption.weight(.medium)).opacity(0.85).padding(.trailing, 13)
                        }.frame(height: 37).foregroundStyle(.white)
                            .background(tint, in: RoundedRectangle(cornerRadius: 10))
                            .opacity(desk.ready ? 1 : 0.48)
                    }.buttonStyle(.plain).disabled(!desk.ready).keyboardShortcut(.return, modifiers: .command)
                }
                if !desk.opening && desk.monitor.session.status != .stopped {
                    Button(action: desk.stop) {
                        Label("停止", systemImage: "stop.fill").padding(.horizontal, 18)
                            .frame(height: 34).foregroundStyle(.red).well()
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("最近反馈").font(.callout.weight(.semibold))
                if !desk.currentMode.acts, let mission = desk.monitor.session.mission {
                    Text(mission.feedback.label)
                }
                Spacer()
                if let sample = desk.monitor.sample {
                    Text(sample.observation.source).lineLimit(1).truncationMode(.middle)
                }
            }.foregroundStyle(.secondary).font(.caption.monospacedDigit())
            if let note = desk.monitor.sample?.observation.coverage, !note.isEmpty {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            if let progress = desk.monitor.toolProgress {
                Label(progress, systemImage: "list.bullet.rectangle").font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let detail = desk.monitor.waitingDetail {
                Label(detail, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let status = desk.monitor.catchUpStatus {
                Text(status.detail).font(.caption).foregroundStyle(.secondary)
            }
            if metricsVisible {
                if desk.monitor.active { RequestReadout(desk: desk) }
                metrics
            }
            if desk.monitor.session.partial.isEmpty, let card = desk.monitor.lastNotice,
                card.kind == .problem || card.kind == .waiting
                    || card.kind == .unchanged || desk.monitor.session.messages.isEmpty
            {
                if card.kind == .problem {
                    WarningText(bodyText: card.body).padding(11).well()
                } else {
                    Text(card.body).foregroundStyle(.secondary)
                }
            } else if case .unreadable(let reason) = desk.monitor.session.status {
                Text(reason).foregroundStyle(.orange)
            }
            if !desk.monitor.session.partial.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("正在输出").font(.caption.weight(.medium)).foregroundStyle(Color.dive)
                        if desk.monitor.session.hasNewerObservation {
                            Text("· 有新变化，接下来跟进").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text(desk.monitor.session.partial).lineSpacing(3).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(11)
                .background(Color.dive.opacity(0.075), in: RoundedRectangle(cornerRadius: 11))
            } else if desk.monitor.session.messages.isEmpty && desk.monitor.lastNotice == nil
                && desk.monitor.active && desk.pendingStatus == nil && desk.monitor.toolProgress == nil
                && desk.monitor.catchUpStatus == nil && desk.monitor.waitingDetail == nil
            {
                Text(
                    desk.monitor.sample == nil
                        ? "正在读取当前内容，准备好后会自动分析。"
                        : desk.monitor.session.status == .analyzing ? "正在分析本次读取的内容…" : "正在观察，等待相关变化。"
                ).foregroundStyle(.secondary).font(.callout)
            }
            ForEach(desk.monitor.session.messages.reversed()) { item in
                let captured = Date(timeIntervalSinceNow: item.capturedAt - ProcessInfo.processInfo.systemUptime)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(captured, format: .dateTime.hour().minute().second())
                        if item.separateSampleLabel { Text("取样回顾") }
                        if metricsVisible, let tokens = item.reasoningTokens {
                            Text("· 思考 \(tokens) token")
                        }
                        Spacer(minLength: 0)
                        if let review = item.review { ReviewLabel(review: review) }
                    }.monospacedDigit().font(.caption).foregroundStyle(.secondary)
                    Text(item.text).strikethrough(item.review == .contradicted).lineSpacing(3).textSelection(
                        .enabled
                    ).fixedSize(
                        horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(10).well()
            }
        }
    }

    private var metrics: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("近一分钟 \(desk.monitor.callsPerMinute) 次请求")
                Spacer()
                Text("其中防护 \(desk.monitor.reviewCallsPerMinute) 次")
            }
            if let sample = desk.monitor.sample {
                Text("最近读取 \(sample.readTime, specifier: "%.2f") s")
            }
            if let duration = desk.monitor.duration {
                HStack {
                    Text("主模型 \(duration, specifier: "%.2f") s")
                    if let t = desk.monitor.computeDuration { Text("计算 \(t, specifier: "%.2f") s") }
                    if let t = desk.monitor.reviewDuration { Text("防护 \(t, specifier: "%.2f") s") }
                }
            }
            if let notice = desk.monitor.lastNotice, notice.kind == .summary || notice.kind == .event,
                let captured = notice.captureTime
            {
                Text("从采集到完成 \(notice.time.timeIntervalSince(captured), specifier: "%.2f") s")
            }
        }.font(.caption.monospacedDigit()).foregroundStyle(.secondary).padding(10).well()
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.shield")
            Text(desk.model.isEmpty ? "本地" : desk.model).lineLimit(1).truncationMode(.middle)
            Spacer()
            if !desk.settings && (desk.monitor.active || !desk.monitor.turns.isEmpty) {
                Button(desk.showsTurns ? "返回任务" : "逐轮回看") {
                    desk.showsTurns.toggle()
                }.buttonStyle(.link).disabled(desk.monitor.turns.isEmpty)
                    .help("主脑每轮结束后查看原答和检查依据。")
            }
            if desk.monitor.active {
                if let t = desk.monitor.firstToken { Text("首字 \(t, specifier: "%.2f") s") }
                IconButton("chart.bar", metricsVisible ? "收起运行详情" : "显示运行详情") {
                    metricsVisible.toggle()
                }.foregroundStyle(metricsVisible ? Color.dive : .secondary)
            } else {
                Text(desk.mode.acts ? "实验性操作" : "只读观察")
            }
            Menu {
                if !desk.settings && desk.monitor.session.status == .stopped {
                    Button("使用引导") { desk.showsWelcome = true }
                }
                Button("重置当前窗口位置和大小", action: desk.resetPosition)
                Button("刷新应用列表", action: desk.refresh)
                if desk.monitor.active { Button("暂停任务", action: desk.monitor.pause) }
                Button("停止任务", action: desk.stop)
                Divider()
                Button("退出 Deep Dark Dive", action: desk.quit)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多操作")
        }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
            .padding(.leading, 16).padding(.trailing, 23).frame(height: 35)
    }
}

private struct TurnHistory: View {
    let desk: Desk
    @State private var selected: UUID?
    @State private var listing = false
    @State private var clearing = false

    var body: some View {
        let turns = desk.monitor.turns
        let index = selected.flatMap { id in turns.lastIndex { $0.id == id } } ?? (turns.count - 1)
        if turns.indices.contains(index) {
            let turn = turns[index]
            HStack(spacing: 6) {
                Button {
                    listing.toggle()
                } label: {
                    Label(
                        listing ? "返回详情" : "全部 \(turns.count) 轮",
                        systemImage: listing ? "chevron.left" : "list.bullet")
                }.buttonStyle(.link)
                Spacer()
                if !listing {
                    IconButton("chevron.left", "上一轮") {
                        if index > 0 { selected = turns[index - 1].id }
                    }.disabled(index == 0)
                    Text("会话第 \(turn.number) 轮").font(.callout.weight(.semibold)).monospacedDigit()
                    IconButton("chevron.right", "下一轮") {
                        if index + 1 < turns.count { selected = turns[index + 1].id }
                    }.disabled(index == turns.count - 1)
                    Spacer()
                }
                Button("最新") {
                    selected = nil
                    listing = false
                }
                .buttonStyle(.link).disabled(selected == nil && !listing).help("跟随最新完成的轮次")
                IconButton("trash", "清空逐轮记录") { clearing = true }
            }
            .padding(.horizontal, 14).frame(height: 40)
            .alert("清空全部逐轮记录？", isPresented: $clearing) {
                Button("取消", role: .cancel) {}
                Button("清空记录", role: .destructive) { desk.monitor.clearTurns() }
            } message: {
                Text("仅删除本机回看记录。当前任务和最近反馈会保留。")
            }
            Divider()
            if listing {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(turns.indices.reversed(), id: \.self) { i in
                            let item = turns[i]
                            if i == turns.count - 1 || turns[i + 1].sessionID != item.sessionID {
                                Text(verbatim: item.target).font(.callout.weight(.semibold))
                                    .lineLimit(1).truncationMode(.middle).padding(.top, 14)
                            }
                            Button {
                                selected = item.id
                                listing = false
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text("第 \(item.number) 轮").fontWeight(.medium)
                                        Text(item.outcome.rawValue).foregroundStyle(tint(item))
                                        Spacer()
                                        stamp(item)
                                    }
                                    HStack(spacing: 5) {
                                        Text(item.stage.rawValue).fontWeight(.medium)
                                        Text(verbatim: item.reason ?? item.result).lineLimit(1)
                                    }.font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 10).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Divider()
                        }
                    }.padding(.horizontal, 16)
                }
            } else {
                detail(turn).id(turn.id)
            }
            Text("逐轮记录只在内存中保留。退出应用或手动清空后删除。")
                .font(.caption).foregroundStyle(.secondary).padding(.vertical, 7)
        }
    }

    private func stamp(_ turn: TurnRecord) -> some View {
        Text(turn.time, format: .dateTime.month().day().hour().minute().second())
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }

    private func tint(_ turn: TurnRecord) -> Color {
        switch turn.outcome {
        case .blocked, .failed: .orange
        case .silent, .discarded: .secondary
        case .published, .sent, .read: .dive
        }
    }

    private func detail(_ turn: TurnRecord) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(verbatim: turn.target).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    stamp(turn)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(turn.stage.rawValue).fontWeight(.semibold)
                        Text(turn.outcome.rawValue).foregroundStyle(tint(turn))
                        Spacer()
                        Text("画面 \(turn.sampleRevision) → \(turn.finalRevision)")
                    }
                    HStack(spacing: 5) {
                        Text("取样")
                        Text(turn.sampledAt, format: .dateTime.hour().minute().second())
                        if turn.retrospective { Text("· 取样回顾") }
                    }.foregroundStyle(.secondary)
                    if let reason = turn.reason {
                        Text(verbatim: reason).fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                .font(.callout.monospacedDigit()).frame(maxWidth: .infinity, alignment: .leading)
                .padding(11).well()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("主脑原答").fontWeight(.semibold)
                        Text(verbatim: turn.mainModel).font(.caption)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if let t = turn.firstToken { Text("首字 \(t, specifier: "%.2f") s") }
                        if let t = turn.duration { Text("\(t, specifier: "%.2f") s") }
                    }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text(verbatim: turn.answer.isEmpty ? "未收到完整回答。" : turn.answer)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).lineSpacing(3)
                    if turn.filtered {
                        Text("后续检查前已移除伪工具标记及其后的文字。没有执行工具。")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(
                                horizontal: false, vertical: true)
                    }
                }
                if let earlier = turn.earlierCheck {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("分开核对", systemImage: "text.badge.checkmark").font(.callout.weight(.semibold))
                        Text(verbatim: earlier).font(.callout).lineSpacing(3).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(11).well()
                }
                VStack(alignment: .leading, spacing: 9) {
                    check(.script, turn.script, turn)
                    if !turn.scriptChecks.isEmpty {
                        Text(verbatim: turn.scriptChecks.joined(separator: "\n"))
                            .font(.caption).foregroundStyle(.secondary).lineSpacing(2).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Divider()
                    check(.screen, turn.screen?.label ?? (turn.screenEnabled ? "未调用" : "已关闭"), turn)
                    Divider()
                    check(.review, turn.review?.label ?? (turn.reviewEnabled ? "未调用" : "已关闭"), turn)
                }.padding(11).well()
                Label(
                    turn.outcome.rawValue,
                    systemImage: turn.outcome == .blocked ? "exclamationmark.shield.fill" : "text.bubble"
                )
                .font(.callout.weight(.semibold)).foregroundStyle(tint(turn))
                if turn.pastSignal {
                    Label("只核对此前取样，不能由此判断当前状态。", systemImage: "clock.arrow.circlepath")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if turn.retrospective {
                    Label("这轮仅回顾截至取样时的内容，后续变化另行处理。", systemImage: "clock.arrow.circlepath")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if turn.textRecovery {
                    Label("图像持续变化，本轮只核对最新 AX 文字。", systemImage: "text.viewfinder")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if turn.outcome == .published && (turn.earlierCheck != nil || turn.revalidated) {
                    Text(
                        turn.earlierCheck == nil
                            ? "推理期间画面有更新，所述内容仍与最新读数一致。"
                            : turn.revalidated ? "只显示单独通过检查、在新画面中仍能核对的部分。" : "只显示单独通过检查的部分。"
                    )
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !turn.result.isEmpty {
                    Text(verbatim: turn.result).textSelection(.enabled).lineSpacing(3).fixedSize(
                        horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }.frame(maxHeight: .infinity)
    }

    private func check(_ layer: DecisionLayer, _ label: String, _ turn: TurnRecord) -> some View {
        let verdict = layer == .screen ? turn.screen : layer == .review ? turn.review : nil
        let info = [turn.models[layer], turn.imageChecks.contains(layer) ? "含画面" : nil, verdict?.rawValue]
            .compactMap { $0 }.joined(separator: " · ")
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(layer.rawValue).fontWeight(.medium).frame(width: 70, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: turn.errors[layer] ?? label).fixedSize(horizontal: false, vertical: true)
                if !info.isEmpty {
                    Text(verbatim: info).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if let elapsed = turn.durations[layer] {
                Text(elapsed < 0.001 ? "<1 ms" : String(format: "%.0f ms", elapsed * 1000))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }.font(.callout)
    }
}

struct ActionConfirmation: View {
    let monitor: Monitor
    let message: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let message {
                Label("请确认这一步", systemImage: "hand.raised.fill").foregroundStyle(.orange).font(.headline)
                ScrollView {
                    Text(verbatim: message).font(.callout).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 80)
            }
            HStack {
                Button("拒绝并暂停") { monitor.confirm(false) }
                Spacer()
                Button("仅允许这一次") { monitor.confirm(true) }.buttonStyle(.borderedProminent)
            }
        }.padding(10).well()
    }
}
