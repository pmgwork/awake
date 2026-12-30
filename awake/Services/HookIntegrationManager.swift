//
//  HookIntegrationManager.swift
//  Awake
//

import Foundation
import AppKit
import Security
import Combine

public enum HookIntegrationStatus: String, Sendable {
    case unlinked
    case linked
    case needsRepair
    case unverified

    var allowsMonitoring: Bool { self == .linked || self == .unverified }

    public var label: String {
        switch self {
        case .unlinked: return L10n.string("Not linked")
        case .linked: return L10n.string("Linked")
        case .needsRepair: return L10n.string("Needs repair")
        case .unverified: return L10n.string("Not tested")
        }
    }
}

@MainActor
public final class HookIntegrationManager: ObservableObject {
    public static let shared = HookIntegrationManager()

    @Published public private(set) var statuses: [AgentProvider: HookIntegrationStatus] = [:]
    @Published public private(set) var isWorking = false
    @Published public private(set) var lastError: String?
    @Published public private(set) var toolAvailability: [AgentProvider: Bool] = [:]

    private static let ownerMarker = "pmgwork.awake"
    private let fileManager: FileManager
    private let sessionStore: AgentSessionStore
    private let settings: SettingsStore
    private let homeURL: URL
    private let applicationSearchDirectories: [URL]
    private let applicationURLForBundleIdentifier: (String) -> URL?
    private var bridgeValidation: Task<Void, Never>?

    public init(
        fileManager: FileManager = .default,
        sessionStore: AgentSessionStore = .shared,
        settings: SettingsStore? = nil,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        applicationSearchDirectories: [URL]? = nil,
        applicationURLForBundleIdentifier: ((String) -> URL?)? = nil
    ) {
        self.fileManager = fileManager
        self.sessionStore = sessionStore
        self.settings = settings ?? .shared
        self.homeURL = homeURL
        self.applicationSearchDirectories = applicationSearchDirectories ?? [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            homeURL.appendingPathComponent("Applications", isDirectory: true),
        ]
        self.applicationURLForBundleIdentifier = applicationURLForBundleIdentifier ?? {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
        }
        refreshStatuses()
    }

    /// Hooks call the copy in Application Support, which app updates don't
    /// touch, so replace it when it differs from the bundled bridge.
    public func updateInstalledBridgeIfNeeded() {
        let bundledURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/AwakeHookBridge", isDirectory: false)
        guard fileManager.fileExists(atPath: bridgeDestinationURL.path),
              fileManager.fileExists(atPath: bundledURL.path),
              AgentProvider.allCases.contains(where: { installedEntryExists(for: $0) }),
              !fileManager.contentsEqual(atPath: bundledURL.path, andPath: bridgeDestinationURL.path)
        else { return }
        perform { _ = try self.installBridge() }
    }

    public func status(for provider: AgentProvider) -> HookIntegrationStatus {
        statuses[provider] ?? .unlinked
    }

    public func isToolInstalled(_ provider: AgentProvider) -> Bool {
        toolAvailability[provider] ?? false
    }

    public func install(_ provider: AgentProvider) {
        // Reinstall updates existing hooks without changing the monitoring
        // switch. Linking and repairing can be initiated by turning it on.
        let reinstalling = status(for: provider).allowsMonitoring
        perform {
            if !self.installedEntryExists(for: provider) {
                // Also covers old installations and hooks delivered late
                // while this agent was unlinked.
                try self.sessionStore.discardOpenSessions(for: provider)
            }
            let bridge = try self.installBridge()
            if provider == .openCode {
                try self.installOpenCodePlugin(bridgeURL: bridge)
            } else {
                try self.mergeHookConfiguration(for: provider, bridgeURL: bridge)
            }
        } onSuccess: { [weak self] in
            self?.settings.clearProviderTest(provider)
            if !reinstalling { self?.settings.setAgentEnabled(true, for: provider) }
        }
    }

    public func uninstall(_ provider: AgentProvider) {
        perform {
            if provider == .openCode {
                try self.uninstallOpenCodePlugin()
            } else {
                try self.removeOwnedHooks(for: provider)
            }
            if !AgentProvider.allCases.contains(where: { self.installedEntryExists(for: $0) }) {
                try? self.fileManager.removeItem(at: self.bridgeDestinationURL)
            }
            // A later relink repeats cleanup before accepting new events.
            try? self.sessionStore.discardOpenSessions(for: provider)
        } onSuccess: { [weak self] in
            self?.settings.setAgentEnabled(false, for: provider)
            self?.settings.clearProviderTest(provider)
        }
    }

    public func test(_ provider: AgentProvider) {
        perform {
            guard Self.checkBridge(at: self.bridgeDestinationURL) else { throw IntegrationError.bridgeUnavailable }
            guard self.configurationMatchesInstallation(for: provider) else {
                throw IntegrationError.invalidConfiguration(self.configurationURL(for: provider).path)
            }
            let sessionID = "\(AgentHookEvent.integrationTestSessionIDPrefix)\(UUID().uuidString)"
            defer { self.sessionStore.remove(provider: provider, sessionID: sessionID) }
            try self.runBridge(provider: provider, sessionID: sessionID, state: .active, reason: "integration-test")
            guard self.sessionStore.receivedTestEvent(provider: provider, sessionID: sessionID) else {
                throw IntegrationError.testEventNotReceived
            }
            try self.runBridge(provider: provider, sessionID: sessionID, state: .idle, reason: "integration-test-complete")
        } onSuccess: { [weak self] in
            guard let self else { return }
            self.settings.markProviderTested(provider)
        }
    }

    public func refreshStatuses() {
        refreshStatuses(verifiedBridge: nil)
    }

    private func refreshStatuses(verifiedBridge: Bool?) {
        bridgeValidation?.cancel()
        refreshToolAvailability()
        let bridge = bridgeDestinationURL
        let available = verifiedBridge ?? fileManager.isExecutableFile(atPath: bridge.path)
        var result: [AgentProvider: HookIntegrationStatus] = [:]
        for provider in AgentProvider.allCases {
            let hasEntry = installedEntryExists(for: provider)
            if !hasEntry {
                result[provider] = .unlinked
            } else if !available || !configurationMatchesInstallation(for: provider) {
                result[provider] = .needsRepair
            } else if settings.providerLastTestedAt[provider] == nil {
                result[provider] = .unverified
            } else {
                result[provider] = .linked
            }
        }
        guard verifiedBridge == nil, result.values.contains(where: \.allowsMonitoring) else {
            statuses = result
            return
        }
        // A single signature check covers all linked agents. Apply missing
        // or broken configs immediately, but never enable a new link before
        // the bridge has passed validation.
        var interim = result
        for (provider, status) in result where status.allowsMonitoring {
            interim[provider] = statuses[provider]
        }
        statuses = interim
        bridgeValidation = Task { [weak self, result] in
            let valid = await Task.detached(priority: .utility) { Self.checkBridge(at: bridge) }.value
            guard !Task.isCancelled else { return }
            self?.statuses = valid ? result : result.mapValues { $0.allowsMonitoring ? .needsRepair : $0 }
        }
    }

    /// Runs an operation off the main thread so a slow or wedged bridge can
    /// never freeze the UI, then publishes the result on the main actor.
    private func perform(_ operation: @escaping () throws -> Void, onSuccess: (() -> Void)? = nil) {
        guard !isWorking else { return }
        bridgeValidation?.cancel()
        let bridge = bridgeDestinationURL
        isWorking = true
        lastError = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome: Result<Void, Error>
            do {
                try operation()
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            let verified = Self.checkBridge(at: bridge)
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch outcome {
                case .success:
                    onSuccess?()
                case .failure(let error):
                    self.lastError = error.localizedDescription
                    NSLog("[HookIntegrationManager] %@", error.localizedDescription)
                }
                self.refreshStatuses(verifiedBridge: verified)
                self.isWorking = false
            }
        }
    }

    private var awakeSupportURL: URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Awake", isDirectory: true)
    }

    var bridgeDestinationURL: URL {
        awakeSupportURL.appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("AwakeHookBridge", isDirectory: false)
    }

    private var openCodePluginURL: URL {
        openCodePluginDirectoryURL.appendingPathComponent("index.ts", isDirectory: false)
    }

    private var openCodePluginDirectoryURL: URL {
        awakeSupportURL.appendingPathComponent("integrations/opencode", isDirectory: true)
    }

    private nonisolated static func checkBridge(at url: URL) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: url.path) else { return false }
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else { return false }
        return SecStaticCodeCheckValidity(staticCode, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil) == errSecSuccess
    }

    private func installBridge() throws -> URL {
        let bundledURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/AwakeHookBridge", isDirectory: false)
        guard fileManager.fileExists(atPath: bundledURL.path) else {
            throw IntegrationError.bundledBridgeMissing
        }
        let directory = bridgeDestinationURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent(".AwakeHookBridge.\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: temporary) }
        try fileManager.copyItem(at: bundledURL, to: temporary)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: temporary.path)
        guard Self.checkBridge(at: temporary) else { throw IntegrationError.invalidBridgeSignature }
        if fileManager.fileExists(atPath: bridgeDestinationURL.path) {
            _ = try fileManager.replaceItemAt(bridgeDestinationURL, withItemAt: temporary)
        } else {
            try fileManager.moveItem(at: temporary, to: bridgeDestinationURL)
        }
        return bridgeDestinationURL
    }

    private var openCodeConfigurationURLs: [URL] {
        let xdgConfigHome = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
        let directory = (xdgConfigHome?.isEmpty == false ? xdgConfigHome.map(URL.init(fileURLWithPath:)) : nil)
            ?? homeURL.appendingPathComponent(".config", isDirectory: true)
        let base = directory.appendingPathComponent("opencode", isDirectory: true)
        let jsonc = base.appendingPathComponent("opencode.jsonc")
        let json = base.appendingPathComponent("opencode.json")
        var urls: [URL] = []
        if fileManager.fileExists(atPath: jsonc.path) { urls.append(jsonc) }
        if fileManager.fileExists(atPath: json.path) { urls.append(json) }
        // The install target when neither file exists yet.
        return urls.isEmpty ? [json] : urls
    }

    private func configurationURL(for provider: AgentProvider) -> URL {
        switch provider {
        case .codex:
            return homeURL.appendingPathComponent(".codex/hooks.json")
        case .claude:
            return homeURL.appendingPathComponent(".claude/settings.json")
        case .antigravity:
            return homeURL.appendingPathComponent(".gemini/config/hooks.json")
        case .openCode:
            return openCodeConfigurationURLs[0]
        }
    }

    /// Every file that may contain this provider's Awake entry. OpenCode may
    /// have both opencode.json and opencode.jsonc, and status checks must not
    /// lose track of an entry just because the other file appeared later.
    private func configurationURLs(for provider: AgentProvider) -> [URL] {
        provider == .openCode ? openCodeConfigurationURLs : [configurationURL(for: provider)]
    }

    /// The installer, status check and Test button share one list of the
    /// events, matchers and command lines required for a complete link.
    private struct Hook {
        let event: String
        let command: String
        let matcher: String?
        let direct: Bool
        let timeout: Int

        var group: [String: Any] {
            let handler: [String: Any] = ["type": "command", "command": command, "timeout": timeout]
            if direct { return handler }
            var result: [String: Any] = ["hooks": [handler]]
            if let matcher { result["matcher"] = matcher }
            return result
        }

        func matches(_ group: [String: Any]) -> Bool {
            if let matcher {
                guard group["matcher"] as? String == matcher else { return false }
            } else if group["matcher"] != nil {
                guard let value = group["matcher"] as? String, value.isEmpty || value == "*" else { return false }
            }
            let handlers = direct ? [group] : (group["hooks"] as? [[String: Any]] ?? [])
            return handlers.contains {
                $0["type"] as? String == "command" && $0["command"] as? String == command
            }
        }
    }

    private func requiredHooks(for provider: AgentProvider, bridgeURL: URL) -> [Hook] {
        let events: [String]
        switch provider {
        case .codex:
            events = ["UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "Interrupt", "SessionEnd"]
        case .claude:
            events = ["UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "StopFailure", "SessionEnd", "Notification"]
        case .antigravity:
            events = ["PreInvocation", "PreToolUse", "PostToolUse", "Stop"]
        case .openCode:
            return []
        }
        return events.map { event in
            if provider == .antigravity {
                let toolHook = event == "PreToolUse" || event == "PostToolUse"
                return Hook(event: event, command: command(bridgeURL, provider: provider, event: event),
                            matcher: toolHook ? "*" : nil, direct: !toolHook, timeout: 5)
            }
            return Hook(event: event, command: command(bridgeURL, provider: provider),
                        matcher: event == "Notification" ? "idle_prompt" : nil, direct: false,
                        timeout: ["Interrupt", "SessionEnd"].contains(event) ? 1 : 2)
        }
    }

    func mergeHookConfiguration(for provider: AgentProvider, bridgeURL: URL) throws {
        let url = configurationURL(for: provider)
        var root = try readJSONObject(at: url)
        var required = requiredHooks(for: provider, bridgeURL: bridgeURL)
        if provider == .antigravity {
            root[Self.ownerMarker] = Dictionary(uniqueKeysWithValues: required.map { ($0.event, [$0.group]) })
        } else {
            guard root["hooks"] == nil || root["hooks"] is [String: Any] else {
                throw IntegrationError.invalidConfiguration(url.path)
            }
            var hooks = root["hooks"] as? [String: Any] ?? [:]
            // Interrupt was added in Claude Code 2.1.335. Keep older links
            // working and avoid writing unknown settings on older clients.
            if provider == .claude, hooks["Interrupt"] != nil || supportsClaudeInterrupt {
                required.append(Hook(event: "Interrupt", command: command(bridgeURL, provider: .claude),
                                     matcher: nil, direct: false, timeout: 1))
            }
            for hook in required {
                let groups = hooks[hook.event]
                guard groups == nil || groups is [[String: Any]] else {
                    throw IntegrationError.invalidConfiguration(url.path)
                }
                let others = removingOwnedGroups(groups as? [[String: Any]] ?? [], provider: provider)
                hooks[hook.event] = others + [hook.group]
            }
            root["hooks"] = hooks
        }
        try writeJSONObject(root, to: url)
    }

    private var supportsClaudeInterrupt: Bool {
        // Native Claude installations link the executable to versions/<semver>.
        // Detect it without launching a provider from the user's PATH.
        for directory in Self.toolSearchDirectories(homeURL: homeURL) {
            let executable = directory.appendingPathComponent("claude")
            guard fileManager.isExecutableFile(atPath: executable.path) else { continue }
            let version = executable.resolvingSymlinksInPath().lastPathComponent
            guard version.wholeMatch(of: #/[0-9]+\.[0-9]+\.[0-9]+/#) != nil else { continue }
            return version.compare("2.1.335", options: .numeric) != .orderedAscending
        }
        return false
    }

    func removeOwnedHooks(for provider: AgentProvider) throws {
        let url = configurationURL(for: provider)
        guard fileManager.fileExists(atPath: url.path) else { return }
        var root = try readJSONObject(at: url)
        if provider == .antigravity {
            root.removeValue(forKey: Self.ownerMarker)
        } else if var hooks = root["hooks"] as? [String: Any] {
            for key in Array(hooks.keys) {
                guard let groups = hooks[key] as? [[String: Any]] else { continue }
                let cleaned = removingOwnedGroups(groups, provider: provider)
                guard !groups.isEmpty else { continue }
                if cleaned.isEmpty { hooks.removeValue(forKey: key) }
                else { hooks[key] = cleaned }
            }
            if hooks.isEmpty { root.removeValue(forKey: "hooks") }
            else { root["hooks"] = hooks }
        }
        try writeJSONObject(root, to: url)
    }

    /// Recognize the exact command we generate, including earlier home
    /// directories. A similar owner name or a different executable is not ours.
    private func isOwnedHandler(_ handler: [String: Any], provider: AgentProvider) -> Bool {
        guard handler["type"] as? String == "command",
              let text = handler["command"] as? String else { return false }
        let arguments = " --provider \(provider.rawValue) --owner \(Self.ownerMarker)"
        guard text.hasSuffix(arguments) else { return false }
        let executable = text.dropLast(arguments.count)
        guard executable.hasPrefix("'/"), executable.hasSuffix("/Awake/bin/AwakeHookBridge'") else { return false }
        let path = executable.dropFirst().dropLast().replacingOccurrences(of: "'\\''", with: "'")
        return shellQuote(path) == executable
    }

    private func removingOwnedGroups(_ groups: [[String: Any]], provider: AgentProvider) -> [[String: Any]] {
        groups.compactMap { group in
            guard let handlers = group["hooks"] as? [[String: Any]] else { return group }
            let remaining = handlers.filter { !isOwnedHandler($0, provider: provider) }
            guard remaining.count != handlers.count else { return group }
            guard !remaining.isEmpty else { return nil }
            var copy = group
            copy["hooks"] = remaining
            return copy
        }
    }

    private func command(_ bridgeURL: URL, provider: AgentProvider, event: String? = nil) -> String {
        var parts = [bridgeURL.path, "--provider", provider.rawValue, "--owner", Self.ownerMarker]
        if let event { parts += ["--event", event] }
        return parts.map(shellQuoteIfNeeded).joined(separator: " ")
    }

    private func shellQuoteIfNeeded(_ value: String) -> String {
        value.contains("/") || value.contains(" ") || value.contains("'") ? shellQuote(value) : value
    }

    private func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private func installOpenCodePlugin(bridgeURL: URL) throws {
        guard let sourceURL = Bundle.main.url(forResource: "OpenCodeAwakePlugin", withExtension: "ts", subdirectory: "Hooks")
                ?? Bundle.main.url(forResource: "OpenCodeAwakePlugin", withExtension: "ts") else {
            throw IntegrationError.pluginResourceMissing
        }
        var source = try String(contentsOf: sourceURL, encoding: .utf8)
        source = source.replacingOccurrences(of: "__AWAKE_BRIDGE_PATH__", with: javaScriptEscaped(bridgeURL.path))
        try atomicWrite(Data(source.utf8), to: openCodePluginURL, permissions: 0o600)
        // V2 beta loaders require a directory. The manifest also lets V1
        // resolve that directory to the shared entrypoint.
        let manifest = """
        {"name":"awake-opencode-plugin","version":"1.0.0","private":true,"type":"module","main":"./index.ts","exports":"./index.ts"}
        """
        try atomicWrite(Data(manifest.utf8), to: openCodePluginDirectoryURL.appendingPathComponent("package.json"), permissions: 0o600)

        let configURL = configurationURL(for: .openCode)
        let root = try readJSONObject(at: configURL, allowsJSONC: true)
        var changes: [(key: String, value: Any?)] = []
        // V1 reads plugin; V2 also accepts it. If native V2 plugins already
        // exists, keep our entry there too because that field takes precedence.
        for key in ["plugin", "plugins"] {
            let value = root[key]
            guard value == nil || value is [Any] else {
                throw IntegrationError.invalidConfiguration(configURL.path)
            }
            if key == "plugins" && value == nil { continue }
            var plugins = value as? [Any] ?? []
            plugins.removeAll { isOwnedOpenCodePlugin($0) }
            if key == "plugins" && plugins.isEmpty {
                changes.append((key, nil))
                continue
            }
            plugins.append(openCodePluginDirectoryURL.absoluteString)
            changes.append((key, plugins))
        }
        try writeJSONCChanges(changes, to: configURL, root: root)
        // Remove stale Awake entries from lower-precedence config files so
        // migrating (for example opencode.json -> opencode.jsonc) stays clean.
        for secondaryURL in openCodeConfigurationURLs.dropFirst()
        where fileManager.fileExists(atPath: secondaryURL.path) {
            guard let secondaryRoot = try? readJSONObject(at: secondaryURL, allowsJSONC: true) else { continue }
            var secondaryChanges: [(key: String, value: Any?)] = []
            for key in ["plugin", "plugins"] {
                if var plugins = secondaryRoot[key] as? [Any] {
                    let countBefore = plugins.count
                    plugins.removeAll { isOwnedOpenCodePlugin($0) }
                    if plugins.count != countBefore {
                        secondaryChanges.append((key, plugins.isEmpty ? nil : plugins))
                    }
                }
            }
            if !secondaryChanges.isEmpty {
                try? writeJSONCChanges(secondaryChanges, to: secondaryURL, root: secondaryRoot)
            }
        }
    }

    private func uninstallOpenCodePlugin() throws {
        for configURL in openCodeConfigurationURLs where fileManager.fileExists(atPath: configURL.path) {
            let root = try readJSONObject(at: configURL, allowsJSONC: true)
            var changes: [(key: String, value: Any?)] = []
            for key in ["plugin", "plugins"] {
                if var plugins = root[key] as? [Any] {
                    plugins.removeAll { isOwnedOpenCodePlugin($0) }
                    changes.append((key, plugins.isEmpty ? nil : plugins))
                }
            }
            try writeJSONCChanges(changes, to: configURL, root: root)
        }
        try? fileManager.removeItem(at: openCodePluginDirectoryURL)
    }

    private func isOwnedOpenCodePlugin(_ value: Any) -> Bool {
        guard let path = value as? String else { return false }
        return [openCodePluginDirectoryURL.path, openCodePluginDirectoryURL.absoluteString, openCodePluginURL.path,
                openCodePluginURL.absoluteString].contains(path)
    }

    private func installedEntryExists(for provider: AgentProvider) -> Bool {
        for url in configurationURLs(for: provider) {
            guard let root = try? readJSONObject(at: url, allowsJSONC: provider == .openCode) else {
                // An unreadable configuration can still depend on the bridge.
                // Never treat it as a working link or delete the bridge for it.
                if let text = try? String(contentsOf: url, encoding: .utf8),
                   text.contains(Self.ownerMarker) || text.contains("AwakeHookBridge")
                    || text.replacingOccurrences(of: "\\/", with: "/").contains(openCodePluginDirectoryURL.path) {
                    return true
                }
                continue
            }
            switch provider {
            case .openCode:
                if ["plugin", "plugins"].contains(where: { key in
                    (root[key] as? [Any])?.contains(where: isOwnedOpenCodePlugin) == true
                }) { return true }
            case .antigravity:
                if root[Self.ownerMarker] != nil { return true }
            case .codex, .claude:
                guard let hooks = root["hooks"] as? [String: Any] else { continue }
                for case let groups as [[String: Any]] in hooks.values {
                    for group in groups {
                        if let handlers = group["hooks"] as? [[String: Any]],
                           handlers.contains(where: { isOwnedHandler($0, provider: provider) }) { return true }
                    }
                }
            }
        }
        return false
    }

    func configurationMatchesInstallation(for provider: AgentProvider) -> Bool {
        let activeURL = configurationURL(for: provider)
        guard let root = try? readJSONObject(at: activeURL, allowsJSONC: provider == .openCode) else { return false }
        if provider == .openCode {
            let accepted: Set<String> = [
                openCodePluginDirectoryURL.absoluteString,
                openCodePluginDirectoryURL.path,
            ]
            let pluginEntries = (root["plugin"] as? [Any])?.compactMap { $0 as? String } ?? []
            guard pluginEntries.contains(where: accepted.contains) else { return false }
            if let v2Value = root["plugins"] {
                guard let v2Entries = (v2Value as? [Any])?.compactMap({ $0 as? String }),
                      v2Entries.contains(where: accepted.contains) else {
                    return false
                }
            }
            return openCodePluginIsValid
        }
        let key = provider == .antigravity ? Self.ownerMarker : "hooks"
        guard let hooks = root[key] as? [String: Any] else { return false }
        return requiredHooks(for: provider, bridgeURL: bridgeDestinationURL).allSatisfy { hook in
            // Links created before PreToolUse still track each model invocation.
            if provider == .antigravity, hook.event == "PreToolUse", hooks[hook.event] == nil { return true }
            guard let groups = hooks[hook.event] as? [[String: Any]] else { return false }
            return groups.contains(where: hook.matches)
        }
    }

    private var openCodePluginIsValid: Bool {
        guard let manifest = try? readJSONObject(at: openCodePluginDirectoryURL.appendingPathComponent("package.json")),
              manifest["main"] as? String == "./index.ts" else { return false }
        guard let source = try? String(contentsOf: openCodePluginURL, encoding: .utf8) else { return false }
        // Plugins written by older builds escaped "/" as "\/" via
        // JSONSerialization. Normalize so existing installs heal on refresh.
        let normalized = source.replacingOccurrences(of: "\\/", with: "/")
        // Require V2 lifecycle handling and subscription recovery so older
        // templates are reinstalled via Repair.
        return normalized.contains("pmgwork.awake")
            && normalized.contains("AwakePlugin")
            && normalized.contains("event.data ?? event.properties")
            && normalized.contains("async server()")
            && normalized.contains("session.execution.started")
            && normalized.contains("subscription.disconnected")
            && normalized.contains(bridgeDestinationURL.path)
            && !normalized.contains("__AWAKE_BRIDGE_PATH__")
    }

    private func refreshToolAvailability() {
        var result: [AgentProvider: Bool] = [:]
        for provider in AgentProvider.allCases {
            result[provider] = provider.toolNames.contains(where: toolExists(named:))
                || applicationExists(for: provider)
        }
        toolAvailability = result
    }

    private func applicationExists(for provider: AgentProvider) -> Bool {
        for directory in applicationSearchDirectories {
            for appName in provider.applicationNames {
                var isDirectory: ObjCBool = false
                let url = directory.appendingPathComponent(appName, isDirectory: true)
                if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                    return true
                }
            }
        }
        for bundleIdentifier in provider.applicationBundleIdentifiers {
            guard let url = applicationURLForBundleIdentifier(bundleIdentifier),
                  !url.pathComponents.contains(".Trash") else { continue }
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                return true
            }
        }
        return false
    }

    private func toolExists(named name: String) -> Bool {
        for directory in Self.toolSearchDirectories(homeURL: homeURL) {
            let url = directory.appendingPathComponent(name, isDirectory: false)
            if fileManager.isExecutableFile(atPath: url.path) { return true }
        }
        return false
    }

    private static func toolSearchDirectories(homeURL: URL) -> [URL] {
        // GUI apps often launch with a minimal PATH, so well-known install
        // locations are checked in addition to PATH entries.
        var seen = Set<String>()
        var result: [URL] = []
        func add(_ url: URL) {
            let path = url.path
            guard !path.isEmpty, seen.insert(path).inserted else { return }
            result.append(url)
        }
        let pathValue = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for component in pathValue.split(separator: ":") {
            add(URL(fileURLWithPath: String(component), isDirectory: true))
        }
        add(URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true))
        add(URL(fileURLWithPath: "/usr/local/bin", isDirectory: true))
        add(homeURL.appendingPathComponent(".local/bin", isDirectory: true))
        // Tool-specific default locations and version-manager shims, which are
        // typically on PATH in a terminal but not for GUI-launched apps.
        add(homeURL.appendingPathComponent(".opencode/bin", isDirectory: true))
        add(homeURL.appendingPathComponent(".proto/shims", isDirectory: true))
        add(homeURL.appendingPathComponent(".local/share/mise/shims", isDirectory: true))
        add(homeURL.appendingPathComponent(".volta/bin", isDirectory: true))
        add(homeURL.appendingPathComponent(".bun/bin", isDirectory: true))
        return result
    }

    private func runBridge(provider: AgentProvider, sessionID: String, state: AgentSessionState, reason: String) throws {
        let process = Process()
        process.executableURL = bridgeDestinationURL
        process.arguments = [
            "--provider", provider.rawValue,
            "--session-id", sessionID,
            "--state", state.rawValue,
            "--reason", reason,
            "--owner", Self.ownerMarker,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        guard waitForExit(process, timeout: 10) else {
            NSLog("[HookIntegrationManager] AwakeHookBridge timed out (provider: %@)", provider.rawValue)
            throw IntegrationError.bridgeFailed
        }
        guard process.terminationStatus == 0 else { throw IntegrationError.bridgeFailed }
    }

    /// Waits for a child process without pumping the caller's run loop and
    /// without waiting forever on a wedged bridge.
    private func waitForExit(_ process: Process, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard process.isRunning else { return true }
        process.terminate()
        let killDeadline = Date().addingTimeInterval(1)
        while process.isRunning, Date() < killDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    private func readJSONObject(at url: URL, allowsJSONC: Bool = false) throws -> [String: Any] {
        guard fileManager.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { return [:] }
        let parseData: Data
        if allowsJSONC, let text = String(data: data, encoding: .utf8) {
            parseData = Data(Self.stripJSONC(text).utf8)
        } else {
            parseData = data
        }
        guard let object = try JSONSerialization.jsonObject(with: parseData) as? [String: Any] else {
            throw IntegrationError.invalidConfiguration(url.path)
        }
        return object
    }

    /// Applies top-level changes to the file's text so the user's comments
    /// and formatting survive. Falls back to rewriting the whole object when
    /// the file is new or the text can't be edited in place.
    private func writeJSONCChanges(_ changes: [(key: String, value: Any?)], to url: URL, root: [String: Any]) throws {
        guard !changes.isEmpty else { return }
        if let data = try? Data(contentsOf: url),
           let text = String(data: data, encoding: .utf8),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let edited = JSONCTextEditor.applying(changes, to: text),
           let parsed = try? JSONSerialization.jsonObject(with: Data(Self.stripJSONC(edited).utf8)) as? [String: Any],
           changes.allSatisfy({ change in
               guard let value = change.value else { return parsed[change.key] == nil }
               return (parsed[change.key] as? NSObject)?.isEqual(value) == true
           }) {
            try writeConfiguration(Data(edited.utf8), to: url, allowsJSONC: true)
            return
        }
        var updated = root
        for change in changes {
            updated[change.key] = change.value
        }
        try writeJSONObject(updated, to: url, allowsJSONC: true)
    }

    private func writeJSONObject(_ object: [String: Any], to url: URL, allowsJSONC: Bool = false) throws {
        guard JSONSerialization.isValidJSONObject(object) else { throw IntegrationError.invalidConfiguration(url.path) }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) + Data("\n".utf8)
        try writeConfiguration(data, to: url, allowsJSONC: allowsJSONC || url.pathExtension == "jsonc")
    }

    private func writeConfiguration(_ data: Data, to url: URL, allowsJSONC: Bool) throws {
        // Keep a dotfile symlink in place. A dangling link is not a new config.
        let destination = url.resolvingSymlinksInPath()
        if (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil {
            guard (try? destination.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                throw IntegrationError.invalidConfiguration(url.path)
            }
        }
        try atomicWrite(data, to: destination, permissions: 0o600) { staged in
            // Validate before committing. The initial backup is for the user,
            // never a rollback source for a later edit.
            _ = try self.readJSONObject(at: staged, allowsJSONC: allowsJSONC)
            let backup = url.appendingPathExtension("awake-backup")
            if self.fileManager.fileExists(atPath: destination.path),
               !self.fileManager.fileExists(atPath: backup.path) {
                try self.fileManager.copyItem(at: destination, to: backup)
            }
        }
    }

    private func atomicWrite(
        _ data: Data, to url: URL, permissions: Int,
        beforeCommit: ((URL) throws -> Void)? = nil
    ) throws {
        let directory = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: temporary) }
        try data.write(to: temporary, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: temporary.path)
        try beforeCommit?(temporary)
        // Staging beside the destination gives rename a single atomic commit
        // point. A failure must leave the original file untouched.
        guard rename(temporary.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func javaScriptEscaped(_ value: String) -> String {
        // Escape for a double-quoted JavaScript string literal. Unlike
        // JSONSerialization, a forward slash must NOT be escaped: the written
        // plugin is later validated with a raw-path substring check.
        var result = ""
        result.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": result += "\\\\"
            case "\"": result += "\\\""
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{08}": result += "\\b"
            case "\u{0C}": result += "\\f"
            default:
                if scalar.value < 0x20 {
                    result += String(format: "\\u%04X", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result
    }

    nonisolated static func stripJSONC(_ text: String) -> String {
        var result = ""
        var index = text.startIndex
        var inString = false
        var escaped = false
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if inString {
                result.append(character)
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
                index = next
                continue
            }
            if character == "\"" {
                inString = true
                result.append(character)
                index = next
                continue
            }
            if character == "/", next < text.endIndex, text[next] == "/" {
                index = text.index(after: next)
                while index < text.endIndex, !text[index].isNewline { index = text.index(after: index) }
                continue
            }
            if character == "/", next < text.endIndex, text[next] == "*" {
                index = text.index(after: next)
                while index < text.endIndex {
                    let following = text.index(after: index)
                    if text[index] == "*", following < text.endIndex, text[following] == "/" {
                        index = text.index(after: following)
                        break
                    }
                    index = following
                }
                continue
            }
            if character == "," {
                // JSONC permits trailing commas. Drop a comma only when the
                // next non-whitespace character closes an array/object; string
                // contents are never rewritten because this runs outside them.
                // Comments may sit between the comma and the closing bracket.
                var lookahead = next
                while lookahead < text.endIndex {
                    if text[lookahead].isWhitespace {
                        lookahead = text.index(after: lookahead)
                        continue
                    }
                    guard text[lookahead] == "/" else { break }
                    let marker = text.index(after: lookahead)
                    guard marker < text.endIndex else { break }
                    if text[marker] == "/" {
                        lookahead = text[marker...].firstIndex(where: \.isNewline) ?? text.endIndex
                    } else if text[marker] == "*" {
                        let body = text.index(after: marker)
                        lookahead = text.range(of: "*/", range: body..<text.endIndex)?.upperBound ?? text.endIndex
                    } else {
                        break
                    }
                }
                if lookahead < text.endIndex, text[lookahead] == "}" || text[lookahead] == "]" {
                    index = next
                    continue
                }
            }
            result.append(character)
            index = next
        }
        return result
    }

    public enum IntegrationError: LocalizedError {
        case bundledBridgeMissing, invalidBridgeSignature, bridgeUnavailable, bridgeFailed
        case pluginResourceMissing, testEventNotReceived, invalidConfiguration(String)

        public var errorDescription: String? {
            switch self {
            case .bundledBridgeMissing: return L10n.string("The AwakeHookBridge included with Awake is missing.")
            case .invalidBridgeSignature: return L10n.string("AwakeHookBridge failed signature validation.")
            case .bridgeUnavailable: return L10n.string("AwakeHookBridge is not installed or is damaged.")
            case .bridgeFailed: return L10n.string("AwakeHookBridge did not complete successfully.")
            case .pluginResourceMissing: return L10n.string("The OpenCode plugin resource is missing.")
            case .testEventNotReceived: return L10n.string("Awake didn't receive the test event.")
            case let .invalidConfiguration(path): return L10n.format("The provider configuration is invalid: %@", path)
            }
        }
    }
}
