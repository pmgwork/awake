import XCTest
@testable import awake

final class LowPowerModeStateTests: XCTestCase {
    func testParsesBatteryAndACSections() {
        let output = """
        Battery Power:
         lowpowermode         1
         standby              1
         Sleep On Power Button 1
         displaysleep         2
        AC Power:
         lowpowermode         0
         displaysleep         10
        """
        XCTAssertEqual(
            LowPowerModeState.parse(pmsetCustomOutput: output),
            LowPowerModeState(key: "lowpowermode", battery: 1, ac: 0)
        )
    }

    func testParsesPowerModeOnMacsWithHighPowerMode() {
        let output = """
        Battery Power:
         powermode            0
        AC Power:
         powermode            2
        """
        XCTAssertEqual(
            LowPowerModeState.parse(pmsetCustomOutput: output),
            LowPowerModeState(key: "powermode", battery: 0, ac: 2)
        )
    }

    func testMissingSettingIsUnavailable() {
        XCTAssertNil(LowPowerModeState.parse(pmsetCustomOutput: "AC Power:\n displaysleep 10\n"))
        XCTAssertNil(LowPowerModeState.parse(pmsetCustomOutput: ""))
    }

    func testHelperArgumentsLeaveMissingSourcesUnchanged() {
        XCTAssertEqual(
            LowPowerModeState(key: "lowpowermode", battery: nil, ac: 0).helperArguments,
            ["lowpowermode", "-", "0"]
        )
        XCTAssertEqual(
            LowPowerModeState(key: "lowpowermode", battery: 1, ac: 0).holdHelperArguments,
            ["lowpowermode", "-", "0"]
        )
        XCTAssertEqual(
            LowPowerModeState(key: "powermode", battery: 0, ac: 2).holdHelperArguments,
            ["powermode", "0", "2"]
        )
    }

    func testRestorationKeepsChangesTheUserMade() {
        let saved = LowPowerModeState(key: "lowpowermode", battery: 0, ac: 0)
        XCTAssertEqual(
            saved.restoration(from: LowPowerModeState(key: "lowpowermode", battery: 1, ac: 1)),
            saved
        )
        // The user turned AC off again themselves: only battery is restored.
        XCTAssertEqual(
            saved.restoration(from: LowPowerModeState(key: "lowpowermode", battery: 1, ac: 0)),
            LowPowerModeState(key: "lowpowermode", battery: 0, ac: nil)
        )
        XCTAssertNil(saved.restoration(from: saved))
        // A source that was already in Low Power Mode needs nothing.
        XCTAssertNil(
            LowPowerModeState(key: "lowpowermode", battery: 1, ac: nil)
                .restoration(from: LowPowerModeState(key: "lowpowermode", battery: 1, ac: nil))
        )
    }
}

@MainActor
final class LowPowerModeManagerTests: XCTestCase {
    private var directory: URL!
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "pmgwork.awake.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suiteName)
    }

    private var invocations: URL { directory.appendingPathComponent("invocations") }
    private var stopped: URL { directory.appendingPathComponent("stopped") }
    private var failSet: URL { directory.appendingPathComponent("fail-set") }

    /// Records each invocation. Normally it holds until stdin closes.
    private func makeHelper(exitAfterReady: Bool = false) throws -> URL {
        let script = directory.appendingPathComponent("helper")
        try """
        #!/bin/sh
        echo "$*" >> '\(invocations.path)'
        test "$1" = "set-lowpower" && test -e '\(failSet.path)' && exit 9
        test "$1" = "hold-lowpower" || exit 0
        echo ready
        \(exitAfterReady ? "exit 0" : "")
        read line
        touch '\(stopped.path)'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }

    private func recordedInvocations() -> [String] {
        ((try? String(contentsOf: invocations, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testHoldsLowPowerModeAndRestoresOnStop() async throws {
        let manager = LowPowerModeManager(
            helperURL: try makeHelper(),
            helperCheck: { true },
            readState: { LowPowerModeState(key: "lowpowermode", battery: 0, ac: 0) },
            defaults: defaults
        )
        manager.update(requested: true)
        try await waitUntil { recordedInvocations().count == 1 }
        XCTAssertEqual(recordedInvocations(), ["hold-lowpower lowpowermode 0 0"])

        manager.update(requested: false)
        try await waitUntil { FileManager.default.fileExists(atPath: stopped.path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: stopped.path))
        let safeToRemove = await manager.prepareForHelperRemoval()
        XCTAssertTrue(safeToRemove)
        XCTAssertNil(manager.lastError)
    }

    func testAlreadyInLowPowerModeDoesNotLaunchHelper() async throws {
        let manager = LowPowerModeManager(
            helperURL: try makeHelper(),
            helperCheck: { true },
            readState: { LowPowerModeState(key: "lowpowermode", battery: 1, ac: 1) },
            defaults: defaults
        )
        manager.update(requested: true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(recordedInvocations(), [])
        XCTAssertNil(manager.lastError)
    }

    func testMissingHelperReportsError() async throws {
        let manager = LowPowerModeManager(
            helperURL: URL(fileURLWithPath: "/does-not-exist"),
            helperCheck: { false },
            readState: { LowPowerModeState(key: "lowpowermode", battery: 0, ac: 0) },
            defaults: defaults
        )
        manager.update(requested: true)
        try await waitUntil { manager.lastError != nil }
        XCTAssertEqual(
            manager.lastError,
            L10n.string("Install or update the helper in Permissions to use Low Power Mode with the lid closed.")
        )
        manager.update(requested: false)
        XCTAssertNil(manager.lastError)
    }

    func testRestoresSavedSettingLeftByAnEarlierSession() async throws {
        let saved = LowPowerModeState(key: "lowpowermode", battery: 0, ac: 0)
        defaults.set(try JSONEncoder().encode(saved), forKey: "pmgwork.awake.lowPowerModeSavedState")
        let manager = LowPowerModeManager(
            helperURL: try makeHelper(),
            helperCheck: { true },
            readState: { LowPowerModeState(key: "lowpowermode", battery: 1, ac: 0) },
            defaults: defaults
        )
        await manager.restoreSavedStateIfNeeded()
        XCTAssertEqual(recordedInvocations(), ["set-lowpower lowpowermode 0 -"])
        XCTAssertNil(defaults.data(forKey: "pmgwork.awake.lowPowerModeSavedState"))
    }

    func testFailedRestorationKeepsOriginalSettingForNextSession() async throws {
        let original = LowPowerModeState(key: "powermode", battery: 0, ac: 0)
        defaults.set(try JSONEncoder().encode(original), forKey: "pmgwork.awake.lowPowerModeSavedState")
        FileManager.default.createFile(atPath: failSet.path, contents: nil)
        // Only the battery still has the Low Power Mode Awake turned on; the
        // user has since switched AC to High Power Mode.
        let manager = LowPowerModeManager(
            helperURL: try makeHelper(),
            helperCheck: { true },
            readState: { LowPowerModeState(key: "powermode", battery: 1, ac: 2) },
            defaults: defaults
        )
        manager.update(requested: true)
        try await waitUntil { recordedInvocations().count == 2 }
        // The new session restores the original battery setting, not the
        // Low Power Mode left behind, and keeps the user's AC choice.
        XCTAssertEqual(recordedInvocations(), ["set-lowpower powermode 0 -", "hold-lowpower powermode 0 2"])
        XCTAssertEqual(
            defaults.data(forKey: "pmgwork.awake.lowPowerModeSavedState")
                .flatMap { try? JSONDecoder().decode(LowPowerModeState.self, from: $0) },
            LowPowerModeState(key: "powermode", battery: 0, ac: 2)
        )
        manager.update(requested: false)
        try await waitUntil { FileManager.default.fileExists(atPath: stopped.path) }
    }

    func testSavedSettingIsDroppedWhenAlreadyRestored() async throws {
        let saved = LowPowerModeState(key: "lowpowermode", battery: 0, ac: 0)
        defaults.set(try JSONEncoder().encode(saved), forKey: "pmgwork.awake.lowPowerModeSavedState")
        let manager = LowPowerModeManager(
            helperURL: try makeHelper(),
            helperCheck: { true },
            readState: { saved },
            defaults: defaults
        )
        await manager.restoreSavedStateIfNeeded()
        XCTAssertEqual(recordedInvocations(), [])
        XCTAssertNil(defaults.data(forKey: "pmgwork.awake.lowPowerModeSavedState"))
    }

    func testStartupRecoveryRestoresOnlyKnownSourcesAndKeepsTheRest() async throws {
        let key = "pmgwork.awake.lowPowerModeSavedState"
        let saved = LowPowerModeState(key: "powermode", battery: 0, ac: 2)
        defaults.set(try JSONEncoder().encode(saved), forKey: key)
        var current: LowPowerModeState?
        let manager = LowPowerModeManager(
            helperURL: try makeHelper(), helperCheck: { true }, readState: { current }, defaults: defaults
        )
        await manager.restoreSavedStateIfNeeded()
        manager.update(requested: false)
        XCTAssertNotNil(manager.lastError)
        current = LowPowerModeState(key: "powermode", battery: nil, ac: 1)
        await manager.restoreSavedStateIfNeeded()
        XCTAssertEqual(recordedInvocations(), ["set-lowpower powermode - 2"])
        let pending = try JSONDecoder().decode(LowPowerModeState.self, from: XCTUnwrap(defaults.data(forKey: key)))
        XCTAssertEqual(pending, LowPowerModeState(key: "powermode", battery: 0, ac: nil))
        current = LowPowerModeState(key: "lowpowermode", battery: 0, ac: 0)
        let unsafe = await manager.prepareForHelperRemoval()
        XCTAssertFalse(unsafe)
        XCTAssertNotNil(manager.lastError)
        current = LowPowerModeState(key: "powermode", battery: 1, ac: 1)
        let safe = await manager.prepareForHelperRemoval()
        XCTAssertTrue(safe)
        XCTAssertNil(manager.lastError)
        XCTAssertEqual(recordedInvocations(), ["set-lowpower powermode - 2", "set-lowpower powermode 0 -"])
    }

    func testUnexpectedCleanExitReportsLostLowPowerMode() async throws {
        let manager = LowPowerModeManager(
            helperURL: try makeHelper(exitAfterReady: true), helperCheck: { true },
            readState: { LowPowerModeState(key: "powermode", battery: 0, ac: 2) }, defaults: defaults
        )
        manager.update(requested: true)
        try await waitUntil { manager.lastError != nil }
        manager.update(requested: true)
        XCTAssertEqual(manager.lastError, L10n.string("Couldn't turn on Low Power Mode."))
        manager.update(requested: false)
        XCTAssertNil(manager.lastError)
    }

    func testUnexpectedCleanExitWithIncompleteReadingKeepsUnverifiedSource() async throws {
        let key = "pmgwork.awake.lowPowerModeSavedState"
        let original = LowPowerModeState(key: "powermode", battery: 0, ac: 2)
        var current = original
        let manager = LowPowerModeManager(
            helperURL: try makeHelper(exitAfterReady: true), helperCheck: { true },
            readState: {
                defer { current.battery = nil }
                return current
            },
            defaults: defaults
        )
        let warning = L10n.string("Couldn't restore the previous Low Power Mode setting.")
        let recovered = expectation(description: "Immediate retry checks the previously missing power source")
        // Polling can miss a completed restoration still being treated as in flight.
        let observation = manager.$lastError.first(where: { $0 == warning }).sink { _ in
            Task { @MainActor in
                manager.update(requested: false)
                XCTAssertEqual(manager.lastError, warning)
                let pending = self.defaults.data(forKey: key)
                    .flatMap { try? JSONDecoder().decode(LowPowerModeState.self, from: $0) }
                XCTAssertEqual(pending, LowPowerModeState(key: "powermode", battery: 0, ac: nil))
                current = original
                let safe = await manager.prepareForHelperRemoval()
                XCTAssertTrue(safe)
                XCTAssertNil(manager.lastError)
                recovered.fulfill()
            }
        }
        manager.update(requested: true)
        await fulfillment(of: [recovered], timeout: 3)
        observation.cancel()
    }

    func testRestartIgnoresPowerReadingFromCancelledRequest() async throws {
        var authorized = false
        var oldReading: CheckedContinuation<LowPowerModeState?, Never>?
        var readCount = 0
        let manager = LowPowerModeManager(
            helperURL: try makeHelper(), helperCheck: { authorized },
            readState: {
                readCount += 1
                if readCount == 1 { return await withCheckedContinuation { oldReading = $0 } }
                return LowPowerModeState(key: "powermode", battery: 1, ac: 1)
            },
            defaults: defaults
        )
        manager.update(requested: true)
        try await waitUntil { manager.lastError != nil }
        authorized = true
        let pending = Task { await manager.retryIfNeeded() }
        try await waitUntil { oldReading != nil }
        let reading = try XCTUnwrap(oldReading)
        manager.update(requested: false)
        manager.update(requested: true)
        try await waitUntil { readCount == 2 }
        reading.resume(returning: LowPowerModeState(key: "powermode", battery: 0, ac: 2))
        await pending.value
        XCTAssertEqual(readCount, 2)
        // The new session already has Low Power Mode on. An outdated
        // reading must not claim ownership of the user's current setting.
        XCTAssertNil(defaults.data(forKey: "pmgwork.awake.lowPowerModeSavedState"))
        _ = await manager.prepareForHelperRemoval()
        XCTAssertTrue(recordedInvocations().isEmpty)
    }

    func testRetryIfNeededStartsPendingRequestAfterHelperBecomesAvailable() async throws {
        var authorized = false
        let manager = LowPowerModeManager(
            helperURL: try makeHelper(),
            helperCheck: { authorized },
            readState: { LowPowerModeState(key: "lowpowermode", battery: 0, ac: 0) },
            defaults: defaults
        )
        manager.update(requested: true)
        try await waitUntil { manager.lastError != nil }
        XCTAssertEqual(recordedInvocations(), [])

        authorized = true
        await manager.retryIfNeeded()
        try await waitUntil { recordedInvocations().count == 1 && manager.lastError == nil }
        XCTAssertEqual(recordedInvocations(), ["hold-lowpower lowpowermode 0 0"])
        XCTAssertNil(manager.lastError)

        manager.update(requested: false)
        try await waitUntil { FileManager.default.fileExists(atPath: stopped.path) }
    }

    func testFailedRestorationWarningSurvivesIdleUpdatesUntilRecovered() async throws {
        let script = directory.appendingPathComponent("fail-restore-helper")
        let recoverable = directory.appendingPathComponent("recoverable")
        try """
        #!/bin/sh
        if [ "$1" = "set-lowpower" ]; then
            test -e '\(recoverable.path)' && exit 0
            exit 9
        fi
        echo ready
        read line
        exit 9
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        var current = LowPowerModeState(key: "lowpowermode", battery: 0, ac: 0)
        let manager = LowPowerModeManager(
            helperURL: script,
            helperCheck: { true },
            readState: { current },
            defaults: defaults
        )
        manager.update(requested: true)
        try await waitUntil { self.defaults.data(forKey: "pmgwork.awake.lowPowerModeSavedState") != nil }
        current = LowPowerModeState(key: "lowpowermode", battery: 1, ac: 1)

        manager.update(requested: false)
        let warning = L10n.string("Couldn't restore the previous Low Power Mode setting.")
        try await waitUntil { manager.lastError == warning }
        try await Task.sleep(for: .milliseconds(100))
        // Repeated idle heartbeats must not clear an unrecovered restoration warning.
        manager.update(requested: false)
        XCTAssertEqual(manager.lastError, warning)

        FileManager.default.createFile(atPath: recoverable.path, contents: nil)
        await manager.restoreSavedStateIfNeeded()
        XCTAssertNil(manager.lastError)
    }
}
