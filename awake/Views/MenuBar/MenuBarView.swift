//
//  MenuBarView.swift
//  Awake
//

import SwiftUI

struct MenuBarView: View {
    @ObservedObject var coordinator: AwakeCoordinator
    @ObservedObject var settings: SettingsStore
    var popoverCloseAction: () -> Void

    @State private var isUpdatingHelper = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ModeSelectorView(
                coordinator: coordinator,
                settings: settings
            )

            Button(action: {
                coordinator.togglePrimaryAction()
            }) {
                Label(
                    primaryActionTitle,
                    systemImage: primaryActionSystemImage
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .tint(.orange)

            ProtectionWarnings(
                sleep: coordinator.sleepManager,
                lid: coordinator.closedDisplayModeManager,
                lowPower: coordinator.lowPowerModeManager
            )

            if coordinator.isFanHelperInstalled && !coordinator.isRemovingHardwareAuthorization {
                Divider()

                CoolingModeSelectorView(
                    coordinator: coordinator,
                    settings: settings
                )

                if coordinator.isCoolingBlockedByLowBattery {
                    Text(L10n.string("Automatic cooling is unavailable while the battery is low."))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if coordinator.isFanHelperOutdated && !coordinator.isRemovingHardwareAuthorization {
                Divider()

                helperUpdateNotice
            }

            // Each list adds its own divider and appears only while something runs.
            // Same order as the sections above: Keep Awake, then cooling.
            if settings.agentMonitoringEnabled {
                RunningAgentsView(
                    eventMonitor: coordinator.eventMonitor,
                    settings: settings
                )
            }

            if (settings.renderKeepAwakeEnabled && coordinator.isRenderKeepAwakeActive)
                || (settings.renderCoolingEnabled && coordinator.isRenderCoolingActive) {
                RenderingAppsView(monitor: coordinator.renderMonitor)
            }

            if settings.downloadMonitoringEnabled && coordinator.isDownloadKeepAwakeActive {
                Divider()

                DownloadStatusView(
                    monitor: coordinator.downloadMonitor,
                    settings: settings
                )
            }

            Divider()

            // Bottom Footer
            HStack {
                settingsButton

                Spacer()

                Button(action: {
                    NSApplication.shared.terminate(nil)
                }) {
                    Text(L10n.string("Quit"))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.borderless)
            }
            .padding(.top, 2)
        }
        .padding(12)
        .frame(width: 280)
    }

    private var settingsLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: "gearshape")
            Text(L10n.string("Settings…"))
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var settingsButton: some View {
        Button {
            popoverCloseAction()
            SettingsWindowController.shared.show()
        } label: {
            settingsLabel
        }
        .buttonStyle(.borderless)
    }

    /// Shown after an update that changed the helper, until it is reinstalled.
    private var helperUpdateNotice: some View {
        HStack(alignment: .center, spacing: 8) {
            Label(L10n.string("Cooling and closed-lid operation need a helper update."),
                  systemImage: "exclamationmark.triangle")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                isUpdatingHelper = true
                Task {
                    _ = await coordinator.installHardwareHelper()
                    isUpdatingHelper = false
                }
            } label: {
                if isUpdatingHelper {
                    ProgressView().controlSize(.mini)
                } else {
                    Text(L10n.string("Update…"))
                }
            }
            .controlSize(.small)
            .disabled(isUpdatingHelper)
        }
    }

    private var primaryActionTitle: String {
        coordinator.isManualKeepAwakeActive ? L10n.string("Stop Keep Awake") : L10n.string("Start Keep Awake")
    }

    private var primaryActionSystemImage: String {
        coordinator.isManualKeepAwakeActive ? "stop.fill" : "play.fill"
    }

}

private struct ProtectionWarnings: View {
    @ObservedObject var sleep: SleepManager
    @ObservedObject var lid: ClosedDisplayModeManager
    @ObservedObject var lowPower: LowPowerModeManager

    var body: some View {
        ForEach([sleep.lastError, lid.lastError, lowPower.lastError].compactMap { $0 }, id: \.self) { error in
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct DownloadStatusView: View {
    @ObservedObject var monitor: DownloadMonitor
    @ObservedObject var settings: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.string("Downloads"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                    .textCase(.uppercase)
                Spacer()
                if monitor.isDownloading {
                    Text(L10n.format("%d downloading", monitor.activeDownloadCount))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.green)
                }
            }

            if monitor.activeFileNames.isEmpty {
                Text(L10n.string("No downloads in progress."))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            } else {
                ForEach(Array(monitor.activeFileNames.prefix(3).enumerated()), id: \.offset) { _, name in
                    Label(name, systemImage: "arrow.down.circle.fill")
                        .font(.system(size: 11))
                        .lineLimit(1)
                }
            }

            Text(settings.downloadFolderPath)
                .font(.system(size: 9))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
