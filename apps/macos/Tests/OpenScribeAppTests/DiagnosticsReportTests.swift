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

  /// T16 (Z): the zip lists every member with its sha256, and a sentinel
  /// title, transcript and marker label reach no member.
  @MainActor
  func testDiagnosticsBundleListsEveryMemberAndCarriesNoUserContent() throws {
    let title = "FICTIONAL_TITLE_SENTINEL_7A1"
    let transcript = "FICTIONAL_TRANSCRIPT_SENTINEL_7A1"
    let label = "FICTIONAL_LABEL_SENTINEL_7A1"
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("diagnostics-bundle-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let sinkDirectory = root.appendingPathComponent("Diagnostics", isDirectory: true)
    let sink = DiagnosticFileSink(directory: sinkDirectory)
    DiagnosticJournal.shared.resetForTest()
    DiagnosticJournal.shared.attach(sink)
    let session = UUID().uuidString.lowercased()
    _ = AppTelemetry.diagnostic(
      DiagnosticEntry(
        lane: .capture, level: .error, code: "capture_failed", sessionId: session,
        runId: UUID().uuidString, source: "microphone", recordingContinues: false,
        journalDurable: true, cause: "posix-28"))
    sink.flush()
    DiagnosticJournal.shared.attach(nil)
    // A hostile line written around the sink must still not leak.
    let handle = try FileHandle(forWritingTo: sink.fileURL(0))
    handle.seekToEndOfFile()
    handle.write(
      Data(
        "{\"code\":\"capture_failed\",\"title\":\"\(title)\",\"cause\":\"\(transcript)\"}\n".utf8))
    try handle.close()

    let report = DiagnosticsReport.text(
      product: title, version: "0.0.0", build: "1", operatingSystem: "Version 27.0",
      architecture: "arm64", bundleIdentifier: "app.open-scribe.dev", microphone: "authorized",
      screenCapture: "authorized", signature: "unsigned", recoveryPhase: "none", recoveredCount: 0,
      sessions: [
        DiagnosticsReport.SessionLine(
          sessionId: session, lifecycle: "saved", health: transcript, recovered: false,
          journalDurable: true, mediaFilesOpen: false)
      ],
      models: [],
      events: [DiagnosticEvent(category: "CaptureProof", message: "label=\(label)")])
    let output = DiagnosticsBundle.make(
      DiagnosticsBundle.Input(
        report: report, sinkDirectory: sinkDirectory, sinkDropped: 2,
        unifiedLog: {
          [
            [
              "ts": "2026-10-23T01:02:03.004Z", "category": "CaptureProof", "level": "error",
              "message": "code=capture_failed title=\(title)",
            ],
            ["ts": title, "category": transcript, "level": label, "message": transcript],
          ]
        },
        recovery: .init(
          captureSafetyComplete: true, playable: 1,
          findings: [(session, "importFailed"), (title, label)]),
        sessions: [session, "missing"],
        sessionEvidence: { id in
          guard id == session else { throw POSIXError(.ENOENT) }
          return .init(
            sessionId: id, lifecycle: "saved", storageLevel: "normal",
            events: [.init(kind: label, sessionNanoseconds: 5)],
            segments: [
              .init(
                trackId: title, segmentId: UUID().uuidString, sequence: 1, sampleCount: 48_000,
                channels: 1, gapNanoseconds: 0)
            ])
        },
        targetSHA: "783d4a984407d848e4b50dea3e8f831b6d64d20e", version: "0.0.0"))

    let zip = root.appendingPathComponent("bundle.zip")
    try output.data.write(to: zip)
    let extracted = root.appendingPathComponent("extracted", isDirectory: true)
    let ditto = Process()
    ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    ditto.arguments = ["-x", "-k", zip.path, extracted.path]
    try ditto.run()
    ditto.waitUntilExit()
    XCTAssertEqual(ditto.terminationStatus, 0, "the stored zip must extract")

    XCTAssertEqual(
      output.members,
      [
        "report.txt", "diagnostics-0.jsonl", "unified-log.jsonl", "recovery.json",
        "sessions.json", "manifest.json",
      ])
    for name in output.members {
      let data = try Data(contentsOf: extracted.appendingPathComponent(name))
      let text = String(decoding: data, as: UTF8.self)
      for sentinel in [title, transcript, label] {
        XCTAssertFalse(text.contains(sentinel), "\(name) carries \(sentinel)")
      }
    }
    let manifestData = try Data(contentsOf: extracted.appendingPathComponent("manifest.json"))
    let manifest = try XCTUnwrap(
      JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
    let listed = try XCTUnwrap(manifest["members"] as? [[String: Any]])
    XCTAssertEqual(listed.map { $0["name"] as? String }, output.members.dropLast().map { $0 })
    for member in listed {
      let name = try XCTUnwrap(member["name"] as? String)
      let data = try Data(contentsOf: extracted.appendingPathComponent(name))
      XCTAssertEqual(member["sha256"] as? String, DiagnosticsBundle.sha256(data), name)
    }
    XCTAssertEqual(manifest["target_sha"] as? String, "783d4a984407d848e4b50dea3e8f831b6d64d20e")
    XCTAssertEqual(manifest["sink_dropped"] as? Int, 2)
    XCTAssertEqual(
      manifest["export_errors"] as? [String], ["sessions.json:redacted:posix-2"],
      "a partial export says what is missing")

    let jsonl = String(
      decoding: try Data(contentsOf: extracted.appendingPathComponent("diagnostics-0.jsonl")),
      as: UTF8.self)
    XCTAssertTrue(jsonl.contains("\"code\":\"capture_failed\""))
    XCTAssertTrue(jsonl.contains("\"cause\":\"redacted\""), "the hostile cause keeps its key")
    XCTAssertTrue(jsonl.contains("\"cause\":\"posix-28\""))
    XCTAssertTrue(jsonl.contains("\"session_id\":\"\(session)\""))
    let sessions = String(
      decoding: try Data(contentsOf: extracted.appendingPathComponent("sessions.json")),
      as: UTF8.self)
    XCTAssertTrue(sessions.contains("\"sample_count\" : 48000"))
    XCTAssertFalse(sessions.contains("label"))
    XCTAssertFalse(sessions.contains("media"))
  }

  @MainActor
  func testExportWithoutUnifiedLogOrSinkIsPartialAndListed() {
    let output = DiagnosticsBundle.make(
      DiagnosticsBundle.Input(
        report: "report", sinkDirectory: nil, sinkDropped: 0,
        unifiedLog: { throw POSIXError(.EPERM) },
        recovery: .init(captureSafetyComplete: false, playable: 0, findings: []),
        sessions: [], sessionEvidence: nil, targetSHA: "unknown", version: "0.0.0"))
    XCTAssertEqual(
      output.errors,
      ["diagnostics-jsonl:unavailable", "unified-log.jsonl:posix-1", "target_sha:unavailable"])
    XCTAssertFalse(output.members.contains("unified-log.jsonl"))
    XCTAssertEqual(output.members.last, "manifest.json")
  }

  /// The build phase stamps git HEAD into the bundle, and the manifest names it.
  @MainActor
  func testManifestTargetSHAIsTheStampedSourceRevision() throws {
    let stamped = try XCTUnwrap(
      Bundle.main.object(forInfoDictionaryKey: DiagnosticsBundle.sourceRevisionKey) as? String,
      "the build must stamp OpenScribeSourceRevision")
    XCTAssertNotNil(stamped.range(of: "^[0-9a-f]{40}$", options: .regularExpression), stamped)
    XCTAssertEqual(DiagnosticsBundle.sourceRevision(Bundle.main.infoDictionary), stamped)
    let output = DiagnosticsBundle.make(
      DiagnosticsBundle.Input(
        report: "report", sinkDirectory: nil, sinkDropped: 0, unifiedLog: { [] },
        recovery: .init(captureSafetyComplete: true, playable: 0, findings: []),
        sessions: [], sessionEvidence: nil,
        targetSHA: DiagnosticsBundle.sourceRevision(Bundle.main.infoDictionary),
        version: "0.0.0"))
    XCTAssertEqual(try manifest(output)["target_sha"] as? String, stamped)
    XCTAssertFalse(output.errors.contains("target_sha:unavailable"))
  }

  /// Without a stamp the export still names the gap: unknown plus
  /// `target_sha:unavailable`.
  @MainActor
  func testMissingOrUnexpandedSourceRevisionFallsBackToUnknown() throws {
    for info: [String: Any]? in [
      nil, [:], ["OpenScribeSourceRevision": "$(OPEN_SCRIBE_SOURCE_REVISION)"],
      ["OpenScribeSourceRevision": "unknown"], ["OpenScribeSourceRevision": "783d4a9"],
      ["OpenScribeSourceRevision": 42],
    ] {
      XCTAssertEqual(DiagnosticsBundle.sourceRevision(info), "unknown")
    }
    let output = DiagnosticsBundle.make(
      DiagnosticsBundle.Input(
        report: "report", sinkDirectory: nil, sinkDropped: 0, unifiedLog: { [] },
        recovery: .init(captureSafetyComplete: true, playable: 0, findings: []),
        sessions: [], sessionEvidence: nil, targetSHA: DiagnosticsBundle.sourceRevision(nil),
        version: "0.0.0"))
    XCTAssertEqual(try manifest(output)["target_sha"] as? String, "unknown")
    XCTAssertTrue(output.errors.contains("target_sha:unavailable"))
  }

  private func manifest(_ output: DiagnosticsBundle.Output) throws -> [String: Any] {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("manifest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let zip = root.appendingPathComponent("bundle.zip")
    try output.data.write(to: zip)
    let ditto = Process()
    ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    ditto.arguments = ["-x", "-k", zip.path, root.appendingPathComponent("x").path]
    try ditto.run()
    ditto.waitUntilExit()
    XCTAssertEqual(ditto.terminationStatus, 0)
    let data = try Data(contentsOf: root.appendingPathComponent("x/manifest.json"))
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  /// T16 (B)(L): a failed save logs its own code and raises Retry with the
  /// ruled copy; a cancelled save is neither.
  @MainActor
  func testExportFailureIsLoggedAndRaisesTheRuledRetryNotice() {
    DiagnosticJournal.shared.resetForTest()
    let center = DiagnosticNoticeCenter()
    XCTAssertTrue(
      DiagnosticsExport.recordResult(
        .failure(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)), center: center))
    XCTAssertTrue(center.notices.isEmpty)
    XCTAssertTrue(recordedDiagnostics("diagnostics_export_failed").isEmpty)

    XCTAssertFalse(DiagnosticsExport.recordResult(.failure(POSIXError(.EACCES)), center: center))
    let entries = recordedDiagnostics("diagnostics_export_failed")
    XCTAssertEqual(entries.count, 1)
    XCTAssertTrue(entries[0].contains("level=error") && entries[0].contains("cause=posix-13"))
    let notice = center.notices.first { $0.code == "diagnostics_export_failed" }
    XCTAssertEqual(notice?.action, .retry)
    XCTAssertEqual(notice?.message, DiagnosticNoticeCopy.exportFailed)
    XCTAssertEqual(notice?.actionLabel, "Retry")
  }

  func testEveryDiagnosticCodeSurvivesSanitizingInBothLanes() {
    let lanes = [
      ("CaptureProof", DiagnosticPrivacy.captureCodes),
      ("Transcript", DiagnosticPrivacy.transcriptionCodes),
      ("CaptureProof", DiagnosticPrivacy.noticeCodes),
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
    XCTAssertEqual(
      DiagnosticPrivacy.sanitize(category: "CaptureProof", message: message).message, message)
    let canary = "FICTIONAL_PRIVATE_CANARY_6C27"
    let hostile =
      "code=capture_failed session_id=\(canary) seq=-1 recording_continues=maybe cause=\(canary) model_id=\(canary)"
    XCTAssertEqual(
      DiagnosticPrivacy.sanitize(category: "CaptureProof", message: hostile).message,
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
      DiagnosticPrivacy.sanitize(category: "CaptureProof", message: long).message,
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
