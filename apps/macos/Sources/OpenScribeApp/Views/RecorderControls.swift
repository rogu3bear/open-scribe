import AppKit
import SwiftUI

/// Pause, Resume, the microphone choices, and Add Marker for the recording in
/// progress. The toolbar and the menu bar show the same controls.
struct RecorderControls: View {
  @ObservedObject var recorder: LiveMicrophoneRecordingController
  @ObservedObject var store: RuntimeLibraryStore

  var body: some View {
    if recorder.canPause {
      HostedButton(
        title: ConversationControlLabels.pause, identifier: "Pause recording",
        shortcut: ConversationControlLabels.pauseShortcut
      ) {
        Task {
          await recorder.stop(pausing: true)
          store.refresh()
        }
      }
    }
    if recorder.canResume {
      HostedButton(
        title: "\(ConversationControlLabels.resume) — \(recorder.sourceSelectionPresentation.summary)",
        identifier: "Resume recording",
        shortcut: ConversationControlLabels.pauseShortcut
      ) {
        Task {
          await recorder.start(resuming: true)
          store.refresh()
        }
      }
    }
    if let microphoneName = recorder.replacementMicrophoneName {
      Button {
        recorder.confirmDifferentMicrophone()
        store.refresh()
      } label: {
        Text("Use \(microphoneName) instead")
          .lineLimit(1)
          .truncationMode(.middle)
      }
      .accessibilityLabel("Use \(microphoneName) instead")
      .help("Use \(microphoneName) instead of the previously selected microphone")
      Button("Keep the selected microphone") {
        recorder.dismissDifferentMicrophone()
        store.refresh()
      }
    } else if recorder.showsReconnect {
      Button("Reconnect microphone") {
        recorder.reconnectMicrophone()
        store.refresh()
      }
    }
    if recorder.canMark {
      HostedButton(
        title: ConversationControlLabels.addMarker, identifier: "Add marker",
        shortcut: ConversationControlLabels.markerShortcut
      ) {
        recorder.addMarker()
        store.refresh()
      }
    }
  }
}

/// Which sources the next recording captures. It is its own control, apart
/// from Record, in the toolbar and in the menu bar.
struct RecorderSourcesControl: View {
  enum Presentation { case panel(onClose: () -> Void), menu }

  @ObservedObject var recorder: LiveMicrophoneRecordingController
  @ObservedObject var store: RuntimeLibraryStore
  let presentation: Presentation
  @StateObject private var picker = RecorderApplicationPicker()

  var body: some View {
    let sourcesEnabled = recorder.canStart || recorder.canResume
    switch presentation {
    case .panel(let close):
      VStack(spacing: 0) {
        HStack(alignment: .center) {
          Text("Recording sources").scribeSectionHeading()
          Spacer()
          Button(action: close) {
            Image(systemName: "xmark").frame(width: 24, height: 24)
          }
          .buttonStyle(.borderless)
          .keyboardShortcut(.cancelAction)
          .accessibilityLabel("Close recording sources")
        }
        .padding(.horizontal, ScribeSpacing.standard)
        .padding(.vertical, ScribeSpacing.compact)
        Divider()
        ScrollView {
          VStack(alignment: .leading, spacing: ScribeSpacing.compact) {
            sourceSelectionSummary
            Divider()
            sourceButtons
              .pickerStyle(.radioGroup)
              .disabled(!sourcesEnabled)
            if let error = picker.errorMessage {
              CaptureIssueLabel(message: error, isFailure: true)
            }
            Text(
              "Source changes take effect when you record or resume."
            )
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(ScribeSpacing.standard)
        }
      }
      .frame(width: 320)
      .frame(maxHeight: .infinity, alignment: .top)
      .background(.regularMaterial)
      .overlay(alignment: .leading) { Divider() }
      .accessibilityElement(children: .contain)
    case .menu:
      Menu("Sources", systemImage: "slider.horizontal.3") {
        sourceSelectionSummary
        sourceButtons
        if let error = picker.errorMessage { CaptureIssueLabel(message: error, isFailure: true) }
      }
      .disabled(!sourcesEnabled)
      .help(recorder.sourceSelectionPresentation.help)
    }
  }

  @ViewBuilder private var sourceSelectionSummary: some View {
    Text(recorder.sourceSelectionPresentation.summary)
      .fixedSize(horizontal: false, vertical: true)
    if recorder.captureSelection.kind == .applicationAudio {
      Text("If you select a browser, its other tabs are in scope.")
        .font(.caption).foregroundStyle(.secondary)
    } else if recorder.captureSelection.kind == nil {
      Text("Choose computer audio to include voices you hear through headphones.")
        .font(.caption).foregroundStyle(.secondary)
    }
    if let notice = recorder.sourceSelectionPresentation.unavailableNotice {
      Text(notice)
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  @ViewBuilder private var sourceButtons: some View {
    if recorder.canStart, let inputs = recorder.microphoneInputs {
      Picker("Microphone", selection: Binding(
        get: { inputs.preferred?.uniqueID },
        set: { uid in
          if let uid {
            if let device = inputs.available.first(where: { $0.uniqueID == uid }) { inputs.select(device) }
          } else { inputs.select(nil) }
        }
      )) {
        Text(inputs.systemDefault.map { "Mac input (\($0.localizedName))" } ?? "Mac input")
          .tag(nil as String?)
        ForEach(inputs.available, id: \.uniqueID) { device in
          Text(device.localizedName).tag(Optional(device.uniqueID))
        }
        if let missing = inputs.preferred, inputs.next == nil {
          Text("\(missing.localizedName) (disconnected)").tag(Optional(missing.uniqueID)).disabled(true)
        }
      }
      if let message = inputs.unavailableMessage {
        Text(message).font(.caption).foregroundStyle(.secondary)
      }
    }
    Button("Microphone only") { select(.microphoneOnly) }
      .disabled(recorder.isMicrophoneRetired)
    Button(recorder.sourceSelectionPresentation.systemAudioOptionTitle) { select(.system) }
    Button("Choose an application…") {
      picker.onSelection = { selection in select(selection) }
      Task { await picker.choose() }
    }
    ForEach(picker.applications, id: \.processID) { application in
      Button(application.applicationName) { Task { await picker.select(application) } }
    }
  }

  private func select(_ selection: RecorderCaptureSelection) {
    recorder.selectCaptureSource(selection)
    store.refresh()
    if case .panel(let close) = presentation { close() }
  }
}

struct RecorderEventList: View {
  let events: [NativeRecorderEvent]
  var heading = "Markers and recording events"
  var body: some View {
    if !events.isEmpty {
      LazyVStack(alignment: .leading, spacing: ScribeSpacing.related) {
        Text(heading).scribeSectionHeading()
        ForEach(events, id: \.id) { event in
          HStack(alignment: .firstTextBaseline) {
            Text(
              String(
                format: "%02d:%02d", max(0, event.sessionNanoseconds / 1_000_000_000) / 60,
                max(0, event.sessionNanoseconds / 1_000_000_000) % 60)
            )
            .monospacedDigit().foregroundStyle(.secondary)
            Text(title(event))
          }
          .accessibilityElement(children: .combine)
        }
      }
    }
  }
  private func title(_ event: NativeRecorderEvent) -> String {
    switch event.kind {
    case .markerAdded: event.label.isEmpty ? "Marker" : event.label
    case .pauseRequested: "Pausing"
    case .stopRequested:
      switch CaptureStopOrigin(rawValue: event.label) {
      case .appTerminate: "Quit requested"
      case .storage: "Storage stopped the recording"
      case .sourceStopped: "Audio source stopped"
      case .systemSleep: "Stop requested for sleep"
      default: "Stop requested"
      }
    case .capturePaused: "Paused"
    case .resumeRequested: "Resuming"
    case .captureResumed: "Resumed"
    case .pausedSessionFinalized: "Saved while paused"
    case .sourceScopeSelected: "Selected: \(event.label)"
    case .storageObserved: "Storage: \(event.label)"
    case .sourceFailed: "\(event.label) stopped"
    case .microphoneRestoreRequested: "Reconnect microphone"
    case .microphoneRestoreCancelled: "Microphone reconnect cancelled"
    case .microphoneRetiredUnstarted: "Microphone stopped"
    case .systemSleepObserved: "Mac went to sleep"
    case .systemWakeObserved: "Mac woke"
    }
  }
}
