import AppKit
import Combine
import SwiftUI

/// The recording in progress: status, title, sources, Copy So Far, the
/// window's notices, markers, and the live interview.
struct CompactLiveView: View {
  @ObservedObject var store: RuntimeLibraryStore
  @ObservedObject var liveRecording: LiveMicrophoneRecordingController
  @ObservedObject var context: ContextScopeModel
  /// Copy So Far acts through the window's one action owner; it copies the
  /// Draft windows stored so far.
  let actions: ConversationActions?
  let notices: WindowNotices

  @MainActor
  init(
    store: RuntimeLibraryStore,
    liveRecording: LiveMicrophoneRecordingController,
    context: ContextScopeModel? = nil,
    actions: ConversationActions? = nil,
    notices: WindowNotices = .none
  ) {
    self.store = store
    self.liveRecording = liveRecording
    self.context = context ?? ContextScopeModel(binding: { nil })
    self.actions = actions
    self.notices = notices
  }

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        InterviewColumn {
          VStack(alignment: .leading, spacing: 0) {
            if store.currentSession != nil {
              noticeList
                .padding(.top, 14)
              let events = liveRecording.recorderDetail?.events ?? []
              let markers = markerRows(events)
              if !markers.isEmpty {
                HostedList(
                  heading: "Markers", identifier: "Live markers", rows: markers, lead: .stampText)
                InterviewRule().padding(.vertical, 20)
              }
              LiveTranscriptColumn(captions: liveRecording.liveCaptions)
              Color.clear.frame(height: 1).id("live-end")
              recordingDetails(events: events)
                .padding(.top, 40)
            } else {
              WindowNoticeList(notices: notices)
                .padding(.top, 14)
              Text(
                "Choose your audio sources, then press Record. Live captions appear here when available."
              )
              .font(Interview.speech())
              .foregroundStyle(Interview.quiet)
              .fixedSize(horizontal: false, vertical: true)
              .padding(.top, 14)
            }
          }
          .padding(.bottom, 64)
        }
      }
      .safeAreaInset(edge: .top, spacing: 0) {
        recordingHeader
      }
      .background(Interview.paper)
      .onReceive(
        liveRecording.liveCaptions.$lines.map { _ in () }
          .merge(with: liveRecording.liveCaptions.$current.map { _ in () })
          .throttle(for: .milliseconds(150), scheduler: RunLoop.main, latest: true)
      ) { _ in
        let captions = liveRecording.liveCaptions
        guard followsLive, !captions.lines.isEmpty || !captions.current.isEmpty else { return }
        proxy.scrollTo("live-end")
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .onAppear {
      AppTelemetry.runtimeSceneAppeared("live-session", session: store.currentSession)
    }
  }

  @State private var followsLive = true
  @State private var copyNote: String?

  private var recordingHeader: some View {
    VStack(spacing: 0) {
      InterviewColumn {
        VStack(alignment: .leading, spacing: 6) {
          if let current = store.currentSession {
            Text(ConversationIdentityPresentation.title(for: current))
              .font(Interview.title())
              .foregroundStyle(Interview.ink)
              .textSelection(.enabled)
              .lineLimit(2)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityAddTraits(.isHeader)
          }
          statusLine
          if let current = store.currentSession {
            let sourceText = current.sources.map { source in
              switch source.lifecycle {
              case .capturing where current.recordingHealth != nil:
                current.isDegradedRecording ? "\(source.name) continues" : source.name
              case .failed: "\(source.name) stopped"
              case nil: "\(source.name) unconfirmed"
              case .required, .opening, .open, .capturing, .sealed, .unavailable:
                "\(source.name): \(source.stateText)"
              }
            }.joined(separator: "  ·  ")
            if !sourceText.isEmpty {
              Text(sourceText)
                .font(Interview.meta)
                .foregroundStyle(Interview.quiet)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            }
            actionRow
          }
        }
        .padding(.vertical, 10)
      }
      InterviewRule()
    }
    .background(Interview.paper)
  }

  private var status: CaptureStatusPresentation {
    CaptureStatusPresentation.current(
      session: store.currentSession, snapshotStale: store.isSnapshotStale,
      livePhase: liveRecording.phase, liveText: liveRecording.statusText)
  }

  /// "● Recording  12:04", the word and the timer always together.
  private var statusLine: some View {
    let status = status
    return HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: status.symbolName)
        .foregroundStyle(status.tint.color)
      Text(status.text)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(status.tint == .quiet ? Interview.quiet : Interview.ink)
      if let timer = status.timer {
        Text(timer)
          .font(.system(size: 13, weight: .medium).monospacedDigit())
          .foregroundStyle(Interview.quiet)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilityStatus)
  }

  private var actionRow: some View {
    HStack(spacing: 12) {
      Button {
        copySoFar()
      } label: {
        Label("Copy So Far", systemImage: "doc.on.doc")
      }
      .controlSize(.large)
      .disabled(actions == nil || liveRecording.liveCaptions.lines.isEmpty)
      .help("Copy the live transcript so far")
      Toggle("Follow", isOn: $followsLive)
        .toggleStyle(.checkbox)
        .font(Interview.meta)
        .foregroundStyle(Interview.quiet)
        .help("Keep the newest words in view")
      if let copyNote {
        Label(copyNote, systemImage: "checkmark")
          .font(Interview.meta)
          .foregroundStyle(Interview.quiet)
          .accessibilityHidden(true)
      }
      Spacer()
    }
  }

  private var noticeList: some View {
    VStack(alignment: .leading, spacing: 0) {
      WindowNoticeList(notices: notices)
      HostedText(
        text: storagePressureNotice, identifier: "Storage notice",
        font: .preferredFont(forTextStyle: .callout), maximumLines: 3)
      .padding(.bottom, storagePressureNotice == nil ? 0 : 10)
      LiveCaptionStatusNotice(captions: liveRecording.liveCaptions)
      if liveRecording.contextBinding != nil {
        ContextInspector(model: context)
          .padding(.top, 10)
      }
    }
  }

  /// Markers written while capture is open. Each names the stored session
  /// time and does not play while the writer holds the file.
  private func markerRows(_ events: [NativeRecorderEvent]) -> [HostedListRow] {
    events.filter { $0.kind == .markerAdded }.map { marker in
      let stamp = transcriptClock(nanoseconds: marker.sessionNanoseconds)
      return HostedListRow(
        id: marker.id, lead: stamp, detail: marker.label.isEmpty ? "Marker" : marker.label,
        label: ConversationControlLabels.liveMarkerAccessibility(stamp: stamp, label: marker.label))
    }
  }

  @ViewBuilder private func recordingDetails(events: [NativeRecorderEvent]) -> some View {
    let details = events.filter { $0.kind != .markerAdded }
    if !details.isEmpty {
      DisclosureGroup("Recording events") {
        ScrollView {
          RecorderEventList(events: details, heading: "Events")
        }
        .frame(maxHeight: 180)
      }
      .font(Interview.meta)
      .foregroundStyle(Interview.quiet)
    }
  }

  private func copySoFar() {
    guard let actions, let current = store.currentSession else { return }
    Task {
      guard let note = await actions.copy(current) else { return }
      copyNote = note
      try? await Task.sleep(nanoseconds: 2_000_000_000)
      if copyNote == note { copyNote = nil }
    }
  }

  var statusSymbol: String { status.symbolName }

  var storagePressureNotice: String? { liveRecording.storagePressureNotice }

  var accessibilityStatus: String {
    var base = status.accessibilityText
    if liveRecording.phase != .requestingPermission, let current = store.currentSession {
      // Only a confirmed recording already names its capturing sources in the status.
      let otherSources = current.sources.filter {
        current.recordingHealth == nil || $0.lifecycle != .capturing
      }
      if !otherSources.isEmpty {
        let details = otherSources.map { "\($0.name): \($0.stateText)" }
        base += ". " + details.joined(separator: ", ") + "."
      }
    }
    guard let storagePressureNotice else { return base }
    return "\(base) \(storagePressureNotice)"
  }
}

/// The words of the recording in progress, as an interview: each settled
/// phrase on its own line in ink, with the speaker's name where the voice
/// changes, and the phrase still being heard in quiet ink beneath them.
/// Phrases are shown as they settle and never merged on screen. Nothing here
/// waits for the recognizer; capture never depends on it.
struct LiveTranscriptColumn: View {
  @ObservedObject var captions: LiveCaptionModel

  var body: some View {
    let settled = captions.lines
    let current = [captions.current[.microphone], captions.current[.computer]].compactMap { $0 }
      .sorted { $0.startNanoseconds < $1.startNanoseconds }
    LazyVStack(alignment: .leading, spacing: 0) {
      if settled.isEmpty, current.isEmpty {
        Text(emptyText)
          .font(Interview.speech())
          .foregroundStyle(Interview.quiet)
          .fixedSize(horizontal: false, vertical: true)
      } else {
        Text(ConversationControlLabels.draftState)
          .font(Interview.meta)
          .foregroundStyle(Interview.quiet)
      }
      // Settled lines redraw only when one is added, not with every word.
      SettledLiveLines(lines: settled).equatable()
      ForEach(Array(current.enumerated()), id: \.element.id) { index, line in
        LiveLineRow(
          line: line,
          startsTurn: (index == 0 ? settled.last?.speaker : current[index - 1].speaker)
            != line.speaker)
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Draft transcript")
  }

  private var emptyText: String {
    switch captions.status {
    case .listening: "Listening. Words appear here as people speak."
    case .off, .unavailable: "You can transcribe the saved audio after recording."
    case .idle: "Live captions appear here when ready."
    }
  }
}

/// The settled live lines, one row per phrase in time order.
private struct SettledLiveLines: View, Equatable {
  let lines: [LiveCaptionLine]

  var body: some View {
    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
      LiveLineRow(line: line, startsTurn: index == 0 || lines[index - 1].speaker != line.speaker)
    }
  }
}

/// One live phrase: its time, the speaker's name where the voice changes,
/// and the words, in ink once settled and quiet ink while still heard.
struct LiveLineRow: View {
  let line: LiveCaptionLine
  let startsTurn: Bool

  var body: some View {
    HStack(alignment: .top, spacing: 0) {
      Text(transcriptClock(nanoseconds: line.startNanoseconds))
        .font(Interview.stamp)
        .foregroundStyle(Interview.quiet)
        .frame(width: Interview.shoulder - 12, alignment: .trailing)
        .padding(.trailing, 12)
        .padding(.top, 4)
        .accessibilityHidden(true)
      LivePhraseText(line: line, startsTurn: startsTurn)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: Interview.measure, alignment: .leading)
      Spacer(minLength: 0)
    }
    .interviewMargins()
    .padding(.top, startsTurn ? Interview.turnSpacing : 6)
  }

}

/// One native owner for both selection and the spoken label. A SwiftUI label
/// override on selectable text can call back into the platform label getter.
private struct LivePhraseText: NSViewRepresentable {
  let line: LiveCaptionLine
  let startsTurn: Bool

  func makeNSView(context: Context) -> HostedTextView {
    let field = HostedTextView()
    field.isSelectable = true
    return field
  }

  func updateNSView(_ field: HostedTextView, context: Context) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = Interview.speechLineSpacing
    let result = NSMutableAttributedString()
    if startsTurn {
      result.append(NSAttributedString(string: line.speaker.uppercased() + "  ", attributes: [
        .font: NSFont.systemFont(ofSize: 12, weight: .bold), .foregroundColor: NSColor(Interview.ink),
        .kern: 0.6, .paragraphStyle: paragraph,
      ]))
    }
    let font = NSFont.systemFont(ofSize: 17)
    let serif = font.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: 0) }
    result.append(NSAttributedString(string: line.text, attributes: [
      .font: serif ?? font, .foregroundColor: NSColor(line.isFinal ? Interview.ink : Interview.quiet),
      .paragraphStyle: paragraph,
    ]))
    if !field.attributedStringValue.isEqual(to: result) { field.attributedStringValue = result }
    field.setAccessibilityLabel(
      "\(line.speaker): \(line.text)\(line.isFinal ? "" : ". Still listening.")")
    field.setAccessibilityHelp("At \(transcriptClock(nanoseconds: line.startNanoseconds))")
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: HostedTextView, context: Context) -> CGSize? {
    nsView.hostedSize(width: proposal.width)
  }
}

/// Why the live transcript is not running, with the one action that helps.
struct LiveCaptionStatusNotice: View {
  @ObservedObject var captions: LiveCaptionModel

  var body: some View {
    switch captions.status {
    case .unavailable(let reason):
      InterviewNotice(message: reason)
    case .off:
      InterviewNotice(
        message: "The live transcript is off.",
        actions: [("Turn On for Next Recording", { captions.isEnabled = true })])
    case .idle, .listening:
      EmptyView()
    }
  }
}
