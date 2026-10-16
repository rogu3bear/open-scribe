import AppKit

struct RuntimeSourcePresentation: Equatable, Sendable {
  let kind: NativeMediaSourceKind
  let name: String
  let lifecycle: String

  init(native: NativeRuntimeSourceSnapshot) {
    kind = native.kind
    name = native.displayName
    lifecycle = native.lifecycle
  }

  init(kind: NativeMediaSourceKind, name: String, lifecycle: String) {
    self.kind = kind
    self.name = name
    self.lifecycle = lifecycle
  }

  var stateText: String {
    switch lifecycle {
    case "required": "Waiting"
    case "opening": "Opening"
    case "open": "Ready"
    case "capturing": "Capturing"
    case "failed": "Failed"
    case "sealed": "Saved"
    default: lifecycle.replacingOccurrences(of: "_", with: " ").capitalized
    }
  }

  var symbolName: String {
    switch kind {
    case .microphone: "mic"
    case .applicationAudio: "macwindow"
    case .systemAudio: "speaker.wave.2"
    }
  }
}

struct RuntimePlayableMediaPresentation: Equatable, Sendable {
  let sourceDisplayName: String
  let availability: String
  let durationNanoseconds: UInt64
  let sampleCount: UInt64
  let byteLength: UInt64

  init(native: NativeRuntimePlayableMediaSnapshot) {
    sourceDisplayName = native.sourceDisplayName
    availability = native.availability
    durationNanoseconds = native.durationNanoseconds
    sampleCount = native.sampleCount
    byteLength = native.byteLength
  }

  var isPlayable: Bool {
    availability == "available" && sampleCount > 0 && byteLength > 0
  }

  var durationText: String {
    guard durationNanoseconds >= 1_000_000_000 else { return "Less than 1 second" }
    let elapsedSeconds = durationNanoseconds / 1_000_000_000
    let hours = elapsedSeconds / 3_600
    let minutes = (elapsedSeconds % 3_600) / 60
    let seconds = elapsedSeconds % 60
    return String(format: "%02llu:%02llu:%02llu", hours, minutes, seconds)
  }

  var statusText: String {
    switch availability {
    case "available": "Ready to play"
    case "unavailable": "Audio unavailable"
    case "corrupt": "Audio appears corrupt"
    default: "Playback unavailable"
    }
  }
}

struct RecoveredTrackPresentation: Identifiable {
  let playableSession: NativeRecoveredPlayableSession

  var source: RuntimeSourcePresentation {
    RuntimeSourcePresentation(
      kind: playableSession.sourceKind,
      name: playableSession.sourceDisplayName,
      lifecycle: "sealed"
    )
  }

  var id: String { playableSession.segmentId }

  var durationText: String {
    let totalMilliseconds = playableSession.durationNanoseconds / 1_000_000
    let hours = totalMilliseconds / 3_600_000
    let minutes = (totalMilliseconds % 3_600_000) / 60_000
    let seconds = (totalMilliseconds % 60_000) / 1_000
    let milliseconds = totalMilliseconds % 1_000
    return String(
      format: "%02llu:%02llu:%02llu.%03llu",
      hours,
      minutes,
      seconds,
      milliseconds
    )
  }
}

struct RuntimeSessionPresentation: Equatable, Sendable, Identifiable {
  let sessionId: String
  let title: String
  private(set) var lifecycle: String
  private(set) var health: String
  let elapsedSeconds: UInt64
  let journalDurable: Bool
  let mediaFilesOpen: Bool
  let interruptionReason: String?
  let recovered: Bool
  let hasCaptureTimeline: Bool
  let sources: [RuntimeSourcePresentation]
  let playableMedia: RuntimePlayableMediaPresentation?

  init(native: NativeRuntimeSessionSnapshot) {
    sessionId = native.sessionId
    title = native.title
    lifecycle = native.lifecycle
    health = native.health
    elapsedSeconds = native.elapsedSeconds
    journalDurable = native.journalDurable
    mediaFilesOpen = native.mediaFilesOpen
    interruptionReason = native.interruptionReason
    recovered = native.recovered
    hasCaptureTimeline = native.hasCaptureTimeline
    sources = native.sources.map(RuntimeSourcePresentation.init(native:))
    playableMedia = native.playableMedia.map(RuntimePlayableMediaPresentation.init(native:))
  }

  var id: String { sessionId }

  func hasVerifiedPreservedAudio(from recoveredSessions: [NativeRecoveredPlayableSession]) -> Bool {
    playableMedia?.isPlayable == true || !recoveredTracks(from: recoveredSessions).isEmpty
  }

  /// Imports have no required capture sources. Captures need Rust's saved
  /// clock calibration before transcripts or exports can use a shared timeline.
  var transcriptionUnavailableReason: String? {
    guard !hasCaptureTimeline, !sources.isEmpty else { return nil }
    return
      "This recording has no saved timing for its audio sources, so it cannot be transcribed or exported."
  }

  var isRecording: Bool {
    lifecycle == "recording" && health == "healthy" && journalDurable && mediaFilesOpen
  }

  /// The recorder journals a source failure before the next library snapshot
  /// can show it. Every surface reads the session through this one projection,
  /// so the header, sidebar, menu bar and the source-lost notice agree from
  /// the first frame instead of waiting for the next poll. The recorder only
  /// reports a loss while it is capturing, so a snapshot still reading
  /// "preparing" is behind it and is shown as the degraded recording too.
  func reconciled(liveSourceLossSessionId: String?) -> RuntimeSessionPresentation {
    guard liveSourceLossSessionId == sessionId,
      lifecycle == "recording" || lifecycle == "preparing", health == "healthy"
    else { return self }
    var reconciled = self
    reconciled.lifecycle = "recording"
    reconciled.health = "degraded"
    return reconciled
  }

  var isDegradedRecording: Bool {
    lifecycle == "recording" && health == "degraded"
  }

  var needsAttention: Bool {
    lifecycle == "interrupted" || health == "degraded"
  }

  /// A start that failed before any media was saved leaves nothing to review,
  /// so the only way forward is a new recording, whatever the lifecycle
  /// (recovery can settle such a session as `ready_for_review`).
  var captureStartFailed: Bool {
    interruptionReason == "capture_start_failed"
  }

  /// A recovered recording keeps the way to its preserved audio even once it
  /// reads "Recovered and ready", where the sidebar no longer marks it.
  func offersReviewPreservedAudio(hasPreservedAudio: Bool) -> Bool {
    hasPreservedAudio && (needsAttention || recovered)
  }

  func offersStartNewRecording(hasPreservedAudio: Bool) -> Bool {
    lifecycle == "interrupted" || (captureStartFailed && !hasPreservedAudio)
  }

  var pausedStatusSymbolName: String? {
    guard lifecycle == "paused", !needsAttention else { return nil }
    return SymbolResolver.pausedCaptureSymbolName
  }

  var captureStatusSymbolName: String {
    if lifecycle == "interrupted" || (recovered && needsAttention) {
      return SymbolResolver.captureSymbol(for: .recoveryRequired)
    }
    if needsAttention { return SymbolResolver.captureSymbol(for: .degraded) }
    if isRecording { return SymbolResolver.captureSymbol(for: .recording) }
    if let pausedStatusSymbolName { return pausedStatusSymbolName }
    let state: SymbolResolver.CaptureState =
      switch lifecycle {
      case "preparing", "recording", "finalizing": .starting
      case "ready_for_review": .ready
      default: .idle
      }
    return SymbolResolver.captureSymbol(for: state)
  }

  /// The sources capturing now, joined for speech: only what this session
  /// records, never a source the selection excluded.
  var capturingSourcesText: String {
    let names = sources.filter { $0.lifecycle == "capturing" }.map(\.name)
    return names.isEmpty ? "audio" : ListFormatter.localizedString(byJoining: names)
  }

  func recoveredTracks(
    from playableSessions: [NativeRecoveredPlayableSession]
  ) -> [RecoveredTrackPresentation] {
    guard recovered, playableMedia == nil else { return [] }

    return
      playableSessions
      .filter { $0.sessionId == sessionId }
      .map { RecoveredTrackPresentation(playableSession: $0) }
  }

  /// Surfaces without the recovered-track list fall back to the session's own
  /// playable media as the preserved-audio witness.
  var statusText: String {
    statusText(hasPreservedAudio: playableMedia?.isPlayable == true)
  }

  /// Uses the same start-failed check as the Start New Recording offer, so a
  /// start that never saved audio is never labelled as a recovered recording.
  func statusText(hasPreservedAudio: Bool) -> String {
    if captureStartFailed && !hasPreservedAudio { return "Could not start" }
    if recovered && needsAttention { return "Recovered partial recording" }
    if isDegradedRecording { return "Recording — degraded" }
    if let playableMedia { return playableMedia.statusText }
    return switch lifecycle {
    case "preparing": "Preparing to record…"
    case "recording": isRecording ? "Recording" : "Confirming recording…"
    case "paused": "Paused"
    case "finalizing": "Securing recording…"
    case "interrupted": interruptedStatusText
    case "ready_for_review": recovered ? "Recovered and ready" : "Saved locally"
    default: lifecycle.replacingOccurrences(of: "_", with: " ").capitalized
    }
  }

  /// The short lifecycle status matches the attention notice's headline for
  /// the causes that have one; crash recovery and other reasons stay generic.
  private var interruptedStatusText: String {
    switch interruptionReason {
    case "capture_failed", "permission_revoked": "Recording stopped"
    case "capture_start_failed": "Could not start"
    default: "Recording interrupted"
    }
  }

  var timerText: String {
    let hours = elapsedSeconds / 3_600
    let minutes = (elapsedSeconds % 3_600) / 60
    let seconds = elapsedSeconds % 60
    return String(format: "%02llu:%02llu:%02llu", hours, minutes, seconds)
  }

  var interruptionText: String? {
    guard let interruptionReason else { return nil }
    return switch interruptionReason {
    case "capture_start_failed": "Recording could not start. The attempt was kept so it can be reviewed."
    case "capture_failed": "An audio source failed; the audio recorded before that was preserved."
    case "first_sample_rejected": "The first audio could not be saved, so recording never started."
    case "stop_without_durable_sample":
      "Recording stopped before any audio from a required source was saved."
    case "segment_seal_failed":
      "The recording could not be finished; the audio saved so far was preserved."
    case "permission_revoked":
      "Capture permission was withdrawn; the audio recorded before that was preserved."
    default: "Recording was interrupted; what was saved before that was preserved."
    }
  }

  /// The main-window attention notice names the cause in its headline and
  /// glyph. Other reasons keep the single interruption message, and the
  /// lifecycle status stays "Recording interrupted" where there is no headline.
  var interruptionNotice: InterruptionNoticePresentation? {
    let headline: String
    let symbolName: String
    switch interruptionReason {
    case "capture_failed":
      headline = "Recording stopped. A microphone or audio source stopped."
      symbolName = "mic.slash"
    case "permission_revoked":
      headline = "Recording stopped. Permission to record was turned off."
      symbolName = "hand.raised.slash"
    case "capture_start_failed":
      headline = "Recording could not start. The attempt was kept so it can be reviewed."
      symbolName = "exclamationmark.circle"
    default:
      return nil
    }
    // Never read the same sentence twice: the body is dropped when it repeats the headline.
    let body = interruptionText == headline ? nil : interruptionText
    return InterruptionNoticePresentation(headline: headline, symbolName: symbolName, body: body)
  }

  var recoveryText: String {
    if recovered && needsAttention { return "Recovered partial recording" }
    if recovered { return "Recovered" }
    if lifecycle == "interrupted" { return "Recovery required" }
    if lifecycle == "ready_for_review" { return "Ready for review" }
    return "Not required"
  }
}

struct InterruptionNoticePresentation: Equatable, Sendable {
  let headline: String
  let symbolName: String
  /// The unchanged interruption facts; nil when they would only repeat the headline.
  let body: String?

  /// VoiceOver reads the headline first so each state sounds different.
  var accessibilityLabel: String {
    [headline, body].compactMap { $0 }.joined(separator: " ")
  }
}

enum SessionTimerBehavior: String, Equatable, Sendable {
  case hidden
  case advancing
  case frozen
}

struct SourcePresentation: Equatable, Sendable {
  let id: String
  let name: String
  let activity: String
  let health: String
  let healthDetail: String?
  let permission: String
  let permissionRecoveryHint: String?
}

struct SurfaceTruth: Equatable, Sendable {
  let label: String
  let timerText: String?
  let accessibilityValue: String
  let symbolName: String?
}

struct SessionPresentation: Equatable, Sendable {
  let fixtureName: String
  let sessionID: String
  let title: String
  let lifecycle: String
  let presentation: String
  let health: String
  let elapsedSeconds: UInt64
  let timerBehavior: SessionTimerBehavior
  let timerText: String?
  let label: String
  let primarySymbol: String?
  let fallbackSymbol: String?
  let accessibilityValue: String
  let announcement: String?
  let journalDurable: Bool
  let mediaFilesOpen: Bool
  let mediaSafe: Bool
  let recoveryStatus: String
  let recoverySummary: String?
  let sources: [SourcePresentation]

  init(native: NativeSessionSnapshot) {
    fixtureName = native.fixture
    sessionID = native.sessionId
    title = native.title
    lifecycle = native.lifecycle
    presentation = native.presentation
    health = native.health
    elapsedSeconds = native.elapsedSeconds
    timerBehavior = SessionTimerBehavior(rawValue: native.timerBehavior) ?? .hidden
    timerText = native.timerText
    label = native.label
    primarySymbol = native.primarySymbol
    fallbackSymbol = native.fallbackSymbol
    accessibilityValue = native.accessibilityValue
    announcement = native.announcement
    journalDurable = native.journalDurable
    mediaFilesOpen = native.mediaFilesOpen
    mediaSafe = native.mediaSafe
    recoveryStatus = native.recoveryStatus
    recoverySummary = native.recoverySummary
    sources = native.sources.map {
      SourcePresentation(
        id: $0.id,
        name: $0.name,
        activity: $0.activity,
        health: $0.health,
        healthDetail: $0.healthDetail,
        permission: $0.permission,
        permissionRecoveryHint: $0.permissionRecoveryHint
      )
    }
  }

  var isDurableRecording: Bool {
    lifecycle == "recording" && journalDurable && mediaFilesOpen
  }

  var isWarning: Bool {
    presentation == "recording_degraded" || presentation == "permission_revoked"
      || presentation == "recovery_required"
  }

  var resolvedSymbolName: String? {
    SymbolResolver.resolve(primary: primarySymbol, fallback: fallbackSymbol)
  }

  var surfaceTruth: SurfaceTruth {
    SurfaceTruth(
      label: label,
      timerText: timerText,
      accessibilityValue: accessibilityValue,
      symbolName: resolvedSymbolName
    )
  }

  var statusText: String {
    switch presentation {
    case "idle": "Idle"
    case "ready": "Ready"
    case "starting": "Starting…"
    case "recording": "Recording"
    case "paused": "Paused"
    case "finalizing": "Finalizing"
    case "recording_degraded": "Recording — degraded"
    case "permission_revoked": "Permission revoked"
    case "recovery_required": "Recovery required"
    case "complete": "Complete"
    default: label
    }
  }

  var nativeFixture: NativeFixture {
    switch fixtureName {
    case "ready": .ready
    case "starting": .starting
    case "recording": .recording
    case "paused": .paused
    case "finalizing": .finalizing
    case "recording_degraded": .recordingDegraded
    case "permission_revoked": .permissionRevoked
    case "recovery_required": .recoveryRequired
    case "complete": .complete
    default: .idle
    }
  }
}

enum FixtureCatalog {
  static func load() -> [SessionPresentation] {
    nativeFixtureCatalog().map(SessionPresentation.init(native:))
  }
}
