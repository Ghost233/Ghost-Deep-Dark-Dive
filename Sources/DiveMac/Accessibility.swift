import AppKit
import DiveCore
import FreefallInput

package let windowContentChanged = Notification.Name("GhostDive.windowContentChanged")

struct AXReading {
    var lines: [String] = []
    private(set) var rowLines: [String] = []
    var bodyCount = 0
    var partial = false
    var clippedRows = false
    var secure = false
    var title = ""
    var controls = [AXControl]()
    var detail = [String]()
    var labels = [ScreenLine]()
    var titleMenu: CGRect?

    /// Starting window capture can replace the macOS title-bar controls with a sharing menu.
    /// Require both the native control geometry and an otherwise identical AX reading.
    func onlyAddedTitleMenu(_ region: CGRect?, from old: AXReading?, sampleSize: CGSize = .zero) -> Bool {
        guard let region, !region.isEmpty, let menu = titleMenu, let old, old.titleMenu == nil,
            !partial, !old.partial, !secure, !old.secure, old.title == title, old.lines == lines
        else { return false }
        // The bounds include the outer half of every edge pixel. Require every
        // changed sample's centre to lie inside the system control.
        return menu.insetBy(dx: -sampleSize.width / 2, dy: -sampleSize.height / 2).contains(region)
    }

    /// A fixed label must cover the entire changed area in *both* observations.
    func explains(_ region: CGRect?, from old: AXReading?) -> Bool {
        guard let region, let old, !partial, !old.partial, !region.isEmpty, !old.labels.isEmpty else {
            return false
        }
        let hits = labels.filter { $0.bounds.contains(region) }
        guard hits.count == 1, let label = hits.first else { return false }
        let previous = old.labels.filter { $0.bounds.contains(region) }
        return previous.count == 1 && previous[0].bounds == label.bounds && previous[0].text != label.text
    }

    /// A list row may expose the exact same phrase as a nested static label.
    /// Do not infer ancestry from sibling positions or merge unrelated numeric values.
    @discardableResult mutating func append(role: String, text: String, row: String?) -> Int {
        if role == kAXStaticTextRole, let row, text.contains(where: \.isLetter),
            (" " + row + " ").contains(" " + text + " ")
        {
            return 0
        }
        // A newline inside an AX value is not the start of another accessibility element.
        let value = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .joined(separator: role == kAXRowRole ? " " : "\n ")
        let line = String(role.dropFirst(2)) + " " + value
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

func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
    return result
}

func metadata(_ element: AXUIElement) -> WindowMetadata {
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
    private(set) var selected: AXUIElement?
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

    func scan(_ target: Target, forControl: Bool = false, locateText: Bool = false) throws -> AXReading {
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
        let titleElement = locateText ? read(window, kAXTitleUIElementAttribute) : nil
        let end = ProcessInfo.processInfo.systemUptime + (forControl ? 1.0 : 0.45)
        var result = AXReading()
        result.title = details[index].title
        guard let children = read(window, kAXChildrenAttribute) as? [AXUIElement] else { return result }
        // A long list can precede the main content. Keep the time and text budgets independent of nesting.
        var remaining = 2048
        if children.count > remaining { result.partial = true }
        var stack: [(AXUIElement, String?, CGRect?, Int?)] = children.prefix(remaining).reversed().map {
            ($0, nil, nil, nil)
        }
        var length = 0
        var names = [
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
            kAXChildrenAttribute, kAXEnabledAttribute, kAXSelectedAttribute, "AXHidden", kAXSizeAttribute,
        ]
        if locateText { names.append(kAXPositionAttribute) }
        while let (element, row, container, inheritedLabel) = stack.popLast() {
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
            // AX can expose a whole document through a small scroll area. Intersect nested
            // viewports in screen coordinates. Keep visiting children to detect secure fields.
            var frame = CGRect.null
            if locateText, CFGetTypeID(data[8]) == AXValueGetTypeID(), CFGetTypeID(data[9]) == AXValueGetTypeID() {
                var position = CGPoint.zero
                var size = CGSize.zero
                if AXValueGetValue(data[8] as! AXValue, .cgSize, &size),
                    AXValueGetValue(data[9] as! AXValue, .cgPoint, &position)
                {
                    frame = CGRect(origin: position, size: size)
                }
            }
            let viewport = container ?? target.bounds
            let offscreen =
                locateText && (viewport.isEmpty || (!frame.isEmpty && viewport.intersection(frame).isEmpty))
            var parts: [String] = []
            for label in [data[2] as? String, data[3] as? String] {
                if let label, !label.isEmpty, !parts.contains(label) { parts.append(String(label.prefix(512))) }
            }
            let isBody = [
                kAXStaticTextRole, kAXTextAreaRole, kAXTextFieldRole, kAXRowRole,
                "AXHeading", "AXCell", "AXLink", "AXWebArea",
            ].contains(role)
            if !offscreen, isBody || [kAXCheckBoxRole, kAXProgressIndicatorRole, kAXSliderRole].contains(role) {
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
            var list = container
            if locateText, role == kAXScrollAreaRole, !frame.isEmpty {
                list = viewport.intersection(frame)
            }
            var rowLabel = role == kAXRowRole ? nil : inheritedLabel
            if forControl {
                if [kAXOutlineRole, kAXTableRole, kAXListRole].contains(role) {
                    list = data[5] as? Bool == false ? nil : target.bounds.intersection(metadata(element).bounds)
                }
                let label = parts.joined(separator: " · ")
                if row == nil, !label.isEmpty,
                    [kAXStaticTextRole, "AXHeading", "AXCell", kAXProgressIndicatorRole, kAXTextAreaRole].contains(
                        role)
                {
                    result.detail.append(label)
                }
                if let rowLabel, !label.isEmpty, role == kAXStaticTextRole || role == "AXCell",
                    result.controls[rowLabel].fields.count < 16
                {
                    // Keep adjacent accessibility labels distinct, including cells in unnamed AppKit rows.
                    result.controls[rowLabel].fields.append(String(label.prefix(256)))
                }
                if let control = AXControl(
                    element, role: role, label: label, selected: data[6] as? Bool,
                    enabled: data[5] as? Bool, window: target.bounds, list: list)
                {
                    if role == kAXRowRole { rowLabel = result.controls.count }
                    result.controls.append(control)
                }
            }
            if let nested = data[4] as? [AXUIElement] {
                if nested.count > remaining { result.partial = true }
                let parentRow = role == kAXRowRole ? parts.joined(separator: " · ") : row
                stack.append(
                    contentsOf: nested.prefix(remaining).reversed().map { ($0, parentRow, list, rowLabel) })
            }
            guard !offscreen, !parts.isEmpty else { continue }
            if locateText, role == kAXMenuButtonRole,
                let parent = read(element, kAXParentAttribute), CFEqual(parent, window),
                let title = titleElement, CFGetTypeID(title) == AXUIElementGetTypeID()
            {
                let menu = metadata(element).bounds
                let label = metadata(title as! AXUIElement).bounds
                if !menu.isEmpty, !label.isEmpty, menu.maxX <= label.minX,
                    menu.minY <= label.midY, menu.maxY >= label.midY
                {
                    let rect = menu.insetBy(dx: -1, dy: -1)
                    result.titleMenu = CGRect(
                        x: (rect.minX - target.bounds.minX) / target.bounds.width,
                        y: (rect.minY - target.bounds.minY) / target.bounds.height,
                        width: rect.width / target.bounds.width, height: rect.height / target.bounds.height)
                    continue
                }
            }
            var writable = DarwinBoolean(false)
            let input =
                row == nil && !frame.isEmpty && role == kAXTextFieldRole
                && AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &writable) == .success
                && writable.boolValue
            if !frame.isEmpty, role == kAXStaticTextRole || input {
                let bounds = CGRect(
                    x: (frame.minX - target.bounds.minX) / target.bounds.width,
                    y: (frame.minY - target.bounds.minY) / target.bounds.height,
                    width: frame.width / target.bounds.width, height: frame.height / target.bounds.height)
                result.labels.append(ScreenLine(text: parts.joined(), bounds: bounds))
            }
            // An AppKit title alone says nothing about the content of a custom drawing view.
            if isBody, titleElement.map({ CFEqual($0, element) }) != true {
                result.bodyCount += parts.joined().count
            }
            if data[5] as? Bool == false { parts.append("不可用") }
            if data[6] as? Bool == true { parts.append("已选中") }
            length += result.append(role: role, text: parts.joined(separator: " · "), row: row)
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
            CFEqual(selected, focused)
        else { throw ActionError.question("应用当前接收输入的窗口和原窗口不一致。未发送操作。") }
        guard read(selected, kAXModalAttribute) as? Bool != true,
            let children = read(selected, kAXChildrenAttribute) as? [AXUIElement],
            !children.contains(where: { read($0, kAXRoleAttribute) as? String == kAXSheetRole })
        else { throw ActionError.question("原窗口可能已打开对话框，无法安全操作。") }
        if keyboard { _ = try inputFocus(target) }
    }

    func inputFocus(_ target: Target) throws -> AXUIElement {
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard let raw = read(app, kAXFocusedUIElementAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID(),
            let selected
        else { throw ActionError.unsupported }
        let field = raw as! AXUIElement
        var pid: pid_t = 0
        guard AXUIElementGetPid(field, &pid) == .success, pid == target.pid,
            CFEqual(field, selected) || read(field, kAXWindowAttribute).map({ CFEqual($0, selected) }) == true,
            let role = read(field, kAXRoleAttribute) as? String, role != kAXMenuRole,
            read(field, kAXEnabledAttribute) as? Bool != false
        else { throw ActionError.changed }
        if read(field, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole {
            throw CaptureProblem.protectedField
        }
        return field
    }
}

func editable(_ element: AXUIElement, role: String) -> Bool {
    if let flag = read(element, "AXEditable") as? Bool { return flag }
    return [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role)
}

/// A row is navigable only when its owning list, selection state and a native operation are exposed.
struct AXControl {
    let element: AXUIElement
    let frame: CGRect
    private let title: String
    var fields = [String]()
    var label: String { title.isEmpty || fields.count > 1 ? fields.joined(separator: " | ") : title }
    let selected: Bool?
    let role: String
    let writable: Bool
    let input: Bool

    init?(
        _ element: AXUIElement, role: String, label: String, selected: Bool?, enabled: Bool?, window: CGRect,
        list: CGRect?
    ) {
        guard enabled != false else { return nil }
        let row = role == kAXRowRole && selected != nil && list != nil
        input =
            !row
            && ([kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXWebArea", kAXGroupRole].contains(role))
            && editable(element, role: role)
        if !input && !row {
            var actions: CFArray?
            guard AXUIElementCopyActionNames(element, &actions) == .success,
                (actions as? [String])?.contains(kAXPressAction) == true
            else { return nil }
        }
        let frame = metadata(element).bounds
        guard frame.width > 1, frame.height > 1, window.contains(frame),
            !row || list?.contains(CGPoint(x: frame.midX, y: frame.midY)) == true
        else { return nil }
        var settable: DarwinBoolean = false
        writable =
            row && AXUIElementIsAttributeSettable(element, kAXSelectedAttribute as CFString, &settable) == .success
            && settable.boolValue
        if row && !writable {
            var actions: CFArray?
            guard AXUIElementCopyActionNames(element, &actions) == .success,
                (actions as? [String])?.contains(kAXPressAction) == true
            else { return nil }
        }
        self.element = element
        self.frame = frame
        self.title = !row && label.isEmpty ? String(role.dropFirst(2)) : String(label.prefix(512))
        self.selected = row ? selected : nil
        self.role = role
    }

    func same(as other: Self, afterSelection: Bool = false) -> Bool {
        guard CFEqual(element, other.element), frame == other.frame, role == other.role,
            writable == other.writable, input == other.input
        else { return false }
        if title == other.title && label == other.label { return true }
        // The unread indicator can disappear on selection. This exception is never used for dispatch.
        if afterSelection && other.selected == true { return true }
        guard role == kAXRowRole, fields.count > 1, fields.count == other.fields.count else { return false }
        func row(_ parts: [String]) -> WindowSnapshot {
            WindowSnapshot("Row " + parts.joined(separator: " · "), at: 0)
        }
        return row(other.fields).updatesOnlyClocks(from: row(fields))
    }
}

struct ControlView: Sendable {
    struct Item: Sendable, Equatable {
        let id: String
        let label: String
        let selected: Bool?
        var role: String = ""
        var input: Bool = false
        var bounds: CGRect = .zero
        var focused = false
        var fields: [String] = []
        func proves(_ quote: String) -> Bool {
            !quote.isEmpty && label.contains(quote) && (fields.count < 2 || fields.contains { $0.contains(quote) })
        }
        var tool: MacTool { input ? .focus : selected == nil ? .press : .select }
        var description: String {
            let point = bounds.isEmpty ? "" : " [\(Int(bounds.midX)),\(Int(bounds.midY))]"
            let state = focused ? "[当前输入框，可直接输入] " : selected == true ? "[已选中] " : ""
            return "\(id) \(role) \(tool.rawValue)\(point) \(state)\(label)"
        }
    }

    let items: [Item]
    let detail: String
    let text: String
    let keyboard: Bool
    let partial: Bool
    var selection: [String] { items.filter { $0.selected == true }.map(\.id) }
}

/// Resolve controls twice on the same serial actor. AX references never cross actors.
actor NativeInput {
    let reader = AccessibilityReader()
    var savedFocus: AXUIElement?
    var controls: [String: AXControl] = [:]
    private var serial = 0
    var held = HeldState()
    var poster: CGEventPoster?
    var releaseTimer: Task<Void, Never>?
    var downPoint: CGPoint?
    var lastPoint: CGPoint?
    var inputTarget: Target?
    var inputMode: RunMode?
    static let eventTag: Int64 = 0x4444_5645

    func inspect(_ target: Target, newRound: Bool = false, afterSelection: String? = nil) throws -> ControlView {
        let reading = try reader.scan(target, forControl: true)
        guard !reading.secure else { throw ActionError.denied }
        if newRound { controls.removeAll() }
        savedFocus = try? reader.inputFocus(target)
        var fresh = [String: AXControl]()
        var items = [ControlView.Item]()
        for control in reading.controls where !control.label.isEmpty {
            let id: String
            if let match = controls.first(where: {
                $0.value.same(as: control, afterSelection: $0.key == afterSelection || $0.value.selected == true)
            }) {
                id = match.key
            } else {
                // Adjacent element handles must not look like an instruction to count forward.
                serial += Int.random(in: 2...9)
                id = (control.input ? "f" : control.selected == nil ? "b" : "r") + String(serial)
            }
            guard fresh[id] == nil else { throw ActionError.changed }
            fresh[id] = control
            items.append(
                .init(
                    id: id, label: control.label, selected: control.selected, role: control.role,
                    input: control.input,
                    bounds: control.frame.offsetBy(dx: -target.bounds.minX, dy: -target.bounds.minY),
                    focused: control.input && savedFocus.map { CFEqual($0, control.element) } == true,
                    fields: control.fields))
        }
        controls = fresh
        return ControlView(
            items: items, detail: reading.detail.joined(separator: "\n"), text: reading.text,
            keyboard: savedFocus != nil && CGPreflightPostEventAccess(),
            partial: reading.partial || reading.clippedRows)
    }

    func send(_ action: ActionDecision, to target: Target, mode: RunMode, proof: String? = nil) throws {
        try Task.checkCancellation()
        let live = try target.refresh()
        guard live.bounds == target.bounds else { throw ActionError.changed }
        let reading = try reader.scan(live, forControl: true)
        guard !reading.secure else { throw ActionError.denied }
        try reader.verifyFocus(live, keyboard: false)
        switch action.kind {
        case .press:
            guard let original = controls[action.target], !original.input, original.selected != true else {
                throw ActionError.denied
            }
            let matches = reading.controls.filter { CFEqual(original.element, $0.element) }
            guard matches.count == 1, let item = matches.first else {
                throw ActionError.question("原控件已消失或不再唯一，未发送操作。")
            }
            guard original.same(as: item), proof.map({ item.label.contains($0) }) ?? true else {
                throw ActionError.question("复核期间控件的内容或位置已变化，未发送操作。")
            }
            guard item.selected == original.selected else {
                throw ActionError.question("复核期间列表的选中状态已变化，未发送操作。")
            }
            if mode == .drive {
                var hit: AXUIElement?
                let result = AXUIElementCopyElementAtPosition(
                    AXUIElementCreateSystemWide(), Float(item.frame.midX), Float(item.frame.midY), &hit)
                guard result == .success, let hit, Self.contains(hit, in: item.element) else {
                    throw ActionError.changed
                }
            }
            try ControlGate.validate(target, mode: mode)
            let result =
                item.writable
                ? AXUIElementSetAttributeValue(item.element, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                : AXUIElementPerformAction(item.element, kAXPressAction as CFString)
            guard result == .success else { throw ActionError.unsupported }
        default: throw ActionError.invalid
        }
    }

    static func contains(_ hit: AXUIElement, in owner: AXUIElement) -> Bool {
        var element = hit
        for _ in 0..<8 {
            if CFEqual(element, owner) { return true }
            guard let parent = read(element, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID()
            else { return false }
            element = parent as! AXUIElement
        }
        return false
    }
}
