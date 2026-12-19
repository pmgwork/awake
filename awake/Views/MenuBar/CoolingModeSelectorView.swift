//
//  CoolingModeSelectorView.swift
//  Awake
//

import SwiftUI

struct CoolingModeSelectorView: View {
    @ObservedObject var coordinator: AwakeCoordinator
    @ObservedObject var settings: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.string("Cooling Mode"))
                    .font(.system(size: 11, weight: .semibold))
                    .textCase(.uppercase)
                Spacer()
                if settings.coolingMode == .timed, settings.coolingArmed,
                   let end = coordinator.forcedCoolingEndDate {
                    let now = Date()
                    Text(timerInterval: now...max(end, now), countsDown: true)
                        .font(.system(size: 10))
                        .monospacedDigit()
                }
            }
            .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                automaticCondition("While Keep Awake Is On", enabled: settings.automaticCoolingEnabled,
                                   active: coordinator.isAutomaticCoolingActive,
                                   setEnabled: coordinator.setAutomaticCoolingEnabled)
                automaticCondition("While Rendering", enabled: settings.renderCoolingEnabled,
                                   active: coordinator.isRenderCoolingActive,
                                   help: "Cools during rendering or sustained Media Encoder load.",
                                   setEnabled: coordinator.setRenderCoolingEnabled)
            }

            durationPresets
                .padding(.top, 4)

            ManualFanSlider(
                selection: settings.coolingArmed ? settings.manualCoolingFanMode : .auto,
                select: coordinator.selectManualFanSpeed
            )
            .disabled(!coordinator.canUseForcedCooling && !settings.coolingArmed)
        }
    }

    private func automaticCondition(_ title: String, enabled: Bool, active: Bool,
                                    help: String? = nil,
                                    setEnabled: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 7) {
            Text(L10n.string(title))
                .foregroundStyle(.primary)
            if active {
                Circle()
                    .fill(Color.blue)
                    .frame(width: 5, height: 5)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 8)
            Toggle(L10n.string(title), isOn: Binding(get: { enabled }, set: setEnabled))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .tint(.blue)
                .fixedSize()
                .disabled(!enabled && coordinator.isCoolingBlockedByLowBattery)
        }
        .frame(minHeight: 20)
        .help(help.map { L10n.string($0) } ?? "")
    }

    private var durationPresets: some View {
        DurationPresetRow(
            presets: SettingsStore.forcedCoolingDurations.map {
                TimerPreset(title: "\(Int($0 / 60))m", duration: $0)
            },
            selection: settings.coolingMode == .timed ? settings.forcedCoolingDuration : nil,
            tint: .blue
        ) { duration in
            coordinator.selectCoolingMode(duration == nil ? .forced : .timed, duration: duration)
        }
    }
}

struct ManualFanSlider: View {
    let selection: FanMode
    let select: (FanMode) -> Void
    @GestureState private var dragPosition: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var stops: [FanMode] { FanMode.sliderStops(current: selection) }
    private var index: Int { stops.firstIndex(of: selection) ?? 0 }

    var body: some View {
        let location = min(dragPosition ?? CGFloat(index), CGFloat(stops.count - 1))
        let current = Int(location.rounded())
        let glass = dragPosition != nil && !reduceTransparency
        GeometryReader { proxy in
            let width = proxy.size.width / CGFloat(stops.count)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.09))
                Capsule()
                    .fill(LinearGradient(colors: [.blue.opacity(0.78), .blue],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: width * (location + (glass ? 0.5 : 1)))
                    .opacity(min(1, Double(location) * 2))
                Capsule()
                    .fill(.white.opacity(glass ? 0 : 1))
                    .glassEffect(glass ? .clear.interactive() : .identity, in: Capsule())
                    .shadow(color: .black.opacity(glass ? 0 : 0.18), radius: 2, y: 1)
                    // Expand the glass beyond the track without changing its hit area.
                    .padding(glass && !reduceMotion ? -5 : 3)
                    .frame(width: width)
                    .offset(x: width * location)
                HStack(spacing: 0) {
                    ForEach(Array(stops.enumerated()), id: \.element) { position, mode in
                        Text(mode == .auto ? "Auto" : mode.displayName)
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(position == current ? (glass ? Color.primary : .black.opacity(0.84))
                                : position < current ? .white : .primary.opacity(0.78))
                            .frame(width: width)
                    }
                }
                .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : motion, value: location)
            .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: glass)
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($dragPosition) { value, state, _ in
                    state = position(value, width: width)
                }
                .onEnded { value in
                    guard abs(value.location.y - proxy.size.height / 2) <= proxy.size.height else { return }
                    commit(Int(position(value, width: width).rounded()))
                })
        }
        .frame(height: 34)
        .focusable()
        .focusEffectDisabled()
        .onMoveCommand { direction in
            if direction == .left { commit(index - 1) }
            if direction == .right { commit(index + 1) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.string("Manual Fan Speed"))
        .accessibilityValue(selection == .auto ? "Auto" : selection.displayName)
        .accessibilityAdjustableAction { direction in
            commit(index + (direction == .increment ? 1 : -1))
        }
        .help(L10n.string("Click or drag to start manual cooling. Auto stops manual cooling and keeps automatic rules enabled."))
    }

    private var motion: Animation {
        dragPosition == nil
            ? .spring(duration: 0.28, bounce: 0.16)
            : .interactiveSpring(response: 0.12, dampingFraction: 0.9)
    }

    // Preserve the grab point on the thumb. A press on the track instead
    // seeks directly to the pointer. Only the committed speed is quantized.
    private func position(_ drag: DragGesture.Value, width: CGFloat) -> CGFloat {
        guard width > 0 else { return CGFloat(index) }
        let start = drag.startLocation.x / width - 0.5
        let grabbedThumb = abs(start - CGFloat(index)) < 0.5
        let origin = grabbedThumb ? CGFloat(index) : start
        return min(max(origin + drag.translation.width / width, 0), CGFloat(stops.count - 1))
    }

    private func commit(_ position: Int) {
        guard stops.indices.contains(position), position != index else { return }
        select(stops[position])
    }
}
