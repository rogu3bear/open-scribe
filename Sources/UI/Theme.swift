import SwiftUI

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16)/255, green: Double((hex >> 8) & 255)/255, blue: Double(hex & 255)/255)
    }
}

enum ScribeTheme: String, CaseIterable {
    case plum = "Plum", ocean = "Ocean", grove = "Grove", clay = "Clay", slate = "Slate"

    // The companion tone is reserved for the small numbered speaker marks.
    func tones(dark: Bool) -> (accent: Color, companion: Color) {
        let pair: (UInt32, UInt32) = switch self {
        case .plum:  dark ? (0xC8AFD6, 0xB7C8A4) : (0x70547E, 0x506644)
        case .ocean: dark ? (0x99C6DD, 0xDFB799) : (0x305F7B, 0x805537)
        case .grove: dark ? (0x99CDB7, 0xDAB0BF) : (0x37634F, 0x814C61)
        case .clay:  dark ? (0xE0B49E, 0x9FC9CE) : (0x854F3B, 0x396368)
        case .slate: dark ? (0xB4C3DB, 0xD5C3A1) : (0x4C5C74, 0x735C37)
        }
        return (Color(hex: pair.0), Color(hex: pair.1))
    }
}

struct Palette {
    let theme: ScribeTheme
    let dark: Bool
    let highContrast: Bool
    var ink: Color { Color(nsColor: .labelColor) }
    var paper: Color { Color(nsColor: .textBackgroundColor) }
    var panel: Color { Color(nsColor: .windowBackgroundColor) }
    var quiet: Color { highContrast ? ink : Color(nsColor: .secondaryLabelColor).mix(with: ink, by: 0.42) }
    var accent: Color { theme.tones(dark: dark).accent }
    var waveRemainder: Color { ink.opacity(highContrast ? 0.82 : 0.6) }
    var activeFill: Color { accent.opacity(dark ? 0.13 : 0.065) }
    var searchFill: Color { accent.opacity(dark ? 0.22 : 0.12) }
    var badgeFill: Color { accent.opacity(dark ? 0.09 : 0.05) }

    func status(_ color: NSColor) -> Color {
        highContrast ? ink : Color(nsColor: color).mix(with: ink, by: dark ? 0.38 : 0.46)
    }

    func voice(_ number: Int) -> Color {
        let tones = theme.tones(dark: dark)
        switch number % 3 {
        case 0: return tones.accent
        case 1: return tones.companion
        default: return quiet
        }
    }
}

extension EnvironmentValues {
    @Entry var palette = Palette(theme: .plum, dark: false, highContrast: false)
}

extension FocusedValues {
    @Entry var findTranscript: Binding<Bool>?
    @Entry var scribeEditor: Binding<Editor?>?
}

struct SoundStrip: View {
    @Environment(\.palette) private var palette
    let values: [Float]
    // Live metering has no playhead. Saved audio can play before transcription.
    var progress: Double?
    var body: some View {
        Canvas { context, size in
            guard !values.isEmpty else {
                // A recovered recording can be playable before transcription
                // has computed the waveform. Show the actual seek range.
                if let progress {
                    let line = CGRect(x: 0, y: size.height / 2 - 1.5, width: size.width, height: 3)
                    context.fill(Path(roundedRect: line, cornerRadius: 1.5), with: .color(palette.waveRemainder))
                    let width = size.width * min(1, max(0, progress))
                    context.fill(Path(CGRect(x: 0, y: line.minY, width: width, height: 3)), with: .color(palette.accent))
                }
                return
            }
            let count = max(1, min(values.count, Int(size.width / 4)))
            let dx = size.width / Double(count)
            let maxLevel = max(values.max() ?? 1, 0.08)
            let played = palette.accent
            let unplayed = palette.waveRemainder
            let position = progress.map { min(1, max(0, $0)) }
            for i in 0..<count {
                let fraction = Double(i) / Double(count)
                let peak = values[(i * values.count / count)..<((i+1) * values.count / count)].max() ?? 0
                let height = max(3, sqrt(Double(peak / maxLevel)) * (size.height - 7))
                let color = fraction < (position ?? 1) ? played : unplayed
                let rect = CGRect(x: Double(i) * dx, y: (size.height - height)/2, width: min(3, dx * 0.68), height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1.5),
                             with: .color(color))
            }
            if let position {
                let x = max(0, min(size.width - 2, position * size.width - 1))
                context.fill(Path(CGRect(x: x, y: 0, width: 2, height: size.height)), with: .color(palette.ink))
            }
        }
    }
}

extension View {
    func readingText() -> some View {
        font(.system(size: 15)).lineSpacing(4)
    }

    func pageTitle(_ size: CGFloat) -> some View {
        font(.system(size: size, weight: .semibold))
    }
}
