import XCTest

@testable import OpenScribeApp

/// Ring lines for one structured code, recorded since the last reset.
func recordedDiagnostics(_ code: String) -> [String] {
  DiagnosticJournal.shared.recent().map(\.message).filter { $0.hasPrefix("code=\(code) ") }
}

final class DiagnosticFileSinkTests: XCTestCase {
  private var directory: URL!

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("diagnostic-sink-\(UUID().uuidString)", isDirectory: true)
    DiagnosticJournal.shared.resetForTest()
  }

  override func tearDownWithError() throws {
    DiagnosticJournal.shared.resetForTest()
    try? FileManager.default.removeItem(at: directory)
  }

  private func lines(_ sink: DiagnosticFileSink, _ index: Int = 0) throws -> [[String: Any]] {
    sink.flush()
    let data = try Data(contentsOf: sink.fileURL(index))
    return try data.split(separator: 0x0A).map {
      try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
    }
  }

  func testEveryEntryCarriesTheSharedSchemaInBothSinks() throws {
    let sink = DiagnosticFileSink(directory: directory)
    DiagnosticJournal.shared.attach(sink)
    let session = UUID().uuidString
    let run = UUID().uuidString
    AppTelemetry.diagnostic(
      DiagnosticEntry(
        lane: .capture, level: .degraded, code: "recording_degraded", sessionId: session,
        runId: run, source: "system_audio", recordingContinues: true, journalSeq: 9,
        cause: "scstream-3821"))
    let line = try XCTUnwrap(try lines(sink).first)
    XCTAssertEqual(line["code"] as? String, "recording_degraded")
    XCTAssertEqual(line["level"] as? String, "degraded")
    XCTAssertEqual(line["lane"] as? String, "capture")
    XCTAssertEqual(line["session_id"] as? String, session.lowercased())
    XCTAssertEqual(line["run_id"] as? String, run.lowercased())
    XCTAssertEqual(line["attempt_seq"] as? Int, 1)
    XCTAssertEqual(line["seq"] as? Int, 1)
    XCTAssertEqual(line["recording_continues"] as? Bool, true)
    XCTAssertEqual(line["journal_seq"] as? Int, 9)
    XCTAssertEqual(line["cause"] as? String, "scstream-3821")
    XCTAssertNotNil(line["ts"] as? String)
    let ring = try XCTUnwrap(DiagnosticJournal.shared.recent().last)
    XCTAssertEqual(ring.category, "CaptureProof")
    XCTAssertTrue(ring.message.hasPrefix("code=recording_degraded level=degraded lane=capture"))
  }

  func testSequenceIsPerProcessAndAttemptSequenceIsTheCallers() throws {
    let sink = DiagnosticFileSink(directory: directory)
    DiagnosticJournal.shared.attach(sink)
    let run = UUID().uuidString
    for attempt in [1, 2] as [UInt64] {
      AppTelemetry.diagnostic(
        DiagnosticEntry(
          lane: .transcript, level: .info, code: attempt == 1 ? "run_started" : "run_resumed",
          runId: run, attemptSeq: attempt))
    }
    let written = try lines(sink)
    XCTAssertEqual(written.map { $0["seq"] as? Int }, [1, 2])
    XCTAssertEqual(written.map { $0["attempt_seq"] as? Int }, [1, 2])
    XCTAssertEqual(Set(written.compactMap { $0["run_id"] as? String }), [run.lowercased()])
    XCTAssertEqual(DiagnosticJournal.shared.recent().last?.category, "Transcript")
  }

  func testPrivateValuesNeverReachTheFile() throws {
    let sink = DiagnosticFileSink(directory: directory)
    DiagnosticJournal.shared.attach(sink)
    let canary = "FICTIONAL_PRIVATE_CANARY_6C27"
    AppTelemetry.diagnostic(
      DiagnosticEntry(
        lane: .capture, level: .error, code: "capture_failed", sessionId: canary, runId: canary,
        cause: "/Users/\(canary)/Library", context: [DiagnosticField("segment_id", canary)]))
    AppTelemetry.diagnostic(DiagnosticEntry(lane: .capture, level: .error, code: canary))
    sink.flush()
    let text = try String(contentsOf: sink.fileURL(0), encoding: .utf8)
    XCTAssertFalse(text.contains(canary))
    XCTAssertFalse(text.contains("/Users"))
  }

  func testRotationKeepsFourFilesAndCarriesOpenNotices() throws {
    let sink = DiagnosticFileSink(directory: directory, maximumFileBytes: 2_048)
    DiagnosticJournal.shared.attach(sink)
    let notice = UUID().uuidString
    AppTelemetry.diagnostic(
      DiagnosticEntry(
        lane: .capture, level: .error, code: "notice_raised",
        context: [DiagnosticField("notice_id", notice), DiagnosticField("action", "restore")]))
    for _ in 0..<200 {
      AppTelemetry.diagnostic(
        DiagnosticEntry(lane: .capture, level: .info, code: "recovery_finding"))
    }
    sink.flush()
    for index in 0..<DiagnosticFileSink.fileCount {
      let size = try XCTUnwrap(
        try FileManager.default.attributesOfItem(atPath: sink.fileURL(index).path)[.size]
          as? NSNumber)
      XCTAssertLessThanOrEqual(size.intValue, 2_048)
    }
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: directory.appendingPathComponent("diagnostics-4.jsonl").path))
    let newest = try lines(sink, 0)
    XCTAssertTrue(
      newest.contains {
        $0["code"] as? String == "notice_carry" && $0["notice_id"] as? String == notice.lowercased()
      })
    let relaunched = DiagnosticFileSink(directory: directory, maximumFileBytes: 2_048)
    XCTAssertEqual(
      relaunched.unresolvedNotices().compactMap { $0["notice_id"] as? String },
      [notice.lowercased()])
  }

  func testActedAndResolvedByStateNoticesNeverComeBack() throws {
    let sink = DiagnosticFileSink(directory: directory)
    DiagnosticJournal.shared.attach(sink)
    let acted = UUID().uuidString
    let resolved = UUID().uuidString
    let open = UUID().uuidString
    for (code, id) in [
      ("notice_raised", acted), ("notice_raised", resolved), ("notice_raised", open),
      ("notice_acted", acted), ("resolved_by_state", resolved),
    ] {
      AppTelemetry.diagnostic(
        DiagnosticEntry(
          lane: .capture, level: .info, code: code, context: [DiagnosticField("notice_id", id)]))
    }
    sink.flush()
    let relaunched = DiagnosticFileSink(directory: directory)
    XCTAssertEqual(
      relaunched.unresolvedNotices().compactMap { $0["notice_id"] as? String }, [open.lowercased()])
    let written = try lines(sink)
    XCTAssertEqual(written.filter { $0["code"] as? String == "resolved_by_state" }.count, 1)
    XCTAssertEqual(written.filter { $0["code"] as? String == "notice_acted" }.count, 1)
  }

  func testWriteFailureIsCountedAndNeverThrows() throws {
    try Data("not a directory".utf8).write(to: directory)
    let sink = DiagnosticFileSink(directory: directory)
    DiagnosticJournal.shared.attach(sink)
    AppTelemetry.diagnostic(DiagnosticEntry(lane: .capture, level: .error, code: "capture_failed"))
    sink.flush()
    XCTAssertEqual(sink.droppedCount, 1)
    XCTAssertEqual(DiagnosticJournal.shared.recent().count, 1)
  }

  func testCriticalStorageSkipsTheFileAndCountsIt() throws {
    let sink = DiagnosticFileSink(directory: directory)
    DiagnosticJournal.shared.attach(sink)
    DiagnosticJournal.shared.setStorageCritical(true)
    AppTelemetry.diagnostic(
      DiagnosticEntry(lane: .capture, level: .error, code: "storage_reserve_stop"))
    sink.flush()
    XCTAssertEqual(sink.droppedCount, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: sink.fileURL(0).path))
  }

  func testConcurrentRecordsStayBoundedAndSequenced() throws {
    let sink = DiagnosticFileSink(directory: directory)
    DiagnosticJournal.shared.attach(sink)
    DispatchQueue.concurrentPerform(iterations: 400) { index in
      if index.isMultiple(of: 2) {
        AppTelemetry.diagnostic(
          DiagnosticEntry(lane: .capture, level: .info, code: "recovery_finding"))
      } else {
        DiagnosticJournal.shared.record(category: "Performance", message: "milliseconds=\(index)")
      }
    }
    XCTAssertEqual(DiagnosticJournal.shared.recent().count, DiagnosticJournal.limit)
    let sequences = try lines(sink).compactMap { $0["seq"] as? Int }
    XCTAssertEqual(Set(sequences), Set(1...200))
  }

  @MainActor
  func testLibraryOpenFailureIsLoggedAndStillDegradesToNil() throws {
    DiagnosticJournal.shared.resetForTest()
    defer { DiagnosticJournal.shared.resetForTest() }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("not a library".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }

    _ = RuntimeLibraryStore(managedRoot: file, refreshesImmediately: false)

    let failed = recordedDiagnostics("library_open_failed")
    XCTAssertFalse(failed.isEmpty)
    XCTAssertTrue(failed.allSatisfy { $0.contains("level=error") && !$0.contains("cause=none") })
  }

  func testCausesAreClosedTokens() {
    XCTAssertEqual(DiagnosticCause.token(ManagedCAFWriterError.storagePressure), "storagePressure")
    XCTAssertEqual(DiagnosticCause.token(POSIXError(.ENOSPC)), "posix-28")
    // §1.3: the adapter keeps the writer's cause and the stream's code.
    XCTAssertEqual(
      DiagnosticCause.token(MicrophoneCaptureAdapterError.writerFailed(cause: "posix-28")),
      "posix-28")
    XCTAssertEqual(
      DiagnosticCause.token(SystemAudioCaptureAdapterError.streamStopped(cause: "scstream-3821")),
      "scstream-3821")
    XCTAssertEqual(
      String(describing: SystemAudioCaptureAdapterError.writerFailed(cause: "posix-28")),
      "writerFailed", "failure codes keep the case name")
    XCTAssertEqual(
      DiagnosticCause.token(
        NSError(domain: "com.apple.ScreenCaptureKit.SCStreamErrorDomain", code: -3821)),
      "scstream-3821")
    XCTAssertEqual(DiagnosticCause.token(NativeStorageError.StorageFailure), "rust-StorageFailure")
    XCTAssertEqual(
      DiagnosticCause.token(
        NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "Jane"])),
      "unclassified")
    for token in [
      "storagePressure", "posix-28", "scstream-3821", "rust-StorageFailure", "unclassified",
    ] {
      XCTAssertTrue(DiagnosticPrivacy.isCause(token))
    }
  }
}
