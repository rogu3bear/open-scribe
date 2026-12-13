import Foundation

/// Pure redaction shared by log emission, export and offscreen boundary checks.
enum DiagnosticPrivacy {
  static let maximumMessageLength = 240
  static let redactedMessage = "redacted=private_or_unbounded"

  private static let categories: Set<String> = [
    "Scenes", "Commands", "CaptureProof", "RecoveryProof", "Launch", "Library", "Performance",
    "redacted",
  ]
  private static let keys: Set<String> = [
    "scene", "rust_core_version", "fixture", "lifecycle", "presentation", "journal_durable",
    "media_files_open", "runtime_session", "command", "stage", "detail", "source", "generation",
    "sequence", "event", "callbacks", "written_frames", "last_progress_uptime_ns", "rust_state",
    "visible_state", "single_instance_failure", "microphone", "screen_capture", "operation",
    "milliseconds", "from", "to", "session", "code", "current", "saved", "count", "ready",
    "model", "result", "tracks", "segments", "phase", "origin", "redacted",
    "expected_channels", "actual_channels", "expected_frames", "actual_frames",
    "meet_end", "sent", "acked", "peak", "ack_gap_ms", "write_ms",
  ]
  // This is a log vocabulary, not a substring blacklist. Free text and unknown
  // upstream values have no diagnostic standing, even when short and path-free.
  // Stages and failure codes come from their enums below.
  private static let words: Set<String> = Set([
    "none", "unknown", "redacted", "private_or_unbounded", "true", "false", "admitted",
    "primary", "menu-bar", "live-session", "settings", "quit", "open-primary",
    "export-diagnostics", "export-diagnostics-failed", "microphone", "system_audio",
    "application_audio", "active", "inactive", "ended", "required", "healthy", "degraded",
    "idle", "requestingPermission", "preparing", "starting", "recording", "capturing", "pausing",
    "paused", "resuming", "stopping", "saved", "failed", "finalizing", "ready_for_review",
    "interrupted", "isolated", "deleted", "progress", "route_interrupted", "route_recovered",
    "writer_failed",
    "notDetermined", "restricted", "denied", "authorized", "not_authorized", "unavailable",
    "verified", "explicit-command", "first-sample-durable", "media-recovery",
    "awaiting-external-kill", "no-playable-session", "playback-not-admitted",
    "playback-wait-cancelled", "playback-open-failed", "playback-open-superseded",
    "playback-open-timeout", "playback-open-state-unavailable", "native-audio-engine", "launch",
    "scanning", "available", "invalid_evidence", "snapshot", "snapshot-failed",
    "rename", "renamed", "refused", "declare", "speech-catalog", "speech-install", "installed",
    "readiness_unavailable", "rejected", "transcription", "started", "committed", "cancelled",
    "ModelNotInstalled", "ModelRejected", "ModelReadiness", "NoTranscribableAudio",
    "DecodedAudioRejected", "DecodedAudioFormatRejected", "DecodedAudioChannelsMismatch",
    "DecodedAudioLengthMismatch", "EvidenceChanged",
    "Cancelled", "CapturePreempted", "Deferred", "TranscriptionFailed",
    "StorageFailure", "alreadyRunning", "library_snapshot", "launch_recovery",
    "launch_recovery_main", "playback_copy", "playback_copy_main",
  ])
  .union(CaptureProofStage.allCases.map(\.rawValue))
  .union(RecoveryProofStage.allCases.map(\.rawValue))
  .union(RecorderFailureCode.allCases.map(\.rawValue))

  static func isCategory(_ value: String) -> Bool {
    categories.contains(value)
  }

  static func sanitize(category: String, message: String) -> (category: String, message: String) {
    let safeCategory = categories.contains(category) ? category : "redacted"
    guard isBounded(message) else { return (safeCategory, redactedMessage) }
    let safeMessage = message.split(separator: " ").map { fragment in
      sanitizeFragment(String(fragment), depth: 0)
    }.joined(separator: " ")
    return (safeCategory, safeMessage)
  }

  static func isPrivate(_ text: String) -> Bool {
    !isBounded(text)
      || text.split(separator: " ").contains {
        sanitizeFragment(String($0), depth: 0) != $0
      }
  }

  /// A machine field, never arbitrary text from a session, file or Error.
  static func token(_ text: String) -> String {
    isBounded(text) && isValue(text) ? text : "redacted"
  }

  static func state(_ value: String) -> String {
    words.contains(value) ? value : "redacted"
  }

  static func session(_ value: String) -> String {
    UUID(uuidString: value) == nil ? "redacted" : value
  }

  static func model(_ value: String, file: Bool = false) -> String {
    if file && (!value.hasPrefix("ggml-") || !value.hasSuffix(".bin")) { return "redacted" }
    let name = file ? "whisper-" + String(value.dropFirst(5).dropLast(4)) : value
    guard name.hasPrefix("whisper-") else { return "redacted" }
    return matches(name, "^whisper-(tiny|base|small|medium|large)(\\.en)?(-q[0-9]+_[0-9]+)?$")
      ? value : "redacted"
  }

  static func metadata(_ value: String, pattern: String) -> String {
    isBounded(value) && matches(value, pattern) ? value : "redacted"
  }

  private static func isBounded(_ text: String) -> Bool {
    !text.isEmpty && text.utf8.count <= maximumMessageLength
      && !text.contains("/") && !text.contains("\\") && !text.contains("..")
      && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
  }

  private static func sanitizeFragment(_ fragment: String, depth: Int) -> String {
    guard depth <= 2 else { return "redacted" }
    guard let separator = fragment.firstIndex(of: "=") else {
      return state(fragment)
    }
    let key = String(fragment[..<separator])
    guard keys.contains(key) else { return "redacted" }
    let value = String(fragment[fragment.index(after: separator)...])
    let safeValue: String
    switch key {
    case "detail" where value.contains("="):
      safeValue = sanitizeFragment(value, depth: depth + 1)
    case "session", "current", "runtime_session":
      safeValue = value == "none" || value == "redacted" ? value : session(value)
    case "model": safeValue = model(value)
    case "generation", "sequence", "callbacks", "written_frames", "last_progress_uptime_ns",
      "milliseconds", "saved", "count", "ready", "tracks", "segments",
      "expected_channels", "actual_channels", "expected_frames", "actual_frames":
      safeValue = unsigned(value) ? value : "redacted"
    case "journal_durable", "media_files_open":
      safeValue = value == "true" || value == "false" ? value : "redacted"
    case "origin":
      safeValue = CaptureStopOrigin(rawValue: value) == nil ? "redacted" : value
    case "meet_end":
      safeValue = MeetEndReason(rawValue: value) == nil ? "redacted" : value
    case "sent", "acked", "peak", "ack_gap_ms", "write_ms":
      safeValue = unsigned(value) ? value : "redacted"
    case "rust_core_version":
      safeValue = metadata(value, pattern: "^[0-9]+\\.[0-9]+\\.[0-9]+$")
    case "single_instance_failure":
      safeValue = value == "alreadyRunning" || validOpenFailure(value) ? value : "redacted"
    case "detail" where value.hasPrefix("bytes-"):
      safeValue = isValue(value) ? value : "redacted"
    default: safeValue = state(value)
    }
    return key + "=" + safeValue
  }

  private static func isValue(_ value: String) -> Bool {
    if words.contains(value) || unsigned(value) { return true }
    if value.utf8.count == 36 && UUID(uuidString: value) != nil { return true }
    if value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
      let parts = value.split(separator: ".", omittingEmptySubsequences: false)
      if parts.count == 3 && parts.allSatisfy({ $0.count <= 8 && unsigned(String($0)) }) {
        return true
      }
    }
    if value.hasPrefix("whisper-") { return model(value) != "redacted" }
    if value.hasPrefix("bytes-") {
      let parts = value.split(separator: "-")
      return parts.count == 4 && parts[2] == "frames"
        && unsigned(String(parts[1])) && unsigned(String(parts[3]))
    }
    return validOpenFailure(value)
  }

  private static func validOpenFailure(_ value: String) -> Bool {
    value.hasPrefix("cannotOpen(") && value.hasSuffix(")")
      && unsigned(String(value.dropFirst(11).dropLast()))
  }

  private static func unsigned(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 20 && value.utf8.allSatisfy { (48...57).contains($0) }
      && UInt64(value) != nil
  }

  private static func matches(_ value: String, _ pattern: String) -> Bool {
    value.range(of: pattern, options: .regularExpression) != nil
  }
}

/// `origin=` values shared by the recorder and the diagnostic filter.
enum CaptureStopOrigin: String, Sendable {
  case user
  case appTerminate = "app_terminate"
  case storage
  case sourceStopped = "source_stopped"
  case systemSleep = "system_sleep"
  case proof
}

/// `stage=` values of the CaptureProof category. Proof scripts read
/// `requested`, `capturing`, `saved` and `failed`.
enum CaptureProofStage: String, CaseIterable, Sendable {
  case meetTerminal = "meet-terminal"
  case requested, capturing, saved, failed, phase, mixdown
  case stopRequested = "stop-requested"
}

enum MeetEndReason: String, Sendable {
  case user, interrupted, overrun, document, muted, navigation, closed, packet, reply, connection
  case audioTimeout, ackTimeout, socketEOF, socketRead, socketTimeout, invalidFrame, writeFailure, clockDrift
}

/// `stage=` values of the RecoveryProof category. Proof scripts read the
/// capture, recovery and playback stages.
enum RecoveryProofStage: String, CaseIterable, Sendable {
  case captureProofRefused = "capture-proof-refused"
  case captureRequested = "capture-requested"
  case captureDurable = "capture-durable"
  case captureFailed = "capture-failed"
  case recoveryEmpty = "recovery-empty"
  case recoveryFailed = "recovery-failed"
  case recovered
  case playbackRequested = "playback-requested"
  case playbackOpened = "playback-opened"
  case playbackStarted = "playback-started"
  case playbackStopped = "playback-stopped"
  case playbackFailed = "playback-failed"
  case scanStarted = "scan-started"
  case scanFinished = "scan-finished"
  case scanCancelled = "scan-cancelled"
  case scanRejected = "scan-rejected"
  case scanFailed = "scan-failed"
}

/// Why a recording failed or lost a source. `rawValue` reaches logs as
/// `code=`; adapter errors map onto these exhaustively.
enum RecorderFailureCode: String, CaseIterable, Sendable {
  case permissionNotDetermined = "permission-notDetermined"
  case permissionDenied = "permission-denied"
  case permissionRestricted = "permission-restricted"
  case permissionAuthorized = "permission-authorized"
  case permissionRevoked = "permission-revoked"
  case captureStartOrSetup = "capture-start-or-setup"
  case captureRouteInterrupted = "capture-route-interrupted"
  case captureInvalidInputFormat = "capture-invalidInputFormat"
  case captureAlreadyStarted = "capture-alreadyStarted"
  case captureBufferPoolExhausted = "capture-bufferPoolExhausted"
  case captureBufferFrameCapacityExceeded = "capture-bufferFrameCapacityExceeded"
  case captureBufferLayoutMismatch = "capture-bufferLayoutMismatch"
  case captureBufferByteSizeMismatch = "capture-bufferByteSizeMismatch"
  case captureMissingHostTime = "capture-missingHostTime"
  case captureWriterFailed = "capture-writerFailed"
  case captureInputDeviceUnavailable = "capture-inputDeviceUnavailable"
  case captureInputDeviceChanged = "capture-inputDeviceChanged"
  case systemAudioUnavailable = "system-audio-unavailable"
  case systemAudioStop = "system-audio-stop"
  case systemAudioNoDisplayAvailable = "system-audio-noDisplayAvailable"
  case systemAudioAlreadyStarted = "system-audio-alreadyStarted"
  case systemAudioOutputRegistrationFailed = "system-audio-outputRegistrationFailed"
  case systemAudioInvalidSampleBuffer = "system-audio-invalidSampleBuffer"
  case systemAudioWriterFailed = "system-audio-writerFailed"
  case systemAudioStreamStopped = "system-audio-streamStopped"
  case systemAudioUserStopped = "system-audio-userStopped"
  case systemAudioPermissionDenied = "system-audio-permissionDenied"
  case microphoneRestoreStart = "microphone-restore-start"
  case microphoneRestoreTimeout = "microphone-restore-timeout"
  case durablePreparation = "durable-preparation"
  case mediaOpenEvidence = "media-open-evidence"
  case firstSampleEvidence = "first-sample-evidence"
  case recordingAuthority = "recording-authority"
  case segmentSeal = "segment-seal"
  case requiredSourcePlan = "required-source-plan"
  case sourceFailureEvidence = "source-failure-evidence"
  case sourceFailureSample = "source-failure-sample"
  case managedRoot = "managed-root"
  case noDurableSample = "no-durable-sample"
  case storageObservationFailed = "storage-observation-failed"
  case applicationExited = "application-exited"
  case startupAudioTimeout = "startup-audio-timeout"
}
