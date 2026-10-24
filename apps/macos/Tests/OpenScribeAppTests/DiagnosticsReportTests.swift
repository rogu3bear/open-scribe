import XCTest

@testable import OpenScribeApp

final class DiagnosticsReportTests: XCTestCase {
  override func tearDown() {
    DiagnosticJournal.shared.resetForTest()
    super.tearDown()
  }

  func testReportKeepsModelIdentityAndOmitsATitleItWasNotGiven() {
    let text = DiagnosticsReport.text(
      product: "Open Scribe",
      version: "0.0.0",
      build: "1",
      operatingSystem: "Version 27.0",
      architecture: "arm64",
      bundleIdentifier: "app.open-scribe.dev",
      microphone: "notDetermined",
      screenCapture: "not_authorized",
      signature: "unsigned",
      recoveryPhase: "none",
      recoveredCount: 0,
      sessions: [
        DiagnosticsReport.SessionLine(
          sessionId: "00000000-0000-0000-0000-000000000001",
          lifecycle: "ready_for_review",
          health: "healthy",
          recovered: false,
          journalDurable: true,
          mediaFilesOpen: false
        )
      ],
      models: [
        DiagnosticsReport.ModelLine(
          modelId: "whisper-tiny", fileName: "ggml-tiny.bin", installed: false)
      ],
      events: [
        DiagnosticEvent(
          category: "Scenes",
          message: "scene=settings lifecycle=idle",
          recordedAt: Date(timeIntervalSince1970: 0),
          id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
      ]
    )

    XCTAssertTrue(text.contains("microphone=notDetermined"))
    XCTAssertTrue(text.contains("signature=unsigned"))
    XCTAssertTrue(text.contains("recovery_phase=none"))
    XCTAssertTrue(
      text.contains(
        "session id=00000000-0000-0000-0000-000000000001 lifecycle=ready_for_review health=healthy recovered=false journal_durable=true media_files_open=false"
      ))
    XCTAssertTrue(text.contains("model id=whisper-tiny installed=false file=ggml-tiny.bin"))
    XCTAssertTrue(text.contains("session titles, transcript text, and file paths are omitted"))
    XCTAssertFalse(text.contains("Monday standup"))
  }

  func testReportRedactsASessionFieldThatLooksLikeAPath() {
    let text = DiagnosticsReport.text(
      product: "Open Scribe",
      version: "0.0.0",
      build: "1",
      operatingSystem: "Version 27.0",
      architecture: "arm64",
      bundleIdentifier: "app.open-scribe.dev",
      microphone: "authorized",
      screenCapture: "authorized",
      signature: "ad_hoc",
      recoveryPhase: "available",
      recoveredCount: 1,
      sessions: [
        DiagnosticsReport.SessionLine(
          sessionId: "/Users/star/Library/Application Support/Open Scribe/secret",
          lifecycle: "ready_for_review",
          health: "healthy",
          recovered: true,
          journalDurable: true,
          mediaFilesOpen: false
        )
      ],
      models: [],
      events: []
    )

    XCTAssertTrue(text.contains("session id=redacted"))
    XCTAssertFalse(text.contains("/Users/star"))
    XCTAssertFalse(text.contains("Application Support"))
  }

  func testJournalRedactsPathsAndKeepsARecoveryNote() {
    let journal = DiagnosticJournal.shared
    journal.resetForTest()
    journal.record(
      category: "RecoveryProof",
      message: "stage=scan-finished detail=phase=none count=0 milliseconds=4")
    journal.record(
      category: "RecoveryProof", message: "stage=scan-failed detail=/tmp/open-scribe/library")
    let recent = journal.recent()
    XCTAssertEqual(
      recent.first?.message, "stage=scan-finished detail=phase=none count=0 milliseconds=4")
    XCTAssertEqual(recent.last?.message, "redacted=private_or_unbounded")
    XCTAssertFalse(recent.contains { $0.message.contains("/") })
  }

  func testKnownCaptureAndRecoveryStagesRemainVisibleToTheProofConsumer() {
    // These controlled producer labels are consumed by build_and_run.sh.
    // Privacy validation must preserve its explicit failure and progress signals.
    for (category, stages) in [
      ("CaptureProof", ["requested", "capturing", "failed", "saved"]),
      (
        "RecoveryProof",
        [
          "capture-requested", "capture-failed", "capture-durable", "recovered",
          "recovery-failed", "playback-opened",
        ]
      ),
    ] {
      for stage in stages {
        let message = "stage=\(stage) detail=unknown"
        let safe = DiagnosticPrivacy.sanitize(category: category, message: message)
        XCTAssertEqual(safe.category, category)
        XCTAssertEqual(safe.message, message)
      }
    }
  }

  func testSignatureStatusOmitsTheExecutablePath() {
    let status = DiagnosticsSignature.current()
    XCTAssertFalse(status.contains("/"))
    XCTAssertFalse(status.contains("\\"))
    XCTAssertTrue(
      status == "unsigned" || status == "ad_hoc" || status.hasPrefix("signed team="))
  }

  func testPlaybackCopyRunsOffTheMainThread() async throws {
    let observation = MainThreadObservation()
    let value = try await StructuredImportedPlaybackCopy.run { _ in
      observation.record(Thread.isMainThread)
      return 7
    }
    XCTAssertEqual(value, 7)
    XCTAssertEqual(observation.value, false)
  }

  func testCaptureProgressStaysOutOfTheJournal() {
    let journal = DiagnosticJournal.shared
    journal.resetForTest()
    let identity = MicrophoneCaptureIdentity.testFixture(generation: 1)
    func observation(
      _ event: MicrophoneSourceHealthEvent
    ) -> MicrophoneSourceHealthObservation {
      MicrophoneSourceHealthObservation(
        identity: identity,
        sequence: 1,
        event: event,
        callbackCount: 1,
        successfullyWrittenFrameCount: 1,
        lastProgressMonotonicNanoseconds: 1
      )
    }
    AppTelemetry.captureSourceHealth(
      CaptureSourceHealthTelemetryRecord(
        observation: observation(.progress),
        rustSourceState: "active",
        visibleState: "capturing"
      )
    )
    XCTAssertTrue(journal.recent().isEmpty)
    AppTelemetry.captureSourceHealth(
      CaptureSourceHealthTelemetryRecord(
        observation: observation(.routeInterrupted),
        rustSourceState: "active",
        visibleState: "capturing"
      )
    )
    let recent = journal.recent()
    XCTAssertEqual(recent.count, 1)
    XCTAssertTrue(recent[0].message.contains("event=route_interrupted"))
    XCTAssertFalse(recent[0].message.contains("/"))
  }

  func testTokenRedactsOneField() {
    XCTAssertEqual(DiagnosticPrivacy.token("/tmp/secret"), "redacted")
    XCTAssertEqual(DiagnosticPrivacy.token("session-1"), "redacted")
    XCTAssertEqual(
      DiagnosticPrivacy.token("00000000-0000-0000-0000-000000000001"),
      "00000000-0000-0000-0000-000000000001")
  }

  func testShortPathFreeContentAndUnknownFieldsHaveNoLogStanding() {
    for canary in ["FICTIONAL_PRIVATE_CANARY_6C27", "Jane Doe", "sk-test-secret-value"] {
      let safe = DiagnosticPrivacy.sanitize(
        category: canary, message: "stage=transcription detail=\(canary)")
      XCTAssertEqual(safe.category, "redacted")
      XCTAssertFalse(safe.message.contains(canary))
      XCTAssertTrue(DiagnosticPrivacy.isPrivate(canary))
    }
    let id = "00000000-0000-0000-0000-000000000001"
    let safe = DiagnosticPrivacy.sanitize(
      category: "Library", message: "stage=\(id) session=\(id) count=Jane result=failed")
    XCTAssertEqual(safe.message, "stage=redacted session=\(id) count=redacted result=failed")
    XCTAssertEqual(
      DiagnosticPrivacy.sanitize(category: "Library", message: safe.message).message, safe.message)
  }

  func testEveryTelemetryEntryUsesTheValidatedJournalRecord() {
    let canary = "FICTIONAL_PRIVATE_CANARY_6C27"
    AppTelemetry.commandInvoked(canary)
    AppTelemetry.captureProof(stage: "phase", detail: canary)
    AppTelemetry.recoveryProof(stage: "scan-failed", detail: canary)
    AppTelemetry.launchFailed(canary)
    AppTelemetry.libraryNote(stage: "snapshot", detail: canary)
    AppTelemetry.performanceStall(operation: canary, milliseconds: 100)
    let events = DiagnosticJournal.shared.recent()
    XCTAssertEqual(events.count, 6)
    XCTAssertTrue(events.allSatisfy { !$0.message.contains(canary) })
    XCTAssertTrue(events.contains { $0.message.contains("milliseconds=100") })
  }

  func testExportRevalidatesRawEventsAndUntrustedMetadataAndBoundsTheDenominator() {
    let canary = "FICTIONAL_PRIVATE_CANARY_6C27"
    let events = (0..<(DiagnosticsReport.maximumListedEvents + 3)).map { _ in
      DiagnosticEvent(category: canary, message: canary)
    }
    let text = DiagnosticsReport.text(
      product: canary, version: canary, build: canary, operatingSystem: canary,
      architecture: canary, bundleIdentifier: canary, microphone: canary, screenCapture: canary,
      signature: canary, recoveryPhase: canary, recoveredCount: 0,
      sessions: [
        DiagnosticsReport.SessionLine(
          sessionId: canary, lifecycle: canary, health: canary, recovered: false,
          journalDurable: true, mediaFilesOpen: false)
      ],
      models: [DiagnosticsReport.ModelLine(modelId: canary, fileName: canary, installed: false)],
      events: events)
    XCTAssertFalse(text.contains(canary))
    XCTAssertTrue(text.contains("events=80"))
    XCTAssertTrue(text.contains("events_omitted=3"))
    XCTAssertTrue(text.contains("session id=redacted lifecycle=redacted health=redacted"))
    XCTAssertTrue(text.contains("model id=redacted installed=false file=redacted"))
  }

  func testEveryDiagnosticCodeSurvivesSanitizingInBothLanes() {
    let lanes = [
      ("Capture", DiagnosticPrivacy.captureCodes), ("Transcription", DiagnosticPrivacy.transcriptionCodes),
      ("Capture", DiagnosticPrivacy.noticeCodes),
    ]
    for (category, codes) in lanes {
      for code in codes {
        let message = "code=\(code) level=error lane=capture"
        let safe = DiagnosticPrivacy.sanitize(category: category, message: message)
        XCTAssertEqual(safe.category, category)
        XCTAssertEqual(safe.message, message, code)
      }
    }
  }

  func testTheSwiftFailureCodesThePhaseLineUsedToRedactNowSurvive() {
    for code in [
      "permission-revoked", "capture-route-interrupted", "application-exited", "system-audio-stop",
      "no-durable-sample", "durable-preparation", "media-open-evidence", "required-source-plan",
      "source-failure-evidence", "source-failure-sample", "managed-root", "permission-denied",
      "capture-writerFailed", "system-audio-streamStopped",
    ] {
      let message = "stage=phase detail=from=capturing to=failed code=\(code)"
      XCTAssertEqual(
        DiagnosticPrivacy.sanitize(category: "CaptureProof", message: message).message, message,
        code)
    }
  }

  func testStructuredKeysKeepBoundedValuesAndRedactEverythingElse() {
    let id = "00000000-0000-0000-0000-000000000001"
    let message =
      "code=capture_failed level=error lane=capture session_id=\(id) run_id=\(id) seq=7 attempt_seq=2 recording_continues=true journal_seq=12 cause=posix-28 failure_code=capture-route-interrupted"
    XCTAssertEqual(DiagnosticPrivacy.sanitize(category: "Capture", message: message).message, message)
    let canary = "FICTIONAL_PRIVATE_CANARY_6C27"
    let hostile =
      "code=capture_failed session_id=\(canary) seq=-1 recording_continues=maybe cause=\(canary) model_id=\(canary)"
    XCTAssertEqual(
      DiagnosticPrivacy.sanitize(category: "Capture", message: hostile).message,
      "code=capture_failed session_id=redacted seq=redacted recording_continues=redacted cause=redacted model_id=redacted"
    )
  }

  func testCausesAreClosedWordsOrBoundedCodes() {
    for cause in [
      "posix-28", "scstream-3801", "rust-StorageFailure", "storagePressure", "writerFailed",
      "truncatedJournal", "unclassified",
    ] {
      XCTAssertTrue(DiagnosticPrivacy.isCause(cause), cause)
    }
    for cause in [
      "posix-", "posix-28a", "scstream--3801", "rust-Nope", "No space left on device",
      "/Users/name/Library", "FICTIONAL_PRIVATE_CANARY_6C27",
    ] {
      XCTAssertFalse(DiagnosticPrivacy.isCause(cause), cause)
    }
  }

  func testMessagesPastTheBoundStillHaveNoStanding() {
    let long = Array(repeating: "seq=1", count: 100).joined(separator: " ")
    XCTAssertGreaterThan(long.utf8.count, DiagnosticPrivacy.maximumMessageLength)
    XCTAssertEqual(
      DiagnosticPrivacy.sanitize(category: "Capture", message: long).message,
      DiagnosticPrivacy.redactedMessage)
  }

  func testJournalKeepsOnlyTheLatestBoundedNotes() {
    let journal = DiagnosticJournal.shared
    journal.resetForTest()
    for index in 0..<(DiagnosticJournal.limit + 5) {
      journal.record(
        category: "Performance", message: "operation=library_snapshot milliseconds=\(index)")
    }
    let recent = journal.recent()
    XCTAssertEqual(recent.count, DiagnosticJournal.limit)
    XCTAssertEqual(recent.first?.message, "operation=library_snapshot milliseconds=5")
    XCTAssertEqual(
      recent.last?.message,
      "operation=library_snapshot milliseconds=\(DiagnosticJournal.limit + 4)")
  }
}

private final class MainThreadObservation: @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: Bool?
  func record(_ value: Bool) {
    lock.lock()
    recorded = value
    lock.unlock()
  }
  var value: Bool? {
    lock.lock()
    defer { lock.unlock() }
    return recorded
  }
}
