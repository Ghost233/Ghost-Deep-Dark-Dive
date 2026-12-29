import AppKit
import DiveCore

package let windowContentChanged = Notification.Name("GhostDive.windowContentChanged")

struct AXReading {
    var lines: [String] = []
    private(set) var rowLines: [String] = []
    var bodyCount = 0
    var partial = false
    var clippedRows = false
    var secure = false
    var title = ""
    var buttons: [String: [AXUIElement]] = [:]

    /// A list row may expose the exact same phrase as a nested static label.
    /// Do not infer ancestry from sibling positions or merge unrelated numeric values.
    @discardableResult mutating func append(role: String, text: String, row: String?) -> Int {
        if role == kAXStaticTextRole, let row, text.contains(where: \.isLetter),
            (" " + row + " ").contains(" " + text + " ")
        {
            return 0
        }
        let line = String(role.dropFirst(2)) + " " + text
        lines.append(line)
        if role == kAXRowRole || row != nil { rowLines.append(line) }
        return line.count
    }

    // Some outlines expose offscreen rows as one-point slivers with full text, even when AXHidden is false.
    mutating func skipClippedRow(size: CGSize?) -> Bool {
        guard let size, size.width > 1, size.height > 0, size.height <= 1 else { return false }
        clippedRows = true
        return true
    }

    func needsSupplement(mode: ReadMode, screen: @autoclosure () -> Bool) -> Bool {
        mode == .automatic && hasBody && partial && !secure && text.count < 15_000 && screen()
    }

    func supplement(from ocr: String) -> String {
        func key(_ line: String) -> String { line.lowercased().filter { !$0.isWhitespace } }
        let known = key(text)
        var added = Set<String>()
        return ocr.components(separatedBy: .newlines).filter { line in
            let value = key(line)
            return value.count >= 2 && value.contains(where: \.isLetter) && !known.contains(value)
                && added.insert(value).inserted
        }.joined(separator: "\n")
    }

    /// Only actual AX rows and their descendants can form an overview. Plain text is never a table.
    var overview: String? {
        guard rowLines.count >= 2, rowLines.count < lines.count, text.count > 4_000 else { return nil }
        return rowLines.joined(separator: "\n")
    }

    var hasBody: Bool { bodyCount >= 8 }
    var text: String { lines.joined(separator: "\n") }
}

private func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
    return result
}

private func metadata(_ element: AXUIElement) -> WindowMetadata {
    var point = CGPoint.zero
    var size = CGSize.zero
    guard let position = read(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
        let dimensions = read(element, kAXSizeAttribute), CFGetTypeID(dimensions) == AXValueGetTypeID(),
        AXValueGetValue(position as! AXValue, .cgPoint, &point),
        AXValueGetValue(dimensions as! AXValue, .cgSize, &size)
    else { return WindowMetadata(title: "", bounds: .null) }
    return WindowMetadata(
        title: read(element, kAXTitleAttribute) as? String ?? "",
        bounds: CGRect(origin: point, size: size))
}

/// All AX calls run on the window reader's actor. The run loop callback only signals a new read.
final class AccessibilityReader {
    private var selected: AXUIElement?
    private var observer: AXObserver?
    private var watched: [AXUIElement] = []

    deinit { stop() }

    func stop() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        selected = nil
        watched.removeAll()
    }

    var minimized: Bool {
        guard let selected else { return false }
        return read(selected, kAXMinimizedAttribute) as? Bool == true
    }

    private func bind(_ window: AXUIElement, pid: pid_t) throws {
        if let selected {
            guard CFEqual(selected, window) else { throw CaptureProblem.axRebuilt }
            return
        }
        selected = window
        var created: AXObserver?
        let result = AXObserverCreate(
            pid,
            { _, _, _, _ in
                NotificationCenter.default.post(name: windowContentChanged, object: nil)
            }, &created)
        guard result == .success, let created else { return }
        observer = created
        for name in [
            kAXUIElementDestroyedNotification, kAXLayoutChangedNotification,
            kAXTitleChangedNotification, kAXResizedNotification, kAXMovedNotification,
            kAXValueChangedNotification, kAXSelectedChildrenChangedNotification,
        ] {
            _ = AXObserverAddNotification(created, window, name as CFString, nil)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
    }

    func scan(_ target: Target, forControl: Bool = false) throws -> AXReading {
        guard Permissions.permitsAX(target) else { throw CaptureProblem.noAX }
        let application = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(application, 0.18)
        guard let windows = read(application, kAXWindowsAttribute) as? [AXUIElement],
            !windows.isEmpty
        else { throw CaptureProblem.empty }
        let details = windows.map(metadata)
        guard let index = target.match(details) else { throw CaptureProblem.ambiguous }
        let window = windows[index]
        try bind(window, pid: target.pid)
        let end = ProcessInfo.processInfo.systemUptime + 0.45
        var result = AXReading()
        result.title = details[index].title
        guard let children = read(window, kAXChildrenAttribute) as? [AXUIElement] else { return result }
        // A long list can precede the main content. Keep the time and text budgets independent of nesting.
        var remaining = 2048
        if children.count > remaining { result.partial = true }
        var stack: [(AXUIElement, String?)] = children.prefix(remaining).reversed().map { ($0, nil) }
        var length = 0
        let names = [
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
            kAXChildrenAttribute, kAXEnabledAttribute, kAXSelectedAttribute, "AXHidden", kAXSizeAttribute,
        ]
        while let (element, row) = stack.popLast() {
            try Task.checkCancellation()
            guard remaining > 0, ProcessInfo.processInfo.systemUptime < end else {
                result.partial = true
                break
            }
            remaining -= 1
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success, pid == target.pid else { continue }
            var batch: CFArray?
            let error = AXUIElementCopyMultipleAttributeValues(
                element, names as CFArray,
                AXCopyMultipleAttributeOptions(rawValue: 0), &batch)
            guard error == .success, let data = batch as? [AnyObject], data.count == names.count,
                let role = data[0] as? String
            else {
                result.partial = true
                continue
            }
            guard data[7] as? Bool != true, role != kAXWindowRole, role != kAXSheetRole else { continue }
            if data[1] as? String == kAXSecureTextFieldSubrole {
                result.secure = true
                continue
            }
            if role == kAXRowRole, CFGetTypeID(data[8]) == AXValueGetTypeID() {
                var size = CGSize.zero
                if AXValueGetValue(data[8] as! AXValue, .cgSize, &size), result.skipClippedRow(size: size) {
                    continue
                }
            }
            if forControl && role == kAXButtonRole, data[5] as? Bool == true,
                let name = (data[2] as? String) ?? (data[3] as? String),
                ActionDecision.navigation.contains(name)
            {
                result.buttons[name, default: []].append(element)
            }
            var parts: [String] = []
            for label in [data[2] as? String, data[3] as? String] {
                if let label, !label.isEmpty, !parts.contains(label) { parts.append(String(label.prefix(512))) }
            }
            let isBody = [
                kAXStaticTextRole, kAXTextAreaRole, kAXTextFieldRole, kAXRowRole,
                "AXHeading", "AXCell", "AXLink", "AXWebArea",
            ].contains(role)
            if isBody || [kAXCheckBoxRole, kAXProgressIndicatorRole, kAXSliderRole].contains(role) {
                let value = read(element, kAXValueAttribute)
                if let raw = (value as? String) ?? (value as? NSAttributedString)?.string
                    ?? (value as? NSNumber)?.stringValue, !raw.isEmpty, !parts.contains(raw)
                {
                    if raw.count > 12000 { result.partial = true }
                    parts.append(String(raw.suffix(12000)))
                }
                if let observer, watched.count < 12, !watched.contains(where: { CFEqual($0, element) }),
                    [kAXTextAreaRole, kAXTextFieldRole, "AXWebArea", kAXProgressIndicatorRole].contains(role)
                {
                    _ = AXObserverAddNotification(observer, element, kAXValueChangedNotification as CFString, nil)
                    watched.append(element)
                }
            }
            if let nested = data[4] as? [AXUIElement] {
                if nested.count > remaining { result.partial = true }
                let parentRow = role == kAXRowRole ? parts.joined(separator: " · ") : row
                stack.append(contentsOf: nested.prefix(remaining).reversed().map { ($0, parentRow) })
            }
            guard !parts.isEmpty else { continue }
            if isBody { result.bodyCount += parts.joined().count }
            if data[5] as? Bool == false { parts.append("不可用") }
            if data[6] as? Bool == true { parts.append("已选中") }
            length += result.append(role: role, text: parts.joined(separator: " · "), row: forControl ? nil : row)
            if length > 16000 {
                result.partial = true
                break
            }
        }
        return result
    }

    func verifyFocus(_ target: Target, keyboard: Bool) throws {
        let application = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(application, 0.2)
        guard let selected, let focused = read(application, kAXFocusedWindowAttribute),
            CFEqual(selected, focused), read(selected, kAXModalAttribute) as? Bool != true,
            let children = read(selected, kAXChildrenAttribute) as? [AXUIElement],
            !children.contains(where: { read($0, kAXRoleAttribute) as? String == kAXSheetRole })
        else { throw ActionError.changed }
        if keyboard {
            guard let focus = read(application, kAXFocusedUIElementAttribute),
                CFGetTypeID(focus) == AXUIElementGetTypeID()
            else { throw ActionError.unsupported }
            let field = focus as! AXUIElement
            guard let role = read(field, kAXRoleAttribute) as? String,
                [
                    kAXWindowRole, kAXGroupRole, kAXScrollAreaRole, kAXListRole, kAXTableRole, kAXOutlineRole,
                    "AXWebArea", "AXCanvas", "AXImage",
                ].contains(role),
                read(field, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
                read(field, "AXEditable") as? Bool != true
            else { throw ActionError.unsupported }
        }
    }
}

/// Resolve controls twice on the same serial actor. AX references never cross actors.
actor NativeInput {
    private let reader = AccessibilityReader()
    private var buttons: [String: (AXUIElement, CGRect)] = [:]
    static let eventTag: Int64 = 0x4444_5645

    func prepare(_ target: Target) throws -> [String] {
        buttons.removeAll()
        let reading = try reader.scan(target, forControl: true)
        guard !reading.secure else { throw ActionError.denied }
        for (name, elements) in reading.buttons where elements.count == 1 {
            let element = elements[0]
            let frame = metadata(element).bounds
            if !frame.isEmpty && target.bounds.contains(frame) { buttons[name] = (element, frame) }
        }
        return Array(buttons.keys).sorted()
    }

    func send(_ action: ActionDecision, to target: Target, mode: RunMode) throws {
        try Task.checkCancellation()
        let reading = try reader.scan(target, forControl: true)
        guard !reading.secure else { throw ActionError.denied }
        try reader.verifyFocus(target, keyboard: action.kind == .key)
        switch action.kind {
        case .press:
            guard let original = buttons[action.target], let matches = reading.buttons[action.target],
                matches.count == 1, CFEqual(original.0, matches[0]), metadata(matches[0]).bounds == original.1
            else { throw ActionError.changed }
            if mode == .drive {
                var hit: AXUIElement?
                let result = AXUIElementCopyElementAtPosition(
                    AXUIElementCreateSystemWide(),
                    Float(original.1.midX), Float(original.1.midY), &hit)
                guard result == .success, let hit, CFEqual(hit, matches[0]) else { throw ActionError.changed }
            }
            try ControlGate.validate(target, mode: mode)
            guard AXUIElementPerformAction(matches[0], kAXPressAction as CFString) == .success else {
                throw ActionError.unsupported
            }
        case .key:
            let codes: [String: CGKeyCode] = ["left": 123, "right": 124, "down": 125, "up": 126]
            guard CGPreflightPostEventAccess(), let code = codes[action.target],
                let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
                let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
            else { throw ActionError.permission }
            for event in [down, up] {
                event.flags = []
                event.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
            }
            try ControlGate.validate(target, mode: mode)
            // Always pair down/up, including cancellation immediately after key-down.
            down.postToPid(target.pid)
            up.postToPid(target.pid)
        default: throw ActionError.invalid
        }
        buttons.removeAll()
    }
}
