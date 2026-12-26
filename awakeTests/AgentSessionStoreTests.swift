import XCTest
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

    func testOlderEventCannotReplaceNewerSessionState() throws {
        let now = Date()
        let newer = AgentHookEvent(
            provider: .codex,
            sessionID: "session-1",
            state: .idle,
            reason: "Stop",
            occurredAt: now
        )
        let older = AgentHookEvent(
            provider: .codex,
            sessionID: "session-1",
            state: .active,
            reason: "UserPromptSubmit",
            occurredAt: now.addingTimeInterval(-100)
        )

        try store.save(newer)
        try store.save(older)

        let events = store.loadValidEvents(cleaningInvalidFiles: false)
        XCTAssertEqual(events.map(\.sessionID), ["session-1"])
        XCTAssertEqual(events.map(\.state), [.idle])
        XCTAssertEqual(events.map(\.reason), ["Stop"])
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
        XCTAssertEqual(reopened.loadValidEvents().map(\.state), [.idle])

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

        let events = store.loadValidEvents(now: now)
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

    func testRepeatedPollsOfAccumulatedTerminalSessions() throws {
        for index in 0..<777 {
            try store.save(AgentHookEvent(provider: .codex, sessionID: "history-\(index)", state: .idle, reason: "stop"))
        }
        XCTAssertEqual(store.loadValidEvents().count, 777)
        let started = Date()
        for _ in 0..<20 {
            XCTAssertEqual(store.loadValidEvents(reloadingFiles: false).count, 777)
        }
        print("Awake cached poll, 777 sessions: \(Date().timeIntervalSince(started) / 20) seconds/poll")
    }

    func testAntigravityTranscriptRecoveryHandlesMissedStopAndPreservesActiveTools() throws {
        try store.prepareDirectory()
        let now = Date()
        let past = now.addingTimeInterval(-(AgentSessionStore.antigravityTranscriptCheckGrace + 5))

        // 1. Final PLANNER_RESPONSE (DONE, no tool_calls) after grace recovers missed Stop.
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

        // 3. Canceled transcript step after grace recovers missed Stop.
        let canceledTranscript = directoryURL.appendingPathComponent("canceled-transcript.jsonl")
        let canceledLine = """
        {"step_index":0,"type":"USER_INPUT","status":"DONE"}
        {"step_index":1,"type":"PLANNER_RESPONSE","status":"CANCELED","tool_calls":[{"name":"run_command"}]}
        """
        try Data(canceledLine.utf8).write(to: canceledTranscript)
        try FileManager.default.setAttributes([.modificationDate: past.addingTimeInterval(1)], ofItemAtPath: canceledTranscript.path)

        // 4. Deleted transcript after grace is dropped.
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
            provider: .antigravity, sessionID: "deleted-conversation", state: .active,
            reason: "PreInvocation", occurredAt: past, transcriptPath: missingTranscript.path
        ))
        try store.save(AgentHookEvent(
            provider: .antigravity, sessionID: "fresh-before-grace", state: .active,
            reason: "PreInvocation", occurredAt: now, transcriptPath: finishedTranscript.path
        ))

        let events = store.loadValidEvents(now: now)
        XCTAssertEqual(Set(events.map(\.sessionID)), ["running-tool", "fresh-before-grace"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(provider: .antigravity, sessionID: "finished-missed-stop").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(provider: .antigravity, sessionID: "canceled-missed-stop").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL(provider: .antigravity, sessionID: "deleted-conversation").path))
    }

    func testAntigravityTranscriptRecoveryHandlesMultibyteUTF8SeekBoundary() throws {
        try store.prepareDirectory()
        let now = Date()
        let past = now.addingTimeInterval(-(AgentSessionStore.antigravityTranscriptCheckGrace + 5))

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
        XCTAssertTrue(events.isEmpty)
        for padding in 0..<3 {
            let url = store.fileURL(provider: .antigravity, sessionID: "multibyte-finished-\(padding)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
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
        XCTAssertTrue(store.loadValidEvents(now: now, enabledProviders: [.antigravity]).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try store.save(AgentHookEvent(
            provider: .antigravity, sessionID: "turns", state: .active, reason: "PreInvocation",
            occurredAt: now.addingTimeInterval(-30), transcriptPath: transcript.path
        ))
        XCTAssertEqual(store.loadValidEvents(now: now).map(\.sessionID), ["turns"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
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
