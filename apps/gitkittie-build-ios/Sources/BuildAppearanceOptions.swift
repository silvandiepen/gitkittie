import SwiftUI

struct BuildAppearanceOptions: View {
    @Binding var appearance: BuildAppearance
    var previewOnly = false
    @Environment(\.colorScheme) private var systemScheme

    var body: some View {
        Section("Live Preview") {
            VStack(alignment: .leading, spacing: CGFloat(appearance.sizing.spacing)) {
                Text("Your app").font(.system(.title2, design: fontDesign).bold())
                Text("A first look at your type and colors.").font(.system(.body, design: fontDesign))
                Text("Primary action")
                    .font(.system(.body, design: fontDesign).weight(.semibold))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .foregroundStyle(accentInk)
                    .background(accent ?? .blue, in: RoundedRectangle(cornerRadius: CGFloat(appearance.corners.radius ?? 12)))
            }
            .padding(CGFloat(appearance.sizing.spacing))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card)
            .environment(\.colorScheme, previewScheme)
            .clipShape(RoundedRectangle(cornerRadius: CGFloat(appearance.corners.radius ?? 12)))
        }

        if !previewOnly {
            Section {
                ColorPicker("Accent Color", selection: accentSelection, supportsOpacity: false)
                TextField("Accent hex, e.g. #4F8CFF", text: $appearance.accentHex)
                    .textInputAutocapitalization(.characters).autocorrectionDisabled()
                if !appearance.hasValidAccent {
                    Text("Enter six hex digits, or clear the field for the system accent.").font(.footnote)
                } else if appearance.accent != nil {
                    Button("Use System Accent") { appearance.accentHex = "" }
                }
                choices("Typography", selection: $appearance.typeface, values: BuildAppearance.Typeface.allCases)
                choices("Appearance", selection: $appearance.mode, values: BuildAppearance.Mode.allCases)
                choices("Sizing", selection: $appearance.sizing, values: BuildAppearance.Sizing.allCases)
                choices("Corner Rounding", selection: $appearance.corners, values: BuildAppearance.Corners.allCases)
                if appearance != .standard {
                    Button("Restore SwiftUI Defaults") { appearance = .standard }
                }
            } header: {
                Text("Customize")
            } footer: {
                Text("Leave every control at its default for a standard SwiftUI appearance.")
            }
        }
    }

    private func choices<Value: DesignChoice>(_ label: String, selection: Binding<Value>, values: [Value]) -> some View {
        Picker(label, selection: selection) {
            ForEach(values, id: \.self) { Text($0.label).tag($0) }
        }
    }

    private var accentSelection: Binding<Color> {
        Binding(get: { accent ?? .blue }, set: { color in
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            guard UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: nil) else { return }
            let channels = [red, green, blue].map { Int((min(max($0, 0), 1) * 255).rounded()) }
            appearance.accentHex = String(format: "#%02X%02X%02X", channels[0], channels[1], channels[2])
        })
    }

    private var accent: Color? {
        appearance.accent.map { value in
            Color(red: Double(value >> 16) / 255, green: Double((value >> 8) & 255) / 255,
                  blue: Double(value & 255) / 255)
        }
    }

    private var accentInk: Color {
        guard let value = appearance.accent else { return .white }
        let components = [value >> 16, (value >> 8) & 255, value & 255].map { component in
            let channel = Double(component) / 255
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * components[0] + 0.7152 * components[1] + 0.0722 * components[2]
        return luminance > 0.179 ? .black : .white
    }

    private var previewScheme: ColorScheme {
        switch appearance.mode {
        case .system: systemScheme
        case .light: .light
        case .dark: .dark
        }
    }

    private var fontDesign: Font.Design {
        switch appearance.typeface {
        case .system: .default
        case .rounded: .rounded
        case .serif: .serif
        case .monospaced: .monospaced
        }
    }
}
