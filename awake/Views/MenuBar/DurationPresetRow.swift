import SwiftUI

struct DurationPresetRow: View {
    let presets: [TimerPreset]
    let selection: TimeInterval?
    let tint: Color
    let select: (TimeInterval?) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)

    var body: some View {
        HStack(spacing: 4) {
            presetButton(nil)
                .help(L10n.string("Indefinitely"))
            ForEach(presets) { preset in
                presetButton(preset)
            }
        }
        .buttonStyle(.plain)
    }

    private func presetButton(_ preset: TimerPreset?) -> some View {
        let selected = selection == preset?.duration
        let title = L10n.string(preset?.title ?? "Indefinitely")
        return Button {
            select(preset?.duration)
        } label: {
            Text(preset == nil ? "∞" : title)
                .font(.system(size: preset == nil ? 16 : 11, weight: selected ? .bold : .medium))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .foregroundStyle(selected && colorScheme == .dark ? tint.mix(with: .white, by: 0.4) : Color.primary)
                .background {
                    if selected {
                        shape.fill(tint.opacity(colorScheme == .dark ? 0.27 : 0.36))
                    }
                    shape.fill(Color.primary.opacity(0.08))
                }
                .contentShape(shape)
        }
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
