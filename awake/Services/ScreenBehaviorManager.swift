//
//  ScreenBehaviorManager.swift
//  Awake
//

import AppKit
import Combine
import CoreGraphics
import Foundation
import IOKit.pwr_mgt

@MainActor
public final class ScreenBehaviorManager: ObservableObject {
    public static let shared = ScreenBehaviorManager()

    @Published public private(set) var lastError: String?

    private var displaySleepAssertionID: IOPMAssertionID = 0
    private var screenPreventionRequested = false
    private var screenLockedObserver: NSObjectProtocol?
    private var screenUnlockedObserver: NSObjectProtocol?
    private var isScreenLocked = false

    private init() {
        let distributedCenter = DistributedNotificationCenter.default()
        screenLockedObserver = distributedCenter.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                let manager = ScreenBehaviorManager.shared
                manager.isScreenLocked = true
                manager.updateDisplaySleepAssertion()
            }
        }
        screenUnlockedObserver = distributedCenter.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                let manager = ScreenBehaviorManager.shared
                manager.isScreenLocked = false
                manager.updateDisplaySleepAssertion()
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillTerminate),
            name: NSApplication.willTerminateNotification,
            object: nil
        )
    }

    public func update(
        sessionActive: Bool,
        keepScreenOn: Bool,
        lidClosed: Bool,
        hasExternalDisplay: Bool
    ) {
        let policy = DisplayBehaviorPolicy(
            lidClosed: lidClosed, hasExternalDisplay: hasExternalDisplay
        )
        screenPreventionRequested = sessionActive && keepScreenOn && policy.allowsScreenPrevention
        updateDisplaySleepAssertion()
    }

    @objc private func handleAppWillTerminate() {
        screenPreventionRequested = false
        updateDisplaySleepAssertion()
    }

    private func updateDisplaySleepAssertion() {
        guard screenPreventionRequested, !currentSessionIsLocked else {
            if displaySleepAssertionID != 0 {
                IOPMAssertionRelease(displaySleepAssertionID)
                displaySleepAssertionID = 0
            }
            if lastError != nil { lastError = nil }
            return
        }

        guard displaySleepAssertionID == 0 else { return }

        // Power management's user-activity assertion does not reset
        // loginwindow's screen saver idle timer. Hold the display awake
        // for the entire eligible session so macOS can suppress idle activation.
        var assertionID: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Awake: Keep Screen On" as CFString,
            &assertionID
        )
        guard result == kIOReturnSuccess, assertionID != 0 else {
            if lastError == nil {
                lastError = L10n.string("Couldn't keep the screen on.")
                NSLog("[ScreenBehaviorManager] Failed to prevent display sleep: %d", result)
            }
            return
        }

        displaySleepAssertionID = assertionID
        if lastError != nil { lastError = nil }
    }

    private var currentSessionIsLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
            let locked = session["CGSSessionScreenIsLocked"] as? Bool
        else {
            return isScreenLocked
        }
        return locked
    }
}
