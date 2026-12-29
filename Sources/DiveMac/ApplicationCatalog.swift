import AppKit
import DiveCore

/// Only these OS-provided choices are selectable. A model reply is never used as a path or URL.
package struct ApplicationCatalog: Sendable {
    private var entries: [String: [ApplicationChoice]] = [:]
    package var names: [String] { entries.keys.sorted() }

    @MainActor package static func snapshot(includeInstalled: Bool) async throws -> Self {
        var result = Self()
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular, !app.isTerminated,
                app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                let url = app.bundleURL, let name = app.localizedName,
                app.bundleIdentifier != Bundle.main.bundleIdentifier,
                app.bundleIdentifier != "com.ghost233.DeepDarkDive"
            else { continue }
            result.entries[name, default: []].append(ApplicationChoice(url: url, running: app))
        }
        if includeInstalled {
            let installed = await Task.detached(priority: .userInitiated) { installedApplications() }.value
            try Task.checkCancellation()
            for (name, urls) in installed where result.entries[name] == nil {
                result.entries[name] = urls.sorted { $0.path < $1.path }.map {
                    ApplicationChoice(url: $0, running: nil)
                }
            }
        }
        return result
    }

    package func choices(for name: String, allowLaunch: Bool) throws -> [ApplicationChoice] {
        guard let choices = entries[name], !choices.isEmpty else {
            throw ActionError.question("主脑选择的目标未能与系统应用对应。请在面板选择应用或窗口。")
        }
        guard allowLaunch || choices.allSatisfy({ $0.running != nil }) else {
            throw ActionError.question("当前任务没有启动应用的授权，请选择正在运行的应用。")
        }
        return choices
    }

    private static func installedApplications() -> [String: Set<URL>] {
        let fm = FileManager.default
        let roots =
            fm.urls(for: .applicationDirectory, in: [.localDomainMask, .systemDomainMask, .userDomainMask])
            + [URL(fileURLWithPath: "/System/Applications", isDirectory: true)]
        var found = [String: Set<URL>]()
        for root in Set(roots) {
            guard
                let entries = fm.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isApplicationKey, .localizedNameKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants])
            else { continue }
            for case let url as URL in entries where url.pathExtension.lowercased() == "app" {
                guard
                    let values = try? url.resourceValues(forKeys: [
                        .isApplicationKey, .localizedNameKey, .isSymbolicLinkKey,
                    ]),
                    values.isApplication == true, values.isSymbolicLink != true,
                    let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
                    id != Bundle.main.bundleIdentifier, id != "com.ghost233.DeepDarkDive",
                    bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true,
                    bundle.object(forInfoDictionaryKey: "LSUIElement") as? Bool != true
                else { continue }
                let name =
                    bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                    ?? values.localizedName ?? url.deletingPathExtension().lastPathComponent
                found[name, default: []].insert(url.resolvingSymlinksInPath())
            }
        }
        return found
    }
}

package struct ApplicationChoice: Identifiable, Sendable {
    package let url: URL
    let running: NSRunningApplication?
    package var id: String { detail }
    package var detail: String { url.path + (running.map { " · PID \($0.processIdentifier)" } ?? "") }

    @MainActor package func connect(for mode: RunMode, activate: Bool, needsWindow: Bool) async throws -> Target? {
        let front = activate && !mode.isBackground
        try Task.checkCancellation()
        guard !Permissions.locked else { throw CaptureProblem.locked }
        let app: NSRunningApplication
        if let running {
            guard !running.isTerminated else { throw CaptureProblem.gone }
            app = running
            if front && !running.isActive {
                if NSApplication.shared.isActive { NSApplication.shared.yieldActivation(to: running) }
                _ = running.activate(options: [])
            }
        } else {
            guard front, url.isFileURL, url.pathExtension.lowercased() == "app" else { throw ActionError.denied }
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = false
            config.allowsRunningApplicationSubstitution = false
            config.promptsUserIfNeeded = false
            config.addsToRecentItems = false
            config.activates = true
            app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
            guard app.bundleURL?.resolvingSymlinksInPath() == url.resolvingSymlinksInPath() else {
                throw CaptureProblem.changed
            }
        }
        let until = ContinuousClock.now + .seconds(12)
        repeat {
            try Task.checkCancellation()
            guard !Permissions.locked else { throw CaptureProblem.locked }
            guard !app.isTerminated else { throw CaptureProblem.gone }
            let active = NSWorkspace.shared.frontmostApplication?.isEqual(app) == true
            if !needsWindow {
                if !front || active { return nil }
            } else {
                let windows = Target.windows()
                // A read-only session can bind now. ScopeReader waits for the foreground before reading.
                if let target = windows.first(where: { $0.instance?.isEqual(app) == true }),
                    mode != .drive || (active && windows.first?.id == target.id)
                {
                    return target
                }
            }
            try await Task.sleep(for: .milliseconds(120))
        } while ContinuousClock.now < until
        if front && (!app.isActive || Target.windows().first?.pid != app.processIdentifier) {
            throw ActionError.question("应用已打开，但没有切到最前面。尚未发送操作。")
        }
        throw ActionError.question("应用已运行，但暂未找到可用窗口。请检查窗口是否最小化或在其他桌面。")
    }
}
