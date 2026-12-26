//
//  PowerMonitor.swift
//  Awake
//

import Foundation
import Combine
import IOKit.ps

@MainActor
public final class PowerMonitor: ObservableObject {
    public static let shared = PowerMonitor()

    @Published public private(set) var isOnACPower: Bool = true
    @Published public private(set) var batteryLevel: Int? = nil

    private var runLoopSource: CFRunLoopSource?
    private var pollingTimer: Timer?

    init(monitoring: Bool = true) {
        guard monitoring else { return }
        updatePowerState()
        setupPowerNotification()
        startPolling()
    }

    deinit {
        pollingTimer?.invalidate()
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
        }
    }

    public func updatePowerState() {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            // No new evidence about either the source or the charge.
            return
        }

        let providingSource = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String?
        let descriptions = list.compactMap {
            IOPSGetPowerSourceDescription(blob, $0)?.takeUnretainedValue() as? [String: Any]
        }
        let parsed = Self.parsePowerSources(providingSourceType: providingSource, descriptions: descriptions)
        apply(isOnACPower: parsed.isOnACPower, batteryLevel: parsed.batteryLevel)
    }

    /// Extracts the Mac's own AC/battery status without letting UPS or
    /// accessory power sources overwrite the internal battery reading.
    nonisolated static func parsePowerSources(
        providingSourceType: String?,
        descriptions: [[String: Any]]
    ) -> (isOnACPower: Bool?, batteryLevel: Int?) {
        let internalBatteries = descriptions.filter {
            ($0[kIOPSTypeKey as String] as? String) == (kIOPSInternalBatteryType as String)
        }
        let targetDescriptions: [[String: Any]]
        if !internalBatteries.isEmpty {
            targetDescriptions = internalBatteries
        } else {
            // Only fall back to untyped entries; never treat a UPS or external
            // accessory battery as the Mac's internal battery.
            targetDescriptions = descriptions.filter { $0[kIOPSTypeKey as String] == nil }
        }

        var isAC: Bool? = nil
        var batteryPct: Int? = nil

        for desc in targetDescriptions {
            if let source = acPower(desc[kIOPSPowerSourceStateKey as String] as? String) {
                isAC = source
            }
            if let currentCapacity = desc[kIOPSCurrentCapacityKey as String] as? Int,
               let maxCapacity = desc[kIOPSMaxCapacityKey as String] as? Int,
               maxCapacity > 0, (0...maxCapacity).contains(currentCapacity) {
                batteryPct = Int((Double(currentCapacity) / Double(maxCapacity)) * 100.0)
            }
        }

        return (isAC ?? acPower(providingSourceType), batteryPct)
    }

    private nonisolated static func acPower(_ source: String?) -> Bool? {
        if source == kIOPSACPowerValue as String { return true }
        if source == kIOPSBatteryPowerValue as String { return false }
        return nil
    }

    // IOKit may omit either field during a power transition. Keep each
    // last valid value independently. Desktops start on AC with no charge.
    func apply(isOnACPower: Bool?, batteryLevel: Int?) {
        if let isOnACPower, self.isOnACPower != isOnACPower { self.isOnACPower = isOnACPower }
        if let batteryLevel, self.batteryLevel != batteryLevel { self.batteryLevel = batteryLevel }
    }

    private func setupPowerNotification() {
        let callback: IOPowerSourceCallbackType = { _ in
            Task { @MainActor in
                PowerMonitor.shared.updatePowerState()
            }
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource(callback, context)?.takeRetainedValue() {
            self.runLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        }
    }

    private func startPolling() {
        pollingTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { _ in
            Task { @MainActor in
                PowerMonitor.shared.updatePowerState()
            }
        }
    }
}
