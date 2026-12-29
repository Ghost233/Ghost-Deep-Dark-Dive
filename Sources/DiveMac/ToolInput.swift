import AppKit
import DiveCore
import FreefallInput

extension MacCall {
    var holdKeyName: String { Keys.normalize(value) ?? "" }

    var combo: [String] {
        switch tool {
        case .key: Keys.parseCombo(value) ?? []
        case .clipboard:
            switch value {
            case "select_all": ["cmd", "a"]
            case "cut": ["cmd", "x"]
            case "copy": ["cmd", "c"]
            case "paste": ["cmd", "v"]
            default: []
            }
        default: []
        }
    }

    /// Held modifiers must never turn an innocent key into an unreviewed paste or submit.
    func checkHeld(_ held: [String]) throws {
        if held.isEmpty || tool == .releaseMouse || tool == .releaseKey { return }
        if tool == .key || tool == .holdKey {
            let keys = tool == .holdKey ? [Keys.normalize(value) ?? ""] : combo
            let combined = Set(held + keys)
            if !combined.isDisjoint(with: ["cmd", "rightcmd", "control", "rightcontrol"]),
                !combined.isDisjoint(with: [
                    "c", "x", "v", "w", "q", "s", "tab", "space", "escape", "return", "delete", "p",
                ])
            {
                throw ActionError.question("当前按住的修饰键会改变本次操作。已松开，请将快捷键作为一次完整组合发送。")
            }
        }
    }

    var kind: ActionDecision.Kind {
        switch tool {
        case .focus: .focus
        case .type: .input
        case .clipboard, .copyRegion: .clipboard
        case .openApp, .openURL, .openFolder: .open
        case .key, .holdKey, .releaseKey: .key
        case .press, .select: .press
        default: .pointer
        }
    }

    func region(in size: CGSize) throws -> CGRect {
        let rect = CGRect(x: number("x"), y: number("y"), width: number("width"), height: number("height"))
        guard number("width") > 0, number("height") > 0, CGRect(origin: .zero, size: size).contains(rect)
        else { throw ActionError.question("区域超出当前窗口，未执行。") }
        return rect
    }

    func commands(in size: CGSize) throws -> [FreefallInput.Command] {
        let x = number("x")
        let y = number("y")
        let window = CGRect(origin: .zero, size: size)
        if Self.hasPoint(tool), !window.contains(CGPoint(x: x, y: y)) { throw ActionError.changed }
        switch tool {
        case .type:
            guard
                self["text"].unicodeScalars.allSatisfy({
                    !CharacterSet.controlCharacters.contains($0) || "\r\n\t".unicodeScalars.contains($0)
                })
            else { throw ActionError.denied }
            return [.type(text: self["text"])]
        case .clipboard, .key:
            guard !combo.isEmpty else { throw ActionError.invalid }
            return [.press(keys: combo)]
        case .holdKey, .releaseKey:
            if tool == .releaseKey && value == "all" { return [.release(key: "all")] }
            guard let k = Keys.normalize(value) else { throw ActionError.invalid }
            return [tool == .holdKey ? .hold(key: k) : .release(key: k)]
        case .move: return [.move(x: x, y: y)]
        case .click, .holdMouse:
            guard let button = MouseButton(rawValue: self["button"]) else { throw ActionError.invalid }
            if tool == .holdMouse { return [.move(x: x, y: y), .holdMouse(button: button)] }
            guard (1...3).contains(number("count")) else { throw ActionError.invalid }
            return [.click(x: x, y: y, button: button, count: number("count"))]
        case .releaseMouse: return [.releaseMouse]
        case .scroll:
            let dx = number("dx")
            let dy = number("dy")
            guard dx != 0 || dy != 0, abs(dx) <= 4096, abs(dy) <= 4096 else { throw ActionError.invalid }
            return [.scroll(x: x, y: y, dx: dx, dy: dy)]
        case .drag:
            let ex = number("endX")
            let ey = number("endY")
            guard window.contains(CGPoint(x: ex, y: ey)) else { throw ActionError.changed }
            return [.drag(x1: x, y1: y, x2: ex, y2: ey)]
        default: throw ActionError.invalid
        }
    }

    static func hasPoint(_ tool: MacTool) -> Bool { tool.fields.contains("x") }
}

extension Target {
    var mapping: Mapping {
        Mapping(
            shotW: Int(bounds.width), shotH: Int(bounds.height),
            display: DisplayGeometry(
                id: id,
                x: bounds.minX, y: bounds.minY, widthPt: bounds.width, heightPt: bounds.height, scale: 1))
    }
}

extension NativeInput {
    /// Emergency releases must also work after task cancellation; never deliver to a reused PID.
    func releaseAll() {
        releaseTimer?.cancel()
        releaseTimer = nil
        let at = downPoint.map { (x: Double($0.x), y: Double($0.y)) }
        let release = EventPlanner.releaseAll(&held, at: at)
        downPoint = nil
        guard let target = inputTarget, let poster else { return }
        for event in release {
            let pointer = event.kind == .mouseUp || event.kind == .mouseDrag
            if pointer && inputMode == .drive {
                try? poster.post(event, to: .system)
            } else if target.instance?.isTerminated == false {
                try? poster.post(event, to: .process(target.pid))
            }
        }
    }

    func heldNames() -> [String] { held.names }

    private func checkPoint(_ p: CGPoint, target: Target, mode: RunMode) throws {
        guard target.bounds.contains(p) else { throw ActionError.changed }
        if mode == .drive {
            var hit: AXUIElement?
            guard let selected = reader.selected,
                AXUIElementCopyElementAtPosition(
                    AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success,
                let hit,
                Self.contains(hit, in: selected)
                    || read(hit, kAXWindowAttribute).map({ CFEqual($0, selected) }) == true
            else { throw ActionError.question("该位置被别的窗口挡住，未点击。") }
        } else {
            guard
                Target.windows(includingFixture: target.pid).first(where: {
                    $0.pid == target.pid && $0.bounds.contains(p)
                })?.id == target.id
            else { throw ActionError.changed }
        }
    }

    func post(_ commands: [FreefallInput.Command], to target: Target, mode: RunMode, focus: AXUIElement? = nil)
        async throws
    {
        guard Permissions.keyboard else { throw ActionError.permission }
        if inputTarget?.id != target.id || inputTarget?.pid != target.pid || inputMode != mode {
            releaseAll()
            poster = CGEventPoster(eventTag: Self.eventTag, windowID: target.id)
            inputTarget = target
            inputMode = mode
            lastPoint = nil
        }
        guard let poster else { throw ActionError.unsupported }
        var next = held
        var events = [OSEvent]()
        for command in commands {
            if case .press(let keys) = command, !Set(keys).isDisjoint(with: held.keys) { throw ActionError.denied }
            if case .click = command, held.button != nil { throw ActionError.denied }
            if case .drag = command, held.button != nil { throw ActionError.denied }
            if case .holdMouse = command, held.button != nil { throw ActionError.denied }
            events += try EventPlanner.plan(command, mapping: target.mapping, held: &next)
        }
        guard !events.isEmpty else { throw ActionError.question("没有需要按下或释放的输入。") }
        releaseTimer?.cancel()
        do {
            var lastCheck = -Double.infinity
            for event in events {
                try Task.checkCancellation()
                if event.kind == .sleep {
                    try await Task.sleep(for: .milliseconds(event.ms))
                    continue
                }
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastCheck >= 0.04 || event.kind == .mouseDown || event.kind == .unicode {
                    try ControlGate.validate(target, mode: mode)
                    try reader.verifyFocus(target, keyboard: false)
                    if let focus, !CFEqual(try reader.inputFocus(target), focus) { throw ActionError.changed }
                    lastCheck = now
                }
                var point = lastPoint
                if let x = event.x, let y = event.y { point = CGPoint(x: x, y: y) }
                let pointer = [.mouseMove, .mouseDown, .mouseUp, .mouseDrag, .scroll].contains(event.kind)
                if pointer {
                    guard let point else { throw ActionError.changed }
                    try checkPoint(point, target: target, mode: mode)
                }
                try poster.post(event, to: pointer && mode == .drive ? .system : .process(target.pid))
                if pointer { lastPoint = point }
                switch event.kind {
                case .mouseDown:
                    held.button = event.button
                    downPoint = point
                case .mouseUp:
                    held.button = nil
                    downPoint = nil
                case .keyDown: if let key = event.key { held.keys.append(key) }
                case .keyUp: held.keys.removeAll { $0 == event.key }
                default: break
                }
            }
            if !held.isEmpty {
                releaseTimer = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(12)) } catch { return }
                    await self?.releaseAll()
                }
            }
        } catch {
            releaseAll()
            throw error
        }
    }
}

// Prefer an AX scroll bar for covered windows. Some apps discard wheel events sent to their PID.
extension NativeInput {
    func scroll(_ call: MacCall, in target: Target) async throws -> String? {
        let p = target.mapping.toGlobal(Double(call.number("x")), Double(call.number("y")))
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &hit) == .success,
            let hit, let window = reader.selected,
            read(hit, kAXWindowAttribute).map({ CFEqual($0, window) }) == true
        else { return nil }
        var node = hit
        var axes = [(element: AXUIElement, from: Double, to: Double)]()
        for _ in 0..<48 {
            if CFEqual(node, window) { break }
            if read(node, kAXRoleAttribute) as? String == kAXScrollAreaRole,
                let children = read(node, kAXChildrenAttribute) as? [AXUIElement]
            {
                let visible = metadata(node).bounds
                let content = children.filter { read($0, kAXRoleAttribute) as? String != kAXScrollBarRole }
                    .map { metadata($0).bounds }.filter { !$0.isEmpty }.max {
                        $0.width * $0.height < $1.width * $1.height
                    }
                if let content, !visible.isEmpty {
                    for (bar, delta, extent) in [
                        (kAXVerticalScrollBarAttribute, call.number("dy"), content.height - visible.height),
                        (kAXHorizontalScrollBarAttribute, call.number("dx"), content.width - visible.width),
                    ] where delta != 0 {
                        guard extent > 1, let obj = read(node, bar), CFGetTypeID(obj) == AXUIElementGetTypeID()
                        else { continue }
                        let element = obj as! AXUIElement
                        var settable: DarwinBoolean = false
                        guard
                            AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
                                == .success,
                            settable.boolValue,
                            let from = (read(element, kAXValueAttribute) as? NSNumber)?.doubleValue, from.isFinite
                        else { continue }
                        let to = min(1, max(0, from + Double(delta) / extent))
                        axes.append((element, from, to))
                    }
                    if !axes.isEmpty { break }
                }
            }
            guard let parent = read(node, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else {
                break
            }
            node = parent as! AXUIElement
        }
        guard axes.count == ["dx", "dy"].filter({ call.number($0) != 0 }).count else { return nil }
        var changed = false
        for axis in axes where axis.from != axis.to {
            try ControlGate.validate(target, mode: .background)
            try reader.verifyFocus(target, keyboard: false)
            guard
                AXUIElementSetAttributeValue(axis.element, kAXValueAttribute as CFString, NSNumber(value: axis.to))
                    == .success
            else { return changed ? "仅部分滚动成功，不重复派发。" : nil }
            try await Task.sleep(for: .milliseconds(110))
            guard let after = (read(axis.element, kAXValueAttribute) as? NSNumber)?.doubleValue, after != axis.from
            else { return "已请求滚动，无法从原滚动条确认变化。" }
            changed = true
        }
        return changed ? "已从滚动条读回新位置。" : "滚动条已在边界。"
    }
}
