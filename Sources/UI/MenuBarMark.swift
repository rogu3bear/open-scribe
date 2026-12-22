import SwiftUI
import AppKit

/// The menu bar mark: three strokes of a voice become three lines of type.
/// Every state shares one canvas, so neighboring menu bar items never move.
enum MenuBarMark: Hashable {
    case idle
    /// Lines written so far, from 0 to 3. The rest stay faint.
    case working(written: Double)
    /// Loudness from 0 to 4, and how many draft passages have arrived, up to 3.
    case recording(loudness: Int, passages: Int)
    case interrupted

    static let size = NSSize(width: 22, height: 16)
    @MainActor private static var drawn: [MenuBarMark: NSImage] = [:]

    @MainActor init(_ studio: Studio, still: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        let signal = studio.signal
        if studio.recording {
            if signal.mic.lost || (signal.mac != .off && signal.mac.lost) {
                self = .interrupted
            } else {
                // The loudest of the last three readings, so short pauses don't flicker.
                let peak = Double(studio.meter.suffix(3).max() ?? 0)
                let loudness = still ? 3 : min(4, Int((sqrt(peak / 0.12) * 4).rounded()))
                self = .recording(loudness: loudness, passages: min(3, studio.live.turns.count))
            }
        } else if studio.locked {
            // Quarter-line steps. A nil total leaves every line faint.
            self = .working(written: ((studio.progress ?? 0) * 12).rounded(.down) / 4)
        } else {
            self = .idle
        }
    }

    var label: String {
        switch self {
        case .idle: "Open Scribe"
        case .working: "Open Scribe working"
        case .recording: "Open Scribe recording"
        case .interrupted: "Open Scribe audio interrupted"
        }
    }

    /// Reuses finished drawings, so an unchanged state costs the menu bar nothing.
    @MainActor var image: NSImage {
        if let image = Self.drawn[self] { return image }
        let image = NSImage(size: Self.size, flipped: false) { _ in
            draw()
            return true
        }
        image.isTemplate = true
        Self.drawn[self] = image
        return image
    }

    // Half-point edges stay sharp on Retina displays.
    private func draw() {
        NSColor.black.setFill()
        switch self {
        case .idle: page(written: 3)
        case .working(let written): page(written: written)
        case .interrupted:
            let style = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            guard let symbol = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(style) else { return }
            symbol.draw(at: NSPoint(x: (Self.size.width - symbol.size.width) / 2, y: (Self.size.height - symbol.size.height) / 2),
                        from: .zero, operation: .sourceOver, fraction: 1)
        case .recording(let loudness, let passages):
            // A filled tile means recording, even when nobody is speaking.
            let tile = NSBezierPath(roundedRect: NSRect(origin: .zero, size: Self.size), xRadius: 4.5, yRadius: 4.5)
            tile.windingRule = .evenOdd
            let heights = [[1.5, 1.5, 1.5], [1.5, 3.5, 2.5], [3.5, 5.5, 4.5], [4.5, 8.5, 6.5], [5.5, 10.5, 8.5]][loudness]
            for (i, height) in heights.enumerated() {
                tile.append(stroke(NSRect(x: 3 + Double(i) * 3, y: 7.75 - height / 2, width: 1.5, height: height)))
            }
            let lines = [NSRect(x: 12.5, y: 10, width: 6.5, height: 1.5), NSRect(x: 12.5, y: 7, width: 6.5, height: 1.5),
                         NSRect(x: 12.5, y: 4, width: 4, height: 1.5)]
            lines.forEach { tile.append(stroke($0)) }
            tile.fill()
            NSColor.black.withAlphaComponent(0.6).setFill()
            lines.dropFirst(passages).forEach { stroke($0).fill() }
        }
    }

    private func page(written: Double) {
        for (i, height) in [5.5, 13.5, 8.5].enumerated() {
            stroke(NSRect(x: 2 + Double(i) * 3, y: 7.75 - height / 2, width: 1.5, height: height)).fill()
        }
        for (i, width) in [8.0, 8.0, 5.0].enumerated() {
            let line = NSRect(x: 12, y: 11 - Double(i) * 4, width: width, height: 1.5)
            let share = min(1, max(0, written - Double(i)))
            if share < 1 {
                NSColor.black.withAlphaComponent(0.35).setFill()
                stroke(line).fill()
                NSColor.black.setFill()
            }
            if share > 0 { stroke(NSRect(x: line.minX, y: line.minY, width: max(1.5, width * share), height: line.height)).fill() }
        }
    }

    private func stroke(_ rect: NSRect) -> NSBezierPath {
        NSBezierPath(roundedRect: rect, xRadius: 0.75, yRadius: 0.75)
    }
}

struct MenuBarIcon: View {
    let studio: Studio
    var body: some View {
        let mark = MenuBarMark(studio)
        Image(nsImage: mark.image).accessibilityLabel(mark.label)
    }
}
