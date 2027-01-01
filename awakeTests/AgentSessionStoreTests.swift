import XCTest
import SQLite3
@testable import awake

final class AgentSessionStoreTests: XCTestCase {
    private var directoryURL: URL!
    private var store: AgentSessionStore!

    override func setUpWithError() throws {
        directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AwakeTests-\(UUID().uuidString)", isDirectory: true)
        store = AgentSessionStore(directoryURL: directoryURL)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directoryURL)
    }

    func testCompletionGraceStartsOnceAndResetsForNextRun() {
        var grace = AgentCompletionGrace()
        let start = Date(timeIntervalSince1970: 1000)
        XCTAssertNil(grace.update(running: [], duration: 180, now: start))
        XCTAssertNil(grace.update(running: [.claude], duration: 180, now: start))
        let finish = start.addingTimeInterval(10)
        XCTAssertEqual(grace.update(running: [], duration: 180, now: finish), finish.addingTimeInterval(180))
        // Repeated polls must not extend the deadline, even after expiry.
        XCTAssertEqual(grace.update(running: [], duration: 180, now: finish.addingTimeInterval(181)), finish.addingTimeInterval(180))
        // Changing the duration applies to the original completion time.
        XCTAssertEqual(grace.update(running: [], duration: 60, now: finish.addingTimeInterval(20)), finish.addingTimeInterval(60))
        XCTAssertNil(grace.update(running: [], duration: 0, now: finish))
        XCTAssertNil(grace.update(running: [.claude], duration: 180, now: finish.addingTimeInterval(200)))
        let nextFinish = finish.addingTimeInterval(300)
        XCTAssertEqual(grace.update(running: [], duration: 180, now: nextFinish), nextFinish.addingTimeInterval(180))
        grace = AgentCompletionGrace()
        XCTAssertNil(grace.update(running: [], duration: 180, now: nextFinish))
    }

    func testUnlinkCancelsOnlyTheRemovedProvidersGraceAndLiveSessions() throws {
        let now = Date()
        var grace = AgentCompletionGrace()
        _ = grace.update(running: [.codex, .claude], duration: 120, now: now)
        grace.retainProviders([.codex])
        XCTAssertNotNil(grace.update(running: [], duration: 120, now: now))
        grace.retainProviders([.antigravity])
        XCTAssertNil(grace.update(running: [], duration: 120, now: now))

        for provider in [AgentProvider.claude, .codex] {
            try store.save(AgentHookEvent(provider: provider, sessionID: "live", state: .active, reason: "PreToolUse"))
        }
        try store.save(AgentHookEvent(provider: .claude, sessionID: "finished", state: .idle, reason: "Stop"))
        _ = store.loadValidEvents()
        try store.discardOpenSessions(for: .claude)
        // Relinking must not resurrect a cached snapshot or its on-disk copy.
        for refresh in [false, true] {
            let events = store.loadValidEvents(reloadingFiles: refresh)
            XCTAssertEqual(events.filter { $0.state == .active }.map(\.provider), [.codex])
            XCTAssertEqual(events.filter { $0.provider == .claude }.map(\.sessionID), ["finished"])
        }
    }

    @MainActor
    func testCompletionGraceRestoresLegacyPreferenceIncludingOff() {
        let name = "AwakeGraceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(SettingsStore.storedCompletionGraceDuration(in: defaults), 180)
        for duration in [0.0, 60, 420, 1800] {
            defaults.set(duration, forKey: "pmgwork.awake.completionGraceDuration")
            XCTAssertEqual(SettingsStore.storedCompletionGraceDuration(in: defaults), duration)
        }
    }

    @MainActor
    func testConsumedTerminalEventRejectsDelayedActivityAndAllowsNewTurn() async throws {
        let now = Date()
        try store.save(AgentHookEvent(
            provider: .codex, sessionID: "finished", state: .idle,
            reason: "Stop", occurredAt: now
        ))
        let monitor = AgentEventMonitor(store: store, startsAutomatically: false)
        // A second poll also drains any cleanup queued by the first poll.
        await reload(monitor)
        await reload(monitor)
        XCTAssertFalse(monitor.hasActiveSession)
        XCTAssertEqual(store.loadValidEvents().map(\.state), [.idle])

        // A new store instance proves ordering survives app restarts.
        let reopened = AgentSessionStore(directoryURL: directoryURL)
        try reopened.save(AgentHookEvent(
            provider: .codex, sessionID: "finished", state: .active,
            reason: "delayed PreToolUse", occurredAt: now.addingTimeInterval(-1)
        ))
        await reload(monitor)
        XCTAssertFalse(monitor.hasActiveSession)
        let persisted = reopened.loadValidEvents()
        XCTAssertEqual(persisted.map(\.state), [.idle])
        XCTAssertEqual(persisted.map(\.reason), ["Stop"])

        try reopened.save(AgentHookEvent(
            provider: .codex, sessionID: "finished", state: .active,
            reason: "UserPromptSubmit", occurredAt: now.addingTimeInterval(1)
        ))
        await reload(monitor)
        XCTAssertTrue(monitor.hasActiveSession)
        XCTAssertEqual(monitor.activeSessionCount, 1)
        XCTAssertEqual(monitor.activeSessionCountByProvider, [.codex: 1])
    }

    @MainActor
    private func reload(_ monitor: AgentEventMonitor) async {
        let applied = expectation(description: "Monitor applied snapshot")
        let subscription = monitor.$activeSessionCount.dropFirst().sink { _ in applied.fulfill() }
        monitor.reloadNow()
        await fulfillment(of: [applied], timeout: 2)
        subscription.cancel()
    }

    func testMultipleSessionsAreAggregatedIndependently() {
        let now = Date()
        let events = [
            AgentHookEvent(provider: .codex, sessionID: "one", state: .active, reason: "start", occurredAt: now),
            AgentHookEvent(provider: .claude, sessionID: "two", state: .active, reason: "start", occurredAt: now),
            AgentHookEvent(provider: .codex, sessionID: "one", state: .idle, reason: "stop", occurredAt: now.addingTimeInterval(1)),
        ]

        let sessions = AgentEventMonitor.activeSessions(
            from: events,
            enabledProviders: Set(AgentProvider.allCases)
        )

        XCTAssertEqual(sessions.map(\.provider), [.claude])
        XCTAssertEqual(sessions.map(\.sessionID), ["two"])
    }

    func testOnlyEnabledNonTestSessionsBecomeActive() {
        let events = [
            AgentHookEvent(provider: .codex, sessionID: "enabled", state: .active, reason: "busy"),
            AgentHookEvent(provider: .openCode, sessionID: "disabled", state: .active, reason: "busy"),
            AgentHookEvent(
                provider: .codex,
                sessionID: "\(AgentHookEvent.integrationTestSessionIDPrefix)test-123",
                state: .active,
                reason: "integration-test"
            ),
        ]

        let sessions = AgentEventMonitor.activeSessions(from: events, enabledProviders: [.codex])
        XCTAssertEqual(sessions.map(\.sessionID), ["enabled"])
    }

    func testFilenameDoesNotContainRawSessionIdentifier() throws {
        let sessionID = "private-provider-session-id"
        let event = AgentHookEvent(provider: .antigravity, sessionID: sessionID, state: .active, reason: "PreInvocation")
        let url = try store.save(event)

        XCTAssertFalse(url.lastPathComponent.contains(sessionID))
    }

    func testLegacyPresetMigratesToStableProviderIdentifier() throws {
        let legacy = """
        {
          "id": "41C1E0A9-ED22-486E-A923-DFD10F704348",
          "name": "Claude",
          "processNames": ["claude"],
          "isEnabled": false,
          "isPreset": true
        }
        """

        let agent = try JSONDecoder().decode(MonitoredAgent.self, from: Data(legacy.utf8))

        XCTAssertEqual(agent.id, AgentProvider.claude.rawValue)
        XCTAssertEqual(agent.provider, .claude)
        XCTAssertFalse(agent.isEnabled)
    }

    func testExpiredSessionsWithoutPIDAreDroppedWhileFreshSessionIsKept() throws {
        let now = Date()
        let fresh = AgentHookEvent(
            provider: .codex,
            sessionID: "fresh-no-pid",
            state: .active,
            reason: "UserPromptSubmit",
            occurredAt: now
        )
        let expiredActive = AgentHookEvent(
            provider: .codex,
            sessionID: "orphan-no-pid",
            state: .active,
            reason: "UserPromptSubmit",
            occurredAt: now.addingTimeInterval(-(AgentSessionStore.orphanSessionTTL + 60))
        )
        let expiredWaiting = AgentHookEvent(
            provider: .claude,
            sessionID: "orphan-waiting",
            state: .waitingForInput,
            reason: "idle_prompt",
            occurredAt: now.addingTimeInterval(-(AgentSessionStore.orphanSessionTTL + 60))
        )

        try store.save(fresh)
        try store.save(expiredActive)
        try store.save(expiredWaiting)
        let timedOut = try store.save(AgentHookEvent(
            provider: .codex, sessionID: "orphan-after-tool", state: .active,
            reason: "PostToolUse", occurredAt: expiredActive.occurredAt
        ))

        let events = store.loadValidEvents(now: now)
        XCTAssertFalse(FileManager.default.fileExists(atPath: timedOut.path))
        XCTAssertEqual(events.map(\.sessionID), ["fresh-no-pid"])
        XCTAssertEqual(events.map(\.state), [.active])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(provider: .codex, sessionID: "orphan-no-pid").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(provider: .claude, sessionID: "orphan-waiting").path))
    }

    func testVerifiedLiveProcessOutlivesOrphanTTL() throws {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        XCTAssertEqual(proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, size), size)
        let startTime = TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000
        let now = Date()
        try store.save(AgentHookEvent(
            provider: .codex, sessionID: "long-run", state: .active, reason: "UserPromptSubmit",
            occurredAt: now.addingTimeInterval(-(AgentSessionStore.orphanSessionTTL + 60)),
            sourcePID: getpid(), sourceProcessStartTime: startTime
        ))
        XCTAssertEqual(store.loadValidEvents(now: now).map(\.sessionID), ["long-run"])
    }

    func testPostToolTimeoutIsPerSessionEvenOnALiveServer() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        XCTAssertEqual(proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, size), size)
        let launch = TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000
        func send(_ id: String, _ reason: String, provider: AgentProvider = .codex, after seconds: TimeInterval = 0) throws {
            try store.save(AgentHookEvent(
                provider: provider, sessionID: id, state: .active, reason: reason,
                occurredAt: start.addingTimeInterval(seconds), sourcePID: getpid(), sourceProcessStartTime: launch
            ))
        }
        try send("lost-stop", "PostToolUse")
        try send("long-tool", "PreToolUse")
        try send("agy-finished", "PostToolUse", provider: .antigravity)
        try send("oc-finished", "PostToolUse", provider: .openCode)
        try send("oc-working", "session.execution.started", provider: .openCode)
        try send("agy-working", "PreToolUse", provider: .antigravity)
        try send("claude-lost-stop", "PostToolUse", provider: .claude)
        try send("claude-long-tool", "PreToolUse", provider: .claude)
        try send("recent", "PostToolUse", after: 600)
        let before = store.loadValidEvents(now: start.addingTimeInterval(899))
        XCTAssertEqual(before.count, 9)
        let cutoff = start.addingTimeInterval(900)
        let remaining = store.loadValidEvents(now: cutoff, reloadingFiles: false)
        XCTAssertEqual(Set(remaining.map(\.sessionID)), ["long-tool", "oc-working", "agy-working", "recent", "claude-long-tool"])
        let reopened = AgentSessionStore(directoryURL: directoryURL)
        XCTAssertEqual(reopened.loadValidEvents(now: cutoff).count, 5)
        try send("lost-stop", "PreToolUse", after: 901)
        XCTAssertEqual(reopened.loadValidEvents(now: start.addingTimeInterval(902)).count, 6)
    }

    private var bridgeSnapshots: AgentSessionStore {
        AgentSessionStore(directoryURL: directoryURL.appendingPathComponent(
            "Library/Application Support/Awake/agent-sessions/v1", isDirectory: true
        ))
    }

    private func invokeBridge(_ provider: AgentProvider, event: [String: String]) throws {
        let bridge = Process()
        bridge.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/AwakeHookBridge")
        bridge.environment = ["CFFIXED_USER_HOME": directoryURL.path]
        bridge.arguments = ["--provider", provider.rawValue]
        let input = Pipe()
        bridge.standardInput = input
        try bridge.run()
        try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(event))
        try input.fileHandleForWriting.close()
        bridge.waitUntilExit()
        XCTAssertEqual(bridge.terminationStatus, 0)
    }

    func testCodexBridgeRejectsLateToolResultsAndStopsAcrossTurns() throws {
        let snapshots = bridgeSnapshots
        let session = UUID().uuidString
        let transcript = directoryURL.appendingPathComponent("codex.jsonl")
        func send(_ name: String, turn: String? = nil) throws -> AgentHookEvent {
            var event = ["session_id": session, "hook_event_name": name]
            event["turn_id"] = turn
            if name == "UserPromptSubmit" { event["transcript_path"] = transcript.path }
            try invokeBridge(.codex, event: event)
            return try XCTUnwrap(snapshots.loadValidEvents().first)
        }

        XCTAssertEqual(try send("Stop", turn: "A").state, .idle)
        XCTAssertEqual(try send("PostToolUse", turn: "A").state, .idle)
        XCTAssertEqual(try send("UserPromptSubmit", turn: "B").state, .active)
        XCTAssertEqual(try send("PreToolUse", turn: "A").turnID, "B")
        XCTAssertEqual(try send("PostToolUse", turn: "A").turnID, "B")
        XCTAssertEqual(try send("Interrupt", turn: "A").state, .active)
        XCTAssertEqual(try send("PostToolUse", turn: "B").reason, "PostToolUse")
        XCTAssertEqual(try send("SessionEnd").state, .idle)
        XCTAssertEqual(try send("PreToolUse", turn: "B").state, .idle)
        XCTAssertEqual(try send("PostToolUse", turn: "B").state, .idle)
        XCTAssertEqual(try send("UserPromptSubmit", turn: "C").state, .active)
        XCTAssertEqual(try send("PostToolUse", turn: "C").state, .active)
        try Data(#"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"C"}}"#.utf8)
            .write(to: transcript)
        XCTAssertEqual(snapshots.loadValidEvents(reloadingFiles: false).first?.state, .idle)
        try FileManager.default.removeItem(at: transcript)
        XCTAssertEqual(try send("PostToolUse", turn: "C").state, .idle)
        XCTAssertEqual(try send("PreToolUse", turn: "B").state, .idle)
        // A missed prompt hook must not prevent a genuinely new tool start.
        XCTAssertEqual(try send("PreToolUse", turn: "D").turnID, "D")
        XCTAssertEqual(try send("PreToolUse", turn: "E").turnID, "E")
        XCTAssertEqual(try send("PreToolUse", turn: "D").turnID, "E")
    }

    func testParallelToolCallbacksWithoutTurnMetadataKeepTheCurrentTurn() throws {
        let snapshots = bridgeSnapshots
        let transcript = directoryURL.appendingPathComponent("turn.jsonl")
        try invokeBridge(.codex, event: [
            "session_id": "tools", "hook_event_name": "UserPromptSubmit",
            "turn_id": "current", "transcript_path": transcript.path
        ])
        func tool(_ hook: String, _ id: String) throws {
            try invokeBridge(.codex, event: ["session_id": "tools", "hook_event_name": hook, "tool_use_id": id])
        }
        try tool("PreToolUse", "slow")
        try tool("PreToolUse", "quick")
        try tool("PostToolUse", "quick")
        try tool("PostToolUse", "quick")
        XCTAssertEqual(snapshots.loadValidEvents(now: Date().addingTimeInterval(901)).first?.state, .active)
        try tool("PostToolUse", "slow")
        XCTAssertTrue(snapshots.loadValidEvents(now: Date().addingTimeInterval(901)).isEmpty)
        try Data(#"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"current"}}"#.utf8)
            .write(to: transcript)
        XCTAssertEqual(snapshots.loadValidEvents().first?.state, .idle)
    }

    func testClaudeBridgeKeepsMainPromptSeparateFromLateHooksAndSubagents() throws {
        let snapshots = bridgeSnapshots
        let transcript = directoryURL.appendingPathComponent("claude.jsonl")
        func send(_ name: String, _ prompt: String, agent: String? = nil) throws -> AgentHookEvent {
            var event = ["session_id": "chat", "hook_event_name": name, "prompt_id": prompt]
            if name == "UserPromptSubmit" { event["transcript_path"] = transcript.path }
            event["agent_id"] = agent
            try invokeBridge(.claude, event: event)
            return try XCTUnwrap(snapshots.loadValidEvents().first)
        }
        XCTAssertEqual(try send("UserPromptSubmit", "A").state, .active)
        XCTAssertEqual(try send("Interrupt", "A").state, .idle)
        XCTAssertEqual(try send("PostToolUse", "A").state, .idle)
        XCTAssertEqual(try send("UserPromptSubmit", "B").state, .active)
        XCTAssertEqual(try send("Interrupt", "A").state, .active)
        XCTAssertEqual(try send("PreToolUse", "child", agent: "worker").turnID, "B")
        XCTAssertEqual(try send("PostToolUse", "B").transcriptPath, transcript.path)
        try Data(#"{"type":"assistant","sessionId":"chat","timestamp":"2099-01-01T00:00:00.000Z","message":{"stop_reason":"end_turn","content":[{"type":"text"}]}}"#.utf8)
            .write(to: transcript)
        XCTAssertEqual(snapshots.loadValidEvents(reloadingFiles: false).first?.state, .idle)
        XCTAssertEqual(try send("PostToolUse", "B").state, .idle)
    }

    func testClaudeTranscriptRejectsPriorTurnAndChildCompletionAndRecognizesInterruption() throws {
        try store.prepareDirectory()
        let transcript = directoryURL.appendingPathComponent("chat.jsonl")
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-30T15:56:00Z"))
        try store.save(AgentHookEvent(
            provider: .claude, sessionID: "chat", turnID: "B", state: .active,
            reason: "PreToolUse", occurredAt: start, transcriptPath: transcript.path
        ))
        let previous = """
        {"type":"assistant","sessionId":"chat","timestamp":"2026-12-30T15:55:59Z","message":{"stop_reason":"end_turn"}}
        {"type":"assistant","sessionId":"chat","isSidechain":true,"timestamp":"2026-12-30T15:56:02Z","message":{"stop_reason":"end_turn"}}
        """
        try Data(previous.utf8).write(to: transcript)
        XCTAssertEqual(store.loadValidEvents(now: start).first?.state, .active)
        let tool = #"{"type":"assistant","sessionId":"chat","timestamp":"2026-12-30T15:56:03Z","message":{"stop_reason":"tool_use"}}"#
        try Data(tool.utf8).write(to: transcript)
        XCTAssertEqual(store.loadValidEvents(now: start, reloadingFiles: false).first?.state, .active)
        let interrupted = """
        {"type":"user","sessionId":"chat","promptId":"B","timestamp":"2026-12-30T15:56:04.000Z","rowSource":"harness","interruptedMessageId":"msg1"}
        {"type":"cost-state"}
        """
        try Data(interrupted.utf8).write(to: transcript)
        XCTAssertEqual(store.loadValidEvents(now: start, reloadingFiles: false).first?.state, .idle)
    }

    func testCodexTranscriptOnlyEndsMatchingTurnsAndRefreshesWithoutAnotherHook() throws {
        try store.prepareDirectory()
        let transcript = directoryURL.appendingPathComponent("rollout.jsonl")
        let initial = """
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"current"}}
        \(String(repeating: "あ", count: 24_000))
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"previous"}}
        {"type":"response_item","payload":{"type":"turn_aborted","turn_id":"current"}}
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"current"}}
        """
        try Data(initial.utf8).write(to: transcript)
        try store.save(AgentHookEvent(
            provider: .codex, sessionID: "conversation", turnID: "current",
            state: .active, reason: "PreToolUse", transcriptPath: transcript.path
        ))
        XCTAssertEqual(store.loadValidEvents().first?.state, .active)
        let updated = initial + "\n" + """
        {"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"current"}}
        {"type":"event_msg","payload":{"type":"token_count"}}
        """
        try Data(updated.utf8).write(to: transcript)
        XCTAssertTrue(store.loadValidEvents(reloadingFiles: false, enabledProviders: [.claude]).isEmpty)
        XCTAssertEqual(store.loadValidEvents(reloadingFiles: false).first?.reason, "TranscriptEnd")
        try store.save(AgentHookEvent(
            provider: .codex, sessionID: "conversation", turnID: "next",
            state: .active, reason: "UserPromptSubmit", transcriptPath: transcript.path
        ))
        XCTAssertEqual(store.loadValidEvents().first?.state, .active)
    }

    func testRemoveByProviderAndSessionID() throws {
        let event = AgentHookEvent(provider: .claude, sessionID: "to-remove", state: .active, reason: "start")
        try store.save(event)
        XCTAssertEqual(store.loadValidEvents().count, 1)

        store.remove(provider: .claude, sessionID: "to-remove")
        XCTAssertTrue(store.loadValidEvents().isEmpty)
    }

    func testCachedSnapshotDetectsSameSizeInPlaceRewriteWithUnchangedTimestamp() throws {
        let event = AgentHookEvent(provider: .codex, sessionID: "cached", state: .active, reason: "first")
        let url = try store.save(event)
        XCTAssertEqual(store.loadValidEvents().first?.reason, "first")
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let original = try String(contentsOf: url, encoding: .utf8)
        let rewritten = original.replacingOccurrences(of: "first", with: "other")
        try Data(rewritten.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: attributes[.modificationDate]!], ofItemAtPath: url.path)
        XCTAssertEqual(store.loadValidEvents().first?.reason, "other")

        try FileManager.default.removeItem(at: url)
        XCTAssertTrue(store.loadValidEvents().isEmpty)
    }

    func testCachedActiveSnapshotStillExpiresWithoutFileChanges() throws {
        let now = Date()
        try store.save(AgentHookEvent(provider: .codex, sessionID: "cached-expiry", state: .active, reason: "start", occurredAt: now))
        XCTAssertEqual(store.loadValidEvents(now: now).count, 1)
        XCTAssertTrue(store.loadValidEvents(now: now.addingTimeInterval(AgentSessionStore.orphanSessionTTL + 1), reloadingFiles: false).isEmpty)
    }

    @MainActor
    func testFilesystemNotificationsRefreshSessionsAndStopDiscardsPendingResults() async throws {
        let monitor = AgentEventMonitor(store: store, startsAutomatically: false)
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }
        try await Task.sleep(for: .milliseconds(300))
        let otherProcessStore = AgentSessionStore(directoryURL: directoryURL)
        try otherProcessStore.save(AgentHookEvent(provider: .codex, sessionID: "notification", state: .active, reason: "start"))
        let deadline = Date().addingTimeInterval(3)
        while !monitor.hasActiveSession, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(monitor.hasActiveSession)
        try otherProcessStore.save(AgentHookEvent(provider: .codex, sessionID: "notification", state: .idle, reason: "Stop"))
        let stopDeadline = Date().addingTimeInterval(2)
        while monitor.hasActiveSession, Date() < stopDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(monitor.hasActiveSession)
        try otherProcessStore.save(AgentHookEvent(provider: .codex, sessionID: "notification", state: .active, reason: "start"))
        monitor.reloadNow()
        monitor.stopMonitoring()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(monitor.hasActiveSession)
        XCTAssertEqual(monitor.activeSessionCount, 0)
    }

    func testInvalidReplacementDoesNotResurrectCachedActivity() throws {
        let url = try store.save(AgentHookEvent(provider: .codex, sessionID: "invalidated", state: .active, reason: "start"))
        XCTAssertEqual(store.loadValidEvents().count, 1)
        try Data("invalid json".utf8).write(to: url, options: .atomic)
        XCTAssertTrue(store.loadValidEvents().isEmpty)
        XCTAssertTrue(store.loadValidEvents(reloadingFiles: false).isEmpty)
    }

    func testIncrementalStopPreservesOtherRunningSessions() throws {
        for id in ["first", "second"] {
            try store.save(AgentHookEvent(provider: .codex, sessionID: id, state: .active, reason: "UserPromptSubmit"))
        }
        XCTAssertEqual(store.loadValidEvents(openSessionsOnly: true).count, 2)
        let stopped = try store.save(AgentHookEvent(provider: .codex, sessionID: "first", state: .idle, reason: "Stop"))
        let remaining = store.loadValidEvents(
            reloadingFiles: false, changedFiles: [stopped.lastPathComponent], openSessionsOnly: true
        )
        XCTAssertEqual(remaining.map(\.sessionID), ["second"])
    }

    func testRecoveryScanFindsResumedSessionAfterMissedNotification() throws {
        let start = Date()
        let url = try store.save(AgentHookEvent(provider: .codex, sessionID: "resume", state: .idle,
                                                reason: "Stop", occurredAt: start))
        let modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]
        XCTAssertTrue(store.loadValidEvents(openSessionsOnly: true).isEmpty)
        try store.save(AgentHookEvent(provider: .codex, sessionID: "resume", state: .active,
                                      reason: "Go", occurredAt: start.addingTimeInterval(1)))
        try FileManager.default.setAttributes([.modificationDate: XCTUnwrap(modified)], ofItemAtPath: url.path)
        XCTAssertEqual(store.loadValidEvents(openSessionsOnly: true).map(\.sessionID), ["resume"])
        try FileManager.default.removeItem(at: url)
        XCTAssertTrue(store.loadValidEvents(openSessionsOnly: true).isEmpty)
    }

    func testTranscriptlessCodexRequiresMatchingLoopExitOnSharedServer() throws {
        try store.prepareDirectory()
        let database = directoryURL.appendingPathComponent("logs.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let turn = UUID().uuidString
        let process = "pid:\(getpid()):server"
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE logs (ts INTEGER, ts_nanos INTEGER, process_uuid TEXT, thread_id TEXT,
                               target TEXT, feedback_log_body TEXT);
            INSERT INTO logs VALUES
            (100, 0, '\(process)', 'a', 'codex_core::tools::parallel',
             'session_loop{thread_id=a}:submission_dispatch{otel.name="op.dispatch.turn_input" submission.id="\(turn)" codex.op="turn_input"}'),
            (101, 0, '\(process)', 'b', 'codex_core::session::handlers', 'session_loop{thread_id=b}: Agent loop exited'),
            (102, 0, '\(process)-other', 'a', 'codex_core::session::handlers', 'session_loop{thread_id=a}: Agent loop exited');
            """, nil, nil, nil), SQLITE_OK)
        let sessions = AgentSessionStore(directoryURL: directoryURL, codexLogURL: database)
        let start = Date(timeIntervalSince1970: 100)
        for id in [turn, UUID().uuidString] {
            try sessions.save(AgentHookEvent(provider: .codex, sessionID: id, turnID: id, state: .active,
                                            reason: "PreToolUse", occurredAt: start, sourcePID: getpid()))
        }
        let cutoff = start.addingTimeInterval(900)
        XCTAssertEqual(sessions.loadValidEvents(now: cutoff, openSessionsOnly: true).count, 2)
        XCTAssertEqual(sqlite3_exec(db, """
            INSERT INTO logs VALUES (1001, 0, '\(process)', 'a', 'codex_core::session::handlers',
                                     'session_loop{thread_id=a}: Agent loop exited');
            """, nil, nil, nil), SQLITE_OK)
        let events = sessions.loadValidEvents(now: cutoff.addingTimeInterval(60), reloadingFiles: false)
        XCTAssertEqual(events.first { $0.turnID == turn }?.state, .idle)
        XCTAssertEqual(events.first { $0.turnID != turn }?.state, .active)
        XCTAssertEqual(store.loadValidEvents().first { $0.turnID == turn }?.state, .idle)
    }

    func testOpenCodeRecoversMissedCompletionFromMatchingDatabaseRow() throws {
        try store.prepareDirectory()
        let database = directoryURL.appendingPathComponent("opencode.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE session_v2 (id TEXT PRIMARY KEY, time_idle INTEGER, idle_outcome TEXT);
            INSERT INTO session_v2 VALUES ('running', 99000, 'succeeded'), ('other', 101000, 'failed');
            """, nil, nil, nil), SQLITE_OK)
        let sessions = AgentSessionStore(directoryURL: directoryURL, openCodeDatabaseURL: database)
        let start = Date(timeIntervalSince1970: 100)
        try sessions.save(AgentHookEvent(provider: .openCode, sessionID: "running", state: .active,
                                         reason: "session.execution.started", occurredAt: start))
        XCTAssertEqual(sessions.loadValidEvents(now: start).first?.state, .active)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE session_v2 SET time_idle=102000, idle_outcome='interrupted' WHERE id='running'",
                                    nil, nil, nil), SQLITE_OK)
        let now = start.addingTimeInterval(2)
        XCTAssertTrue(sessions.loadValidEvents(now: now, reloadingFiles: false, enabledProviders: [.claude]).isEmpty)
        XCTAssertEqual(sessions.loadValidEvents(now: now, reloadingFiles: false).first?.state, .idle)
        try sessions.save(AgentHookEvent(provider: .openCode, sessionID: "running", state: .active,
                                         reason: "session.execution.started", occurredAt: start.addingTimeInterval(3)))
        XCTAssertEqual(sessions.loadValidEvents(now: start.addingTimeInterval(4)).first?.state, .active)
    }

    func testAntigravityToolFailureIsNotTheEndAndLateResultCannotRestart() throws {
        let snapshots = bridgeSnapshots
        let transcript = directoryURL.appendingPathComponent("transcript.jsonl")
        func send(_ name: String) throws {
            try invokeBridge(.antigravity, event: ["conversationId": "agy", "hookEventName": name,
                                                   "transcriptPath": transcript.path])
        }
        try send("PreInvocation")
        try Data(#"{"type":"GENERIC","status":"ERROR"}"#.utf8).write(to: transcript)
        XCTAssertEqual(snapshots.loadValidEvents().first?.state, .active)
        try Data(#"{"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[]}"#.utf8).write(to: transcript)
        XCTAssertEqual(snapshots.loadValidEvents(reloadingFiles: false).first?.state, .idle)
        try send("PostToolUse")
        XCTAssertEqual(snapshots.loadValidEvents().first?.state, .idle)
    }

    func testAntigravityTranscriptRecoveryHandlesMissedStopAndPreservesActiveTools() throws {
        try store.prepareDirectory()
        let now = Date()
        let past = now.addingTimeInterval(-1.1)

        // 1. Final PLANNER_RESPONSE (DONE, no tool_calls) immediately recovers missed Stop.
        let finishedTranscript = directoryURL.appendingPathComponent("finished-transcript.jsonl")
        let finishedLine = """
        {"step_index":0,"type":"USER_INPUT","status":"DONE"}
        {"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE"}
        """
        try Data(finishedLine.utf8).write(to: finishedTranscript)
        try FileManager.default.setAttributes([.modificationDate: past.addingTimeInterval(1)], ofItemAtPath: finishedTranscript.path)

        // 2. PLANNER_RESPONSE with tool_calls keeps long-running tool active past grace.
        let activeToolTranscript = directoryURL.appendingPathComponent("active-tool-transcript.jsonl")
        let activeToolLine = """
        {"step_index":0,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"run_command"}]}
        """
        try Data(activeToolLine.utf8).write(to: activeToolTranscript)
        try FileManager.default.setAttributes([.modificationDate: past.addingTimeInterval(1)], ofItemAtPath: activeToolTranscript.path)

        // 3. Canceled transcript step immediately recovers missed Stop.
        let canceledTranscript = directoryURL.appendingPathComponent("canceled-transcript.jsonl")
        let canceledLine = """
        {"step_index":0,"type":"USER_INPUT","status":"DONE"}
        {"step_index":1,"type":"PLANNER_RESPONSE","status":"CANCELED","tool_calls":[{"name":"run_command"}]}
        """
        try Data(canceledLine.utf8).write(to: canceledTranscript)
        try FileManager.default.setAttributes([.modificationDate: past.addingTimeInterval(1)], ofItemAtPath: canceledTranscript.path)

        // 4. The first transcript write can lag the hook. Absence alone is inconclusive.
        let missingTranscript = directoryURL.appendingPathComponent("missing-transcript.jsonl")

        try store.save(AgentHookEvent(
            provider: .antigravity, sessionID: "finished-missed-stop", state: .active,
            reason: "PreInvocation", occurredAt: past, transcriptPath: finishedTranscript.path
        ))
        try store.save(AgentHookEvent(
            provider: .antigravity, sessionID: "canceled-missed-stop", state: .active,
            reason: "PreInvocation", occurredAt: past, transcriptPath: canceledTranscript.path
        ))
        try store.save(AgentHookEvent(
            provider: .antigravity, sessionID: "running-tool", state: .active,
            reason: "PreInvocation", occurredAt: past, transcriptPath: activeToolTranscript.path
        ))
        try store.save(AgentHookEvent(
            provider: .antigravity, sessionID: "not-created-yet", state: .active,
            reason: "PreInvocation", occurredAt: past, transcriptPath: missingTranscript.path
        ))
        try store.save(AgentHookEvent(
            provider: .antigravity, sessionID: "new-turn", state: .active,
            reason: "PreInvocation", occurredAt: now, transcriptPath: finishedTranscript.path
        ))

        let events = store.loadValidEvents(now: now)
        XCTAssertEqual(Set(events.filter { $0.state == .active }.map(\.sessionID)),
                       ["running-tool", "new-turn", "not-created-yet"])
        XCTAssertEqual(Set(events.filter { $0.state == .idle }.map(\.sessionID)),
                       ["finished-missed-stop", "canceled-missed-stop"])
    }

    func testAntigravityTranscriptRecoveryHandlesMultibyteUTF8SeekBoundary() throws {
        try store.prepareDirectory()
        let now = Date()
        let past = now.addingTimeInterval(-1.1)

        // Try 0, 1, and 2 bytes of ASCII padding so at least one case lands
        // inside a 3-byte Japanese UTF-8 character at fileSize - 64 KiB.
        for padding in 0..<3 {
            let transcript = directoryURL.appendingPathComponent("multibyte-\(padding).jsonl")
            let japaneseChunk = String(repeating: "あ", count: 25_000) // 75,000 bytes
            let contents = """
            {"step_index":0,"type":"USER_INPUT","status":"DONE","content":"\(String(repeating: "a", count: padding))\(japaneseChunk)"}
            {"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE"}
            """
            try Data(contents.utf8).write(to: transcript)
            try FileManager.default.setAttributes([.modificationDate: past.addingTimeInterval(1)], ofItemAtPath: transcript.path)

            let sessionID = "multibyte-finished-\(padding)"
            try store.save(AgentHookEvent(
                provider: .antigravity, sessionID: sessionID, state: .active,
                reason: "PreInvocation", occurredAt: past, transcriptPath: transcript.path
            ))
        }

        let events = store.loadValidEvents(now: now)
        XCTAssertEqual(events.map(\.state), [.idle, .idle, .idle])
    }

    func testDisabledAntigravityDoesNotConsumeTranscriptAndOldDoneCannotEndANewTurn() throws {
        try store.prepareDirectory()
        let transcript = directoryURL.appendingPathComponent("conversation.jsonl")
        let now = Date()
        try Data(#"{"type":"PLANNER_RESPONSE","status":"DONE"}"#.utf8).write(to: transcript)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: transcript.path)
        let file = try store.save(AgentHookEvent(
            provider: .antigravity, sessionID: "turns", state: .active, reason: "PreInvocation",
            occurredAt: now.addingTimeInterval(-120), transcriptPath: transcript.path
        ))
        XCTAssertTrue(store.loadValidEvents(now: now, enabledProviders: [.codex]).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(store.loadValidEvents(now: now, enabledProviders: [.antigravity]).first?.state, .idle)
        try store.save(AgentHookEvent(
            provider: .antigravity, sessionID: "turns", state: .active, reason: "PreInvocation",
            occurredAt: now.addingTimeInterval(-30), transcriptPath: transcript.path
        ))
        XCTAssertEqual(store.loadValidEvents(now: now).map(\.sessionID), ["turns"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor
    func testClaudeInterruptHookPreservesOtherHandlersAndExistingLinks() throws {
        let command = directoryURL.appendingPathComponent(".local/bin/claude")
        let binary = directoryURL.appendingPathComponent("versions/2.1.335")
        try FileManager.default.createDirectory(at: command.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try FileManager.default.createSymbolicLink(at: command, withDestinationURL: binary)
        let manager = HookIntegrationManager(homeURL: directoryURL)
        let file = directoryURL.appendingPathComponent(".claude/settings.json")
        try manager.mergeHookConfiguration(for: .claude, bridgeURL: manager.bridgeDestinationURL)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var hooks = try XCTUnwrap(json["hooks"] as? [String: Any])
        XCTAssertNotNil(hooks["Interrupt"])
        let other = [["hooks": [["type": "command", "command": "other-tool"]]]]
        hooks["Interrupt"] = other
        json["hooks"] = hooks
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        XCTAssertTrue(manager.configurationMatchesInstallation(for: .claude))
        try manager.mergeHookConfiguration(for: .claude, bridgeURL: manager.bridgeDestinationURL)
        try manager.removeOwnedHooks(for: .claude)
        let remaining = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual((remaining["hooks"] as? NSDictionary)?["Interrupt"] as? NSArray, other as NSArray)
    }

    @MainActor
    func testFailedRewritePreservesCurrentDotfileAndSymlink() throws {
        final class WriteFailure: FileManager, @unchecked Sendable {
            override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        let file = directoryURL.appendingPathComponent(".claude/settings.json")
        let target = directoryURL.appendingPathComponent("dotfiles.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        let backup = file.appendingPathExtension("awake-backup")
        let old = Data(#"{"theme":"old"}"#.utf8)
        let current = Data(#"{"theme":"recent"}"#.utf8)
        try old.write(to: backup)
        try current.write(to: target)
        let failing = HookIntegrationManager(fileManager: WriteFailure(), homeURL: directoryURL)
        XCTAssertThrowsError(try failing.mergeHookConfiguration(for: .claude, bridgeURL: failing.bridgeDestinationURL))
        XCTAssertEqual(try Data(contentsOf: file), current)
        XCTAssertEqual(try Data(contentsOf: backup), old)
        let manager = HookIntegrationManager(homeURL: directoryURL)
        try manager.mergeHookConfiguration(for: .claude, bridgeURL: manager.bridgeDestinationURL)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: file.path), target.path)
        let updated = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: target)) as? [String: Any])
        XCTAssertEqual(updated["theme"] as? String, "recent")
        XCTAssertTrue(manager.configurationMatchesInstallation(for: .claude))
        XCTAssertEqual(try Data(contentsOf: backup), old)
    }

    @MainActor
    func testHookRepairsRequireTerminalEventsAndPreserveOtherCommands() throws {
        let manager = HookIntegrationManager(homeURL: directoryURL)
        let file = directoryURL.appendingPathComponent(".codex/hooks.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let commands = ["other-tool --owner pmgwork.awake-extra", "other-tool --owner pmgwork.awake",
                        "'/old/Awake/bin/AwakeHookBridge' --provider codex --owner pmgwork.awake-extra"]
        let handlers = commands.map { ["type": "command", "command": $0] }
        let other = ["hooks": ["Stop": [["hooks": handlers]]]]
        try JSONSerialization.data(withJSONObject: other).write(to: file)
        manager.refreshStatuses()
        XCTAssertEqual(manager.status(for: .codex), .unlinked)
        try manager.mergeHookConfiguration(for: .codex, bridgeURL: manager.bridgeDestinationURL)
        XCTAssertTrue(manager.configurationMatchesInstallation(for: .codex))
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var hooks = try XCTUnwrap(root["hooks"] as? [String: Any])
        hooks.removeValue(forKey: "SessionEnd")
        root["hooks"] = hooks
        try JSONSerialization.data(withJSONObject: root).write(to: file)
        XCTAssertFalse(manager.configurationMatchesInstallation(for: .codex))
        manager.refreshStatuses()
        XCTAssertEqual(manager.status(for: .codex), .needsRepair)
        try manager.mergeHookConfiguration(for: .codex, bridgeURL: manager.bridgeDestinationURL)
        try manager.removeOwnedHooks(for: .codex)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary, other as NSDictionary)
    }

    @MainActor
    func testHookIntegrationManagerDetectsAntigravityDesktopApp() throws {
        let tempHome = directoryURL.appendingPathComponent("home", isDirectory: true)
        let appsDir = directoryURL.appendingPathComponent("Applications", isDirectory: true)
        let trashApp = directoryURL.appendingPathComponent(".Trash/Antigravity.app", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trashApp, withIntermediateDirectories: true)

        let managerWithoutApp = HookIntegrationManager(
            homeURL: tempHome,
            applicationSearchDirectories: [appsDir],
            applicationURLForBundleIdentifier: { _ in trashApp }
        )
        XCTAssertFalse(managerWithoutApp.isToolInstalled(.antigravity))

        let installedApp = appsDir.appendingPathComponent("Antigravity.app", isDirectory: true)
        try FileManager.default.createDirectory(at: installedApp, withIntermediateDirectories: true)
        let managerWithAppFolder = HookIntegrationManager(
            homeURL: tempHome,
            applicationSearchDirectories: [appsDir],
            applicationURLForBundleIdentifier: { _ in nil }
        )
        XCTAssertTrue(managerWithAppFolder.isToolInstalled(.antigravity))

        let customLocationApp = directoryURL.appendingPathComponent("Custom/Antigravity.app", isDirectory: true)
        try FileManager.default.createDirectory(at: customLocationApp, withIntermediateDirectories: true)
        let managerWithBundleID = HookIntegrationManager(
            homeURL: tempHome,
            applicationSearchDirectories: [],
            applicationURLForBundleIdentifier: { $0 == "com.google.antigravity" ? customLocationApp : nil }
        )
        XCTAssertTrue(managerWithBundleID.isToolInstalled(.antigravity))
    }

    @MainActor
    func testOpenCodeNeedsRepairWhenHigherPrecedenceJSONCLacksEntry() throws {
        let tempHome = directoryURL.appendingPathComponent("opencode-home", isDirectory: true)
        let configDir = tempHome.appendingPathComponent(".config/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)

        let pluginDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Awake/integrations/opencode", isDirectory: true)
        let jsonConfig = configDir.appendingPathComponent("opencode.json")
        let jsoncConfig = configDir.appendingPathComponent("opencode.jsonc")
        let entry = """
        {"plugin":["\(pluginDir.absoluteString)"]}
        """
        try Data(entry.utf8).write(to: jsonConfig)
        try Data("{\"theme\":\"dark\"}\n".utf8).write(to: jsoncConfig)

        let manager = HookIntegrationManager(
            homeURL: tempHome,
            applicationSearchDirectories: [],
            applicationURLForBundleIdentifier: { _ in nil }
        )
        XCTAssertEqual(manager.status(for: .openCode), .needsRepair)
    }
}
