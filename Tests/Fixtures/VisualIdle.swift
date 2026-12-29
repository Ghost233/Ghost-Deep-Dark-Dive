import AppKit
import DiveCore

@testable import DiveMac

// Opt-in real-time test. The fixture draws its own text without AX text nodes.
@MainActor private final class Canvas: NSView {
    var cursor = false
    var value = 42
    var paints = 0

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        NSColor.black.setFill()
        if cursor { NSRect(x: 312, y: 65, width: 1, height: 16).fill() }
        let font = NSFont.monospacedSystemFont(ofSize: 27, weight: .medium)
        ("BUILD STATUS \(value)" as NSString).draw(
            at: NSPoint(x: 50, y: 60), withAttributes: [.font: font, .foregroundColor: NSColor.black])
        paints += 1
    }
}

@main @MainActor
private final class IdleTest: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private let canvas = Canvas(frame: NSRect(x: 0, y: 0, width: 480, height: 160))

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = IdleTest()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--canvas") {
            let window = NSWindow(
                contentRect: canvas.frame.offsetBy(dx: 120, dy: 80),
                styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
            self.window = window
            window.title = "本机识字测试"
            window.contentView = canvas
            window.ignoresMouseEvents = true
            window.isRestorable = false
            window.orderBack(nil)
            Task.detached {
                while let line = readLine() { await self.update(line) }
                await self.end()
            }
            return
        }
        Task {
            do {
                try await run(seconds: CommandLine.arguments.contains("--smoke") ? 6 : 300)
                exit(0)
            } catch {
                print("未通过", error.localizedDescription)
                exit(1)
            }
        }
    }

    private func update(_ line: String) {
        if line == "move" {
            Task {
                for n in 1...35 {
                    window?.setFrameOrigin(NSPoint(x: 120 + n * 2, y: 80 + n))
                    try? await Task.sleep(for: .milliseconds(28))
                }
                canvas.value = 78
                canvas.display()
            }
            return
        }
        if line == "minimize" {
            window?.miniaturize(nil)
            return
        }
        if line == "restore" {
            canvas.value = 78
            window?.deminiaturize(nil)
            window?.orderBack(nil)
            canvas.display()
            return
        }
        canvas.cursor = line == "blink" && !canvas.cursor
        if line == "change" { canvas.value = 78 }
        canvas.display()
    }

    private func end() {
        FileHandle.standardOutput.write(Data("\(canvas.paints)".utf8))
        exit(0)
    }

    private func checkMovement(_ target: Target, input: Pipe) async throws {
        let watch = ScopeReader(.window(target), mode: .follow, reading: .automatic, instruction: "观察数字")
        let before = try await watch.sample()
        guard before.observation.text.contains("42") else { throw CaptureProblem.empty }
        try input.fileHandleForWriting.write(contentsOf: Data("move\n".utf8))
        try await Task.sleep(for: .milliseconds(40))
        let moving = try await watch.sample()
        if moving.observation.localStatus != nil {
            guard moving.observation.text.isEmpty, moving.observation.images.isEmpty else {
                throw CaptureProblem.failed
            }
        }
        try await Task.sleep(for: .seconds(1.5))
        let after = try await watch.sample()
        await watch.stop()
        guard after.observation.text.contains("78"), !after.observation.text.contains("42"),
            Target.windows().contains(where: {
                $0.id == target.id && $0.pid == target.pid && $0.bounds != target.bounds
            })
        else { throw CaptureProblem.changed }
        print("窗口已移动，原身份不变，取到新值 78。移动期等待", moving.observation.localStatus != nil)
    }

    private func checkVisibility(_ target: Target, input: Pipe) async throws {
        let reader = WindowReader(target: target, mode: .automatic)
        let watch = ScopeReader(.window(target), mode: .follow, reading: .automatic, instruction: "观察数字")
        let oldScope = try await watch.sample()
        guard oldScope.observation.text.contains("42") else { throw CaptureProblem.empty }
        let page = try await reader.sample()
        guard page.observation.text.contains("42") else { throw CaptureProblem.empty }
        try input.fileHandleForWriting.write(contentsOf: Data("minimize\n".utf8))
        try await Task.sleep(for: .seconds(1.2))
        let hidden = try await watch.sample()
        guard hidden.observation.localStatus?.contains("最小化") == true,
            hidden.observation.images.isEmpty, !hidden.observation.text.contains("42")
        else { throw CaptureProblem.failed }
        print("观察会话明确等待，无旧画面")
        do {
            _ = try await reader.sample()
            throw CaptureProblem.failed
        } catch let issue as CaptureProblem {
            print("最小化", issue)
            guard issue == .offScreen else { throw issue }
        }
        try input.fileHandleForWriting.write(contentsOf: Data("restore\n".utf8))
        try await Task.sleep(for: .seconds(1.4))
        let newScope = try await watch.sample()
        guard newScope.observation.localStatus == nil, newScope.observation.text.contains("78"),
            !newScope.observation.text.contains("42")
        else { throw CaptureProblem.changed }
        await watch.stop()
        let fresh = try await reader.sample()
        guard fresh.observation.text.contains("78"), !fresh.observation.text.contains("42"),
            fresh.observation.capturedAt > page.observation.capturedAt, fresh.visualChanged,
            Target.windows().contains(where: { $0.id == target.id && $0.pid == target.pid })
        else { throw CaptureProblem.changed }
        print("恢复后同一窗口，仅读到新的 78")
        await reader.stop()
    }

    private func run(seconds: Int) async throws {
        VisionReader.prepare()
        let child = Process()
        child.executableURL = Bundle.main.executableURL
        child.arguments = ["--canvas"]
        let input = Pipe()
        let output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer {
            if child.isRunning {
                try? input.fileHandleForWriting.close()
                child.waitUntilExit()
            }
        }
        try await Task.sleep(for: .seconds(1))
        let limit = ContinuousClock.now + .seconds(65)
        while try await !VisionReader.prepared() {
            guard ContinuousClock.now < limit else { throw CaptureProblem.failed }
            try await Task.sleep(for: .milliseconds(200))
        }
        guard let target = Target.windows().first(where: { $0.pid == child.processIdentifier }),
            child.isRunning
        else { throw CaptureProblem.gone }
        let move = CommandLine.arguments.contains("--move")
        if move || CommandLine.arguments.contains("--minimize") {
            if move {
                try await checkMovement(target, input: input)
            } else {
                try await checkVisibility(target, input: input)
            }
            try input.fileHandleForWriting.close()
            child.waitUntilExit()
            guard child.terminationStatus == 0 else { throw CaptureProblem.failed }
            return
        }
        let reader = WindowReader(target: target, mode: .automatic)
        var session = Session()
        var calls = 0
        session.start(Mission("观察构建状态", feedback: .continuous), at: ProcessInfo.processInfo.systemUptime)
        for stage in ["still", "blink", "change"] {
            let start = ProcessInfo.processInfo.systemUptime
            var samples = 0
            var accepted = 0
            var ocr = 0
            let before = calls
            let duration = stage == "change" ? 3 : seconds
            repeat {
                if stage != "still" {
                    try input.fileHandleForWriting.write(contentsOf: Data("\(stage)\n".utf8))
                }
                try await Task.sleep(for: .milliseconds(495))
                let sample = try await reader.sample()
                if samples == 0 || sample.visualChanged && accepted < 3 {
                    print(
                        "Source", sample.observation.source, sample.observation.text.contains("BUILD"),
                        sample.observation.text.contains("42"), sample.observation.text.contains("78"),
                        sample.observation.images.count)
                }
                if sample.visualChanged { accepted += 1 }
                if sample.observation.source.contains("OCR")
                    && sample.observation.text.contains(stage == "change" ? "78" : "42")
                {
                    ocr += 1
                }
                samples += 1
                session.observe(sample.observation)
                if let job = session.next(at: sample.observation.capturedAt) {
                    calls += 1
                    session.complete(
                        job, reply: stage == "change" ? "78" : "42", at: sample.observation.capturedAt)
                }
            } while ProcessInfo.processInfo.systemUptime - start < Double(duration)
            print(
                stage, "seconds", Int(ProcessInfo.processInfo.systemUptime - start), "samples", samples,
                "accepted", accepted, "ocrText", ocr, "requests", calls - before)
            let expected = stage == "blink" ? 0 : 1
            guard samples >= duration, accepted == expected, calls - before == expected,
                ocr == samples
            else { throw CaptureProblem.failed }
        }
        await reader.stop()
        try input.fileHandleForWriting.close()
        child.waitUntilExit()
        let paints = Int(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)) ?? 0
        print("绘制次数", paints, "共触发", calls)
        guard child.terminationStatus == 0, paints > seconds, calls == 2 else { throw CaptureProblem.failed }
    }
}
