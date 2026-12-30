import DiveCore
import DiveMac
import SwiftUI

struct ReviewLabel: View {
    let review: Review

    private var style: (String, Color) {
        switch review {
        case .screened, .clear: ("bolt.shield", .secondary)
        case .supported: ("checkmark.circle", .secondary)
        case .contradicted: ("exclamationmark.triangle.fill", .red)
        case .insufficient, .escalate: ("questionmark.circle", .orange)
        case .unavailable, .visualOnly: ("minus.circle", .secondary)
        }
    }

    var body: some View {
        Label(review.label, systemImage: style.0).foregroundStyle(style.1).font(.caption.weight(.medium))
    }
}

struct StatusIndicator: View {
    let desk: Desk

    var body: some View {
        HStack(spacing: 6) {
            if desk.monitor.active && (desk.monitor.session.status == .analyzing || desk.monitor.sample == nil) {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
            } else {
                Circle().fill(desk.status.1).frame(width: 7, height: 7)
            }
            Text(desk.status.0).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }.fixedSize(horizontal: true, vertical: false)
    }
}

struct PendingLine: View {
    let label: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "ellipsis.bubble").foregroundStyle(Color.dive).accessibilityHidden(true)
            Text(label).lineLimit(1).truncationMode(.middle)
        }
        .font(.callout).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WarningText: View {
    let bodyText: String

    var body: some View {
        let lines = bodyText.split(separator: "\n", maxSplits: 2)
        if lines.count >= 2 {
            VStack(alignment: .leading, spacing: 6) {
                Label(String(lines[0]), systemImage: "exclamationmark.shield.fill")
                    .font(.callout.weight(.semibold)).foregroundStyle(.orange)
                Text(String(lines[1])).font(.system(size: 14))
                if lines.count == 3 {
                    Text(String(lines[2])).font(.callout).foregroundStyle(.secondary)
                }
            }.fixedSize(horizontal: false, vertical: true)
        } else {
            Text(bodyText).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct RequestReadout: View {
    let desk: Desk
    var compact = false
    private var exchange: HTTPActivity? { desk.opening ? desk.planningHTTP : desk.monitor.http }
    private var color: Color {
        if exchange?.phase == .failed { return .orange }
        return exchange?.running == true ? .dive : .secondary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 6) {
            HStack(spacing: 7) {
                Image(systemName: "waveform.path.ecg").foregroundStyle(color)
                Text(exchange?.model ?? desk.model).font(.callout.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle)
                if desk.monitor.round > 0 {
                    Text("第 \(desk.monitor.round) 轮" + (exchange?.layer.map { " · " + $0.rawValue } ?? ""))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
                if compact, let exchange {
                    Text(exchange.startedAt, format: .dateTime.hour().minute().second()).monospacedDigit()
                    if exchange.running {
                        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                            Text("\(exchange.elapsed(), specifier:"%.1f") 秒").monospacedDigit()
                        }
                    } else {
                        Text("\(exchange.elapsed(), specifier:"%.1f") 秒").monospacedDigit()
                    }
                } else if let code = exchange?.code {
                    Text("HTTP \(String(code))").foregroundStyle(.secondary)
                }
                Text(exchange?.phase.rawValue ?? (desk.pendingStatus == nil ? "空闲" : "等待响应")).foregroundStyle(
                    color
                ).fontWeight(.medium)
            }.lineLimit(1).font(.caption)
            if !compact, let exchange {
                HStack(spacing: 0) {
                    Text("开始 \(exchange.startedAt, format: .dateTime.hour().minute().second())")
                    Spacer()
                    if exchange.running {
                        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                            Text("已用 \(exchange.elapsed(), specifier:"%.1f") 秒")
                        }.foregroundStyle(Color.dive).fontWeight(.medium)
                    } else {
                        Text("用时 \(exchange.elapsed(), specifier:"%.2f") 秒")
                    }
                    Spacer()
                    if let first = exchange.firstText {
                        Text("首字 \(first, specifier:"%.2f") 秒")
                    } else {
                        Text("首字 —")
                    }
                }.lineLimit(1).font(.callout.monospacedDigit())
            } else if !compact {
                let activeHint = desk.currentMode.acts ? "Esc 暂停 · 连按两次 Esc 强制终止" : "当前没有请求 · 继续观察新进展"
                Text(desk.monitor.active ? activeHint : "当前没有请求").font(.callout).foregroundStyle(.secondary)
            }
            if let reply = desk.monitor.lastAnswer {
                HStack(spacing: 6) {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let seconds = max(0, Int(ProcessInfo.processInfo.systemUptime - reply.at))
                        Text(seconds < 60 ? "上次回答 \(seconds) 秒前" : "上次回答 \(seconds / 60) 分前")
                    }
                    Spacer(minLength: 0)
                    Text("Prefill \(time(reply.prefill))")
                    Text("Decode \(time(reply.decode))")
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.82)
                .help("上次已显示回答的主脑耗时。Prefill 为处理输入，Decode 为生成输出。— 表示接口未返回。")
            } else if let status = desk.monitor.firstAnswerStatus {
                Text(status).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.82)
            }
        }.padding(.horizontal, 14).frame(maxWidth: .infinity, alignment: .leading)
            .frame(
                height: (compact ? 27 : 60)
                    + (desk.monitor.lastAnswer == nil && desk.monitor.firstAnswerStatus == nil ? 0 : 18))
    }

    private func time(_ seconds: TimeInterval?) -> String {
        guard let seconds else { return "—" }
        return seconds < 1 ? String(format: "%.0fms", seconds * 1000) : String(format: "%.2fs", seconds)
    }
}

/// Persistent, non-activating presentation of the same monitor used by the focus panel.
struct LiveView: View {
    @Bindable var desk: Desk
    @State private var editing = false
    @State private var moreBelow = false
    @FocusState private var typing: Bool
    private var current: Notice? { desk.monitor.draft ?? desk.monitor.lastNotice }
    private let corners = RoundedRectangle(cornerRadius: 17, style: .continuous)

    var body: some View {
        GeometryReader { bounds in
            panel(compact: bounds.size.height < 204)
        }
        .onChange(of: typing) { if !typing { finishEditing() } }
        .onChange(of: desk.monitor.active) { finishEditing() }
        .onChange(of: desk.mode) { finishEditing() }
    }

    private func beginEditing() {
        guard desk.canEditSession || !desk.mode.acts, !desk.opening, !desk.showsWelcome else {
            desk.openTask()
            return
        }
        desk.editLive(true)
        editing = true
    }

    private func finishEditing() {
        guard editing else { return }
        editing = false
        typing = false
        desk.editLive(false)
    }

    private var editor: some View {
        let running = desk.canEditSession
        let canSend = running ? desk.canFollowUp : desk.ready && !desk.checking
        func send() {
            guard canSend, running || !desk.mode.acts, !desk.opening else { return }
            finishEditing()
            if running { desk.sendFollowUp() } else { desk.start() }
        }
        return HStack(spacing: 6) {
            TextField(
                running ? "补充要求或追问…" : "输入观察要求…",
                text: running ? $desk.followUp : $desk.prompt
            )
            .textFieldStyle(.plain).focused($typing)
            .onAppear { typing = true }.onSubmit(send)
            .onExitCommand(perform: finishEditing)
            IconButton("arrow.up.circle.fill", running ? "发送追问" : "开始观察", action: send)
                .disabled(!canSend)
            IconButton("chevron.down", "收起并保留草稿", action: finishEditing)
        }.padding(.horizontal, 12).frame(height: 35)
    }

    private func panel(compact: Bool) -> some View {
        let showModelControl = !compact || current?.kind != .problem || desk.monitor.http != nil
        return VStack(spacing: 0) {
            HStack(spacing: 7) {
                HStack(spacing: 7) {
                    DiveMark(size: 21)
                    Text(desk.targetLabel).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                    StatusIndicator(desk: desk)
                }
                .overlay(PanelHandle()).help("拖动标题栏移动窗口，拖动边缘或四角调整大小")
                Button(action: desk.reveal) {
                    Label("专注", systemImage: "rectangle.expand.vertical")
                }.buttonStyle(.borderless).fixedSize().accessibilityLabel("切换到专注模式")
                IconButton("xmark", "隐藏浮窗，任务继续运行", action: desk.hide)
            }.frame(height: compact ? 35 : 42).padding(.horizontal, 13)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    if let request = desk.monitor.confirmation {
                        Text(verbatim: request).foregroundStyle(.primary)
                    } else if !desk.candidates.isEmpty {
                        Text(desk.openingText)
                        Button("选择应用", action: desk.reveal)
                    } else if !desk.issue.isEmpty && !desk.monitor.active {
                        Text(desk.issue).foregroundStyle(.orange)
                    } else if let detail = desk.monitor.waitingDetail {
                        Text(detail).foregroundStyle(.secondary)
                    } else if let current {
                        if current.kind == .problem {
                            WarningText(bodyText: current.body)
                        } else {
                            Text(verbatim: current.body + (current.kind == .streaming ? " ▍" : ""))
                                .font(.system(size: 15, weight: .medium)).lineSpacing(3)
                        }
                        if let status = desk.monitor.catchUpStatus {
                            Text(status.detail).font(.caption).foregroundStyle(.secondary)
                        } else if current.following && desk.monitor.session.status == .analyzing {
                            Text("有新变化，正在跟进").font(.caption).foregroundStyle(.secondary)
                        }
                        if let review = current.review { ReviewLabel(review: review) }
                    } else if let status = desk.monitor.catchUpStatus {
                        Text(status.detail).foregroundStyle(.secondary)
                    } else if desk.monitor.active, desk.pendingStatus == nil {
                        Text(
                            desk.monitor.sample == nil
                                ? "正在读取当前内容…"
                                : desk.monitor.session.status == .analyzing
                                    ? "正在分析本次读取的内容…" : desk.currentMode.acts ? "等待目标窗口更新。" : "正在观察，等待相关变化。"
                        )
                        .foregroundStyle(.secondary)
                    } else if let previous = desk.monitor.session.messages.last {
                        if !desk.opening && !desk.monitor.active {
                            Text("暂停前的反馈").font(.caption).foregroundStyle(.secondary)
                        }
                        Text(verbatim: previous.text).font(.system(size: 15, weight: .medium)).lineSpacing(3)
                    } else if desk.pendingStatus == nil {
                        if desk.mode.acts || desk.showsWelcome {
                            Button("打开任务面板", action: desk.openTask).buttonStyle(.link)
                        } else if !editing {
                            Button(action: beginEditing) {
                                Label(desk.prompt.isEmpty ? "输入或粘贴观察要求…" : desk.prompt, systemImage: "pencil")
                                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.plain)
                        }
                    }
                }.fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 15).padding(
                        .vertical, compact ? 5 : 8
                    )
                    .onGeometryChange(for: Bool.self) { content in
                        guard let viewport = content.bounds(of: .scrollView) else { return false }
                        return content.size.height > viewport.maxY + 1
                    } action: {
                        moreBelow = $0
                    }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(
                    desk.monitor.confirmation
                        ?? (current?.id ?? desk.monitor.session.messages.last?.id)?.uuidString)
            if desk.monitor.confirmation != nil {
                ActionConfirmation(monitor: desk.monitor, message: nil)
            } else if let label = desk.pendingStatus {
                PendingLine(label: label).padding(.horizontal, 14).padding(.vertical, compact ? 2 : 5)
            }
            if editing {
                Divider()
                editor
            } else if desk.showsModel && showModelControl && desk.monitor.confirmation == nil {
                Divider()
                RequestReadout(desk: desk, compact: compact)
            }
            Divider()
            HStack(spacing: 6) {
                if let notice = current {
                    Text(notice.captureTime ?? notice.time, format: .dateTime.hour().minute().second())
                        .monospacedDigit()
                    Text("·")
                }
                if current?.separateSampleLabel == true {
                    Text("取样回顾").lineLimit(1)
                } else {
                    Text(desk.modeLabel).lineLimit(1)
                }
                Spacer()
                if moreBelow, current != nil {
                    ViewThatFits(in: .horizontal) {
                        Label("向下滚动", systemImage: "chevron.down").fixedSize()
                        Text("向下滚动").fixedSize()
                        Image(systemName: "chevron.down").accessibilityLabel("向下滚动")
                    }.help("向下滚动查看剩余内容，也可以切到专注模式查看完整反馈。")
                }
                if showModelControl {
                    IconButton("waveform.path.ecg", desk.showsModel ? "收起模型状态" : "展开模型状态") {
                        desk.showsModel.toggle()
                    }
                }
                if desk.canEditSession {
                    if desk.monitor.confirmation == nil && !desk.opening && !editing {
                        IconButton("text.bubble", "补充要求或追问", action: beginEditing)
                    }
                    if desk.monitor.active {
                        IconButton("pause.fill", desk.currentMode.acts ? "暂停操作，连按两次 Esc 强制终止" : "暂停") {
                            desk.monitor.pause()
                        }
                    }
                } else {
                    Button(desk.monitor.session.status == .paused ? "查看并处理" : "打开任务", action: desk.openTask)
                        .buttonStyle(.link)
                }
                if desk.opening || desk.monitor.session.status != .stopped {
                    IconButton("stop.fill", "停止", action: desk.stop).foregroundStyle(.red)
                }
            }.font(.caption).foregroundStyle(.secondary)
                .padding(.leading, 14).padding(.trailing, 21).frame(height: compact ? 29 : 33)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial.opacity(0.44), in: corners)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.36), in: corners)
        .overlay(corners.strokeBorder(.primary.opacity(0.18)))
        .tint(.dive)
    }
}
