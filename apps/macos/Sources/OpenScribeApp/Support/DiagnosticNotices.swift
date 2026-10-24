import Foundation

/// One persistent banner with exactly one action (SPEC.md v3 §2). A notice stays
/// until its action runs, it is dismissed, or the state it reports resolves.
struct DiagnosticNotice: Identifiable, Equatable, Sendable {
  enum Action: String, Sendable {
    case retry
    case restore
    case exportDiagnostics = "export_diagnostics"
    case openSystemSettings = "open_system_settings"
  }

  enum Style: String, Sendable {
    case failure
    case degraded
  }

  /// The `notice_id` written to the JSONL, a lowercase UUID.
  let id: String
  let code: String
  let sessionId: String
  let runId: String
  let source: String?
  let message: String
  let action: Action
  let style: Style
  var acknowledged = false

  var isFailure: Bool { style == .failure }

  /// Transcript notices log on the transcript lane and always read "Retry"
  /// when their action is retry (Continuity steering, 9:07 PM).
  var isTranscript: Bool { Self.isTranscriptCode(code) }

  nonisolated static func isTranscriptCode(_ code: String) -> Bool {
    DiagnosticPrivacy.transcriptionCodes.contains(code)
  }

  /// Ruled labels only: every retry reads exactly "Retry" (Continuity ruling 3,
  /// 9:07 PM CT); restore keeps "Review Preserved Audio" (R6).
  var actionLabel: String {
    switch action {
    case .retry: "Retry"
    case .restore: "Review Preserved Audio"
    case .exportDiagnostics: "Export Diagnostics…"
    case .openSystemSettings: "Open System Settings"
    }
  }
}

/// Ruled copy, verbatim, plus existing static strings used when a notice is
/// rebuilt at launch. Free text never reaches the JSONL, so a rebuilt notice
/// whose code has neither falls back to its action label.
enum DiagnosticNoticeCopy {
  static let storageWarning =
    "Storage is running low. Recording continues; free up space to keep recording."
  static let recoveryFindings =
    "Some preserved audio could not be verified. Original files were not changed."
  static let exportFailed =
    "Diagnostics could not be exported. Nothing was changed; try Export Diagnostics… again."
  // Transcript copy ruled for OS-DIAG-1 (C3, C4).
  static let transcriptionStalled = "Transcription stalled."
  static let capturePreempted = "Paused so another transcription could run."
  static let superseded = "Replaced by a newer transcription."
  static let requestSaveFailed = "The transcription request could not be saved. Try again."
  /// Codes with no ruled copy show their action label (Continuity, 9:07 PM).
  static let exportLabel = "Export Diagnostics…"

  static func relaunchMessage(code: String) -> String? {
    switch code {
    case "storage_warning": storageWarning
    case "recovery_finding": recoveryFindings
    case "diagnostics_export_failed": exportFailed
    case "storage_reserve_stop":
      "Recording stopped at the storage reserve. Existing audio is preserved."
    case "storage_check_failed":
      "Storage availability could not be checked. Recording was stopped to preserve audio."
    case "library_open_failed":
      "Live recording state is unavailable. The saved list is last known; recorded media was not changed."
    case "recovery_unconfirmed", "recovery_scan_failed":
      "Recovery could not confirm playable local media. Original files were not changed."
    case "transcription_stalled": transcriptionStalled
    case "capture_preempted": capturePreempted
    case "request_save_failed": requestSaveFailed
    case "engine_error", "resource_exhausted", "storage_error", "invalid_result",
      "stale_reconciliation", "orphaned", "input_unavailable", "model_unavailable":
      RuntimeTranscriptPresentation.failureText(code)
    default: nil
    }
  }
}

@MainActor
final class DiagnosticNoticeCenter: ObservableObject {
  static let shared = DiagnosticNoticeCenter()

  @Published private(set) var notices: [DiagnosticNotice] = []
  /// Notices dismissed in this launch. Nothing about a dismissal is written,
  /// so an unacted notice comes back at relaunch; its state can still resolve.
  private var dismissed: [DiagnosticNotice] = []
  /// The transcript scheduler's Retry: a same-identity request, never a
  /// recording. Unset, a transcript Retry does nothing.
  var transcriptRetry: (@MainActor (DiagnosticNotice) -> Void)?

  func retryTranscript(_ notice: DiagnosticNotice) { transcriptRetry?(notice) }

  /// The one action for a code (SPEC.md v3 §2, rulings Q1 and Q2). `nil` means
  /// the code never raises a banner.
  nonisolated static func policy(
    code: String, journalDurable: Bool?, recordingContinues: Bool?
  ) -> (DiagnosticNotice.Action, DiagnosticNotice.Style)? {
    switch code {
    case "capture_start_failed", "storage_check_failed", "library_open_failed",
      "recovery_scan_failed", "diagnostics_export_failed":
      return (.retry, .failure)
    case "capture_permission_denied":
      return (.openSystemSettings, .failure)
    case "permission_revoked" where recordingContinues == true:
      return (.openSystemSettings, .degraded)
    case "recording_degraded", "storage_warning":
      // Retry would stop a live recording.
      return (.exportDiagnostics, .degraded)
    case "recovery_unconfirmed", "segment_abandon_failed", "power_journal_failed",
      "recovery_finding":
      return (.exportDiagnostics, .failure)
    case "capture_failed", "permission_revoked", "first_sample_rejected",
      "stop_without_durable_sample", "segment_seal_failed", "storage_reserve_stop":
      return (journalDurable == true ? .restore : .exportDiagnostics, .failure)
    // Transcript (SPEC.md v3 T.1). Superseded, cancelled, waiting and the
    // lifecycle codes never raise a banner.
    case "engine_error", "resource_exhausted", "storage_error", "invalid_result",
      "stale_reconciliation", "orphaned", "transcription_stalled", "request_save_failed":
      return (.retry, .failure)
    case "capture_preempted":
      return (.retry, .degraded)
    case "input_unavailable", "fail_write_failed", "status_unknown", "model_unavailable":
      // No model-setup action exists that a notice can run, so model_unavailable
      // exports diagnostics (Q4). Nothing is ever downloaded.
      return (.exportDiagnostics, .failure)
    default:
      return nil
    }
  }

  /// Raises a notice and logs `notice_raised`. The same code for the same
  /// session and run is raised once.
  @discardableResult
  func raise(
    code: String, sessionId: String, runId: String, source: String? = nil, message: String,
    journalDurable: Bool? = nil, recordingContinues: Bool? = nil
  ) -> DiagnosticNotice? {
    guard
      let (action, style) = Self.policy(
        code: code, journalDurable: journalDurable, recordingContinues: recordingContinues)
    else { return nil }
    let session = sessionId.lowercased()
    let run = runId.lowercased()
    guard
      !dismissed.contains(where: {
        $0.code == code && $0.sessionId == session && $0.runId == run
      })
    else { return nil }
    if let open = notices.first(where: {
      $0.code == code && $0.sessionId == session && $0.runId == run
    }) {
      return open
    }
    let notice = DiagnosticNotice(
      id: UUID().uuidString.lowercased(), code: code, sessionId: session, runId: run,
      source: source, message: message, action: action, style: style)
    notices.append(notice)
    log("notice_raised", notice, action: action.rawValue)
    return notice
  }

  /// The notice's action ran. Logs `notice_acted`; the notice is gone for good.
  func act(_ id: String) { close(id, code: "notice_acted", action: nil) }

  /// Hidden for this launch only, without running the action. A dismissal is
  /// not an act and is not logged, so the notice comes back at relaunch
  /// (Continuity ruling 3, 9:07 PM CT).
  func dismiss(_ id: String) {
    guard let index = notices.firstIndex(where: { $0.id == id }) else { return }
    dismissed.append(notices.remove(at: index))
  }

  /// The reported state no longer holds. Logs `resolved_by_state`, which is not
  /// an act; the notice never comes back.
  func resolveByState(code: String, sessionId: String? = nil) {
    for notice in notices + dismissed
    where notice.code == code && (sessionId == nil || notice.sessionId == sessionId?.lowercased()) {
      close(notice.id, code: "resolved_by_state", action: nil)
    }
  }

  /// The launch path: attaches the rolling file in `directory` and rebuilds
  /// the banners nobody acted on. Acted and `resolved_by_state` notices never
  /// come back. Tests pass a temporary directory.
  @discardableResult
  func attachSinkAtLaunch(
    directory: URL, journal: DiagnosticJournal = .shared,
    maximumFileBytes: Int = DiagnosticFileSink.maximumFileBytes
  ) -> DiagnosticFileSink {
    let sink = DiagnosticFileSink(directory: directory, maximumFileBytes: maximumFileBytes)
    journal.attach(sink)
    rebuild(from: sink.unresolvedNotices())
    return sink
  }

  /// Rebuilds unacted notices recorded by the JSONL sink before this launch.
  func rebuild(from records: [[String: Any]]) {
    for record in records {
      guard let id = record["notice_id"] as? String, id != "redacted",
        let code = record["notice_code"] as? String,
        let actionName = record["action"] as? String,
        let action = DiagnosticNotice.Action(rawValue: actionName),
        !notices.contains(where: { $0.id == id })
      else { continue }
      let style: DiagnosticNotice.Style =
        ["recording_degraded", "storage_warning", "capture_preempted"].contains(code)
          || (code == "permission_revoked" && action == .openSystemSettings)
        ? .degraded : .failure
      let sessionId = record["session_id"] as? String ?? "none"
      let runId = record["run_id"] as? String ?? "none"
      let source = record["source"] as? String
      let label = DiagnosticNotice(
        id: id, code: code, sessionId: sessionId, runId: runId, source: source, message: "",
        action: action, style: style
      ).actionLabel
      let notice = DiagnosticNotice(
        id: id, code: code, sessionId: sessionId, runId: runId, source: source,
        message: DiagnosticNoticeCopy.relaunchMessage(code: code) ?? label, action: action,
        style: style)
      notices.append(notice)
    }
  }

  func resetForTest() {
    notices = []
    dismissed = []
  }

  private func close(_ id: String, code: String, action: String?) {
    var notice: DiagnosticNotice
    if let index = notices.firstIndex(where: { $0.id == id }) {
      notice = notices.remove(at: index)
    } else if let index = dismissed.firstIndex(where: { $0.id == id }) {
      notice = dismissed.remove(at: index)
    } else {
      return
    }
    notice.acknowledged = code == "notice_acted"
    log(code, notice, action: action ?? notice.action.rawValue)
  }

  private func log(_ code: String, _ notice: DiagnosticNotice, action: String) {
    AppTelemetry.diagnostic(
      DiagnosticEntry(
        lane: notice.isTranscript
          ? .transcript : notice.code.hasPrefix("recovery_") ? .recovery : .capture,
        level: .info, code: code,
        sessionId: notice.sessionId, runId: notice.runId, source: notice.source,
        context: [
          DiagnosticField("notice_id", notice.id), DiagnosticField("notice_code", notice.code),
          DiagnosticField("action", action),
        ]))
  }
}
