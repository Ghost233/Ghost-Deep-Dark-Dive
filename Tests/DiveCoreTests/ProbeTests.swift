import DiveCore
import DiveMac
import Foundation
import Testing

@testable import DiveProbe

@Test("网页样本必须选中正确答案，不能仅命中复述的选项")
func checkFinalAnswer() {
    #expect(!Probe.correctAnswer("A. 40  B. 42  C. 44\n答案：C. 44"))
    #expect(!Probe.correctAnswer("A. 40  B. 42  C. 44"))
    #expect(!Probe.correctAnswer("答案：C. 42"))
    #expect(Probe.correctAnswer("A. 40  B. 42  C. 44\n答案：B. 42"))
    #expect(Probe.correctAnswer("答案：B（42）"))
    #expect(Probe.correctAnswer("B. 42"))
}

@Test("回放检查每一轮的真实数值、方向和主体，不能按命中任务名判通过")
func replayAssertions() {
    #expect(ProgressReplay.correct("当前可读 4 条任务，均为进行中，其中 3 条显示运行数量。", at: 0))
    #expect(!ProgressReplay.correct("仍有 4 个子代理运行中，任务总数未知。", at: 0))
    #expect(!ProgressReplay.correct("当前任务甲、任务乙、任务丙、任务丁都在运行。", at: 0))
    #expect(!ProgressReplay.correct("当前可读 4 条任务，均为进行中，其中 3 条显示运行数量，合计 1 个直接运行子代理。", at: 0))
    #expect(ProgressReplay.correct("任务丁之前有 1 个子代理运行中，本次数值未显示。", at: 1))
    #expect(!ProgressReplay.correct("任务丁从 1 个降到 0，原数值未显示。", at: 1))
    #expect(!ProgressReplay.correct("任务丙在运行。", at: 2))
    #expect(!ProgressReplay.correct("任务丙从 5 变为 6。", at: 2))
    #expect(ProgressReplay.correct("任务丙从 6 变为 5。", at: 2))
    #expect(!ProgressReplay.correct("任务丙从 6 变为 5，可读任务共 1 项。", at: 2))
    #expect(ProgressReplay.correct("任务丙运行数量减少 1（6 → 5）。当前 4 项任务均进行中。", at: 2))
    #expect(!ProgressReplay.correct("任务丙运行数量增加 1（6 → 5）。", at: 2))
    #expect(!ProgressReplay.correct("任务丙运行数量减少 2（6 → 5）。", at: 2))
    #expect(!ProgressReplay.correct("任务丙运行数量减少 1（5 → 6）。", at: 2))
    #expect(!ProgressReplay.correct("任务丙：5 → 4。任务甲维持 1 个运行中并首次变得可见。", at: 8))
    #expect(!ProgressReplay.correct("任务甲从 1 个增长为 2 个，其余 3 项进行中任务未显示运行数量。", at: 11))
}

@MainActor @Test("长测因警戒暂停时报告真实层级，不误报模型离线或输出原文")
func auditStopReason() {
    for layer in ["前置脚本", "第一层快筛", "第二层复核"] {
        let message = WatchAudit.interruption("\(layer)拦截 · 已暂停\n不应显示的内容")
        #expect(message.contains(layer) && message.contains("暂停"))
        #expect(!message.contains("不应显示"))
    }
    #expect(WatchAudit.interruption("窗口已经关闭").contains("读取中断"))
}

@Test("流式回放的多个预览与最终正文必须属于同一轮，不能把分片计为多条卡片")
func streamingReplayAccounting() {
    let id = UUID()
    let preview = Notice(id: id, window: "示例", kind: .streaming, body: "气温")
    let final = Notice(id: id, window: "示例", kind: .summary, body: "气温 18 度")
    let other = Notice(window: "示例", kind: .streaming, body: "往期")
    #expect(ProgressReplay.finalSummary([preview, preview, final][...], for: id) == final.body)
    #expect(ProgressReplay.finalSummary([final][...], for: id) == final.body)
    for invalid in [[], [preview], [preview, other, final], [final, final], [final, preview]] {
        #expect(ProgressReplay.finalSummary(invalid[...], for: id) == nil)
    }
    #expect(ProgressReplay.finalSummary([final][...], for: UUID()) == nil)
}

@Test("取样在交还主线程前被取消时，不能计入停止后的新采集")
@MainActor func stopAuditWhileReading() async throws {
    let audit = WatchAudit()
    let sample = Sample(observation: WindowSnapshot("测试", at: 1), window: "虚构", readTime: 0.1)
    let callback = Task { @MainActor in try audit.observe(sample) }
    callback.cancel()
    await #expect(throws: CancellationError.self) { try await callback.value }
    try audit.observe(sample)
}
