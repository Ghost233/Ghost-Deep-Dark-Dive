import DiveCore
import SwiftUI

struct WelcomeView: View {
    @Bindable var desk: Desk

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                HStack(spacing: 9) {
                    DiveMark(size: 24)
                    Text("Deep Dark Dive").font(.headline)
                    Text("预览版").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }.overlay(PanelHandle()).help("拖动标题栏移动窗口")
                IconButton("xmark", "收起引导，点菜单栏图标重新打开", action: desk.hide)
            }.padding(.horizontal, 17).frame(height: 54)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("想让我留意什么？").font(.title2.bold())
                        Text("选一个窗口，写下要求。内容有变化时，在浮窗看结果。")
                            .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 9) {
                        ModelConnection(desk: desk, title: "连接本机接口", profile: $desk.models[.main])
                        if !desk.issue.isEmpty {
                            Text(desk.issue).font(.callout).foregroundStyle(.orange)
                        }
                        if desk.validModel {
                            Text("应用不含模型。请启动可信的本机 OpenAI 兼容服务，也可以稍后在设置里配置。")
                                .font(.callout).foregroundStyle(.secondary)
                        } else {
                            Text(ModelError.invalidEndpoint.localizedDescription).font(.callout)
                                .foregroundStyle(.orange)
                            Button("恢复默认接口和模型") {
                                desk.address = Endpoint.defaultAddress
                                desk.model = Endpoint.defaultModel
                            }.buttonStyle(.link)
                        }
                    }.padding(13).well()
                    step(
                        "macwindow", "先选一个窗口",
                        "从范围菜单选「只看一个窗口」。辅助功能用于读取文字，屏幕录制用于看图。按需申请即可。")
                    step(
                        "eye", "写下要求，再点「开始观察」",
                        "例如「发现新错误时，告诉我可能的原因」。默认只读，实验性操作需单独开启。")
                    step(
                        "menubar.rectangle", "随时回到菜单栏",
                        "点 × 只收起面板。点菜单栏图标可找回面板，右键可停止任务或退出。")
                }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
            }
            Divider()
            HStack(spacing: 12) {
                Button("检查权限") { desk.finishWelcome(openPermissions: true) }
                Spacer()
                Button("进入任务面板") { desk.finishWelcome(openPermissions: false) }
                    .buttonStyle(.borderedProminent)
            }.controlSize(.large).disabled(!desk.validModel).padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .pane()
        .onExitCommand { desk.hide() }
    }

    private func step(_ icon: String, _ title: String, _ description: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(Color.dive).frame(width: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                Text(description).font(.callout).foregroundStyle(.secondary).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
