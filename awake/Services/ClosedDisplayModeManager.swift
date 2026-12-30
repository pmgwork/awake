//
//  ClosedDisplayModeManager.swift
//  Awake
//

import AppKit
import Combine
import Foundation

/// Owns a helper process that disables clamshell sleep while Awake is active.
/// While the lid is closed, the helper also turns on the system-wide
/// SleepDisabled setting, because powerd can clear the clamshell override at
/// any time on battery. The helper holds both only while its stdin remains
/// open, so it restores normal lid behavior even if Awake exits without
/// notification.
@MainActor
public final class ClosedDisplayModeManager: NSObject, ObservableObject {
    public static let shared = ClosedDisplayModeManager()

    @Published public private(set) var lastError: String?
    @Published public private(set) var isLidProtected = false
    @Published public private(set) var isHelperInstalled = false
    @Published public private(set) var isCheckingHelper = false
    @Published public private(set) var hasCheckedHelper = false

    public var needsHelperPermissionHint: Bool {
        hasCheckedHelper && !isHelperInstalled
    }

    private let helperURL: URL
    private let helperCheck: () async -> Bool
    private let sleepMarkerPath: String

    private var process: Process?
    private var input: Pipe?
    private var requested = false
    private var isStopping = false
    private var restorationFailed = false
    private var receivedReady = false
    private var recoveryTask: Task<Bool, Never>?
    /// Bounds automatic helper checks from the heartbeat while the helper is
    /// missing, outdated, or keeps exiting. Each check launches the helper.
    private var lastAutomaticCheck: Date?
    private let automaticCheckInterval: TimeInterval = 15

    init(
        helperURL: URL = SMCHelper.shared.closedDisplayHelperURL,
        helperCheck: @escaping () async -> Bool = { await SMCHelper.shared.refreshHelperInstallState() },
        sleepMarkerPath: String = "/var/db/pmgwork.awake.sleepdisabled"
    ) {
        self.helperURL = helperURL
        self.helperCheck = helperCheck
        self.sleepMarkerPath = sleepMarkerPath
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(stop), name: NSApplication.willTerminateNotification, object: nil
        )
    }

    public func update(sessionActive: Bool, enabled: Bool) {
        requested = sessionActive && enabled
        guard requested else {
            stop()
            return
        }
        // Wait for a previous helper to release the override before starting
        // another one, including after a rapid stop/start. Its termination
        // callback records the restoration result and starts the next lease.
        guard process == nil else { return }
        guard !isCheckingHelper else { return }
        let now = Date()
        if let lastAutomaticCheck, now.timeIntervalSince(lastAutomaticCheck) < automaticCheckInterval {
            return
        }
        lastAutomaticCheck = now
        Task { await refreshHelperState() }
    }

    public func refreshHelperState() async {
        // An install/removal refresh must not return an older in-flight result.
        while isCheckingHelper {
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(25))
        }
        isCheckingHelper = true
        isHelperInstalled = await helperCheck()
        hasCheckedHelper = true
        isCheckingHelper = false
        guard requested else { return }
        guard isHelperInstalled else {
            if !restorationFailed {
                lastError = L10n.string("Install or update the helper in Permissions to stay awake with the lid closed.")
            }
            return
        }
        // Let any in-flight startup recovery finish before launching a new
        // clamshell holder so recover-sleep cannot clear the new lease's flag.
        if let recoveryTask {
            _ = await recoveryTask.value
        }
        guard requested, isHelperInstalled, process == nil else { return }
        start()
    }

    private func start() {
        isStopping = false
        receivedReady = false
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = helperURL
        process.arguments = ["hold-clamshell"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let lines = HelperOutputLines()
        output.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            let received = lines.append(data)
            guard !received.isEmpty || data.isEmpty else { return }
            // The main queue keeps the lines in order.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let process else { return }
                    self.handleOutput(received, endOfOutput: data.isEmpty, from: process)
                }
            }
        }
        process.terminationHandler = { [weak self] process in
            output.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                guard let self, self.process === process else { return }
                self.process = nil
                self.input = nil
                self.isLidProtected = false
                let failed = process.terminationStatus != 0
                if self.isStopping {
                    if failed {
                        self.recordRestorationFailure()
                        // Try the marker-based recovery once; the warning stays
                        // until restoration succeeds.
                        await self.recoverSleepSettingIfNeeded()
                    } else {
                        self.recordRestorationSuccess()
                    }
                    // A session requested again while this lease was stopping.
                    if self.requested { await self.refreshHelperState() }
                } else if self.requested {
                    if self.hasSleepMarker {
                        self.recordRestorationFailure()
                    } else {
                        self.lastError = L10n.string("Couldn't keep the Mac awake with the lid closed.")
                    }
                }
            }
        }
        do {
            try process.run()
            self.process = process
            self.input = input
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            lastError = error.localizedDescription
            NSLog("[ClosedDisplayModeManager] Failed to start helper: %@", error.localizedDescription)
        }
    }

    /// While the lid is closed, the helper also turns on the system-wide
    /// SleepDisabled setting, which pmset saves. If a helper was killed before
    /// it could restore that setting (for example by a crash or restart), the
    /// helper restores it here.
    @discardableResult
    public func recoverSleepSettingIfNeeded() async -> Bool {
        if let recoveryTask {
            return await recoveryTask.value
        }
        guard process == nil else { return true }
        let task = Task { await performSleepRecovery() }
        recoveryTask = task
        return await task.value
    }

    private func performSleepRecovery() async -> Bool {
        // A warning can trigger a retry before the original caller resumes.
        defer { recoveryTask = nil }
        guard process == nil else { return true }
        guard await helperCheck() else {
            if hasSleepMarker { recordRestorationFailure() }
            return false
        }
        guard process == nil else { return true }
        let recovery = Process()
        recovery.executableURL = helperURL
        recovery.arguments = ["recover-sleep"]
        recovery.standardInput = FileHandle.nullDevice
        recovery.standardOutput = FileHandle.nullDevice
        recovery.standardError = FileHandle.nullDevice
        let status: Int32? = await withCheckedContinuation { continuation in
            recovery.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try recovery.run()
            } catch {
                recovery.terminationHandler = nil
                continuation.resume(returning: nil)
            }
        }
        if status == 0 && !hasSleepMarker {
            recordRestorationSuccess()
            return true
        }
        if restorationFailed || hasSleepMarker { recordRestorationFailure() }
        NSLog("[ClosedDisplayModeManager] Could not recover the sleep setting (status: %d)", status ?? -1)
        return false
    }

    private var hasSleepMarker: Bool {
        FileManager.default.fileExists(atPath: sleepMarkerPath)
    }

    private func recordRestorationFailure() {
        restorationFailed = true
        lastError = L10n.string("Couldn't restore normal sleep when the lid closes.")
    }

    private func recordRestorationSuccess() {
        if restorationFailed { lastError = nil }
        restorationFailed = false
    }

    public func prepareForHelperRemoval() async -> Bool {
        let retiringProcess = process
        stop()
        if let retiringProcess {
            let deadline = Date().addingTimeInterval(3)
            while process === retiringProcess, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
            guard process !== retiringProcess else { return false }
        }
        guard restorationFailed || hasSleepMarker else { return true }
        return await recoverSleepSettingIfNeeded()
    }

    /// The helper writes "ready" once the override is armed, then "protected",
    /// "unprotected", "open", or "restore-failed" on changes.
    private func handleOutput(_ lines: [String], endOfOutput: Bool, from process: Process) {
        guard self.process === process, requested, !isStopping else { return }
        let failure = L10n.string("Couldn't keep the Mac awake with the lid closed.")
        for line in lines {
            switch (receivedReady, line) {
            case (false, "ready"):
                receivedReady = true
                // Authorization succeeded. Only a subsequent "protected"
                // line can confirm the current lid is actually protected.
                if !restorationFailed { lastError = nil }
            case (true, "protected"):
                isLidProtected = true
                if !restorationFailed { lastError = nil }
            case (true, "open"):
                isLidProtected = false
                restorationFailed = false
                lastError = nil
            case (true, "restore-failed"):
                isLidProtected = false
                recordRestorationFailure()
            default:
                // "unprotected", or anything else from a helper that failed.
                isLidProtected = false
                if !restorationFailed { lastError = failure }
            }
        }
        if endOfOutput {
            isLidProtected = false
            if !restorationFailed { lastError = failure }
        }
    }

    @objc private func stop() {
        requested = false
        if isLidProtected { isLidProtected = false }
        // A new session checks the helper right away.
        lastAutomaticCheck = nil
        // Called on every heartbeat while idle; @Published fires on every assignment.
        // A failed restoration stays visible until recovery succeeds.
        if lastError != nil && !restorationFailed { lastError = nil }
        guard process != nil else { return }
        isStopping = true
        // A normal stop still goes through the helper's restoration path.
        input?.fileHandleForWriting.closeFile()
        input = nil
        // Keep the process until the termination callback records restoration
        // success/failure, even if it has already exited.
    }
}

/// Splits helper output into lines across reads. The pipe's readability
/// handler runs on one queue at a time, and the lock covers the rest.
private nonisolated final class HelperOutputLines: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()

    func append(_ data: Data) -> [String] {
        lock.withLock {
            pending.append(data)
            var lines: [String] = []
            while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                lines.append(String(decoding: pending[pending.startIndex..<newline], as: UTF8.self))
                pending.removeSubrange(pending.startIndex...newline)
            }
            return lines
        }
    }
}
