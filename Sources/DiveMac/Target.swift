import AppKit

package struct Target: Identifiable, Equatable, Sendable {
    package let id: CGWindowID
    package let pid: pid_t
    package let launched: Date?
    package let instance: NSRunningApplication?
    package let app: String
    package let title: String
    package let bounds: CGRect

    package init(
        id: CGWindowID, pid: pid_t, launched: Date?, app: String, title: String, bounds: CGRect,
        instance: NSRunningApplication? = nil
    ) {
        self.id = id
        self.pid = pid
        self.launched = launched
        self.instance = instance
        self.app = app
        self.title = title
        self.bounds = bounds
    }

    package var label: String { app + " · " + (title.isEmpty ? "窗口 #\(id)" : title) }
}

struct WindowMetadata {
    let title: String
    let bounds: CGRect
}

package enum CaptureProblem: Error, LocalizedError, Equatable {
    case gone, offScreen, changed, moving, axRebuilt, locked, noAX, noScreen, empty, ambiguous, protectedField,
        failed, streamEnded

    func mayRetry(_ mode: RunMode) -> Bool {
        // A redraw can briefly yield a blank frame. A second invalid frame still ends the read.
        !mode.acts && (self == .empty || self == .gone || self == .moving || self == .failed)
    }

    package var errorDescription: String? {
        switch self {
        case .gone: "目标已关闭或进程已重启，请重新选择窗口。"
        case .offScreen: "目标已最小化或当前桌面不可见，请恢复窗口。"
        case .changed: "无法确认窗口身份，请重新选择。"
        case .moving: "窗口位置或大小正在变化，本次读取已丢弃。"
        case .axRebuilt: "窗口的辅助功能对象已变化，请重新核对目标。"
        case .locked: "屏幕已锁定或当前用户不活跃，已暂停。"
        case .noAX: "需要辅助功能权限，也可切换到画面读取。"
        case .noScreen: "需要屏幕录制权限。请在系统设置中允许 Deep Dark Dive 读取画面，再重新开始。"
        case .empty: "窗口没有暴露可读取的正文。"
        case .ambiguous: "多个窗口可能重合，无法确定对应的辅助功能窗口。"
        case .protectedField: "当前窗口含受保护的输入框，已暂停画面读取。"
        case .failed: "无法获得有效画面，请检查窗口和录屏权限。"
        case .streamEnded: "屏幕共享已停止，未继续读取。请确认目标后重新开始。"
        }
    }
}

extension Target {
    func match(_ candidates: [WindowMetadata]) -> Int? {
        let matches = candidates.indices.filter { index in
            let other = candidates[index]
            let r = other.bounds
            return (title.isEmpty || title == other.title)
                && abs(bounds.minX - r.minX) <= 1 && abs(bounds.minY - r.minY) <= 1
                && abs(bounds.width - r.width) <= 1 && abs(bounds.height - r.height) <= 1
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// Exact app name only. Multiple windows are allowed only for the same live instance.
    package static func uniqueApplication(_ name: String, in windows: [Target]) -> Target? {
        let candidates = windows.filter { $0.app == name }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let first = candidates.first,
            first.instance != nil || first.launched != nil,
            candidates.allSatisfy({ first.sameApplication($0) })
        else { return nil }
        return first
    }

    package static func windows(includingFixture pid: pid_t? = nil) -> [Target] {
        let list =
            CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { parse($0, fixture: pid) }
    }

    private static func parse(_ row: [String: Any], fixture: pid_t? = nil) -> Target? {
        guard let id = row[kCGWindowNumber as String] as? CGWindowID,
            let pid = row[kCGWindowOwnerPID as String] as? pid_t,
            pid != ProcessInfo.processInfo.processIdentifier,
            row[kCGWindowLayer as String] as? Int == 0,
            let rect = row[kCGWindowBounds as String] as? NSDictionary,
            let bounds = CGRect(dictionaryRepresentation: rect),
            bounds.width > 50, bounds.height > 30,
            let process = NSRunningApplication(processIdentifier: pid), !process.isTerminated
        else { return nil }
        let name = process.localizedName ?? row[kCGWindowOwnerName as String] as? String ?? "应用"
        guard process.bundleIdentifier != "com.ghost233.DeepDarkDive" || pid == fixture else { return nil }
        return Target(
            id: id, pid: pid, launched: process.launchDate, app: name,
            title: row[kCGWindowName as String] as? String ?? "", bounds: bounds, instance: process)
    }

    // launchDate can be nil when launched outside Launch Services. The AppKit instance
    // remains comparable after exit, whereas a PID alone can be reused.
    func sameApplication(_ other: Target) -> Bool {
        guard pid == other.pid, instance?.isTerminated != true else { return false }
        if let instance { return instance.isEqual(other.instance) }
        return other.instance == nil && launched == other.launched
    }

    func refresh() throws -> Target {
        guard !Permissions.locked else { throw CaptureProblem.locked }
        // .optionIncludingWindow omits hidden windows. Ask for this ID alone so a temporary
        // order-out can be distinguished from a missing binding without scanning other windows.
        // Quartz represents CGWindowIDs as raw integer entries in a callback-free CFArray.
        var entry = UnsafeRawPointer(bitPattern: Int(id))
        guard id != kCGNullWindowID, let ids = CFArrayCreate(nil, &entry, 1, nil),
            let list = CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]],
            let row = list.first, let fresh = Self.parse(row)
        else { throw CaptureProblem.gone }
        guard fresh.id == id, sameApplication(fresh) else { throw CaptureProblem.changed }
        guard row[kCGWindowIsOnscreen as String] as? Bool == true else { throw CaptureProblem.offScreen }
        return fresh
    }
}

package enum Permissions {
    package static var accessibility: Bool { AXIsProcessTrusted() }
    package static func permitsAX(_ target: Target?, prompt: Bool = false) -> Bool {
        // Passing an empty dictionary crashes AXIsProcessTrustedWithOptions on macOS 27.2.
        // kAXTrustedCheckOptionPrompt is imported as a mutable global in Swift 6.
        var options: [String: Any] = ["AXTrustedCheckOptionPrompt": prompt]
        #if compiler(>=6.4)
        if #available(macOS 27.3, *), let target,
            let bundleID = NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier
        {
            options[kAXTrustedCheckOptionTargetBundleIdentifier as String] = bundleID
        }
        #endif
        if !prompt && options.count == 1 { return AXIsProcessTrusted() }
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }
    package static var screen: Bool { CGPreflightScreenCaptureAccess() }
    package static var inputMonitoring: Bool { CGPreflightListenEventAccess() }
    package static var keyboard: Bool { CGPreflightPostEventAccess() }
    package static var locked: Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return info["CGSSessionScreenIsLocked"] as? Bool == true
            || info[kCGSessionOnConsoleKey as String] as? Bool == false
    }

    @MainActor package static func requestScreen() {
        _ = CGRequestScreenCaptureAccess()
    }
}
