import AppKit
import DiveCore

/// Parse only the user's leading, explicit request. A name is never passed to a shell or URL opener.
package struct ApplicationRequest: Equatable, Sendable {
    package let name: String
    package let task: String

    package init?(_ instruction: String) {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            let prefix = text.prefixMatch(
                of:
                    /(?:(?:请)?(?:帮我)?(?:打开|启动|切换到|切到|激活)|(?i:(?:please )?(?:open|launch|switch to|activate)\s+))\s*/
            )
        else { return nil }
        let rest = String(text[prefix.range.upperBound...])
        let split = rest.firstMatch(
            of: /[,，。；;\n]|然后|再帮我|(?i:\s+and\s+)|\s+(?=看一下|查看|检查|观察|帮我)/)
        let title = String(rest[..<(split?.range.lowerBound ?? rest.endIndex)])
        name = title.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "“”「」\"'")))
        task =
            split.map { String(rest[$0.range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines) }
            ?? ""
    }

    package var validName: Bool {
        !name.isEmpty && name.count <= 128 && !name.contains(/[\/\\:]/) && name != "." && name != ".."
    }

    package func matches(_ candidate: String) -> Bool {
        func key(_ text: String) -> String {
            text.replacing(/(?i:\.app)$/, with: "").lowercased().filter { !$0.isWhitespace }
        }
        return validName && !key(name).isEmpty && key(candidate) == key(name)
    }

    package static func requestsInput(_ task: String) -> Bool {
        if task.contains(
            /只读|仅读取|(?:不要|禁止|不用|无需|不允许)(?:替我|帮我)?(?:点击|按|翻页|操作|输入)|(?i:\b(?:read[ -]only|(?:do not|don't|never) (?:click|press|play|type))\b)/
        ) {
            return false
        }
        return task.contains(/点击|按下|方向键|翻页|通关|操作按钮|(?i:\b(?:click|press|play)\b)/)
    }
}

extension ApplicationRequest {
    /// Running apps can have a localized display name unrelated to their executable or bundle filename.
    @MainActor package func candidates(front: Bool) async throws -> [ApplicationChoice] {
        guard validName else { throw ActionError.question("请写应用名称。不能打开网址、命令或文件路径。") }
        let running = NSWorkspace.shared.runningApplications.compactMap { app -> ApplicationChoice? in
            guard app.activationPolicy == .regular, !app.isTerminated,
                app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                let url = app.bundleURL, app.bundleIdentifier != Bundle.main.bundleIdentifier,
                matches(app.localizedName ?? "") || matches(url.lastPathComponent)
            else { return nil }
            return ApplicationChoice(url: url, running: app)
        }
        if !running.isEmpty { return running }
        guard front else {
            throw ActionError.question("「\(name)」未运行。后台模式不会启动应用，请用前台操作打开。")
        }
        let installed = await Task.detached(priority: .userInitiated) { installedApplications() }.value
        try Task.checkCancellation()
        guard !installed.isEmpty else {
            throw ActionError.question("未找到「\(name)」。请核对应用名。没有切换到其他应用。")
        }
        return installed.map { ApplicationChoice(url: $0, running: nil) }
    }

    private func installedApplications() -> [URL] {
        let fm = FileManager.default
        let roots =
            fm.urls(for: .applicationDirectory, in: [.localDomainMask, .systemDomainMask, .userDomainMask])
            + [URL(fileURLWithPath: "/System/Applications", isDirectory: true)]
        var found = Set<URL>()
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
                    id != Bundle.main.bundleIdentifier,
                    bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true,
                    bundle.object(forInfoDictionaryKey: "LSUIElement") as? Bool != true
                else { continue }
                let names = [
                    url.lastPathComponent, values.localizedName,
                    bundle.object(forInfoDictionaryKey: "CFBundleName") as? String,
                    bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                ]
                if names.compactMap({ $0 }).contains(where: matches) {
                    found.insert(url.resolvingSymlinksInPath())
                }
            }
        }
        return found.sorted { $0.path < $1.path }
    }
}

package struct ApplicationChoice: Identifiable, Sendable {
    package let url: URL
    let running: NSRunningApplication?
    package var id: String { detail }
    package var detail: String { url.path + (running.map { " · PID \($0.processIdentifier)" } ?? "") }

    @MainActor package func connect(for mode: RunMode, needsWindow: Bool) async throws -> Target? {
        let front = !mode.isBackground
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
