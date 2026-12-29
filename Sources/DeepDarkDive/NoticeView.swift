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
    private var exchange: HTTPActivity? { desk.monitor.http }
    private var color: Color {
        if exchange?.phase == .failed { return .orange }
        return exchange?.running == true ? .dive : .secondary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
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
                Text(exchange?.phase.rawValue ?? "空闲").foregroundStyle(color).fontWeight(.medium)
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
                let activeHint = desk.mode.acts ? "Esc 暂停 · 连按两次 Esc 强制终止" : "当前没有请求 · 继续观察新进展"
                Text(desk.monitor.active ? activeHint : "当前没有请求").font(.callout).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 14).frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: compact ? 27 : 60)
    }
}

/// Persistent, non-activating presentation of the same monitor used by the focus panel.
struct LiveView: View {
    let desk: Desk
    private var current: Notice? { desk.monitor.draft ?? desk.monitor.lastNotice }
    private let corners = RoundedRectangle(cornerRadius: 17, style: .continuous)

    var body: some View {
        GeometryReader { bounds in
            panel(compact: bounds.size.height < 204)
        }
    }

    private func panel(compact: Bool) -> some View {
        let showModelControl = !compact || current?.kind != .problem || desk.monitor.http != nil
        return VStack(spacing: 0) {
            HStack(spacing: 7) {
                HStack(spacing: 7) {
                    DiveMark(size: 21)
                    Text(desk.targetLabel).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                }
                .overlay(PanelHandle()).help("拖动标题栏移动窗口")
                StatusIndicator(desk: desk)
                Button(action: desk.reveal) {
                    Label("专注", systemImage: "rectangle.expand.vertical")
                }.buttonStyle(.borderless).fixedSize().accessibilityLabel("切换到专注模式")
                IconButton("xmark", "隐藏浮窗，任务继续运行", action: desk.hide)
            }.frame(height: compact ? 35 : 42).padding(.horizontal, 13)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    if desk.opening {
                        Text(desk.openingText)
                        if !desk.candidates.isEmpty {
                            Button("选择应用", action: desk.reveal)
                        }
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
                    } else if desk.monitor.active {
                        Text(
                            desk.monitor.sample == nil
                                ? "正在读取当前内容…"
                                : desk.monitor.session.status == .analyzing
                                    ? "正在分析本次读取的内容…" : desk.mode.acts ? "等待目标窗口更新。" : "正在观察，等待相关变化。"
                        )
                        .foregroundStyle(.secondary)
                    } else if let previous = desk.monitor.session.messages.last {
                        Text("暂停前的反馈").font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: previous.text).font(.system(size: 15, weight: .medium)).lineSpacing(3)
                    } else {
                        Text("切换到专注模式，输入指令后开始。").foregroundStyle(.secondary)
                    }
                }.fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 15).padding(
                        .vertical, compact ? 5 : 8)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(current?.id ?? desk.monitor.session.messages.last?.id)
            if desk.showsModel && showModelControl {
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
                Text(desk.mode.acts ? desk.mode.rawValue + "（实验性）" : desk.mode.rawValue).lineLimit(1)
                Spacer()
                if showModelControl {
                    IconButton("waveform.path.ecg", desk.showsModel ? "收起模型状态" : "展开模型状态") {
                        desk.showsModel.toggle()
                    }
                }
                if desk.monitor.active {
                    if !desk.mode.acts { IconButton("text.bubble", "补充要求或追问", action: desk.openTask) }
                    IconButton("pause.fill", desk.mode.acts ? "暂停操作，连按两次 Esc 强制终止" : "暂停") {
                        desk.monitor.pause()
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
        .background(.ultraThinMaterial.opacity(0.52), in: corners)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.47), in: corners)
        .overlay(corners.strokeBorder(.primary.opacity(0.18)))
        .tint(.dive)
    }
}
