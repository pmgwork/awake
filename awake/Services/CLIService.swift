import Foundation
import CoreFoundation

/// CFMessagePort uses the current login session; the name also scopes it to the user.
@MainActor
final class CLIService {
    static let shared = CLIService()
    private var port: CFMessagePort?
    private var source: CFRunLoopSource?

    func start() {
        guard port == nil else { return }
        var context = CFMessagePortContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        port = CFMessagePortCreateLocal(nil, CLIProtocol.portName as CFString, { _, _, data, _ in
            guard let data else { return nil }
            // This port is attached exclusively to the main run loop.
            return MainActor.assumeIsolated {
                let response: CLIResponse
                do {
                    let request = try JSONDecoder().decode(CLIRequest.self, from: data as Data)
                    response = CLIService.shared.handle(request)
                } catch {
                    response = CLIService.shared.snapshot(error: error.localizedDescription)
                }
                guard let encoded = try? JSONEncoder().encode(response) else { return nil }
                return Unmanaged.passRetained(encoded as CFData)
            }
        }, &context, nil)
        guard let port else {
            NSLog("[CLI] Could not register command port; another Awake instance may be running.")
            return
        }
        source = CFMessagePortCreateRunLoopSource(nil, port, 0)
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
    }

    func handle(_ request: CLIRequest) -> CLIResponse {
        do { try CLIProtocol.validate(request) }
        catch { return snapshot(error: error.localizedDescription) }
        let coordinator = AwakeCoordinator.shared
        let settings = coordinator.settings
        if coordinator.isRemovingHardwareAuthorization,
           !["status", "cooling.status", "stop", "cooling.stop"].contains(request.command) {
            return snapshot(error: "Hardware authorization is being removed. Try again when it finishes.")
        }
        switch request.command {
        case "start", "mode":
            let mode: KeepAwakeModeType
            if let requestedMode = request.mode {
                mode = keepAwakeMode(requestedMode)
            } else if request.durationSeconds != nil {
                mode = .timer
            } else {
                mode = settings.selectedMode == .timer ? .timer : .indefinitely
            }
            if request.command == "mode" {
                coordinator.selectMode(mode, duration: request.durationSeconds, stopRunning: true)
            } else {
                settings.selectedMode = mode
                if let duration = request.durationSeconds { settings.selectedTimerDuration = duration }
                coordinator.startKeepAwake(userInitiated: true)
                if !coordinator.isManualKeepAwakeActive {
                    return snapshot(error: "Keep Awake could not be started.")
                }
            }
        case "stop":
            if request.all == true {
                coordinator.stopKeepAwake()
            } else {
                coordinator.stopManualKeepAwake()
            }
        case "auto":
            let enabled = request.enabled == true
            switch request.condition {
            case "agent":
                coordinator.setAgentMonitoringEnabled(enabled)
            case "download":
                coordinator.setDownloadMonitoringEnabled(enabled)
            case "render":
                coordinator.setRenderKeepAwakeEnabled(enabled)
            default:
                return snapshot(error: CLIProtocol.invalidArguments)
            }
        case "cooling.start", "cooling.mode":
            ensureHelperStateIfNeeded()
            // Keep a failed start from replacing a running cooling session or its settings.
            coordinator.evaluateState()
            let mode: CoolingMode
            if let requestedMode = request.mode {
                mode = coolingMode(requestedMode)
            } else if request.durationSeconds != nil {
                mode = .timed
            } else {
                mode = settings.coolingMode == .timed ? .timed : .forced
            }
            if request.command == "cooling.start" && !coordinator.canStartCooling(mode) {
                return snapshot(error: coolingUnavailableReason())
            }
            if request.command == "cooling.mode" {
                coordinator.selectCoolingMode(mode, duration: request.durationSeconds, stopRunning: true)
            } else {
                settings.coolingMode = mode
                if let duration = request.durationSeconds { settings.forcedCoolingDuration = duration }
                coordinator.startCooling()
                guard settings.coolingArmed else { return snapshot(error: coolingUnavailableReason()) }
            }
        case "cooling.stop":
            if request.all == true {
                coordinator.stopCooling()
            } else {
                coordinator.stopManualCooling()
            }
        case "cooling.auto":
            ensureHelperStateIfNeeded()
            coordinator.evaluateState()
            let enabled = request.enabled == true
            switch request.condition {
            case "awake":
                if enabled && !coordinator.canStartCooling(.whileKeepAwakeIsOn) {
                    return snapshot(error: coolingUnavailableReason())
                }
                coordinator.setAutomaticCoolingEnabled(enabled)
                if enabled && !settings.automaticCoolingEnabled {
                    return snapshot(error: coolingUnavailableReason())
                }
            case "render":
                if enabled && !coordinator.canStartCooling(.whileKeepAwakeIsOn) {
                    return snapshot(error: coolingUnavailableReason())
                }
                coordinator.setRenderCoolingEnabled(enabled)
                if enabled && !settings.renderCoolingEnabled {
                    return snapshot(error: coolingUnavailableReason())
                }
            default:
                return snapshot(error: CLIProtocol.invalidArguments)
            }
        case "cooling.speed":
            ensureHelperStateIfNeeded()
            coordinator.evaluateState()
            guard coordinator.isFanHelperInstalled else {
                return snapshot(error: "Cooling requires the helper. Install it in Settings → Permissions.")
            }
            guard let speed = FanMode.allCases.first(where: { $0.percent == request.speed }) else {
                return snapshot(error: CLIProtocol.invalidArguments)
            }
            if request.speedTarget == "automatic" { settings.automaticCoolingFanMode = speed }
            else { settings.manualCoolingFanMode = speed }
            coordinator.evaluateState()
        case "status", "cooling.status":
            ensureHelperStateIfNeeded()
            coordinator.evaluateState()
        default: return snapshot(error: "Unknown command.")
        }
        return snapshot()
    }

    private func ensureHelperStateIfNeeded() {
        if !SMCHelper.shared.hasCheckedHelperInstallState {
            SMCHelper.shared.ensureHelperInstallStateChecked()
        }
    }

    private func keepAwakeMode(_ name: String) -> KeepAwakeModeType {
        name == "timer" ? .timer : .indefinitely
    }

    /// Reports modes with the names the command accepts.
    static func modeName(_ mode: KeepAwakeModeType) -> String {
        mode == .timer ? "timer" : "indefinitely"
    }

    private func coolingMode(_ name: String) -> CoolingMode {
        name == "timer" ? .timed : .forced
    }

    private func coolingUnavailableReason() -> String {
        let coordinator = AwakeCoordinator.shared
        if !coordinator.isFanHelperInstalled {
            return "Cooling requires the helper. Install it in Settings → Permissions, then try again."
        }
        return "Cooling could not start. Check the low-battery cutoff and Settings → Permissions."
    }

    private func snapshot(error: String? = nil) -> CLIResponse {
        let coordinator = AwakeCoordinator.shared
        let settings = coordinator.settings
        let remaining = coordinator.timerEndDate.map { max(0, Int(ceil($0.timeIntervalSinceNow))) } ?? 0
        let coolingMode = settings.coolingMode == .timed ? "timer" : "indefinitely"
        return CLIResponse(
            success: error == nil, error: error, active: coordinator.isActive,
            mode: Self.modeName(settings.selectedMode),
            remainingSeconds: remaining, timerEndsAt: coordinator.timerEndDate,
            sleepPreventionHealth: coordinator.sleepManager.health.rawValue,
            cooling: CLICoolingStatus(
                mode: coolingMode, armed: settings.coolingArmed || settings.automaticCoolingEnabled || settings.renderCoolingEnabled, active: coordinator.isForcedCoolingActive,
                available: coordinator.canUseForcedCooling, helperInstalled: coordinator.isFanHelperInstalled,
                blockedByLowBattery: coordinator.isCoolingBlockedByLowBattery,
                durationSeconds: Int(settings.forcedCoolingDuration),
                remainingSeconds: coordinator.forcedCoolingEndDate.map { max(0, Int(ceil($0.timeIntervalSinceNow))) } ?? 0,
                timerEndsAt: coordinator.forcedCoolingEndDate,
                automaticSpeed: settings.automaticCoolingFanMode.percent,
                manualSpeed: settings.manualCoolingFanMode.percent, onlyOnAC: settings.onlyOnACPower,
                fanControl: coordinator.fanController.activeMode == .auto ? "auto" : "\(coordinator.fanController.activeMode.percent)%",
                error: coordinator.fanController.controlError,
                automaticEnabled: settings.automaticCoolingEnabled,
                automaticActive: coordinator.isAutomaticCoolingActive,
                manualArmed: settings.coolingArmed,
                manualActive: coordinator.isManualCoolingActive,
                renderEnabled: settings.renderCoolingEnabled,
                renderActive: coordinator.isRenderCoolingActive
            ),
            waitingForActivity: !coordinator.isActive && (
                settings.agentMonitoringEnabled
                    || settings.downloadMonitoringEnabled
                    || settings.renderKeepAwakeEnabled
            ),
            manualActive: coordinator.isManualKeepAwakeActive,
            agentMonitoringEnabled: settings.agentMonitoringEnabled,
            downloadMonitoringEnabled: settings.downloadMonitoringEnabled,
            renderMonitoringEnabled: settings.renderKeepAwakeEnabled,
            agentActive: coordinator.isAgentKeepAwakeActive,
            downloadActive: coordinator.isDownloadKeepAwakeActive,
            renderActive: coordinator.isRenderKeepAwakeActive
        )
    }
}
