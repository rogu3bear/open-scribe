import SwiftUI

/// Minimal, unstyled live draft: a toggle, the "Live — not final" marker,
/// and Rust's ordered lines with the same speaker-name rule the final
/// transcript uses. Nothing here is evidence; the final pass replaces it.
struct LiveDraftPane: View {
  @ObservedObject var model: LiveDraftTranscriptModel
  /// Session speakers, so a user's rename wins over "You" / "Others".
  var speakers: [NativeSessionSpeaker] = []
  /// Whether the toggle is offered (only while a recording can still draft).
  var showsToggle = true

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline) {
        Text("Live draft")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Text(LiveDraftTranscriptModel.notFinalText)
          .font(.callout)
          .foregroundStyle(.secondary)
        Spacer()
        if showsToggle {
          Toggle("Draft while recording", isOn: $model.isEnabled)
            .toggleStyle(.checkbox)
        }
      }
      if let status = model.statusText {
        Text(status).font(.callout).foregroundStyle(.secondary)
      }
      ForEach(model.lines) { line in
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(TranscriptSection.timestamp(line.offsetNanoseconds))
            .monospacedDigit()
            .foregroundStyle(.secondary)
          Text(Self.title(line, speakers: speakers))
            .foregroundStyle(.secondary)
          Text(line.text)
            .italic(line.kind == .gap)
            .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
      }
    }
    .accessibilityLabel("Live draft transcript, not final")
  }

  /// "You", "Others", or the renamed speaker; gaps keep the source too.
  static func title(_ line: LiveDraftLine, speakers: [NativeSessionSpeaker]) -> String {
    LiveDraftLine.speakerLabel(for: line.source, speakers: speakers)
  }
}
