import XCTest

@testable import OpenScribeApp

/// The open notice for one code in the shared center, if any.
@MainActor
func raisedNotice(_ code: String) -> DiagnosticNotice? {
  DiagnosticNoticeCenter.shared.notices.first { $0.code == code }
}

@MainActor
final class DiagnosticNoticeTests: XCTestCase {
  private var directory: URL!

  override func setUp() async throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("diagnostic-notices-\(UUID().uuidString)", isDirectory: true)
    DiagnosticJournal.shared.resetForTest()
    DiagnosticNoticeCenter.shared.resetForTest()
  }

  override func tearDown() async throws {
    DiagnosticJournal.shared.resetForTest()
    DiagnosticNoticeCenter.shared.resetForTest()
    try? FileManager.default.removeItem(at: directory)
  }

  func testEachCodeGetsExactlyOneRuledAction() {
    func action(_ code: String, durable: Bool? = nil, continues: Bool? = nil)
      -> DiagnosticNotice.Action?
    {
      DiagnosticNoticeCenter.policy(
        code: code, journalDurable: durable, recordingContinues: continues)?.0
    }
    for code in [
      "capture_start_failed", "storage_check_failed", "library_open_failed",
      "recovery_scan_failed", "diagnostics_export_failed",
    ] {
      XCTAssertEqual(action(code), .retry, code)
    }
    // Q2: denied before a session starts. Q1: revoked while another source records.
    XCTAssertEqual(action("capture_permission_denied"), .openSystemSettings)
    XCTAssertEqual(
      action("permission_revoked", durable: true, continues: true), .openSystemSettings)
    XCTAssertEqual(action("permission_revoked", durable: true, continues: false), .restore)
    // Degraded never offers Retry, which would stop a live recording.
    XCTAssertEqual(action("recording_degraded", continues: true), .exportDiagnostics)
    XCTAssertEqual(action("storage_warning", continues: true), .exportDiagnostics)
    XCTAssertEqual(
      DiagnosticNoticeCenter.policy(
        code: "recording_degraded", journalDurable: true, recordingContinues: true)?.1, .degraded)
    XCTAssertEqual(action("capture_failed", durable: true), .restore)
    XCTAssertEqual(action("capture_failed", durable: false), .exportDiagnostics)
    for code in ["recovery_unconfirmed", "segment_abandon_failed", "power_journal_failed"] {
      XCTAssertEqual(action(code), .exportDiagnostics, code)
    }
    XCTAssertNil(action("mixdown_unavailable"))
    XCTAssertNil(action("capture_stop_failed"))
  }

  func testRuledCopyIsVerbatim() {
    XCTAssertEqual(
      DiagnosticNoticeCopy.storageWarning,
      "Storage is running low. Recording continues; free up space to keep recording.")
    XCTAssertEqual(
      DiagnosticNoticeCopy.recoveryFindings,
      "Some preserved audio could not be verified. Original files were not changed.")
    XCTAssertEqual(
      DiagnosticNoticeCopy.exportFailed,
      "Diagnostics could not be exported. Nothing was changed; try Export Diagnostics… again.")
    let notice = DiagnosticNoticeCenter.shared.raise(
      code: "capture_permission_denied", sessionId: "none", runId: "none", message: "m")
    XCTAssertEqual(notice?.actionLabel, "Open System Settings")
  }

  /// Continuity ruling 3, 9:07 PM: every retry action reads exactly "Retry",
  /// restore keeps "Review Preserved Audio" and export keeps its label.
  func testRetryLabelIsRetryForEveryCode() {
    func label(_ code: String, _ action: DiagnosticNotice.Action) -> String {
      DiagnosticNotice(
        id: "n", code: code, sessionId: "none", runId: "none", source: nil, message: "",
        action: action, style: .failure
      ).actionLabel
    }
    for code in [
      "engine_error", "resource_exhausted", "storage_error", "invalid_result",
      "stale_reconciliation", "orphaned", "transcription_stalled", "request_save_failed",
      "capture_preempted",
    ] {
      XCTAssertEqual(label(code, .retry), "Retry", code)
      XCTAssertTrue(DiagnosticNotice.isTranscriptCode(code), code)
    }
    for code in [
      "capture_start_failed", "storage_check_failed", "library_open_failed",
      "recovery_scan_failed", "diagnostics_export_failed",
    ] {
      XCTAssertEqual(label(code, .retry), "Retry", code)
    }
    XCTAssertEqual(label("capture_failed", .restore), "Review Preserved Audio")
    XCTAssertEqual(label("recovery_unconfirmed", .exportDiagnostics), "Export Diagnostics…")
    XCTAssertFalse(DiagnosticNotice.isTranscriptCode("capture_failed"))
  }

  func testRaiseActDismissAndResolveAreEachLogged() throws {
    let center = DiagnosticNoticeCenter.shared
    let session = UUID().uuidString
    let run = UUID().uuidString
    let first = try XCTUnwrap(
      center.raise(
        code: "capture_start_failed", sessionId: session, runId: run, message: "Failed"))
    // The same code for the same run is one banner, not two.
    XCTAssertEqual(
      center.raise(code: "capture_start_failed", sessionId: session, runId: run, message: "x")?.id,
      first.id)
    // A new start adds its own notice; the old one stays.
    let second = try XCTUnwrap(
      center.raise(
        code: "capture_start_failed", sessionId: session, runId: UUID().uuidString,
        message: "Failed"))
    let warning = try XCTUnwrap(
      center.raise(
        code: "storage_warning", sessionId: session, runId: run,
        message: DiagnosticNoticeCopy.storageWarning, recordingContinues: true))
    XCTAssertEqual(center.notices.count, 3)
    XCTAssertEqual(warning.style, .degraded)

    let raised = recordedDiagnostics("notice_raised")
    XCTAssertEqual(raised.count, 3)
    XCTAssertTrue(
      raised[0].contains("notice_id=\(first.id) notice_code=capture_start_failed action=retry"))
    XCTAssertTrue(
      raised[0].contains("session_id=\(session.lowercased()) run_id=\(run.lowercased())"))

    center.act(first.id)
    center.dismiss(second.id)
    center.resolveByState(code: "storage_warning", sessionId: session)
    XCTAssertTrue(center.notices.isEmpty)
    let acted = recordedDiagnostics("notice_acted")
    XCTAssertEqual(acted.count, 1, "a dismissal is not an act")
    XCTAssertTrue(acted[0].contains("notice_id=\(first.id)") && acted[0].contains("action=retry"))
    XCTAssertFalse(
      DiagnosticJournal.shared.recent().contains {
        $0.message.contains(second.id) && !$0.message.hasPrefix("code=notice_raised ")
      }, "a dismissal writes nothing")
    let resolved = recordedDiagnostics("resolved_by_state")
    XCTAssertEqual(resolved.count, 1)
    XCTAssertTrue(resolved[0].contains("notice_id=\(warning.id)"))
  }

  /// Continuity ruling 3, 9:07 PM: Dismiss hides a banner for this launch
  /// only, is not logged as acted, and the notice comes back at relaunch.
  func testDismissHidesForThisLaunchOnlyAndTheNoticeComesBackAtRelaunch() throws {
    let sink = DiagnosticFileSink(directory: directory)
    DiagnosticJournal.shared.attach(sink)
    let center = DiagnosticNoticeCenter.shared
    let session = UUID().uuidString
    let run = UUID().uuidString
    let notice = try XCTUnwrap(
      center.raise(
        code: "recovery_unconfirmed", sessionId: session, runId: run, message: "x"))
    center.dismiss(notice.id)
    XCTAssertTrue(center.notices.isEmpty)
    // The same failure in this launch stays hidden; nothing new is logged.
    XCTAssertNil(
      center.raise(code: "recovery_unconfirmed", sessionId: session, runId: run, message: "x"))
    XCTAssertTrue(center.notices.isEmpty)
    XCTAssertEqual(recordedDiagnostics("notice_raised").count, 1)
    XCTAssertTrue(recordedDiagnostics("notice_acted").isEmpty)
    XCTAssertTrue(recordedDiagnostics("resolved_by_state").isEmpty)
    sink.flush()
    DiagnosticJournal.shared.attach(nil)

    let relaunched = DiagnosticFileSink(directory: directory)
    let rebuilt = DiagnosticNoticeCenter()
    rebuilt.rebuild(from: relaunched.unresolvedNotices())
    XCTAssertEqual(rebuilt.notices.map(\.id), [notice.id])
    XCTAssertEqual(rebuilt.notices.first?.action, .exportDiagnostics)
    XCTAssertEqual(rebuilt.notices.first?.acknowledged, false)
  }

  /// A dismissed notice whose state resolves later in the launch is closed by
  /// `resolved_by_state`, so it does not come back at relaunch either.
  func testDismissedNoticeStillClosesWhenItsStateResolves() throws {
    let sink = DiagnosticFileSink(directory: directory)
    DiagnosticJournal.shared.attach(sink)
    let center = DiagnosticNoticeCenter.shared
    let session = UUID().uuidString
    let notice = try XCTUnwrap(
      center.raise(
        code: "storage_warning", sessionId: session, runId: "none",
        message: DiagnosticNoticeCopy.storageWarning, recordingContinues: true))
    center.dismiss(notice.id)
    center.resolveByState(code: "storage_warning", sessionId: session)
    XCTAssertEqual(recordedDiagnostics("resolved_by_state").count, 1)
    XCTAssertTrue(recordedDiagnostics("notice_acted").isEmpty)
    sink.flush()
    DiagnosticJournal.shared.attach(nil)
    let relaunched = DiagnosticFileSink(directory: directory)
    XCTAssertTrue(relaunched.unresolvedNotices().isEmpty)
  }

  func testUnactedNoticesComeBackAtLaunchAndResolvedOnesDoNot() throws {
    let sink = DiagnosticFileSink(directory: directory)
    DiagnosticJournal.shared.attach(sink)
    let center = DiagnosticNoticeCenter.shared
    let session = UUID().uuidString
    let open = try XCTUnwrap(
      center.raise(
        code: "storage_warning", sessionId: session, runId: UUID().uuidString,
        message: DiagnosticNoticeCopy.storageWarning, recordingContinues: true))
    let finding = try XCTUnwrap(
      center.raise(
        code: "recovery_finding", sessionId: session, runId: "none",
        message: DiagnosticNoticeCopy.recoveryFindings))
    let acted = try XCTUnwrap(
      center.raise(code: "capture_start_failed", sessionId: session, runId: "none", message: "x"))
    let resolved = try XCTUnwrap(
      center.raise(
        code: "capture_failed", sessionId: session, runId: UUID().uuidString, message: "x",
        journalDurable: true))
    center.act(acted.id)
    center.resolveByState(code: "capture_failed")
    sink.flush()
    DiagnosticJournal.shared.attach(nil)

    // Relaunch: a new sink replays the files and a new center rebuilds.
    let relaunched = DiagnosticFileSink(directory: directory)
    let rebuilt = DiagnosticNoticeCenter()
    rebuilt.rebuild(from: relaunched.unresolvedNotices())

    XCTAssertEqual(rebuilt.notices.map(\.id), [open.id, finding.id])
    XCTAssertFalse(rebuilt.notices.contains { $0.id == resolved.id || $0.id == acted.id })
    XCTAssertEqual(rebuilt.notices[0].message, DiagnosticNoticeCopy.storageWarning)
    XCTAssertEqual(rebuilt.notices[0].action, .exportDiagnostics)
    XCTAssertEqual(rebuilt.notices[0].style, .degraded)
    XCTAssertEqual(rebuilt.notices[1].message, DiagnosticNoticeCopy.recoveryFindings)
    XCTAssertEqual(rebuilt.notices[1].sessionId, session.lowercased())
  }

  func testEachBannerActionRunsAndClosesItsNoticeAsActed() async throws {
    let center = DiagnosticNoticeCenter.shared
    let navigation = MainWorkspaceNavigation()
    let store = RuntimeLibraryStore(managedRoot: nil, refreshesImmediately: false)
    let recovery = RecoveredSessionController(managedRoot: nil)
    let live = LiveMicrophoneRecordingController()
    let exporter = DiagnosticsExporter()
    let exported = expectation(description: "the bundle is built for the save panel")
    exporter.makeBundle = { _ in
      exported.fulfill()
      return DiagnosticsBundle.Output(data: Data(), members: [], errors: [])
    }
    var opened: [URL] = []
    func perform(_ notice: DiagnosticNotice) {
      DiagnosticNoticeActions.perform(
        notice, liveRecording: live, store: store, recovery: recovery, navigation: navigation,
        openURL: { opened.append($0) }, center: center, exporter: exporter)
    }
    let session = UUID().uuidString.lowercased()

    let restore = try XCTUnwrap(
      center.raise(
        code: "capture_failed", sessionId: session, runId: "none", message: "x",
        journalDurable: true))
    perform(restore)
    XCTAssertEqual(navigation.audioReviewRequest?.sessionId, session)

    let revoked = try XCTUnwrap(
      center.raise(
        code: "permission_revoked", sessionId: session, runId: "none", source: "system_audio",
        message: "x", journalDurable: true, recordingContinues: true))
    perform(revoked)
    let denied = try XCTUnwrap(
      center.raise(
        code: "capture_permission_denied", sessionId: "none", runId: "none", message: "x"))
    perform(denied)
    XCTAssertEqual(
      opened.map(\.absoluteString),
      [
        "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
      ])

    let degraded = try XCTUnwrap(
      center.raise(
        code: "recording_degraded", sessionId: session, runId: "none", source: "microphone",
        message: "x", recordingContinues: true))
    perform(degraded)
    await fulfillment(of: [exported], timeout: 10)

    XCTAssertTrue(center.notices.isEmpty)
    XCTAssertEqual(recordedDiagnostics("notice_acted").count, 4)
    XCTAssertTrue(recordedDiagnostics("notice_acted").allSatisfy { !$0.contains("action=dismiss") })
  }

  func testOpenNoticesSurviveRotation() throws {
    let sink = DiagnosticFileSink(directory: directory, maximumFileBytes: 2_048)
    DiagnosticJournal.shared.attach(sink)
    let open = try XCTUnwrap(
      DiagnosticNoticeCenter.shared.raise(
        code: "recovery_unconfirmed", sessionId: "none", runId: "none", message: "x"))
    for _ in 0..<200 {
      AppTelemetry.diagnostic(
        DiagnosticEntry(lane: .capture, level: .info, code: "storage_warning"))
    }
    sink.flush()
    DiagnosticJournal.shared.attach(nil)
    let relaunched = DiagnosticFileSink(directory: directory, maximumFileBytes: 2_048)
    let rebuilt = DiagnosticNoticeCenter()
    rebuilt.rebuild(from: relaunched.unresolvedNotices())
    XCTAssertEqual(rebuilt.notices.map(\.id), [open.id])
  }
}
