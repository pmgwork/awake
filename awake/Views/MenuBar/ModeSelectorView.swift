//
//  ModeSelectorView.swift
//  Awake
//

import SwiftUI

struct ModeSelectorView: View {
    @ObservedObject var coordinator: AwakeCoordinator
    @ObservedObject var settings: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.string("Keep Awake Mode"))
                    .font(.system(size: 11, weight: .semibold))
                    .textCase(.uppercase)
                Spacer()
                if coordinator.isManualKeepAwakeActive, let end = coordinator.timerEndDate {
                    let now = Date()
                    Text(timerInterval: now...max(end, now), countsDown: true)
                        .font(.system(size: 10))
                        .monospacedDigit()
                }
            }
            .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                automaticCondition("While Agent Is Running", enabled: settings.agentMonitoringEnabled,
                                   active: coordinator.isAgentKeepAwakeActive,
                                   countdownEnd: coordinator.agentCompletionGraceEndDate,
                                   setEnabled: coordinator.setAgentMonitoringEnabled)
                automaticCondition("While Downloading", enabled: settings.downloadMonitoringEnabled,
                                   active: coordinator.isDownloadKeepAwakeActive,
                                   setEnabled: coordinator.setDownloadMonitoringEnabled)
                automaticCondition("While Rendering", enabled: settings.renderKeepAwakeEnabled,
                                   active: coordinator.isRenderKeepAwakeActive,
                                   help: "Keeps your Mac awake during rendering or sustained Media Encoder load.",
                                   setEnabled: coordinator.setRenderKeepAwakeEnabled)

                timerPresetsRow
                    .padding(.top, 4)
            }
        }
    }

    private func automaticCondition(_ title: String, enabled: Bool, active: Bool,
                                    countdownEnd: Date? = nil,
                                    help: String? = nil,
                                    setEnabled: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 7) {
            Text(L10n.string(title))
                .foregroundStyle(.primary)
            if active {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 5, height: 5)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 8)
            let now = Date()
            if enabled, let end = countdownEnd, end > now {
                Text(timerInterval: now...end, countsDown: true)
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 42, alignment: .trailing)
                    .help(L10n.string("Keeping Awake After Completion"))
                    .accessibilityLabel(L10n.string("Keeping Awake After Completion"))
            }
            Toggle(L10n.string(title), isOn: Binding(get: { enabled }, set: setEnabled))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .tint(.orange)
                .fixedSize()
                .accessibilityValue(L10n.string(enabled ? (active ? "Keeping Awake" : "Waiting for Activity") : "Off"))
        }
        .frame(minHeight: 20)
        .help(help.map { L10n.string($0) } ?? L10n.string(enabled ? (active ? "Keeping Awake" : "Waiting for Activity") : "Off"))
    }

    private var timerPresetsRow: some View {
        DurationPresetRow(
            presets: TimerPreset.standardPresets,
            selection: settings.selectedMode == .timer ? settings.selectedTimerDuration : nil,
            tint: .orange
        ) { duration in
            coordinator.selectMode(duration == nil ? .indefinitely : .timer, duration: duration)
        }
    }
}
