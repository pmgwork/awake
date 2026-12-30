import Foundation
import CryptoKit
import Darwin
private enum Provider: String, Codable {
    case codex, claude, opencode, antigravity
}

private enum SessionState: String, Codable {
    case active, waitingForInput, idle, stale
}

private struct StoredEvent: Codable {
    let schemaVersion: Int
    let provider: Provider
    let sessionID: String
    var turnID: String?
    let state: SessionState
    var reason: String
    var occurredAt: Date
    let sourcePID: Int32?
    let sourceProcessStartTime: TimeInterval?
    var transcriptPath: String?
    var priorTurnID: String?
    var pendingTools: Set<String>?

    func canReplace(_ previous: StoredEvent) -> Bool {
        guard occurredAt >= previous.occurredAt else { return false }
        // Hook timestamps are assigned on receipt. An outstanding tool can
        // report completion after Stop, Interrupt or SessionEnd.
        let hook = reason.lowercased()
        // A missing prompt hook can make a tool the first signal of a new
        // turn. Reject a known old turn without blocking an unseen one.
        if hook == "pretooluse", let turnID, turnID == previous.priorTurnID { return false }
        if previous.state == .idle || previous.state == .waitingForInput {
            if hook == "posttooluse" { return false }
            if state == .active, let turnID, turnID == previous.turnID { return false }
        }
        if previous.state == .active, let turnID, let previousTurn = previous.turnID,
           turnID != previousTurn {
            // A delayed tool hook or Stop from the preceding turn must not
            // overwrite the prompt or tool start for the new turn.
            return !["posttooluse", "stop", "stopfailure", "interrupt", "notification"].contains(hook)
        }
        return true
    }

    mutating func mergeContext(from previous: StoredEvent?, toolID: String?) {
        let hook = reason.lowercased()
        let isTool = hook == "pretooluse" || hook == "posttooluse"
        // Some providers omit the turn ID on tool and terminal callbacks.
        // A fresh prompt must never inherit the previous turn's identity.
        if turnID == nil, state != .active || (isTool && previous?.state == .active) {
            turnID = previous?.turnID
        }
        if let previous {
            priorTurnID = previous.turnID != turnID ? previous.turnID : previous.priorTurnID
        }
        guard isTool, state == .active else { return }
        if let previous, previous.state == .active,
           previous.turnID == nil || previous.turnID == turnID {
            transcriptPath = transcriptPath ?? previous.transcriptPath
            pendingTools = previous.pendingTools
        }
        // OpenCode already aggregates tools in its plugin. When no call ID
        // is available, keep the original per-event fallback.
        guard let toolID, !toolID.isEmpty else {
            pendingTools = nil
            return
        }
        let key = Data(SHA256.hash(data: Data(toolID.utf8))).base64EncodedString()
        var pending = pendingTools ?? []
        if hook == "pretooluse" {
            // Bound the snapshot well below the store's 64 KiB limit.
            if pending.count < 512 { pending.insert(key) }
        } else {
            pending.remove(key)
            if !pending.isEmpty { reason = "PreToolUse" }
        }
        pendingTools = pending.isEmpty ? nil : pending
    }
}

private struct AwakeHookBridge {
    static func run() {
        // A hook integration must never stop or fail the provider. All malformed
        // input and filesystem errors intentionally become a successful no-op.
        autoreleasepool {
            let arguments = parseArguments(ProcessInfo.processInfo.arguments)
            let eventName = arguments["event"]
            defer { writeNeutralProviderResponse(provider: arguments["provider"], eventName: eventName) }
            guard let providerValue = arguments["provider"],
                  let provider = Provider(rawValue: providerValue) else { return }

            let input = readInput()
            guard let normalized = normalize(
                provider: provider,
                explicitEvent: eventName,
                arguments: arguments,
                input: input
            ) else { return }
            try? save(
                normalized,
                reportedAt: arguments["occurred-at"].flatMap(iso8601Date(from:)),
                toolID: input["tool_use_id"] as? String ?? input["toolUseId"] as? String
            )
        }
    }

    private static func normalize(
        provider: Provider,
        explicitEvent: String?,
        arguments: [String: String],
        input: [String: Any]
    ) -> StoredEvent? {
        let eventName = explicitEvent
            ?? input["hook_event_name"] as? String
            ?? input["hookEventName"] as? String
            ?? arguments["reason"]
            ?? "unknown"
        let sessionID = arguments["session-id"]
            ?? input["session_id"] as? String
            ?? input["sessionID"] as? String
            ?? input["conversationId"] as? String
        guard let sessionID,
              !sessionID.isEmpty,
              sessionID.utf8.count <= 1024 else { return nil }

        let state: SessionState
        if let rawState = arguments["state"], let directState = SessionState(rawValue: rawState) {
            state = directState
        } else {
            switch provider {
            case .codex:
                switch eventName.lowercased() {
                case "userpromptsubmit", "pretooluse", "posttooluse": state = .active
                case "stop", "interrupt", "sessionend": state = .idle
                default: return nil
                }
            case .claude:
                // Subagents share their parent's session_id. Their tool and
                // stop callbacks must not change the main conversation.
                if let agent = input["agent_id"] as? String, !agent.isEmpty { return nil }
                if eventName.caseInsensitiveCompare("Notification") == .orderedSame,
                   (input["notification_type"] as? String) == "idle_prompt" {
                    state = .waitingForInput
                } else {
                    switch eventName.lowercased() {
                    case "userpromptsubmit", "pretooluse", "posttooluse": state = .active
                    case "stop", "stopfailure", "interrupt", "sessionend": state = .idle
                    default: return nil
                    }
                }
            case .antigravity:
                switch eventName.lowercased() {
                case "preinvocation", "pretooluse", "posttooluse": state = .active
                case "stop": state = .idle
                default: return nil
                }
            case .opencode:
                guard let rawState = arguments["state"], let openCodeState = SessionState(rawValue: rawState) else {
                    return nil
                }
                state = openCodeState
            }
        }

        let identity = providerProcessIdentity(provider: provider)
        let rawTranscriptPath: String?
        switch provider {
        case .codex, .claude:
            rawTranscriptPath = state == .active ? input["transcript_path"] as? String : nil
        case .antigravity:
            rawTranscriptPath = arguments["transcript-path"] ?? input["transcriptPath"] as? String
        default:
            rawTranscriptPath = nil
        }
        let transcriptPath = rawTranscriptPath.flatMap { path -> String? in
            guard !path.isEmpty, path.utf8.count <= 4096 else { return nil }
            return path
        }
        return StoredEvent(
            schemaVersion: 1,
            provider: provider,
            sessionID: sessionID,
            turnID: arguments["turn-id"] ?? (provider == .claude ? input["prompt_id"] as? String : nil)
                ?? input["turn_id"] as? String,
            state: state,
            reason: arguments["reason"] ?? eventName,
            occurredAt: Date(),
            sourcePID: identity?.pid,
            sourceProcessStartTime: identity?.startTime,
            transcriptPath: transcriptPath
        )
    }

    private static func save(_ event: StoredEvent, reportedAt: Date?, toolID: String?) throws {
        let manager = FileManager.default
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let directory = support
            .appendingPathComponent("Awake", isDirectory: true)
            .appendingPathComponent("agent-sessions", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
        try manager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        let key = "\(event.provider.rawValue)\u{0}\(event.sessionID)"
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = directory.appendingPathComponent("\(digest).json")
        let lockURL = directory.appendingPathComponent(".write.lock")
        let lockDescriptor = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard lockDescriptor >= 0 else { return }
        defer {
            flock(lockDescriptor, LOCK_UN)
            close(lockDescriptor)
        }
        guard flock(lockDescriptor, LOCK_EX) == 0 else { return }
        // Parallel hooks can acquire the lock in a different order from
        // process launch. Timestamp local receipts here so no tool update
        // is discarded as older than a sibling. Preserve provider timestamps.
        var event = event
        event.occurredAt = reportedAt ?? Date()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            guard let date = iso8601Date(from: value) else {
                throw CocoaError(.coderReadCorrupt)
            }
            return date
        }
        let existing = (try? Data(contentsOf: url)).flatMap { try? decoder.decode(StoredEvent.self, from: $0) }
        if let existing, !event.canReplace(existing) { return }
        event.mergeContext(from: existing, toolID: toolID)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(iso8601String(from: date))
        }
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(event).write(to: url, options: .atomic)
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func parseArguments(_ arguments: [String]) -> [String: String] {
        var result: [String: String] = [:]
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            if argument.hasPrefix("--"), index + 1 < arguments.count {
                result[String(argument.dropFirst(2))] = arguments[index + 1]
                index += 2
            } else {
                index += 1
            }
        }
        return result
    }

    private static func readInput() -> [String: Any] {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard !data.isEmpty,
              data.count <= 1024 * 1024,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }

    private static func writeNeutralProviderResponse(provider: String?, eventName: String?) {
        guard provider == Provider.antigravity.rawValue else { return }
        if eventName?.caseInsensitiveCompare("Stop") == .orderedSame {
            print("{\"decision\":\"\"}")
        } else {
            print("{}")
        }
    }

    private static func iso8601String(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func iso8601Date(from value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    private static func providerProcessIdentity(provider: Provider) -> (pid: Int32, startTime: TimeInterval)? {
        let expectedNames: Set<String>
        switch provider {
        case .codex: expectedNames = ["codex"]
        case .claude: expectedNames = ["claude"]
        case .opencode: expectedNames = ["opencode", "opencode2"]
        case .antigravity: expectedNames = ["antigravity", "agy"]
        }
        let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "csh", "tcsh", "ksh"]
        let runtimeHosts: Set<String> = ["node", "bun", "deno", "electron"]

        var pid = getppid()
        var matched: (pid: Int32, startTime: TimeInterval)?
        for _ in 0..<12 where pid > 1 {
            guard let identity = processIdentity(pid: pid) else { break }
            let url = URL(fileURLWithPath: identity.path)
            let executable = url.lastPathComponent.lowercased()
            if !shells.contains(executable) {
                let matchesExecutable = expectedNames.contains(executable)
                let matchesAppBundle = url.pathComponents.contains { component in
                    let lower = component.lowercased()
                    guard lower.hasSuffix(".app") else { return false }
                    return expectedNames.contains(String(lower.dropLast(4)))
                }
                let matchesRuntime = runtimeHosts.contains(executable)
                    && (processArguments(pid: pid).map { argumentsMatchProvider($0, expectedNames: expectedNames) } ?? false)
                if matchesExecutable || matchesAppBundle || matchesRuntime {
                    // Keep walking so a short-lived hook runner inside the same
                    // bundle cannot shadow the long-lived provider process.
                    matched = (pid, identity.startTime)
                }
            }
            pid = identity.parentPID
        }
        return matched
    }

    private static func argumentsMatchProvider(_ arguments: [String], expectedNames: Set<String>) -> Bool {
        // Inspect only argv (never envp) on path/identifier token boundaries so
        // usernames or unrelated paths (e.g. /Users/nagy) do not false-match.
        for argument in arguments.dropFirst() {
            let tokens = argument.lowercased().split { ch in
                ch == "/" || ch == "-" || ch == "_" || ch == "." || ch == ":" || ch == "="
            }
            if tokens.contains(where: { expectedNames.contains(String($0)) }) {
                return true
            }
        }
        return false
    }

    private static func processIdentity(pid: Int32) -> (path: String, parentPID: Int32, startTime: TimeInterval)? {
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        let pathLength = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        guard pathLength > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let startTime = TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000
        return (String(cString: pathBuffer), Int32(info.pbi_ppid), startTime)
    }

    private static func processArguments(pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0 else { return [] }
        var index = MemoryLayout<Int32>.size
        // Skip exec_path and NUL padding.
        while index < size && buffer[index] != 0 { index += 1 }
        while index < size && buffer[index] == 0 { index += 1 }
        var arguments: [String] = []
        while arguments.count < Int(argc) && index < size {
            let start = index
            while index < size && buffer[index] != 0 { index += 1 }
            arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return arguments
    }
}

AwakeHookBridge.run()
