import Foundation
import Security

struct DiagnosticEvent: Equatable, Sendable, Identifiable {
  let id: UUID
  let recordedAt: Date
  let category: String
  let message: String

  init(category: String, message: String, recordedAt: Date = Date(), id: UUID = UUID()) {
    self.id = id
    self.recordedAt = recordedAt
    self.category = category
    self.message = message
  }
}

/// A bounded, process-local record of privacy-safe log lines. It never leaves
/// the Mac and never stores transcript text, names, or file paths.
final class DiagnosticJournal: @unchecked Sendable {
  static let shared = DiagnosticJournal()
  static let limit = 80

  private let lock = NSLock()
  private var events: [DiagnosticEvent] = []
  private var nextSequence: UInt64 = 1
  private var sink: DiagnosticFileSink?
  private var storageCritical = false

  /// The production launch path attaches the rolling file. Tests attach one
  /// in a temporary directory, so nothing writes into a real library.
  func attach(_ sink: DiagnosticFileSink?) {
    lock.lock()
    self.sink = sink
    lock.unlock()
  }

  var attachedSink: DiagnosticFileSink? {
    lock.lock()
    defer { lock.unlock() }
    return sink
  }

  /// At the critical level diagnostic file I/O is skipped and counted, so it
  /// never spends the storage reserve.
  func setStorageCritical(_ critical: Bool) {
    lock.lock()
    storageCritical = critical
    lock.unlock()
  }

  /// Records one structured entry in the ring and the rolling file. Returns
  /// the sanitized line both sinks received.
  @discardableResult
  func record(_ entry: DiagnosticEntry, at date: Date = Date()) -> DiagnosticEvent {
    lock.lock()
    let sequence = nextSequence
    nextSequence += 1
    let sink = self.sink
    let critical = storageCritical
    lock.unlock()
    let safe = DiagnosticPrivacy.sanitize(
      category: entry.category, message: entry.message(seq: sequence))
    append(DiagnosticEvent(category: safe.category, message: safe.message, recordedAt: date))
    if let sink {
      if critical {
        sink.countDropped()
      } else {
        sink.append(DiagnosticFileSink.object(message: safe.message, at: date))
      }
    }
    return DiagnosticEvent(category: safe.category, message: safe.message, recordedAt: date)
  }

  func record(category: String, message: String) {
    let safe = DiagnosticPrivacy.sanitize(category: category, message: message)
    append(DiagnosticEvent(category: safe.category, message: safe.message))
  }

  private func append(_ event: DiagnosticEvent) {
    lock.lock()
    events.append(event)
    if events.count > Self.limit {
      events.removeFirst(events.count - Self.limit)
    }
    let snapshot = events
    lock.unlock()
    // Settings observes this copy. Publishing on the next main-actor turn
    // keeps a note recorded during a view update from redrawing that update.
    DispatchQueue.main.async {
      DiagnosticLog.shared.replace(snapshot)
    }
  }

  func recent() -> [DiagnosticEvent] {
    lock.lock()
    defer { lock.unlock() }
    return events
  }

  func resetForTest() {
    lock.lock()
    events.removeAll()
    nextSequence = 1
    sink = nil
    storageCritical = false
    lock.unlock()
  }
}

/// One OS-DIAG-1 entry (SPEC.md v3 §1). Capture and Transcript share it.
/// Values are closed tokens; `DiagnosticPrivacy` still validates every one.
struct DiagnosticEntry: Equatable, Sendable {
  enum Lane: String, Sendable { case capture, recovery, transcript, proof }
  enum Level: String, Sendable { case info, degraded, error }

  var lane: Lane
  var level: Level
  var code: String
  var sessionId: String = "none"
  var runId: String = "none"
  var attemptSeq: UInt64 = 1
  var source: String?
  var recordingContinues: Bool?
  var journalDurable: Bool?
  var journalSeq: UInt64?
  var cause: String?
  /// Context only (`failure_code`, `writer_generation`, `segment_id`,
  /// `storage_level`, `available_bytes`, `action`, `notice_id`, `disposition`).
  var context: [DiagnosticField] = []

  /// The os_log category for the lane: the existing `CaptureProof` and
  /// `RecoveryProof`, plus `Transcript`, the only new one (SPEC.md v4 §1.1).
  var category: String {
    switch lane {
    case .transcript: "Transcript"
    case .recovery: "RecoveryProof"
    case .capture, .proof: "CaptureProof"
    }
  }

  func message(seq: UInt64) -> String {
    var parts = [
      "code=\(code)", "level=\(level.rawValue)", "lane=\(lane.rawValue)",
      "session_id=\(sessionId.lowercased())", "run_id=\(runId.lowercased())",
      "attempt_seq=\(attemptSeq)", "seq=\(seq)",
    ]
    if let source { parts.append("source=\(source)") }
    if let recordingContinues { parts.append("recording_continues=\(recordingContinues)") }
    if let journalDurable { parts.append("journal_durable=\(journalDurable)") }
    if let journalSeq { parts.append("journal_seq=\(journalSeq)") }
    parts.append("cause=\(cause ?? "none")")
    parts += context.map { field in
      let identifier = ["notice_id", "segment_id", "track_id"].contains(field.key)
      return "\(field.key)=\(identifier ? field.value.lowercased() : field.value)"
    }
    return parts.joined(separator: " ")
  }
}

struct DiagnosticField: Equatable, Sendable {
  let key: String
  let value: String
  init(_ key: String, _ value: String) {
    self.key = key
    self.value = value
  }
}

/// Closed cause tokens for a preserved `Error`. Never the error's text.
enum DiagnosticCause {
  static func token(_ error: Error) -> String {
    switch error {
    case let error as ManagedCAFWriterError: return caseName(error)
    case MicrophoneCaptureAdapterError.writerFailed(let cause): return cause
    case SystemAudioCaptureAdapterError.writerFailed(let cause): return cause
    case SystemAudioCaptureAdapterError.streamStopped(let cause): return cause
    case let error as MicrophoneCaptureAdapterError: return error.description
    case let error as SystemAudioCaptureAdapterError: return error.description
    case let error as NativeStorageError: return "rust-\(caseName(error))"
    case let error as POSIXError: return "posix-\(error.code.rawValue)"
    default: break
    }
    let nsError = error as NSError
    if nsError.domain == NSPOSIXErrorDomain { return "posix-\(nsError.code)" }
    if nsError.domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain" {
      return "scstream-\(abs(nsError.code))"
    }
    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
      underlying.domain == NSPOSIXErrorDomain
    {
      return "posix-\(underlying.code)"
    }
    return "unclassified"
  }

  /// The enum case without its associated values, which may carry text.
  private static func caseName(_ value: Any) -> String {
    String(String(describing: value).prefix { $0 != "(" })
  }
}

/// The rolling JSONL sink: four files of at most 1 MiB, written on one serial
/// utility queue with `O_APPEND` and no fsync. It never throws into callers;
/// a failed write is counted in `sink_dropped`. Open notices are carried into
/// each new file so a rotation never loses one.
final class DiagnosticFileSink: @unchecked Sendable {
  static let fileCount = 4
  static let maximumFileBytes = 1 << 20
  static let directoryName = "Diagnostics"

  let directory: URL
  let maximumFileBytes: Int
  private let queue = DispatchQueue(label: "app.open-scribe.diagnostics-sink", qos: .utility)
  private let lock = NSLock()
  private var dropped: UInt64 = 0
  private var openNotices: [String: [String: Any]] = [:]
  private var noticeOrder: [String] = []

  init(directory: URL, maximumFileBytes: Int = DiagnosticFileSink.maximumFileBytes) {
    self.directory = directory
    self.maximumFileBytes = maximumFileBytes
    queue.sync { replay() }
  }

  func fileURL(_ index: Int) -> URL {
    directory.appendingPathComponent("diagnostics-\(index).jsonl", isDirectory: false)
  }

  var droppedCount: UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return dropped
  }

  func countDropped() {
    lock.lock()
    dropped += 1
    lock.unlock()
  }

  /// Waits for every queued write. Export and tests call this.
  func flush() { queue.sync {} }

  /// Notices raised and not yet acted on or resolved, oldest first, as the
  /// file recorded them. Launch rebuilds its banners from these.
  func unresolvedNotices() -> [[String: Any]] {
    queue.sync { noticeOrder.compactMap { openNotices[$0] } }
  }

  func append(_ object: [String: Any]) {
    queue.async { [self] in write(object) }
  }

  static func object(message: String, at date: Date) -> [String: Any] {
    var object: [String: Any] = ["ts": timestamp(date)]
    for fragment in message.split(separator: " ") {
      guard let separator = fragment.firstIndex(of: "=") else { continue }
      let key = String(fragment[..<separator])
      let value = String(fragment[fragment.index(after: separator)...])
      switch key {
      case "seq", "attempt_seq", "journal_seq", "writer_generation", "available_bytes",
        "chunks_done", "chunks_total":
        object[key] = UInt64(value).map { NSNumber(value: $0) } ?? value
      case "recording_continues", "journal_durable":
        if value == "true" || value == "false" {
          object[key] = value == "true"
        } else {
          object[key] = value
        }
      default: object[key] = value
      }
    }
    return object
  }

  private static func timestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(identifier: "UTC")
    return formatter.string(from: date)
  }

  private func write(_ object: [String: Any]) {
    guard let line = Self.line(object) else { return countDropped() }
    do {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      if currentSize() + line.count > maximumFileBytes {
        try rotate()
      }
      try appendLine(line)
      track(object)
    } catch {
      countDropped()
    }
  }

  private static func line(_ object: [String: Any]) -> Data? {
    guard JSONSerialization.isValidJSONObject(object),
      var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    else { return nil }
    data.append(0x0A)
    return data
  }

  private func currentSize() -> Int {
    let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL(0).path)
    return (attributes?[.size] as? NSNumber)?.intValue ?? 0
  }

  private func rotate() throws {
    let manager = FileManager.default
    let last = fileURL(Self.fileCount - 1)
    if manager.fileExists(atPath: last.path) { try manager.removeItem(at: last) }
    for index in stride(from: Self.fileCount - 2, through: 0, by: -1) {
      let from = fileURL(index)
      if manager.fileExists(atPath: from.path) {
        try manager.moveItem(at: from, to: fileURL(index + 1))
      }
    }
    for id in noticeOrder {
      guard var carried = openNotices[id] else { continue }
      carried["code"] = "notice_carry"
      if let line = Self.line(carried) { try appendLine(line) }
    }
  }

  private func appendLine(_ line: Data) throws {
    let descriptor = open(fileURL(0).path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(descriptor) }
    let written = line.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
    guard written == line.count else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
  }

  /// `notice_raised` and `notice_carry` open a notice; `notice_acted` and
  /// `resolved_by_state` close it for good (SPEC.md v3 header item 2).
  private func track(_ object: [String: Any]) {
    guard let code = object["code"] as? String, let id = object["notice_id"] as? String,
      id != "redacted"
    else { return }
    switch code {
    case "notice_raised", "notice_carry":
      if openNotices[id] == nil { noticeOrder.append(id) }
      var raised = object
      raised["code"] = "notice_raised"
      openNotices[id] = raised
    case "notice_acted", "resolved_by_state":
      openNotices[id] = nil
      noticeOrder.removeAll { $0 == id }
    default: break
    }
  }

  private func replay() {
    for index in stride(from: Self.fileCount - 1, through: 0, by: -1) {
      guard let data = try? Data(contentsOf: fileURL(index)) else { continue }
      for line in data.split(separator: 0x0A) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
        else { continue }
        track(object)
      }
    }
  }
}

enum DiagnosticPrivacy {
  // One structured entry carries two ids, its sequence numbers and a cause.
  static let maximumMessageLength = 480
  static let redactedMessage = "redacted=private_or_unbounded"

  private static let categories: Set<String> = [
    "Scenes", "Commands", "CaptureProof", "RecoveryProof", "Launch", "Library", "Performance",
    "Transcript", "redacted",
  ]
  private static let keys: Set<String> = [
    "scene", "rust_core_version", "fixture", "lifecycle", "presentation", "journal_durable",
    "media_files_open", "runtime_session", "command", "stage", "detail", "source", "generation",
    "sequence", "event", "callbacks", "written_frames", "last_progress_uptime_ns", "rust_state",
    "visible_state", "single_instance_failure", "microphone", "screen_capture", "operation",
    "milliseconds", "from", "to", "session", "code", "current", "saved", "count", "ready",
    "model", "result", "tracks", "segments", "phase", "redacted",
    // OS-DIAG-1 structured entry keys (one shared schema for both lanes).
    "lane", "level", "seq", "session_id", "run_id", "attempt_seq", "recording_continues",
    "journal_seq", "cause", "failure_code", "writer_generation", "segment_id", "storage_level",
    "available_bytes", "action", "notice_id", "disposition", "track_id", "chunks_done",
    "chunks_total", "model_id", "sink_dropped", "notice_code",
  ]
  // This is a log vocabulary, not a substring blacklist. Free text and unknown
  // upstream values have no diagnostic standing, even when short and path-free.
  private static let baseWords: Set<String> = [
    "none", "unknown", "redacted", "private_or_unbounded", "true", "false", "admitted",
    "primary", "menu-bar", "live-session", "settings", "quit", "open-primary",
    "export-diagnostics", "export-diagnostics-failed", "microphone", "system_audio",
    "application_audio", "active", "inactive", "ended", "required", "healthy", "degraded",
    "idle", "requestingPermission", "preparing", "starting", "recording", "capturing", "pausing",
    "paused", "resuming", "stopping", "saved", "failed", "finalizing", "ready_for_review",
    "interrupted", "deleted", "progress", "route_interrupted", "route_recovered", "writer_failed",
    "notDetermined", "restricted", "denied", "authorized", "not_authorized", "unavailable",
    "phase", "mixdown", "verified", "requested", "explicit-command", "first-sample-durable",
    "capture-proof-refused", "media-recovery", "capture-requested", "capture-durable",
    "awaiting-external-kill", "recovery-empty", "recovery-failed", "no-playable-session",
    "capture-failed", "recovered", "playback-not-admitted", "playback-wait-cancelled",
    "playback-open-failed",
    "playback-open-superseded", "playback-open-timeout", "playback-opened",
    "playback-open-state-unavailable", "native-audio-engine", "playback-failed", "playback-started",
    "playback-stopped", "playback-requested", "scan-started", "launch", "scan-finished",
    "scan-cancelled",
    "scan-rejected",
    "scan-failed", "scanning", "available", "invalid_evidence", "snapshot", "snapshot-failed",
    "rename", "renamed", "refused", "declare", "speech-catalog", "speech-install", "installed",
    "readiness_unavailable", "rejected", "transcription", "started", "committed", "cancelled",
    "ModelNotInstalled", "ModelRejected", "ModelReadiness", "NoTranscribableAudio",
    "DecodedAudioRejected", "Cancelled", "CapturePreempted", "Deferred", "TranscriptionFailed",
    "StorageFailure", "alreadyRunning", "library_snapshot", "launch_recovery",
    "launch_recovery_main",
    "playback_copy", "playback_copy_main", "capture-start-or-setup", "first-sample-evidence",
    "recording-authority",
    "storage-observation-failed", "system-audio-unavailable", "segment-seal", "stop-without-sample",
  ]
  private static let words = baseWords.union(diagnosticCodes).union(diagnosticVocabulary)

  /// OS-DIAG-1 closed code set shared by the Capture and Transcription lanes.
  /// The Rust snake_case reasons are the codes of record.
  static let captureCodes: Set<String> = [
    "capture_start_failed", "capture_permission_denied", "capture_failed", "permission_revoked",
    "recording_degraded", "first_sample_rejected", "stop_without_durable_sample",
    "segment_seal_failed", "segment_abandon_failed", "storage_warning", "storage_reserve_stop",
    "storage_check_failed", "recovery_scan_failed", "recovery_finding", "recovery_unconfirmed",
    "library_open_failed", "power_journal_failed", "mixdown_unavailable",
    "diagnostics_export_failed", "capture_stop_failed",
  ]
  static let transcriptionCodes: Set<String> = [
    "engine_error", "model_unavailable", "resource_exhausted", "input_unavailable",
    "storage_error", "invalid_result", "stale_reconciliation", "orphaned", "superseded",
    "capture_preempted", "cancelled", "transcription_stalled", "fail_write_failed",
    "request_save_failed", "status_unknown", "transcription_waiting", "orphans_reaped",
    "run_started", "run_resumed", "run_failed", "run_finished", "run_reaped",
  ]
  static let noticeCodes: Set<String> = [
    "notice_raised", "notice_acted", "notice_carry", "resolved_by_state",
  ]
  static let diagnosticCodes = captureCodes.union(transcriptionCodes).union(noticeCodes)

  /// Closed values carried in `lane`, `level`, `action`, `cause`, `disposition`
  /// and `storage_level`. Swift failure codes stay for tests and log as `failure_code`.
  private static let diagnosticVocabulary: Set<String> = [
    "capture", "recovery", "transcript", "proof", "info", "error",
    "retry", "restore", "export_diagnostics", "open_system_settings", "dismiss",
    "normal", "warning", "critical", "unchecked", "unclassified",
    // Swift failure codes that the phase line used to redact.
    "permission-revoked", "capture-route-interrupted", "application-exited",
    "system-audio-stop", "no-durable-sample", "durable-preparation", "media-open-evidence",
    "required-source-plan", "source-failure-evidence", "source-failure-sample", "managed-root",
    "permission-notDetermined", "permission-denied", "permission-restricted",
    "capture-invalidInputFormat", "capture-alreadyStarted", "capture-bufferPoolExhausted",
    "capture-bufferFrameCapacityExceeded", "capture-bufferLayoutMismatch",
    "capture-bufferByteSizeMismatch", "capture-missingHostTime", "capture-writerFailed",
    "system-audio-noDisplayAvailable", "system-audio-alreadyStarted",
    "system-audio-outputRegistrationFailed", "system-audio-invalidSampleBuffer",
    "system-audio-writerFailed", "system-audio-streamStopped", "system-audio-userStopped",
    "system-audio-permissionDenied",
    // Closed writer and adapter causes.
    "unsupportedAuthorization", "pathAlreadyExists", "bufferAllocationFailed",
    "mediaAttributesUnavailable", "conversionFailed", "alreadySealed", "storagePressure",
    "invalidInputFormat", "alreadyStarted", "bufferPoolExhausted", "bufferFrameCapacityExceeded",
    "bufferLayoutMismatch", "bufferByteSizeMismatch", "missingHostTime", "writerFailed",
    "noDisplayAvailable", "outputRegistrationFailed", "invalidSampleBuffer", "streamStopped",
    "userStopped", "permissionDenied",
    // NativeRecoveryDisposition, as Swift spells the cases.
    "prepared", "projectionRepaired", "mediaOpenPrepared", "mediaOpenProjectionRepaired",
    "mediaOpenAwaitingReceipt", "firstSamplePrepared", "firstSampleProjectionRepaired",
    "segmentSealedPrepared", "segmentSealProjectionRepaired", "importedMediaReady",
    "importProjectionRepaired", "importFailed", "sourceFailedRecording",
    "sourceFailureProjectionRepaired", "interruptedPrepared", "interruptedMediaOpen",
    "interruptedFirstSample", "interruptedSegmentSealed", "interruptionProjectionRepaired",
    "playableMediaRecovered", "transcriptRunOrphaned", "missingMediaFile", "invalidMediaFile",
    "missingDirectory", "missingJournal", "truncatedJournal", "malformedJournal",
    "integrityMismatch", "unsupportedJournalVersion", "orphanDirectory",
  ]

  /// A preserved cause: a closed word, `posix-<errno>`, `scstream-<code>` or
  /// `rust-<NativeStorageError>`. Never an Error's text.
  static func isCause(_ value: String) -> Bool {
    if value == "none" || words.contains(value) { return true }
    return matches(value, "^posix-[0-9]{1,5}$") || matches(value, "^scstream-[0-9]{1,6}$")
      || matches(
        value,
        "^rust-(InvalidManagedRoot|InvalidRequest|ImportSizeLimit|ImportDurationLimit|InvalidState|IntegrityMismatch|StorageFailure)$"
      )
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

  /// A bounded value that matches `pattern`, or `redacted`.
  static func metadataToken(_ value: String, pattern: String) -> String {
    metadata(value, pattern: pattern)
  }

  fileprivate static func metadata(_ value: String, pattern: String) -> String {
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
    case "session", "current", "runtime_session", "session_id", "run_id", "notice_id",
      "segment_id", "track_id":
      safeValue = value == "none" || value == "redacted" ? value : session(value)
    case "model", "model_id": safeValue = model(value)
    case "generation", "sequence", "callbacks", "written_frames", "last_progress_uptime_ns",
      "milliseconds", "saved", "count", "ready", "tracks", "segments", "seq", "attempt_seq",
      "journal_seq", "writer_generation", "available_bytes", "chunks_done", "chunks_total",
      "sink_dropped":
      safeValue = unsigned(value) ? value : "redacted"
    case "cause": safeValue = isCause(value) ? value : "redacted"
    case "journal_durable", "media_files_open", "recording_continues":
      safeValue = value == "true" || value == "false" ? value : "redacted"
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

/// The journal lines Settings is currently showing. `replace` runs on the main
/// thread; the journal itself stays lock-protected for capture callbacks.
final class DiagnosticLog: ObservableObject, @unchecked Sendable {
  static let shared = DiagnosticLog()
  @Published private(set) var events: [DiagnosticEvent] = []

  func replace(_ events: [DiagnosticEvent]) {
    self.events = events
  }
}

enum DiagnosticTiming {
  static let stallMilliseconds = 80

  static func milliseconds(since started: ContinuousClock.Instant) -> Int {
    let parts = started.duration(to: .now).components
    let value = parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
    return Int(clamping: value)
  }

  static func note(_ operation: String, milliseconds: Int) {
    guard milliseconds >= stallMilliseconds else { return }
    AppTelemetry.performanceStall(operation: operation, milliseconds: milliseconds)
  }
}

enum DiagnosticsSignature {
  /// Coarse signature state for a local diagnostics export. The executable
  /// path is never included.
  static func current() -> String {
    guard let executable = Bundle.main.executableURL else { return "unknown" }
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(executable as CFURL, [], &code) == errSecSuccess,
      let code
    else { return "unsigned" }
    var information: CFDictionary?
    let copied = SecCodeCopySigningInformation(
      code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
    guard copied == errSecSuccess,
      let values = information as NSDictionary?
    else { return "unsigned" }
    let team = values[kSecCodeInfoTeamIdentifier as String] as? String
    if let team, !team.isEmpty, team.allSatisfy({ $0.isLetter || $0.isNumber }) {
      return "signed team=\(team)"
    }
    let identifier = values[kSecCodeInfoIdentifier as String] as? String
    if identifier?.isEmpty != false { return "unsigned" }
    return "ad_hoc"
  }
}

enum DiagnosticsReport {
  static let maximumListedSessions = 40
  static let maximumListedModels = 40
  static let maximumListedEvents = 80

  struct ModelLine: Equatable, Sendable {
    var modelId: String
    var fileName: String
    var installed: Bool
  }

  struct SessionLine: Equatable, Sendable {
    var sessionId: String
    var lifecycle: String
    var health: String
    var recovered: Bool
    var journalDurable: Bool
    var mediaFilesOpen: Bool
  }

  static func text(
    product: String,
    version: String,
    build: String,
    operatingSystem: String,
    architecture: String,
    bundleIdentifier: String,
    microphone: String,
    screenCapture: String,
    signature: String,
    recoveryPhase: String,
    recoveredCount: Int,
    sessions: [SessionLine],
    models: [ModelLine],
    events: [DiagnosticEvent]
  ) -> String {
    var lines = [
      "Open Scribe diagnostics",
      "product=\(product == "Open Scribe" ? product : "redacted")",
      "version=\(DiagnosticPrivacy.metadata(version, pattern: "^[0-9]+\\.[0-9]+\\.[0-9]+$"))",
      "build=\(DiagnosticPrivacy.metadata(build, pattern: "^[0-9]+$"))",
      "os=\(DiagnosticPrivacy.metadata(operatingSystem, pattern: "^Version [0-9]+(?:\\.[0-9]+){1,2}(?: \\(Build [A-Za-z0-9]+\\))?$"))",
      "arch=\(["arm64", "x86_64", "unknown"].contains(architecture) ? architecture : "redacted")",
      "bundle=\(DiagnosticPrivacy.metadata(bundleIdentifier, pattern: "^app\\.open-scribe(?:\\.dev(?:\\.verification)?)?$"))",
      "microphone=\(DiagnosticPrivacy.state(microphone))",
      "screen_capture=\(DiagnosticPrivacy.state(screenCapture))",
      "signature=\(DiagnosticPrivacy.metadata(signature, pattern: "^(unsigned|ad_hoc|unknown|signed team=[A-Z0-9]{10})$"))",
      "recovery_phase=\(DiagnosticPrivacy.state(recoveryPhase))",
      "recovered_count=\(recoveredCount)",
      "models_installed=\(models.filter(\.installed).count)",
      "models_catalog=\(models.count)",
      "sessions=\(sessions.count)",
    ]
    let listed = sessions.prefix(maximumListedSessions)
    if sessions.count > listed.count {
      lines.append("sessions_omitted=\(sessions.count - listed.count)")
    }
    for session in listed {
      lines.append(
        "session id=\(DiagnosticPrivacy.session(session.sessionId)) lifecycle=\(DiagnosticPrivacy.state(session.lifecycle)) health=\(DiagnosticPrivacy.state(session.health)) recovered=\(session.recovered) journal_durable=\(session.journalDurable) media_files_open=\(session.mediaFilesOpen)"
      )
    }
    for model in models.prefix(maximumListedModels) {
      lines.append(
        "model id=\(DiagnosticPrivacy.model(model.modelId)) installed=\(model.installed) file=\(DiagnosticPrivacy.model(model.fileName, file: true))"
      )
    }
    if models.count > maximumListedModels {
      lines.append("models_omitted=\(models.count - maximumListedModels)")
    }
    let listedEvents = events.suffix(maximumListedEvents)
    lines.append("events=\(listedEvents.count)")
    if events.count > listedEvents.count {
      lines.append("events_omitted=\(events.count - listedEvents.count)")
    }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    for event in listedEvents {
      let safe = DiagnosticPrivacy.sanitize(category: event.category, message: event.message)
      lines.append(
        "\(formatter.string(from: event.recordedAt)) \(safe.category) \(safe.message)")
    }
    lines.append(
      "note=session titles, transcript text, and file paths are omitted")
    return lines.joined(separator: "\n") + "\n"
  }

}
