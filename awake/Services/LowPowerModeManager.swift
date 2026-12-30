//
//  LowPowerModeManager.swift
//  Awake
//

import AppKit
import Combine
import Foundation

/// Owns a helper process that turns on Low Power Mode while the lid is closed
/// during a session. The helper restores the previous setting when its stdin
/// closes, on a signal, or when Awake exits. The previous setting is also
/// saved here, so it can be restored on the next launch if the helper could
/// not restore it.
@MainActor
public final class LowPowerModeManager: NSObject, ObservableObject {
    public static let shared = LowPowerModeManager()

    @Published public private(set) var lastError: String?

    private let helperURL: URL
    private let helperCheck: () async -> Bool
    private let readState: () async -> LowPowerModeState?
    private let defaults: UserDefaults

    private var process: Process?
    private var input: Pipe?
    private var requested = false
    /// Set once a request has been handled (held, already in Low Power Mode,
    /// or failed) so the 1 Hz heartbeat does not retry until the next request.
    private var handledRequest = false
    private var startGeneration = 0
    private var retryAfterUnexpectedExit: Date?
    private var isStopping = false
    private var restorationFailed = false
    private var restoreTask: Task<Void, Never>?

    private static let savedStateKey = "pmgwork.awake.lowPowerModeSavedState"

    init(
        helperURL: URL = SMCHelper.shared.closedDisplayHelperURL,
        helperCheck: @escaping () async -> Bool = { await SMCHelper.shared.refreshHelperInstallState() },
        readState: @escaping () async -> LowPowerModeState? = { await LowPowerModeState.readCurrent() },
        defaults: UserDefaults = .standard
    ) {
        self.helperURL = helperURL
        self.helperCheck = helperCheck
        self.readState = readState
        self.defaults = defaults
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(stop), name: NSApplication.willTerminateNotification, object: nil
        )
    }

    public func update(requested: Bool) {
        guard requested else {
            stop()
            return
        }
        if self.requested {
            guard let retryAfterUnexpectedExit, Date() >= retryAfterUnexpectedExit else { return }
        }
        retryAfterUnexpectedExit = nil
        self.requested = true
        handledRequest = false
        Task { await start() }
    }

    /// Re-runs any pending restoration or active request after the helper is
    /// installed or updated.
    public func retryIfNeeded() async {
        guard requested else {
            await restoreSavedStateIfNeeded()
            return
        }
        guard process == nil else { return }
        retryAfterUnexpectedExit = nil
        handledRequest = false
        await start()
    }

    private func start() async {
        // Wait for a previous helper to restore the setting first, including
        // after a rapid stop/start; its termination retries the request.
        guard process == nil else { return }
        await restoreSavedStateIfNeeded()
        guard requested, !handledRequest, process == nil else { return }
        handledRequest = true
        // A stop/start or a helper update can supersede either async read.
        // Never restore a later session to an earlier session's settings.
        startGeneration += 1
        let generation = startGeneration
        let installed = await helperCheck()
        guard generation == startGeneration, requested, process == nil else { return }
        guard installed else {
            if !restorationFailed {
                lastError = L10n.string("Install or update the helper in Permissions to use Low Power Mode with the lid closed.")
            }
            return
        }
        let current = await readState()
        guard generation == startGeneration, requested, process == nil else { return }
        guard let state = current else {
            if !restorationFailed { lastError = L10n.string("Low Power Mode isn't available on this Mac.") }
            return
        }
        let previous = savedState()
        guard previous?.unverifiedSources(in: state) == nil else {
            recordRestorationFailure()
            return
        }
        // A source that could not be restored still has the user's original
        // setting: hold it again instead of saving the Low Power Mode left
        // behind, so this session restores it when it ends. A source the user
        // has changed since keeps its current setting.
        let unrestored = previous?.restoration(from: state)
        let original = LowPowerModeState(
            key: state.key,
            battery: unrestored?.battery ?? state.battery,
            ac: unrestored?.ac ?? state.ac
        )
        if unrestored == nil {
            clearSavedState()
            restorationFailed = false
            lastError = nil
        }
        guard !original.isLowPowerEverywhere else { return }
        saveState(original)
        launch(arguments: ["hold-lowpower"] + original.holdHelperArguments,
               keepsSavedStateOnFailure: unrestored != nil)
    }

    private func launch(arguments: [String], keepsSavedStateOnFailure: Bool = false) {
        isStopping = false
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = helperURL
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            handle.readabilityHandler = nil
            guard let self, let process else { return }
            Task { @MainActor in self.handleReady(data, from: process) }
        }
        process.terminationHandler = { [weak self] process in
            output.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                guard let self, self.process === process else { return }
                self.process = nil
                self.input = nil
                let unexpected = self.requested && !self.isStopping
                // An unsolicited exit (even with status 0) is not a
                // confirmed restoration. Check each source before dropping
                // the settings we may still need to recover.
                if process.terminationStatus == 0 && !unexpected {
                    if self.restorationFailed { self.lastError = nil }
                    self.restorationFailed = false
                    self.clearSavedState()
                } else {
                    if !unexpected { self.recordRestorationFailure() }
                    await self.restoreSavedStateIfNeeded()
                }
                // Even a clean exit releases the setting. Report the gap
                // and allow the heartbeat to retry with a bounded rate.
                if unexpected && self.requested && self.process == nil {
                    if !self.restorationFailed {
                        self.lastError = L10n.string("Couldn't turn on Low Power Mode.")
                    }
                    self.retryAfterUnexpectedExit = Date().addingTimeInterval(15)
                }
                // A request made while the previous helper was restoring.
                if self.requested && self.isStopping {
                    self.handledRequest = false
                    await self.start()
                }
            }
        }
        do {
            try process.run()
            self.process = process
            self.input = input
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            if keepsSavedStateOnFailure {
                recordRestorationFailure()
            } else {
                lastError = error.localizedDescription
                clearSavedState()
            }
            NSLog("[LowPowerModeManager] Failed to start helper: %@", error.localizedDescription)
        }
    }

    private func handleReady(_ data: Data, from process: Process) {
        guard self.process === process, requested, !isStopping else { return }
        if data == Data("ready\n".utf8), process.isRunning {
            if !restorationFailed { lastError = nil }
        } else {
            lastError = L10n.string("Couldn't turn on Low Power Mode.")
        }
    }

    @objc private func stop() {
        if requested { startGeneration += 1 }
        requested = false
        retryAfterUnexpectedExit = nil
        handledRequest = false
        guard process != nil else {
            // Called on every heartbeat while idle; @Published fires on every assignment.
            // A failed restoration stays visible until recovery succeeds.
            if lastError != nil && !restorationFailed { lastError = nil }
            return
        }
        isStopping = true
        // A normal stop still goes through the helper's restoration path.
        input?.fileHandleForWriting.closeFile()
        input = nil
        // Keep the process until the termination callback records restoration
        // success/failure, even if it has already exited.
    }

    public func prepareForHelperRemoval() async -> Bool {
        let retiringProcess = process
        stop()
        if let retiringProcess {
            let deadline = Date().addingTimeInterval(5)
            while process === retiringProcess, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
            // The termination callback has not recorded the result yet.
            guard process !== retiringProcess else { return false }
        }
        // The helper must stay until a saved setting has been restored.
        await restoreSavedStateIfNeeded()
        return savedState() == nil
    }

    // MARK: - Saved State

    /// Restores a setting saved by a session whose helper did not restore it
    /// (for example after a restart or a crash), unless the user has changed
    /// it since. Concurrent callers wait for the same attempt.
    public func restoreSavedStateIfNeeded() async {
        if let restoreTask {
            await restoreTask.value
            return
        }
        guard process == nil, savedState() != nil else { return }
        let task = Task { await performRestore() }
        restoreTask = task
        await task.value
    }

    private func performRestore() async {
        // Clear the in-flight task before it completes. An immediate retry
        // after a warning can run before the original caller resumes.
        defer { restoreTask = nil }
        guard let saved = savedState() else { return }
        guard let current = await readState() else {
            recordRestorationFailure()
            return
        }
        if let restoration = saved.restoration(from: current) {
            guard await helperCheck(),
                  await runHelper(arguments: ["set-lowpower"] + restoration.helperArguments) else {
                recordRestorationFailure()
                return
            }
        }
        if let pending = saved.unverifiedSources(in: current) {
            saveState(pending)
            recordRestorationFailure()
            return
        }
        clearSavedState()
        if restorationFailed { lastError = nil }
        restorationFailed = false
    }

    private func recordRestorationFailure() {
        restorationFailed = true
        lastError = L10n.string("Couldn't restore the previous Low Power Mode setting.")
    }

    private func runHelper(arguments: [String]) async -> Bool {
        let process = Process()
        process.executableURL = helperURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return await withCheckedContinuation { continuation in
            process.terminationHandler = { process in
                continuation.resume(returning: process.terminationStatus == 0)
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(returning: false)
            }
        }
    }

    private func savedState() -> LowPowerModeState? {
        defaults.data(forKey: Self.savedStateKey)
            .flatMap { try? JSONDecoder().decode(LowPowerModeState.self, from: $0) }
    }

    private func saveState(_ state: LowPowerModeState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: Self.savedStateKey)
    }

    private func clearSavedState() {
        defaults.removeObject(forKey: Self.savedStateKey)
    }
}
