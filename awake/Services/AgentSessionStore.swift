//
//  AgentSessionStore.swift
//  Awake
//

import Foundation
import CryptoKit
import Darwin

public nonisolated final class AgentSessionStore: @unchecked Sendable {
    public static let shared = AgentSessionStore(
        openCodeDatabaseURL: OpenCodeSessionStatus.defaultURL, codexLogURL: CodexSessionStatus.defaultURL
    )

    /// Safety net for orphaned non-terminal sessions (e.g. a missed Stop event
    /// combined with an unverifiable sourcePID). Sessions whose process is
    /// verified alive by PID and start time are exempt from this general limit.
    /// Long model runs and tools can go hook-silent for hours.
    public static let orphanSessionTTL: TimeInterval = 24 * 60 * 60
    /// An agent process can outlive individual turns. Only apply this shorter
    /// window after a tool finished, never while waiting for a tool to finish.
    static let postToolTimeout: TimeInterval = 15 * 60
    private let codexStatus: CodexSessionStatus?
    private let openCodeStatus: OpenCodeSessionStatus?

    public let directoryURL: URL
    private let fileManager: FileManager
    private let cacheLock = NSLock()
    // Atomic replacements can preserve both file length and modification date.
    // Check the inode and status-change time as well during recovery scans.
    private struct FileStamp: Equatable {
        let inode: ino_t
        let seconds: time_t
        let nanoseconds: Int
        let size: off_t

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            inode = info.st_ino
            seconds = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
            size = info.st_size
        }
    }

    private struct CachedEvent {
        let stamp: FileStamp?
        let data: Data
        let event: AgentHookEvent
    }
    private struct CachedTranscriptCheck {
        let modificationDate: Date?
        let isFinished: Bool
        var event: AgentHookEvent?
        var size: UInt64?
    }
    private var cachedEvents: [URL: CachedEvent] = [:]
    private var openEvents: [URL: CachedEvent] = [:]
    private var cachedTranscriptChecks: [String: CachedTranscriptCheck] = [:]

    public init(directoryURL: URL? = nil, fileManager: FileManager = .default, openCodeDatabaseURL: URL? = nil,
                codexLogURL: URL? = nil) {
        codexStatus = codexLogURL.map(CodexSessionStatus.init)
        openCodeStatus = openCodeDatabaseURL.map(OpenCodeSessionStatus.init)
        self.fileManager = fileManager
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.directoryURL = applicationSupport
                .appendingPathComponent("Awake", isDirectory: true)
                .appendingPathComponent("agent-sessions", isDirectory: true)
                .appendingPathComponent("v1", isDirectory: true)
        }
    }

    public func prepareDirectory() throws {
        if !fileManager.fileExists(atPath: directoryURL.path) {
            try fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        // Avoid emitting a filesystem change on every poll of our own directory.
        let permissions = try? fileManager.attributesOfItem(atPath: directoryURL.path)[.posixPermissions] as? NSNumber
        if permissions?.intValue != 0o700 {
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
        }
    }

    @discardableResult
    public func save(_ event: AgentHookEvent) throws -> URL {
        guard event.schemaVersion == AgentHookEvent.currentSchemaVersion,
              !event.sessionID.isEmpty else {
            throw StoreError.invalidEvent
        }
        try prepareDirectory()
        let url = fileURL(provider: event.provider, sessionID: event.sessionID)
        if let existing = try? read(url), existing.occurredAt > event.occurredAt {
            return url
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(Self.iso8601String(from: date))
        }
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(event)
        try data.write(to: url, options: .atomic)
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    public func loadValidEvents(
        cleaningInvalidFiles: Bool = true,
        now: Date = Date(),
        reloadingFiles: Bool = true,
        enabledProviders: Set<AgentProvider> = Set(AgentProvider.allCases),
        changedFiles: Set<String> = [],
        openSessionsOnly: Bool = false
    ) -> [AgentHookEvent] {
        guard !enabledProviders.isEmpty else { return [] }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        // Foundation's URL directory listing can resolve /var to /private/var.
        // Build every cache key from the same base, including FSEvents updates.
        let changed: [URL]
        if reloadingFiles {
            guard (try? prepareDirectory()) != nil,
                  let files = try? fileManager.contentsOfDirectory(atPath: directoryURL.path) else { return [] }
            changed = files.compactMap(snapshotURL)
            let existingURLs = Set(changed)
            for url in cachedEvents.keys where !existingURLs.contains(url) {
                evict(url)
            }
        } else {
            changed = changedFiles.compactMap(snapshotURL)
        }
        for url in changed {
            // Notifications always win over metadata, even during a full scan.
            let canReuse = openSessionsOnly && reloadingFiles
                && (changedFiles.isEmpty || !changedFiles.contains(url.lastPathComponent))
            guard let event = try? readCached(url, reuseUnchanged: canReuse),
                  event.schemaVersion == AgentHookEvent.currentSchemaVersion,
                  !event.sessionID.isEmpty else {
                evict(url)
                // Removal notifications can race the next atomic replacement.
                if cleaningInvalidFiles && reloadingFiles { try? fileManager.removeItem(at: url) }
                continue
            }
        }
        var activeTranscriptPaths = Set<String>()
        var newestBySession: [String: AgentHookEvent] = [:]
        for (url, snapshot) in openSessionsOnly ? openEvents : cachedEvents {
            let event = snapshot.event
            // Snapshots have hashed filenames. Check the provider as soon as
            // it is known, before any PID checks, cleanup or transcript I/O.
            guard enabledProviders.contains(event.provider) else { continue }
            let timedOut = event.state == .active &&
                now.timeIntervalSince(event.occurredAt) >= Self.postToolTimeout &&
                event.reason.caseInsensitiveCompare("PostToolUse") == .orderedSame
            if event.state == .active && !timedOut {
                if let path = event.transcriptPath { activeTranscriptPaths.insert(path) }
                let isFinished = event.provider == .openCode
                    ? openCodeStatus?.finished(event) == true
                    : event.transcriptPath.map { turnFinished(path: $0, event: event) } ?? false
                let loopExited = event.provider == .codex && codexStatus?.finished(event, now: now) == true
                if isFinished || loopExited {
                    // Confirmed completion must survive transcript rotation and late tool callbacks.
                    var finished = AgentHookEvent(
                        provider: event.provider, sessionID: event.sessionID, turnID: event.turnID,
                        state: .idle, reason: loopExited ? "CodexLoopExit" :
                            (event.provider == .openCode ? "session.idle" : "TranscriptEnd"),
                        occurredAt: event.occurredAt
                    )
                    finished.priorTurnID = event.priorTurnID
                    if cleaningInvalidFiles {
                        _ = replaceIfUnchanged(url: url, event: event, with: finished)
                        // The bridge may already have published the next turn.
                        if (try? readCached(url)) == nil { evict(url) }
                    }
                    if !openSessionsOnly { newestBySession[event.sessionKey] = finished }
                    continue
                }
            }
            if (event.state == .active || event.state == .waitingForInput),
               let pid = event.sourcePID,
               !Self.processIsSame(pid: pid, expectedStartTime: event.sourceProcessStartTime) {
                if cleaningInvalidFiles, removeIfUnchanged(url: url, event: event) {
                    evict(url)
                }
                continue
            }
            // The orphan TTL only covers sessions whose process cannot be
            // identified; a verified live process may run long without hooks.
            if (event.state == .active || event.state == .waitingForInput),
               event.sourcePID == nil || event.sourceProcessStartTime == nil,
               now.timeIntervalSince(event.occurredAt) > Self.orphanSessionTTL {
                if cleaningInvalidFiles, removeIfUnchanged(url: url, event: event) {
                    evict(url)
                }
                continue
            }
            // A fresh hook can resume a timed-out turn. It still needs the
            // same dead-process and orphan cleanup as other open snapshots.
            if timedOut { continue }
            if let current = newestBySession[event.sessionKey], current.occurredAt > event.occurredAt {
                continue
            }
            newestBySession[event.sessionKey] = event
        }
        cachedTranscriptChecks = cachedTranscriptChecks.filter { activeTranscriptPaths.contains($0.key) }
        return newestBySession.values.sorted { $0.occurredAt < $1.occurredAt }
    }

    private func snapshotURL(_ name: String) -> URL? {
        guard name.hasSuffix(".json"), !name.hasPrefix("."), !name.contains("/"),
              !name.utf8.contains(0) else { return nil }
        return directoryURL.appendingPathComponent(name, isDirectory: false)
    }

    private func evict(_ url: URL) {
        cachedEvents.removeValue(forKey: url)
        openEvents.removeValue(forKey: url)
    }

    private func readCached(_ url: URL, reuseUnchanged: Bool = false) throws -> AgentHookEvent {
        // Stat before reading so a concurrent replacement cannot tag old data
        // with the new file's identity. Never skip a read for a live session.
        let stamp = FileStamp(url)
        let cached = cachedEvents[url]
        if reuseUnchanged, let stamp, let cached, cached.stamp == stamp, openEvents[url] == nil {
            return cached.event
        }
        let data = try Data(contentsOf: url)
        guard data.count <= 64 * 1024 else { throw StoreError.invalidEvent }
        let event: AgentHookEvent
        if let cached, cached.data == data {
            if cached.stamp == stamp { return cached.event }
            event = cached.event
        } else {
            event = try decode(data)
        }
        let snapshot = CachedEvent(stamp: stamp, data: data, event: event)
        cachedEvents[url] = snapshot
        openEvents[url] = event.state == .idle || event.state == .stale ? nil : snapshot
        return event
    }

    public func remove(provider: AgentProvider, sessionID: String) {
        try? fileManager.removeItem(at: fileURL(provider: provider, sessionID: sessionID))
    }

    func receivedTestEvent(provider: AgentProvider, sessionID: String) -> Bool {
        guard let event = try? read(fileURL(provider: provider, sessionID: sessionID)) else { return false }
        return event.isIntegrationTest && event.provider == provider && event.sessionID == sessionID
            && event.state == .active && event.schemaVersion == AgentHookEvent.currentSchemaVersion
    }

    /// Unlinked agents can no longer send a Stop. Remove only their live
    /// snapshots, keeping terminal events that reject delayed activity.
    func discardOpenSessions(for provider: AgentProvider) throws {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard fileManager.fileExists(atPath: directoryURL.path) else { return }
        let files = try fileManager.contentsOfDirectory(atPath: directoryURL.path)
        for url in files.compactMap(snapshotURL) {
            guard let event = try? read(url), event.provider == provider,
                  event.state == .active || event.state == .waitingForInput else { continue }
            guard removeIfUnchanged(url: url, event: event) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
            evict(url)
        }
    }

    private func removeIfUnchanged(url: URL, event: AgentHookEvent) -> Bool {
        replaceIfUnchanged(url: url, event: event, with: nil)
    }

    /// Compare the entire snapshot under the bridge lock. Different turns
    /// can share the same state and millisecond timestamp.
    private func replaceIfUnchanged(url: URL, event: AgentHookEvent, with replacement: AgentHookEvent?) -> Bool {
        let lockURL = directoryURL.appendingPathComponent(".write.lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return false }
        defer {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        guard flock(descriptor, LOCK_EX) == 0 else { return false }
        guard fileManager.fileExists(atPath: url.path) else { return true }
        guard (try? read(url)) == event else { return false }
        if let replacement {
            guard url == fileURL(provider: event.provider, sessionID: event.sessionID) else { return false }
            return (try? save(replacement)) != nil
        }
        try? fileManager.removeItem(at: url)
        return !fileManager.fileExists(atPath: url.path)
    }

    public func fileURL(provider: AgentProvider, sessionID: String) -> URL {
        let key = "\(provider.rawValue)\u{0}\(sessionID)"
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directoryURL.appendingPathComponent("\(digest).json", isDirectory: false)
    }

    private func read(_ url: URL) throws -> AgentHookEvent {
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        guard data.count <= 64 * 1024 else { throw StoreError.invalidEvent }
        return try decode(data)
    }

    private func decode(_ data: Data) throws -> AgentHookEvent {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            guard let date = Self.iso8601Date(from: value) else { throw StoreError.invalidEvent }
            return date
        }
        return try decoder.decode(AgentHookEvent.self, from: data)
    }

    private static func iso8601String(from date: Date) -> String {
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        return fractionalFormatter.string(from: date)
    }

    private static func iso8601Date(from value: String) -> Date? {
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        return fractionalFormatter.date(from: value) ?? wholeSecondsFormatter.date(from: value)
    }

    private static let dateFormatterLock = NSLock()
    private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let wholeSecondsFormatter = ISO8601DateFormatter()

    private func turnFinished(path: String, event: AgentHookEvent) -> Bool {
        if event.provider == .codex && (event.turnID ?? "").isEmpty { return false }
        guard path.hasPrefix("/"), path.hasSuffix(".jsonl"), !path.utf8.contains(0),
              let attributes = try? fileManager.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let date = attributes[.modificationDate] as? Date,
              let size = (attributes[.size] as? NSNumber)?.uint64Value else { return false }
        // Antigravity reuses its transcript across turns. A prior DONE must
        // not close a new invocation before it has written its first step.
        if event.provider == .antigravity, date < event.occurredAt { return false }
        if let cached = cachedTranscriptChecks[path], cached.event == event,
           cached.modificationDate == date, cached.size == size {
            return cached.isFinished
        }
        guard let tail = Self.transcriptTail(atPath: path) else { return false }
        let finished: Bool
        switch event.provider {
        case .claude: finished = Self.claudeTurnFinished(tail, event: event)
        case .codex: finished = Self.codexTurnFinished(tail, turn: event.turnID ?? "")
        case .antigravity: finished = Self.antigravityTurnFinished(tail, event: event)
        case .openCode: return false
        }
        cachedTranscriptChecks[path] = CachedTranscriptCheck(
            modificationDate: date, isFinished: finished, event: event, size: size
        )
        return finished
    }

    private static func codexTurnFinished(_ tail: Data, turn: String) -> Bool {
        let complete = Data("task_complete".utf8)
        let aborted = Data("turn_aborted".utf8)
        return tail.split(separator: 0x0A).reversed().contains { line in
            guard line.range(of: complete) != nil || line.range(of: aborted) != nil,
                  let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  record["type"] as? String == "event_msg",
                  let payload = record["payload"] as? [String: Any],
                  payload["turn_id"] as? String == turn,
                  let type = payload["type"] as? String else { return false }
            return type == "task_complete" || type == "turn_aborted"
        }
    }

    private static func claudeTurnFinished(_ tail: Data, event: AgentHookEvent) -> Bool {
        // Claude assistant rows usually omit promptId. Only the latest main
        // conversation message for this session can finish the current turn.
        for line in tail.split(separator: 0x0A).reversed() {
            guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = row["type"] as? String, type == "assistant" || type == "user",
                  row["isSidechain"] as? Bool != true,
                  (row["sessionId"] as? String ?? row["session_id"] as? String) == event.sessionID
            else { continue }
            guard let timestamp = row["timestamp"] as? String, let date = iso8601Date(from: timestamp),
                  date >= event.occurredAt else { return false }
            if let prompt = row["promptId"] as? String, let expected = event.turnID,
               prompt != expected { return false }
            if type == "user" {
                // A typed message containing interruption text is not evidence.
                return row["rowSource"] as? String == "harness"
                    && row["interruptedMessageId"] as? String != nil
            }
            guard let message = row["message"] as? [String: Any],
                  message["stop_reason"] as? String == "end_turn" else { return false }
            if let blocks = message["content"] as? [[String: Any]] {
                return blocks.contains { $0["type"] as? String == "text" }
                    && !blocks.contains { $0["type"] as? String == "tool_use" }
            }
            return true
        }
        return false
    }

    private static func transcriptTail(atPath path: String) -> Data? {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let maxTailBytes: UInt64 = 64 * 1024
        guard let fileSize = try? handle.seekToEnd(), fileSize > 0 else { return nil }
        let startOffset = fileSize > maxTailBytes ? fileSize - maxTailBytes : 0
        // Don't read past the sampled end if another turn is being appended.
        let count = Int(fileSize - startOffset)
        guard (try? handle.seek(toOffset: startOffset)) != nil,
              var data = try? handle.read(upToCount: count), data.count == count else { return nil }
        // Seeking into the middle of the file may land inside a line or a
        // multi-byte UTF-8 sequence; drop bytes through the first newline so
        // the trailing JSONL entries always decode cleanly.
        if startOffset > 0 {
            guard let newline = data.firstIndex(of: 0x0A) else { return nil }
            data = data.suffix(from: data.index(after: newline))
        }
        return data
    }

    private static func antigravityTurnFinished(_ data: Data, event: AgentHookEvent) -> Bool {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline)
        guard let lastLine = lines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              let lineData = lastLine.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
            return false
        }
        // created_at is second-resolution. A rewritten file can still end in
        // a stale response from an earlier invocation.
        if let raw = json["created_at"] as? String, let date = iso8601Date(from: raw),
           date.timeIntervalSince1970 < floor(event.occurredAt.timeIntervalSince1970) { return false }
        let status = (json["status"] as? String)?.uppercased()
        let stepType = (json["type"] as? String)?.uppercased()
        if status == "CANCELED" || status == "CANCELLED" { return true }
        // A GENERIC tool error can be followed by a retry or another model call.
        if stepType == "ERROR_MESSAGE" { return status == "DONE" || status == "ERROR" }
        if stepType == "PLANNER_RESPONSE", status == "ERROR" { return true }
        let toolCalls = json["tool_calls"] as? [Any]
        if stepType == "PLANNER_RESPONSE",
           status == "DONE",
           (toolCalls?.isEmpty ?? true) {
            return true
        }
        return false
    }

    private static func processIsSame(pid: Int32, expectedStartTime: TimeInterval?) -> Bool {
        guard pid > 1, kill(pid, 0) == 0 || errno == EPERM else { return false }
        guard let expectedStartTime else { return true }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        let actual = TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000
        return abs(actual - expectedStartTime) < 0.001
    }

    public enum StoreError: Error {
        case invalidEvent
    }
}
