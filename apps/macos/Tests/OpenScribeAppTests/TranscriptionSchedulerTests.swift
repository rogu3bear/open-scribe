import AVFoundation
import AppKit
import SwiftUI
import XCTest

@testable import OpenScribeApp

@MainActor
final class TranscriptionSchedulerTests: XCTestCase {
  /// Production coordinator and store against owned synthetic audio. Only the
  /// ASR executor and native observations are injected, never a separate app.
  @MainActor private final class Harness {
    let root: URL
    let defaults: UserDefaults
    let coordinator: NativeWorkCoordinator
    let session: String
    var capture = false
    var recovery = false
    var readiness: NativeModelReadiness = .ready
    var started: [NativeTranscriptionWork] = []
    var continuation: CheckedContinuation<NativeWorkOutcome, Never>?
    /// Injected stored run facts; nil reads the production coordinator.
    let facts = RunFactsBox()
    var clock: Date?
    lazy var scheduler = TranscriptionScheduler(
      coordinator: coordinator,
      runner: { [weak self] entry in
        guard let self else { return .deferred }
        started.append(entry)
        return await withCheckedContinuation { continuation = $0 }
      },
      observations: { [weak self] in
        guard let self else {
          return NativeWorkObservations(
            automatic: false, paused: false, captureActive: false,
            mediaRecoveryPending: true, model: .absent, availableDiskBytes: nil,
            memoryCritical: false, thermalCritical: false)
        }
        return NativeWorkObservations(
          automatic: true, paused: false, captureActive: capture,
          mediaRecoveryPending: recovery, model: readiness, availableDiskBytes: nil,
          memoryCritical: false, thermalCritical: false)
      },
      stop: { [weak self] preempt in
        self?.finish(preempt ? .capturePreempted : .userCancelled)
      },
      defaults: defaults,
      runFacts: { [facts = self.facts, coordinator = self.coordinator] session in
        try facts.read(session) ?? coordinator.transcriptionRunFacts(sessionId: session)
      },
      now: { [weak self] in self?.clock ?? Date() })

    init() throws {
      root = FileManager.default.temporaryDirectory.appendingPathComponent("scheduler-\(UUID())")
        .resolvingSymlinksInPath()
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      defaults = UserDefaults(suiteName: "OpenScribe.Proof.Scheduler.\(UUID())")!
      let source = root.appendingPathComponent("source.caf")
      do {
        let file = try AVAudioFile(
          forWriting: source,
          settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000.0,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
          ], commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_800)!
        buffer.frameLength = 4_800
        buffer.int16ChannelData![0].initialize(repeating: 0, count: 4_800)
        try file.write(from: buffer)
      }
      let preparation = try NativeRecordingPreparation.open(
        managedRoot: root.appendingPathComponent("Library").path)
      session = try preparation.importRecoverableCaf(title: "Synthetic", sourcePath: source.path)
        .sessionId
      coordinator = try NativeWorkCoordinator.open(
        managedRoot: root.appendingPathComponent("Library").path)
    }
    func finish(_ outcome: NativeWorkOutcome) {
      let pending = continuation
      continuation = nil
      pending?.resume(returning: outcome)
    }
    func removeOwnedFixture() { try? FileManager.default.removeItem(at: root) }
  }
  private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<500 {
      if condition() { return }
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("The isolated scheduler did not reach the expected state.")
  }

  // MARK: - OS-DIAG-1 transcript rows 18–28 (SPEC-reconcile R12)

  /// Thread-safe injected run facts for the read-only diagnostics FFI.
  final class RunFactsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var provider: ((String?) -> [NativeTranscriptionRunFacts])?
    func set(_ provider: ((String?) -> [NativeTranscriptionRunFacts])?) {
      lock.lock()
      self.provider = provider
      lock.unlock()
    }
    func read(_ session: String?) -> [NativeTranscriptionRunFacts]? {
      lock.lock()
      defer { lock.unlock() }
      return provider?(session)
    }
  }

  /// A mutable flag a facts provider can flip while the box lock is held.
  final class Flag: @unchecked Sendable { var value = false }

  private var sinkDirectory: URL!
  private var sink: DiagnosticFileSink!

  override func setUp() async throws {
    DiagnosticJournal.shared.resetForTest()
    DiagnosticNoticeCenter.shared.resetForTest()
    sinkDirectory = FileManager.default.temporaryDirectory
      .appendingPathComponent("scheduler-diagnostics-\(UUID().uuidString)", isDirectory: true)
    sink = DiagnosticFileSink(directory: sinkDirectory)
    DiagnosticJournal.shared.attach(sink)
  }

  override func tearDown() async throws {
    DiagnosticJournal.shared.resetForTest()
    DiagnosticNoticeCenter.shared.resetForTest()
    try? FileManager.default.removeItem(at: sinkDirectory)
  }

  private func runFacts(
    session: String, runId: String = UUID().uuidString.lowercased(), state: String,
    failure: String? = nil, created: Date, updated: Date, done: UInt32 = 1, total: UInt32 = 2
  ) -> NativeTranscriptionRunFacts {
    NativeTranscriptionRunFacts(
      sessionId: session, runId: runId, trackId: "4c0b3f9e-2f66-4c3c-9a59-6f2b8b1f0a11",
      state: state, failureClass: failure, modelId: "burst-model",
      createdAtMs: Int64(created.timeIntervalSince1970 * 1000),
      updatedAtMs: Int64(updated.timeIntervalSince1970 * 1000), chunksDone: done,
      chunksTotal: total)
  }

  /// Transcript-lane journal messages for one code (L). Read through the
  /// DiagnosticEntry lane, never the os_log category literal.
  private func entries(_ code: String) -> [String] {
    DiagnosticJournal.shared.recent().map(\.message).filter {
      $0.hasPrefix("code=\(code) ") && $0.contains(" lane=transcript ")
    }
  }

  private func notice(_ code: String) -> DiagnosticNotice? {
    DiagnosticNoticeCenter.shared.notices.first { $0.code == code }
  }

  /// Z: the export succeeds, its manifest lists the JSONL, the JSONL carries
  /// each code, and the conversation title never appears.
  private func assertBundleCarries(
    _ codes: [String], file: StaticString = #filePath, line: UInt = #line
  ) {
    sink.flush()
    let output = DiagnosticsBundle.make(
      DiagnosticsBundle.Input(
        report: "report", sinkDirectory: sinkDirectory, sinkDropped: 0, unifiedLog: { [] },
        recovery: .init(captureSafetyComplete: true, playable: 0, findings: []),
        sessions: [], sessionEvidence: nil,
        targetSHA: "783d4a984407d848e4b50dea3e8f831b6d64d20e", version: "0.0.0"))
    XCTAssertTrue(output.members.contains("diagnostics-0.jsonl"), file: file, line: line)
    XCTAssertEqual(output.members.last, "manifest.json", file: file, line: line)
    let text = String(decoding: output.data, as: UTF8.self)
    for code in codes {
      XCTAssertTrue(text.contains("\"code\":\"\(code)\""), code, file: file, line: line)
    }
    XCTAssertFalse(text.contains("Synthetic"), "the title stays out", file: file, line: line)
  }

  private func reconsider(_ h: Harness, until condition: () -> Bool) async {
    for _ in 0..<300 {
      if condition() { return }
      h.scheduler.reconsider()
      try? await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("The isolated scheduler did not reach the expected state.")
  }

  /// Row 18: engine stops mid-run.
  func testEngineErrorLogsRunFailedAndRaisesRetryOnTheTranscriptLane() async throws {
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    let session = h.session
    h.scheduler.request(sessionId: session)
    await waitUntil { h.started.count == 1 }
    let run = runFacts(
      session: session, state: "failed", failure: "engine_error", created: Date(),
      updated: Date())
    h.facts.set { $0 == session ? [run] : [] }
    h.finish(.failed)
    await waitUntil { h.scheduler.runningSessionId == nil }
    XCTAssertEqual(entries("run_started").count, 1)
    let failed = try XCTUnwrap(entries("run_failed").first)
    XCTAssertTrue(failed.contains("cause=engine_error"), failed)
    XCTAssertTrue(failed.contains("run_id=\(run.runId)"), failed)
    XCTAssertTrue(failed.contains("chunks_done=1 chunks_total=2"), failed)
    let code = try XCTUnwrap(entries("engine_error").first)
    XCTAssertTrue(code.contains("level=error"), code)
    let banner = try XCTUnwrap(notice("engine_error"))
    XCTAssertEqual(banner.actionLabel, "Retry")
    XCTAssertEqual(banner.action, .retry)
    XCTAssertTrue(banner.isFailure)
    XCTAssertEqual(banner.runId, run.runId)
    XCTAssertEqual(banner.message, RuntimeTranscriptPresentation.failureText("engine_error"))
    XCTAssertTrue(
      DiagnosticJournal.shared.recent().contains {
        $0.message.hasPrefix("code=notice_raised ") && $0.message.contains("lane=transcript")
          && $0.message.contains("notice_code=engine_error")
      }, "item 1: transcript notices log on the transcript lane")
    assertBundleCarries(["run_failed", "engine_error", "notice_raised"])
  }

  /// Row 19: the model is missing or invalid. Export, never a download.
  func testMissingModelRaisesModelUnavailableOnceWithExportAndResolves() async throws {
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    h.readiness = .absent
    h.scheduler.reconsider()
    await waitUntil { h.scheduler.hold == .noSpeechModel }
    for _ in 0..<5 { h.scheduler.reconsider() }
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(entries("model_unavailable").count, 1)
    XCTAssertTrue(entries("model_unavailable")[0].contains("level=error"))
    let banner = try XCTUnwrap(notice("model_unavailable"))
    XCTAssertEqual(banner.action, .exportDiagnostics)
    XCTAssertEqual(banner.actionLabel, "Export Diagnostics…")
    XCTAssertEqual(banner.message, TranscriptionHold.noSpeechModel.text)
    XCTAssertTrue(h.started.isEmpty)
    assertBundleCarries(["model_unavailable"])
    h.readiness = .ready
    h.scheduler.reconsider()
    await waitUntil { h.started.count == 1 }
    XCTAssertNil(notice("model_unavailable"), "resolved by state once the model is ready")
    h.finish(.userCancelled)
    await waitUntil { h.scheduler.runningSessionId == nil }
  }

  /// Rows 20 and 22, plus resource_exhausted: each stored class is its own
  /// code with Retry and its existing plain-words line.
  func testStoredFailureClassesRaiseRetryWithTheirOwnCode() async throws {
    for failure in ["storage_error", "invalid_result", "resource_exhausted"] {
      DiagnosticJournal.shared.resetForTest()
      DiagnosticNoticeCenter.shared.resetForTest()
      let h = try Harness()
      defer { h.removeOwnedFixture() }
      let session = h.session
      h.scheduler.request(sessionId: session)
      await waitUntil { h.started.count == 1 }
      let run = runFacts(
        session: session, state: "failed", failure: failure, created: Date(), updated: Date(),
        done: 2, total: 2)
      h.facts.set { $0 == session ? [run] : [] }
      h.finish(.failed)
      await waitUntil { h.scheduler.runningSessionId == nil }
      XCTAssertTrue(
        entries("run_failed").first?.contains("cause=\(failure)") == true, failure)
      XCTAssertEqual(entries(failure).count, 1, failure)
      let banner = try XCTUnwrap(notice(failure), failure)
      XCTAssertEqual(banner.actionLabel, "Retry", failure)
      XCTAssertEqual(banner.message, RuntimeTranscriptPresentation.failureText(failure), failure)
    }
  }

  /// Row 21: the failed-attempt write was lost, so the run still reads as
  /// running; export, with storage_error as the primary cause.
  func testLostFailWriteLogsFailWriteFailedWithThePrimaryCauseAndExport() async throws {
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    let session = h.session
    h.scheduler.request(sessionId: session)
    await waitUntil { h.started.count == 1 }
    let run = runFacts(
      session: session, state: "running", created: Date(), updated: Date(), done: 2, total: 2)
    h.facts.set { $0 == session ? [run] : [] }
    h.finish(.failed)
    await waitUntil { h.scheduler.runningSessionId == nil }
    let entry = try XCTUnwrap(entries("fail_write_failed").first)
    XCTAssertTrue(entry.contains("cause=storage_error"), entry)
    XCTAssertTrue(entry.contains("level=error"), entry)
    let banner = try XCTUnwrap(notice("fail_write_failed"))
    XCTAssertEqual(banner.action, .exportDiagnostics)
    XCTAssertEqual(banner.actionLabel, "Export Diagnostics…")
    XCTAssertTrue(entries("run_failed").isEmpty)
    assertBundleCarries(["fail_write_failed"])
  }

  /// Row 23: crash-reap trace. Runs running before launch maintenance and
  /// orphaned after it are each logged, counted once, and the orphaned
  /// notice comes back from the JSONL after a relaunch.
  func testLaunchReapingLogsEachRunTheCountAndAnOrphanedRetryThatSurvivesRelaunch()
    async throws
  {
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    let session = h.session
    let before = Date(timeIntervalSinceNow: -600)
    let running = runFacts(session: session, state: "running", created: before, updated: before)
    let orphaned = runFacts(
      session: session, runId: running.runId, state: "failed", failure: "orphaned",
      created: before, updated: Date())
    let reaped = Flag()
    h.facts.set { requested in
      if requested == nil { return reaped.value ? [] : [running] }
      reaped.value = true
      return [orphaned]
    }
    h.scheduler.isAutomatic = false
    await reconsider(h) { !entries("orphans_reaped").isEmpty }
    let run = try XCTUnwrap(entries("run_reaped").first)
    XCTAssertTrue(run.contains("run_id=\(running.runId)"), run)
    XCTAssertTrue(run.contains("cause=orphaned"), run)
    XCTAssertEqual(entries("run_reaped").count, 1)
    XCTAssertTrue(entries("orphaned").first?.contains("level=error") == true)
    let count = try XCTUnwrap(entries("orphans_reaped").first)
    XCTAssertTrue(count.contains("count=1"), count)
    XCTAssertEqual(entries("orphans_reaped").count, 1)
    let banner = try XCTUnwrap(notice("orphaned"))
    XCTAssertEqual(banner.actionLabel, "Retry")
    XCTAssertEqual(banner.message, RuntimeTranscriptPresentation.failureText("orphaned"))
    XCTAssertTrue(entries("transcription_stalled").isEmpty, "a reaped run is not a stall")
    XCTAssertTrue(h.started.isEmpty, "reaping never restarts work")
    assertBundleCarries(["run_reaped", "orphaned", "orphans_reaped"])
    // R2: relaunch rebuilds the unacted notice from the JSONL.
    let records = sink.unresolvedNotices()
    DiagnosticNoticeCenter.shared.resetForTest()
    DiagnosticNoticeCenter.shared.rebuild(from: records)
    let restored = try XCTUnwrap(notice("orphaned"))
    XCTAssertEqual(restored.runId, running.runId)
    XCTAssertEqual(restored.actionLabel, "Retry")
    XCTAssertEqual(restored.message, RuntimeTranscriptPresentation.failureText("orphaned"))
  }

  /// Rows 24 and 25: a running run with no runner and no progress for the
  /// threshold is reported once and never restarted; the human Retry resumes
  /// the same run with attempt_seq + 1.
  func testStalledRunIsReportedOnceAndRetryResumesTheSameRun() async throws {
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    let session = h.session
    let old = Date(timeIntervalSinceNow: -(TranscriptionScheduler.TRANSCRIPTION_STALL_THRESHOLD + 5))
    let stalled = runFacts(session: session, state: "running", created: old, updated: old)
    let resumed = Flag()
    h.facts.set { requested in
      if resumed.value {
        guard requested == session else { return [] }
        return [
          NativeTranscriptionRunFacts(
            sessionId: stalled.sessionId, runId: stalled.runId, trackId: stalled.trackId,
            state: "complete", failureClass: nil, modelId: stalled.modelId,
            createdAtMs: stalled.createdAtMs,
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000), chunksDone: 2,
            chunksTotal: 2)
        ]
      }
      return requested == nil || requested == session ? [stalled] : []
    }
    h.scheduler.isAutomatic = false
    await reconsider(h) { !entries("transcription_stalled").isEmpty }
    for _ in 0..<10 { h.scheduler.reconsider() }
    try? await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(entries("transcription_stalled").count, 1, "once per run")
    let stall = entries("transcription_stalled")[0]
    XCTAssertTrue(stall.contains("run_id=\(stalled.runId)"), stall)
    XCTAssertTrue(stall.contains("attempt_seq=1"), stall)
    XCTAssertTrue(stall.contains("level=error"), stall)
    XCTAssertTrue(h.started.isEmpty, "a stall is never restarted without a human Retry")
    let banner = try XCTUnwrap(notice("transcription_stalled"))
    XCTAssertEqual(banner.message, "Transcription stalled.")
    XCTAssertEqual(banner.actionLabel, "Retry")
    XCTAssertTrue(banner.isFailure)
    assertBundleCarries(["transcription_stalled"])

    // The window's action path: act, then the scheduler's Retry.
    DiagnosticNoticeCenter.shared.act(banner.id)
    DiagnosticNoticeCenter.shared.retryTranscript(banner)
    await waitUntil { h.started.count == 1 }
    XCTAssertEqual(h.started[0].intent, .resumeIncomplete)
    XCTAssertTrue(h.started[0].manual)
    resumed.value = true
    h.finish(.completed)
    await waitUntil { h.scheduler.runningSessionId == nil }
    let resume = try XCTUnwrap(entries("run_resumed").first)
    XCTAssertTrue(resume.contains("run_id=\(stalled.runId)"), resume)
    XCTAssertTrue(resume.contains("attempt_seq=2"), resume)
    XCTAssertTrue(entries("run_started").isEmpty, "the same run resumes; no new run")
    XCTAssertTrue(entries("run_finished").first?.contains("attempt_seq=2") == true)
    XCTAssertNil(notice("transcription_stalled"))
    XCTAssertTrue(
      DiagnosticJournal.shared.recent().contains {
        $0.message.hasPrefix("code=notice_acted ")
          && $0.message.contains("notice_code=transcription_stalled")
      })
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(h.started.count, 1)
    assertBundleCarries(["run_resumed", "notice_acted"])
  }

  /// Row 26: a superseded run is info with its own ruled line, never the
  /// default failure text, and raises no banner.
  func testSupersededRunIsInfoWithItsOwnLineAndNoBanner() async throws {
    XCTAssertEqual(
      RuntimeTranscriptPresentation.failureText("superseded"), "Replaced by a newer transcription.")
    XCTAssertNotEqual(
      RuntimeTranscriptPresentation.failureText("superseded"),
      RuntimeTranscriptPresentation.failureText(nil))
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    let session = h.session
    h.scheduler.request(sessionId: session)
    await waitUntil { h.started.count == 1 }
    let old = Date(timeIntervalSinceNow: -60)
    let replaced = runFacts(
      session: session, state: "cancelled", failure: "superseded", created: old, updated: Date())
    let newer = runFacts(
      session: session, state: "complete", created: Date(), updated: Date(), done: 2, total: 2)
    h.facts.set { $0 == session ? [replaced, newer] : [] }
    h.finish(.completed)
    await waitUntil { h.scheduler.runningSessionId == nil }
    let entry = try XCTUnwrap(entries("superseded").first)
    XCTAssertTrue(entry.contains("level=info"), entry)
    XCTAssertTrue(entry.contains("run_id=\(replaced.runId)"), entry)
    XCTAssertNil(notice("superseded"))
    XCTAssertTrue(DiagnosticNoticeCenter.shared.notices.isEmpty)
    XCTAssertEqual(entries("run_started").count, 1)
    XCTAssertTrue(entries("run_started")[0].contains("run_id=\(newer.runId)"))
    assertBundleCarries(["superseded", "run_finished"])
  }

  /// Row 27: capture preemption is info with its ruled line and Retry,
  /// never the default failure text.
  func testCapturePreemptionIsInfoWithItsRuledLineAndRetry() async throws {
    XCTAssertEqual(
      RuntimeTranscriptPresentation.failureText("capture_preempted"),
      "Paused so another transcription could run.")
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    let session = h.session
    h.scheduler.request(sessionId: session)
    await waitUntil { h.started.count == 1 }
    let run = runFacts(
      session: session, state: "cancelled", failure: "capture_preempted", created: Date(),
      updated: Date())
    h.facts.set { $0 == session ? [run] : [] }
    h.finish(.capturePreempted)
    await waitUntil { h.scheduler.runningSessionId == nil }
    let entry = try XCTUnwrap(entries("capture_preempted").first)
    XCTAssertTrue(entry.contains("level=info"), entry)
    let banner = try XCTUnwrap(notice("capture_preempted"))
    XCTAssertEqual(banner.message, "Paused so another transcription could run.")
    XCTAssertNotEqual(banner.message, RuntimeTranscriptPresentation.failureText(nil))
    XCTAssertEqual(banner.actionLabel, "Retry")
    XCTAssertEqual(banner.style, .degraded)
    XCTAssertTrue(entries("run_failed").isEmpty)
    assertBundleCarries(["capture_preempted"])
  }

  /// Row 28: the intent write throws.
  func testRequestSaveFailureLogsAndRaisesRetry() async throws {
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    let missing = UUID().uuidString.lowercased()
    h.scheduler.request(sessionId: missing)
    await waitUntil { self.notice("request_save_failed") != nil }
    let entry = try XCTUnwrap(entries("request_save_failed").first)
    XCTAssertTrue(entry.contains("level=error"), entry)
    let banner = try XCTUnwrap(notice("request_save_failed"))
    XCTAssertEqual(banner.message, "The transcription request could not be saved. Try again.")
    XCTAssertEqual(banner.actionLabel, "Retry")
    XCTAssertTrue(banner.isFailure)
    XCTAssertEqual(
      h.scheduler.hold, .unavailable("The transcription request could not be saved. Try again."))
    assertBundleCarries(["request_save_failed"])
  }

  func testRefreshAfterFixtureOwnerEndsHasNoBorrowedObservation() async throws {
    weak var departed: Harness?
    let scheduler: TranscriptionScheduler
    do {
      let fixture = try Harness()
      fixture.readiness = .absent
      departed = fixture
      scheduler = fixture.scheduler
      fixture.removeOwnedFixture()
    }
    XCTAssertNil(departed)
    scheduler.reconsider()
    await waitUntil { scheduler.hold == .launchRecoveryPending }
    XCTAssertNil(scheduler.runningSessionId)
  }

  func testManualPausePreemptionAndRefreshPreserveOneManualRunner() async throws {
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    h.scheduler.isAutomatic = false
    h.scheduler.isPaused = true
    h.scheduler.request(sessionId: h.session)
    await waitUntil { h.started.count == 1 }
    XCTAssertTrue(h.started[0].manual)
    for _ in 0..<20 { h.scheduler.reconsider() }
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(h.started.count, 1, "refresh cannot admit a second runner")
    h.capture = true
    h.scheduler.reconsider()
    await waitUntil { h.scheduler.runningSessionId == nil }
    await waitUntil { h.scheduler.queue.first?.requestedByUser == true }
    XCTAssertEqual(h.scheduler.hold, .recordingInProgress)
    h.capture = false
    h.scheduler.reconsider()
    await waitUntil { h.started.count == 2 }
    XCTAssertTrue(h.started[1].manual)
    h.finish(.completed)
    await waitUntil { h.scheduler.runningSessionId == nil }
  }
  func testAutomaticOffDoesNotRestartPreemptedWorkAndCancellationIsNotFailure() async throws {
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    h.scheduler.reconsider()
    await waitUntil { h.started.count == 1 }
    h.scheduler.isAutomatic = false
    h.capture = true
    h.scheduler.reconsider()
    await waitUntil { h.scheduler.runningSessionId == nil }
    h.capture = false
    h.scheduler.reconsider()
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(h.started.count, 1)
    h.scheduler.request(sessionId: h.session)
    await waitUntil { h.started.count == 2 }
    h.scheduler.cancel(sessionId: h.session)
    await waitUntil { h.scheduler.state(for: h.session) == .cancelled }
    XCTAssertFalse(
      h.scheduler.outcomes.values.contains {
        if case .failed = $0 { return true }
        return false
      },
      "the former cancellation-as-failure assertion described a defect, not a product invariant")
  }
  func testQueuedManualIntentSurvivesAReopenedCoordinatorWithAutomationOff() async throws {
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    h.capture = true
    h.scheduler.isAutomatic = false
    h.scheduler.request(sessionId: h.session)
    await waitUntil { h.scheduler.queue.count == 1 }
    let reopened = try NativeWorkCoordinator.open(
      managedRoot: h.root.appendingPathComponent("Library").path)
    let queue = try reopened.queue(
      observations: NativeWorkObservations(
        automatic: false, paused: true,
        captureActive: true, mediaRecoveryPending: false, model: .absent, availableDiskBytes: nil,
        memoryCritical: false, thermalCritical: false))
    XCTAssertEqual(queue.map(\.sessionId), [h.session])
    XCTAssertTrue(queue[0].manual)
    XCTAssertEqual(queue[0].hold, .capture)
  }

  func testIncompleteRebuildEndsManualIntentAndLeavesRecognitionEligible() async throws {
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    h.readiness = .absent
    h.scheduler.isAutomatic = false
    h.scheduler.request(sessionId: h.session, intent: .reconcileRetained)
    await waitUntil { h.started.count == 1 }
    XCTAssertEqual(h.started[0].intent, .reconcileRetained)
    h.finish(.incomplete)
    await waitUntil { h.scheduler.state(for: h.session) == .incomplete }
    h.scheduler.reconsider()
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(h.started.count, 1, "an exhausted rebuild must not spin")
    h.scheduler.isAutomatic = true
    await waitUntil { h.scheduler.hold == .noSpeechModel }
    XCTAssertEqual(h.scheduler.queue.map(\.sessionId), [h.session])
    h.readiness = .ready
    h.scheduler.reconsider()
    await waitUntil { h.started.count == 2 }
    XCTAssertEqual(h.started[1].intent, .resumeIncomplete)
    XCTAssertFalse(h.started[1].manual)
    h.finish(.userCancelled)
    await waitUntil { h.scheduler.runningSessionId == nil }
  }

  /// Render the production controls beside real durable absent/invalid holds.
  /// Keep PNGs with OPEN_SCRIBE_RENDER_DIR for visual inspection: SwiftUI's
  /// in-process accessibility tree does not expose all controls on every SDK.
  func testPriorityActionUsesDurableRequestOriginAndPreservesManualOrder() async throws {
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    h.readiness = .absent
    let preparation = try NativeRecordingPreparation.open(
      managedRoot: h.root.appendingPathComponent("Library").path)
    let second = try preparation.importRecoverableCaf(
      title: "Second request", sourcePath: h.root.appendingPathComponent("source.caf").path
    )
    .sessionId
    h.scheduler.request(sessionId: h.session)
    await waitUntil { h.scheduler.queue.first?.requestedByUser == true }
    h.scheduler.request(sessionId: second)
    await waitUntil {
      h.scheduler.queue.count == 2 && h.scheduler.queue.allSatisfy(\.requestedByUser)
    }
    XCTAssertEqual(h.scheduler.queue.map(\.sessionId), [h.session, second])
    XCTAssertFalse(h.scheduler.canPrioritize(sessionId: second))
    let third = try preparation.importRecoverableCaf(
      title: "Automatic arrival", sourcePath: h.root.appendingPathComponent("source.caf").path
    )
    .sessionId
    h.scheduler.reconsider()
    await waitUntil { h.scheduler.queue.count == 3 }
    XCTAssertTrue(h.scheduler.canPrioritize(sessionId: third))
    h.scheduler.request(sessionId: third)
    await waitUntil { h.scheduler.queue.last?.requestedByUser == true }
    XCTAssertEqual(
      h.scheduler.queue.map(\.sessionId), [h.session, second, third],
      "new requests follow earlier explicit requests")
    XCTAssertFalse(h.scheduler.canPrioritize(sessionId: third))
  }

  func testQueuedConversationsRenderModelHoldsAndControls() async throws {
    let cases: [(NativeModelReadiness, Bool)] = [
      (.absent, false), (.invalid, false), (.absent, true),
    ]
    for (readiness, manualSecond) in cases {
      let h = try Harness()
      defer { h.removeOwnedFixture() }
      h.readiness = readiness
      h.scheduler.reconsider()
      await waitUntil { h.scheduler.queue.map(\.sessionId) == [h.session] }
      let root = h.root.appendingPathComponent("Library")
      let preparation = try NativeRecordingPreparation.open(managedRoot: root.path)
      var target = h.session
      if manualSecond {
        h.scheduler.request(sessionId: h.session)
        await waitUntil { h.scheduler.queue.first?.requestedByUser == true }
        target = try preparation.importRecoverableCaf(
          title: "Second manual request",
          sourcePath: h.root.appendingPathComponent("source.caf").path
        ).sessionId
        h.scheduler.request(sessionId: target)
        await waitUntil {
          h.scheduler.queue.count == 2 && h.scheduler.queue.allSatisfy(\.requestedByUser)
        }
      }
      let session = RuntimeSessionPresentation(
        native: try XCTUnwrap(
          preparation.runtimeLibrarySnapshot().savedSessions.first { $0.sessionId == target }))
      let model = NativeSpeechModel(
        modelId: "whisper-small.en-q5_1", profile: "fixture", languages: ["en"],
        fileName: "fixture.bin", byteLength: 10, sha256: String(repeating: "a", count: 64),
        downloadOrigin: "https://example.invalid/fixture", license: "MIT", engine: "fixture",
        installed: false, readiness: readiness, diagnostic: nil)
      let content = TranscriptSection(
        session: session, transcripts: TranscriptLibraryModel(managedRoot: root),
        speech: SpeechTranscriptionModel(preview: [model]), scheduler: h.scheduler,
        canSeek: true, onSeek: { _ in }
      ).padding(24).frame(width: 600).background(Color(nsColor: .windowBackgroundColor))
      XCTAssertNotNil(h.scheduler.hold)
      let host = NSHostingView(rootView: content)
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
        styleMask: [.titled], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = host
      window.orderFront(nil)
      defer { window.close() }
      try await Task.sleep(for: .milliseconds(30))
      host.layoutSubtreeIfNeeded()
      let size = host.fittingSize
      XCTAssertLessThanOrEqual(size.width, 601)
      XCTAssertGreaterThan(size.height, 80)
      if let directory = ProcessInfo.processInfo.environment["OPEN_SCRIBE_RENDER_DIR"] {
        // Render this mounted view in process, including its AppKit controls;
        // this does not read the screen or request screen-capture permission.
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let png = try XCTUnwrap(
          image.representation(using: .png, properties: [:]))
        try png.write(
          to: URL(fileURLWithPath: directory).appendingPathComponent(
            manualSecond ? "queued-manual-second.png" : "queued-model-\(readiness).png"))
      }
    }
  }

  func testFinalDocumentKeepsHeldReplacementControlsAndDurableWithdrawal() async throws {
    let h = try Harness()
    defer { h.removeOwnedFixture() }
    h.capture = true
    h.scheduler.isAutomatic = false
    h.scheduler.request(sessionId: h.session, intent: .reprocessAll)
    await waitUntil { h.scheduler.queue.first?.requestedByUser == true }
    XCTAssertEqual(
      h.scheduler.state(for: h.session), .queued(position: 1, hold: .recordingInProgress))
    let libraryRoot = h.root.appendingPathComponent("Library")
    let preparation = try NativeRecordingPreparation.open(managedRoot: libraryRoot.path)
    let saved = try XCTUnwrap(preparation.runtimeLibrarySnapshot().savedSessions.first)
    // Document availability and durable scheduling intent are independent:
    // render the selected Final projection beside the real held native request.
    let session = RuntimeSessionPresentation(
      native: NativeRuntimeSessionSnapshot(
        sessionId: saved.sessionId, title: saved.title, lifecycle: saved.lifecycle,
        health: saved.health, elapsedSeconds: saved.elapsedSeconds,
        journalDurable: saved.journalDurable, mediaFilesOpen: saved.mediaFilesOpen,
        interruptionReason: saved.interruptionReason, recovered: saved.recovered,
        hasCaptureTimeline: saved.hasCaptureTimeline, sources: saved.sources,
        playableMedia: saved.playableMedia,
        transcript: NativeRuntimeTranscriptSnapshot(
          document: .final, replacementResumable: false, state: .final,
          selectedRevisionIds: ["reviewed-revision"], documentVersion: "reviewed-document",
          attempt: .complete, attemptFailure: nil, totalTracks: 1, finalTracks: 1,
          completedChunks: 1, totalChunks: 1, failureClass: nil)))
    let transcript = TranscriptLibraryModel(
      preview: .final,
      segments: [
        NativeTranscriptSegment(
          revisionId: "reviewed-revision", trackId: "fixture", sequence: 0,
          startNanoseconds: 0, endNanoseconds: 100_000_000,
          verbatimText: "Machine reading", effectiveText: "Human corrected reading",
          corrected: true, speakerLabel: "Local user", speakerNamedByUser: false)
      ], speakers: [])
    let section = TranscriptSection(
      session: session, transcripts: transcript,
      speech: SpeechTranscriptionModel(speech: nil), scheduler: h.scheduler,
      canSeek: true, onSeek: { _ in })
    XCTAssertTrue(section.showsTranscriptionControls, "queued replacement must remain withdrawable")
    let host = NSHostingView(
      rootView: section.padding(24).frame(width: 600)
        .background(Color(nsColor: .windowBackgroundColor)))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFront(nil)
    defer { window.close() }
    try await Task.sleep(for: .milliseconds(30))
    host.layoutSubtreeIfNeeded()
    if let directory = ProcessInfo.processInfo.environment["OPEN_SCRIBE_RENDER_DIR"] {
      let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: image)
      let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
      try png.write(
        to: URL(fileURLWithPath: directory).appendingPathComponent("final-held-replacement.png"))
    }
    h.scheduler.cancel(sessionId: h.session)
    await waitUntil { h.scheduler.queue.isEmpty }
    XCTAssertFalse(
      section.showsTranscriptionControls, "an idle Final document needs no queue controls")
    XCTAssertEqual(transcript.availability, .final)
    XCTAssertEqual(transcript.segments.first?.effectiveText, "Human corrected reading")
    h.capture = false
    h.scheduler.reconsider()
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertTrue(h.started.isEmpty, "withdrawing the held replacement prevents later admission")
    let reopened = try NativeWorkCoordinator.open(managedRoot: libraryRoot.path)
    XCTAssertTrue(
      try reopened.queue(
        observations: NativeWorkObservations(
          automatic: true, paused: false, captureActive: false,
          mediaRecoveryPending: false, model: .ready, availableDiskBytes: nil,
          memoryCritical: false, thermalCritical: false)
      ).isEmpty, "withdrawal remains durable across restart, including automatic processing")
  }

  func testPressureReadingNamesOnlyMeasuredHolds() {
    let base = SystemPressureReading(
      availableDiskBytes: 40 << 30, memoryPressure: .normal, memoryPressureObserved: false,
      freeMemoryBytes: 2 << 30, totalMemoryBytes: 16 << 30, thermalState: .nominal,
      processCPUCores: 3.25, residentMemoryBytes: 900 << 20, sampledAt: Date())
    XCTAssertNil(base.transcriptionHoldReason)
    XCTAssertEqual(base.diskText, "42.95 GB free")
    XCTAssertTrue(base.memoryText.hasPrefix("Memory no pressure reported, "))
    XCTAssertEqual(base.processText, "Open Scribe using 3.2 CPU cores, 943.7 MB resident")

    let low = SystemPressureReading(
      availableDiskBytes: 512 << 20, memoryPressure: .warning, memoryPressureObserved: true,
      freeMemoryBytes: nil, totalMemoryBytes: 16 << 30, thermalState: .serious,
      processCPUCores: nil, residentMemoryBytes: nil, sampledAt: Date())
    XCTAssertTrue(low.diskIsLow)
    XCTAssertEqual(
      low.transcriptionHoldReason, "Waiting: less than 1.07 GB is free on the library disk.")
    XCTAssertEqual(low.memoryText, "Memory warning")
    XCTAssertNil(low.processText)

    let hot = SystemPressureReading(
      availableDiskBytes: nil, memoryPressure: .critical, memoryPressureObserved: true,
      freeMemoryBytes: nil, totalMemoryBytes: 16 << 30, thermalState: .critical,
      processCPUCores: nil, residentMemoryBytes: nil, sampledAt: Date())
    XCTAssertEqual(hot.transcriptionHoldReason, "Waiting: macOS reports critical memory pressure.")
    XCTAssertEqual(hot.diskText, "Disk space unavailable")

    // The monitor's measurements come from macOS and are present on this Mac.
    XCTAssertNotNil(SystemPressureMonitor.hostFreeMemoryBytes())
    XCTAssertNotNil(SystemPressureMonitor.residentMemoryBytes())
    XCTAssertGreaterThan(SystemPressureMonitor.processCPUTime(), 0)
    XCTAssertNotNil(
      SystemPressureMonitor.availableDiskBytes(at: FileManager.default.temporaryDirectory))
  }

  func testTranscriptPresentationReadsTheSnapshot() {
    let running = RuntimeTranscriptPresentation(
      native: NativeRuntimeTranscriptSnapshot(
        document: .partial, replacementResumable: false,
        state: .running, selectedRevisionIds: ["reviewed-A"], documentVersion: "v1",
        attempt: .running, attemptFailure: nil, totalTracks: 2, finalTracks: 1,
        completedChunks: 43, totalChunks: 83,
        failureClass: nil))
    XCTAssertEqual(running.state, .running)
    XCTAssertEqual(running.statusText, "Transcript ready for 1 of 2 tracks · transcription running")
    XCTAssertEqual(running.runningFraction.map { ($0 * 100).rounded() }, 52)
    let failed = RuntimeTranscriptPresentation(
      native: NativeRuntimeTranscriptSnapshot(
        document: .partial, replacementResumable: true,
        state: .failed, selectedRevisionIds: ["reviewed-A"], documentVersion: "v1",
        attempt: .failed, attemptFailure: "invalid_result", totalTracks: 2,
        finalTracks: 1, completedChunks: 0, totalChunks: 0,
        failureClass: "invalid_result"))
    XCTAssertEqual(failed.statusText, "Transcript ready for 1 of 2 tracks · latest attempt failed")
    XCTAssertTrue(failed.replacementResumable)
    XCTAssertEqual(failed.selectedRevisionIds, ["reviewed-A"])
    XCTAssertTrue(
      RuntimeTranscriptPresentation.failureText(failed.failureClass).contains(
        "rebuilds it from the parts that were kept"))
    let absent = RuntimeTranscriptPresentation(native: nil)
    XCTAssertEqual(absent.state, .unknown)
    XCTAssertEqual(absent.documentAvailability, .unavailable)
    XCTAssertFalse(absent.hasTranscribableAudio)
    XCTAssertEqual(
      RuntimeTranscriptPresentation(
        native: NativeRuntimeTranscriptSnapshot(
          document: .partial, replacementResumable: false,
          state: .partial, selectedRevisionIds: ["reviewed-A"], documentVersion: "v1",
          attempt: .none, attemptFailure: nil, totalTracks: 2, finalTracks: 1,
          completedChunks: 0, totalChunks: 0,
          failureClass: nil)
      ).statusText,
      "Transcript ready for 1 of 2 tracks")
  }

  func testReadableFinalAndReplacementOutcomesShareOneProjection() {
    for attempt: NativeAttemptState in [.running, .failed, .cancelled, .preempted] {
      let document = RuntimeTranscriptPresentation(
        native: NativeRuntimeTranscriptSnapshot(
          document: .final, replacementResumable: attempt == .failed,
          state: .final, selectedRevisionIds: ["reviewed"], documentVersion: "reviewed-v1",
          attempt: attempt, attemptFailure: attempt == .failed ? "engine_error" : nil,
          totalTracks: 1, finalTracks: 1, completedChunks: 0, totalChunks: 0, failureClass: nil))
      XCTAssertEqual(document.documentAvailability, .final)
      XCTAssertTrue(document.line(for: nil).text.hasPrefix("Transcript ready · replacement"))
      XCTAssertEqual(document.line(for: nil).text, document.statusText)
    }
    let available = RuntimeTranscriptPresentation(state: .final, finalTracks: 1)
    XCTAssertTrue(available.line(for: .preempted).text.contains("yielded to capture"))
    XCTAssertTrue(available.line(for: .cancelled).text.contains("cancelled"))
    XCTAssertFalse(available.line(for: .cancelled).text.contains("failed"))
  }

  func testIsolatedHistoricalCaptureCannotClaimRecordingOrLeaveTheAttentionList() {
    for lifecycle in ["preparing", "recording", "paused", "finalizing"] {
      let session = RuntimeSessionPresentation(
        native: NativeRuntimeSessionSnapshot(
          sessionId: "historical", title: "Unavailable history", lifecycle: lifecycle,
          health: "healthy", elapsedSeconds: 1, journalDurable: true, mediaFilesOpen: true,
          interruptionReason: nil, recovered: false, hasCaptureTimeline: true,
          sources: [], playableMedia: nil, captureRecoveryIsolated: true))
      XCTAssertEqual(session.lifecycle, lifecycle)
      XCTAssertFalse(session.isRecording)
      XCTAssertFalse(session.isDegradedRecording)
      XCTAssertNil(session.pausedStatusSymbolName)
      XCTAssertTrue(session.needsAttention)
      XCTAssertEqual(session.statusText, "Capture recovery unavailable")
      XCTAssertTrue(session.interruptionText?.contains(lifecycle) == true)
      XCTAssertNotNil(session.transcriptionUnavailableReason)
      XCTAssertTrue(session.deletionUnavailableReason?.contains("recovery") == true)
      XCTAssertEqual(
        LibraryConversationLists.interrupted([session]).map(\.sessionId), ["historical"])
    }
  }

  func testSavedAndInterruptedConversationsRetainTheirTrashAction() {
    for lifecycle in ["ready_for_review", "interrupted"] {
      let session = RuntimeSessionPresentation(
        native: NativeRuntimeSessionSnapshot(
          sessionId: "saved", title: "Saved conversation", lifecycle: lifecycle,
          health: "healthy", elapsedSeconds: 1, journalDurable: true, mediaFilesOpen: false,
          interruptionReason: nil, recovered: lifecycle == "interrupted", hasCaptureTimeline: true,
          sources: [], playableMedia: nil))
      XCTAssertNil(session.deletionUnavailableReason)
    }
  }

  func testRenameRoutesThroughRustAndReportsRefusals() async {
    let titles = TitleBox()
    let store = RuntimeLibraryStore(
      snapshotProvider: { titles.snapshot() },
      renameProvider: { sessionId, title in
        guard sessionId == "s1", !title.isEmpty else { throw NativeStorageError.InvalidRequest }
        titles.set(title)
        return title
      },
      startsPolling: false)
    await waitUntil { store.savedSessions.first != nil }
    XCTAssertEqual(store.savedSessions.first?.title, "Conversation 2026-10-13T17:00:14Z")
    let renamed = await store.rename(sessionId: "s1", title: "Weekly planning")
    XCTAssertEqual(renamed, "Weekly planning")
    XCTAssertNil(store.editMessage)
    for _ in 0..<20 where store.savedSessions.first?.title != "Weekly planning" {
      try? await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(store.savedSessions.first?.title, "Weekly planning", "the library is reread")

    let refused = await store.rename(sessionId: "s1", title: "")
    XCTAssertNil(refused)
    XCTAssertTrue(store.editMessageIsFailure)
    XCTAssertEqual(
      store.editMessage,
      "Open Scribe could not rename the conversation: the text is empty, too long, or contains characters that cannot be stored."
    )
    XCTAssertEqual(store.savedSessions.first?.title, "Weekly planning")
  }

  /// A one-session library whose title the test can change.
  private final class TitleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var title = "Conversation 2026-10-13T17:00:14Z"

    func set(_ value: String) {
      lock.lock()
      title = value
      lock.unlock()
    }

    func snapshot() -> NativeRuntimeLibrarySnapshot {
      lock.lock()
      defer { lock.unlock() }
      return NativeRuntimeLibrarySnapshot(
        currentSession: nil,
        savedSessions: [
          NativeRuntimeSessionSnapshot(
            sessionId: "s1", title: title, lifecycle: "ready_for_review", health: "healthy",
            elapsedSeconds: 1, journalDurable: true, mediaFilesOpen: false,
            interruptionReason: nil, recovered: false, hasCaptureTimeline: true,
            sources: [], playableMedia: nil,
            transcript: NativeRuntimeTranscriptSnapshot(
              document: .final, replacementResumable: false,
              state: .final, selectedRevisionIds: ["reviewed-A"], documentVersion: "v1",
              attempt: .complete, attemptFailure: nil, totalTracks: 1,
              finalTracks: 1, completedChunks: 0, totalChunks: 0,
              failureClass: nil))
        ])
    }
  }
}
