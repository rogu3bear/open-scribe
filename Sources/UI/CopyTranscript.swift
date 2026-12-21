import AppKit
import SwiftUI

struct CopyTranscript: View {
    let text: () -> String
    @State private var copied: Bool?

    @MainActor static func write(_ text: String, to board: NSPasteboard) -> Bool {
        guard !text.isEmpty else { return false }
        board.clearContents()
        return board.setString(text, forType: .string)
    }

    var body: some View {
        Button {
            copied = Self.write(text(), to: .general)
        } label: {
            switch copied {
            case .some(true): Label("Copied", systemImage: "checkmark")
            case .some(false): Label("Retry", systemImage: "exclamationmark.triangle")
            case nil: Label("Copy All", systemImage: "doc.on.doc")
            }
        }
        .fixedSize()
        .help(copied == false ? "Copy failed. Try again." : "Copy the entire transcript with timestamps and speaker labels")
        .task(id: copied) {
            guard copied == true else { return }
            do { try await Task.sleep(for: .seconds(2)); copied = nil } catch {}
        }
    }
}
