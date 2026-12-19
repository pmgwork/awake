import SwiftUI
import UserNotifications

struct OnboardingView: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var notificationManager: NotificationManager
    @ObservedObject var eventMonitor: AgentEventMonitor
    @ObservedObject var integrationManager: HookIntegrationManager
    @ObservedObject var closedDisplayModeManager: ClosedDisplayModeManager
    var onFinished: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step: Step = Step.initial
    @State private var pendingProvider: AgentProvider?

    enum Step: Int, CaseIterable {
        case welcome
        case agents
        case permissions
        case preferences
        case completion

        static var initial: Step {
            #if DEBUG
            // Lets screenshots of each page be taken without clicking through.
            if UserDefaults.standard.object(forKey: "AwakeDebugOnboardingStep") != nil,
               let step = Step(rawValue: UserDefaults.standard.integer(forKey: "AwakeDebugOnboardingStep")) {
                return step
            }
            #endif
            return .welcome
        }

        var accent: Color {
            switch self {
            case .welcome: .orange
            case .agents: .indigo
            case .permissions: .blue
            case .preferences: .teal
            case .completion: .green
            }
        }

        var title: String {
            switch self {
            case .welcome: return "Welcome to Awake"
            case .agents: return "Link Your Agents"
            case .permissions: return "Closed Lid & Fans"
            case .preferences: return "Preferences"
            case .completion: return "You're Ready"
            }
        }

        var subtitle: String {
            switch self {
            case .welcome: return "Keep your Mac awake for as long as your work takes."
            case .completion: return "Look for the cup in your menu bar."
            case .agents: return "Awake keeps your Mac awake while a linked agent is working and lets it sleep when the work is done."
            case .permissions: return "Optional. You need this only to keep working with the lid closed or to control the fans."
            case .preferences: return "You can change these later in Settings."
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                header
                switch step {
                case .welcome: welcomePage
                case .completion: completionPage
                default: formPage
                }
            }
            .id(step)
            .transition(.opacity)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            footer
        }
        .frame(width: OnboardingWindowController.contentSize.width,
               height: OnboardingWindowController.contentSize.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: step)
        .onAppear {
            notificationManager.refreshAuthorizationStatus()
            integrationManager.refreshStatuses()
        }
        .confirmationDialog(
            L10n.string("Hook Integration"),
            isPresented: Binding(
                get: { pendingProvider != nil },
                set: { if !$0 { pendingProvider = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let provider = pendingProvider {
                Button(L10n.string("Update Configuration")) {
                    integrationManager.install(provider)
                    pendingProvider = nil
                }
            }
            Button(L10n.string("Cancel"), role: .cancel) {
                pendingProvider = nil
            }
        } message: {
            if let provider = pendingProvider {
                Text(L10n.format(
                    "Awake backs up your configuration and changes only its own %@ entry.",
                    provider.integrationKind
                ))
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            if step != .completion {
                Button(L10n.string("Set Up Later")) { finish() }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if step != .welcome {
                Button(L10n.string("Back")) { move(by: -1) }
                    .buttonStyle(.glass)
            }
            Button {
                if step == .completion { finish() } else { move(by: 1) }
            } label: {
                HStack(spacing: 6) {
                    Text(L10n.string(primaryButtonTitle))
                    if step != .completion { Image(systemName: "arrow.right").accessibilityHidden(true) }
                }
                .fontWeight(.semibold)
                .frame(minWidth: 74)
            }
            .buttonStyle(.glassProminent)
            .keyboardShortcut(.defaultAction)
        }
        .controlSize(.large)
        .overlay { stepIndicator }
        .padding(.horizontal, 30)
        .frame(height: 76)
    }

    private var primaryButtonTitle: String {
        switch step {
        case .welcome: return "Get Started"
        case .completion: return "Done"
        default: return "Continue"
        }
    }

    private var stepIndicator: some View {
        HStack(spacing: 6) {
            ForEach(Step.allCases, id: \.self) { item in
                Capsule()
                    .fill(item == step ? Color.accentColor : Color.secondary.opacity(0.28))
                    .frame(width: item == step ? 19 : 6, height: 6)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(L10n.format("Step %d of %d", step.rawValue + 1, Step.allCases.count))
    }

    // MARK: - Pages

    private var header: some View {
        VStack(spacing: 10) {
            Group {
                switch step {
                case .welcome:
                    if let icon = AppIcon.image(size: 108) {
                        Image(nsImage: icon)
                            .shadow(color: .black.opacity(0.12), radius: 12, y: 8)
                    }
                case .completion: menuBarIllustration
                case .agents: emblem("terminal.fill")
                case .permissions: emblem("lock.shield.fill")
                case .preferences: emblem("slider.horizontal.3")
                }
            }
            .frame(height: step == .welcome ? 108 : 78)
            .accessibilityHidden(true)

            Text(L10n.string(step.title))
                .font(.system(size: step == .welcome ? 32 : 26, weight: .bold, design: .rounded))
                .accessibilityAddTraits(.isHeader)
            Text(L10n.string(step.subtitle))
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .lineSpacing(2)
                .frame(maxWidth: 492)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.center)
        .padding(.top, step == .welcome ? 38 : 32)
        .padding(.bottom, step == .agents ? 12 : 24)
    }

    private func emblem(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 29, weight: .medium))
            .foregroundStyle(step.accent.gradient)
            .frame(width: 68, height: 68)
            .glassEffect(.regular, in: .circle)
    }

    private var welcomePage: some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                feature("terminal", .indigo, "Agents", "Stay awake while linked coding agents work.")
                feature("timer", .orange, "For Duration", "Keep your Mac awake for a time you choose.")
            }
            GridRow {
                feature("arrow.down.circle", .teal, "Downloads", "Stay awake until your downloads finish.")
                feature("fanblades.fill", .blue, "Cooling", "Cool your Mac during renders or set the fan speed yourself.")
            }
        }
        .padding(.horizontal, 36)
    }

    private var formPage: some View {
        Form {
            switch step {
            case .agents: agentsContent
            case .permissions: permissionsContent
            case .preferences: preferencesContent
            case .welcome, .completion: EmptyView()
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .padding(.horizontal, 32)
    }

    @ViewBuilder
    private var agentsContent: some View {
        Section {
            ForEach(AgentProvider.allCases) { provider in
                providerRow(provider)
            }
        } footer: {
            HStack {
                Button {
                    eventMonitor.reloadNow()
                    integrationManager.refreshStatuses()
                } label: {
                    Label(L10n.string("Refresh"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.link)
                Spacer(minLength: 12)
                if let error = integrationManager.lastError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
        }
    }

    @ViewBuilder
    private var permissionsContent: some View {
        Section {
            HelperAuthorizationRow(
                closedDisplayModeManager: closedDisplayModeManager,
                allowsRemoval: false,
                onInstalled: { settings.closedDisplayModeEnabled = true }
            )
            Toggle(L10n.string("Stay Awake with the Lid Closed"), isOn: Binding(
                get: { settings.closedDisplayModeEnabled && closedDisplayModeManager.isHelperInstalled },
                set: { settings.closedDisplayModeEnabled = $0 }
            ))
            .disabled(!closedDisplayModeManager.isHelperInstalled)
        } footer: {
            Text(L10n.string("Closed-lid operation and fan control use this helper. macOS asks for an administrator password the first time."))
        }
    }

    @ViewBuilder
    private var preferencesContent: some View {
        Section {
            Toggle(L10n.string("Launch Awake at Login"), isOn: $settings.launchAtLogin)
            Toggle(L10n.string("Enable Notifications"), isOn: $settings.notificationsEnabled)
            if settings.notificationsEnabled && notificationManager.authorizationStatus == .denied {
                Label(
                    L10n.string("Notifications are turned off in System Settings."),
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.red)
            }
        }

        Section {
            Toggle(isOn: $settings.keepScreenOn) {
                Text(L10n.string("Keep Screen On"))
                Text(L10n.string("Also prevents the screen saver and automatic lock."))
            }
        } footer: {
            Text(L10n.string("These settings apply only while Keep Awake is on."))
        }
    }

    private var menuBarIllustration: some View {
        HStack(spacing: 18) {
            Image("MenuBarCup")
                .resizable().scaledToFit().frame(width: 23, height: 19)
                .foregroundStyle(.white)
                .frame(width: 41, height: 32)
                .background(.blue.gradient, in: RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "cursorarrow")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.black)
                        .shadow(color: .white, radius: 1)
                        .offset(x: 4, y: 12)
                }
            Image(systemName: "battery.100percent")
            Image(systemName: "wifi")
            Image(systemName: "magnifyingglass")
            Image(systemName: "switch.2")
        }
        .font(.system(size: 16, weight: .medium))
        .padding(.leading, 8).padding(.trailing, 20).padding(.vertical, 7)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 15))
    }

    private var completionPage: some View {
        VStack(spacing: 10) {
            feature("cursorarrow.click", .blue, "Left-Click the Cup",
                    "Start Keep Awake or drag the fan slider to start cooling.")
            feature("cursorarrow.click.2", .orange, "Right-Click the Cup",
                    "Start or stop manual Keep Awake with one click.")
            feature("gearshape", .secondary, "Settings",
                    "Open Settings from the menu at any time. You can reopen this guide from General.")
        }
        .padding(.horizontal, 58)
    }

    private func feature(_ symbol: String, _ color: Color, _ title: String, _ description: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 36, height: 36)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.string(title))
                    .font(.system(size: 14, weight: .semibold))
                Text(L10n.string(description))
                    .font(.system(size: 13))
                    .foregroundStyle(.primary.opacity(0.8))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: step == .welcome ? 102 : 78, alignment: .leading)
        .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))
        .accessibilityElement(children: .combine)
    }

    private func providerRow(_ provider: AgentProvider) -> some View {
        let agent = settings.monitoredAgents.first { $0.provider == provider }
        let status = integrationManager.status(for: provider)
        let isInstalled = integrationManager.isToolInstalled(provider)
        let canMonitor = isInstalled && (status == .linked || status == .unverified)

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.displayName)
                    .fontWeight(.medium)
                let missingMessage = provider.applicationNames.isEmpty ? "CLI not installed" : "Not installed"
                Text(isInstalled ? status.label : L10n.string(missingMessage))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            switch status {
            case .unlinked, .needsRepair:
                Button(status == .needsRepair ? L10n.string("Repair") : L10n.string("Link")) {
                    pendingProvider = provider
                }
                .disabled(!isInstalled)
            case .unverified, .linked:
                Toggle(
                    L10n.format("Monitor %@", provider.displayName),
                    isOn: Binding(
                        get: { canMonitor && (agent?.isEnabled ?? false) },
                        set: { enabled in
                            if let agent, canMonitor, enabled != agent.isEnabled {
                                settings.toggleAgent(id: agent.id)
                            }
                        }
                    )
                )
                .labelsHidden()
                .disabled(!canMonitor)
            }
        }
    }

    // MARK: - Navigation

    private func move(by offset: Int) {
        guard let next = Step(rawValue: step.rawValue + offset) else { return }
        step = next
        switch next {
        case .agents: integrationManager.refreshStatuses()
        case .permissions: Task { await closedDisplayModeManager.refreshHelperState() }
        default: break
        }
    }

    private func finish() {
        settings.completeOnboarding()
        onFinished()
    }
}
