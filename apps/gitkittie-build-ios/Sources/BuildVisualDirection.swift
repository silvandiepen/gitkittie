import SwiftUI

enum BuildVisualDirection: String, CaseIterable, Identifiable, Codable {
    case calm, playful, editorial, utility

    var id: String { rawValue }
    var name: String {
        switch self {
        case .calm: "Calm and minimal"
        case .playful: "Bright and playful"
        case .editorial: "Editorial"
        case .utility: "Clean and practical"
        }
    }

    var description: String {
        switch self {
        case .calm: "Quiet colors, generous spacing, and one clear action."
        case .playful: "Friendly shapes and bold accents."
        case .editorial: "Expressive type, strong hierarchy, and an image-led layout."
        case .utility: "System controls and compact, scannable information."
        }
    }

    var suggestedAppearance: BuildAppearance {
        switch self {
        case .calm: BuildAppearance(accentHex: "#557360", sizing: .spacious, corners: .subtle)
        case .playful: BuildAppearance(accentHex: "#8052C7", typeface: .rounded, corners: .rounded)
        case .editorial: BuildAppearance(accentHex: "#923D38", typeface: .serif, sizing: .spacious, corners: .subtle)
        case .utility: BuildAppearance(accentHex: "#244F91", sizing: .compact)
        }
    }

    var colors: [Color] {
        switch self {
        case .calm: [Color(red: 0.89, green: 0.91, blue: 0.85), Color(red: 0.33, green: 0.45, blue: 0.38)]
        case .playful: [Color(red: 1, green: 0.74, blue: 0.35), Color(red: 0.50, green: 0.32, blue: 0.78)]
        case .editorial: [Color(red: 0.93, green: 0.87, blue: 0.77), Color(red: 0.57, green: 0.24, blue: 0.22)]
        case .utility: [Color(red: 0.75, green: 0.82, blue: 0.91), Color(red: 0.14, green: 0.31, blue: 0.57)]
        }
    }
}

struct BuildVisualDirectionPicker: View {
    @Binding var direction: BuildVisualDirection?

    var body: some View {
        ForEach(BuildVisualDirection.allCases) { choice in
            Button {
                direction = direction == choice ? nil : choice
            } label: {
                HStack(spacing: 12) {
                    HStack(spacing: 3) {
                        ForEach(choice.colors.indices, id: \.self) { index in
                            Capsule().fill(choice.colors[index]).frame(width: 14, height: 28)
                        }
                    }
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(choice.name).foregroundStyle(.primary)
                        Text(choice.description).font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: direction == choice ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(direction == choice ? Theme.accentText : Color.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(direction == choice ? .isSelected : [])
        }
    }
}
