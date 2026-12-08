import AVFoundation
import XCTest

@testable import OpenScribeApp

@MainActor
private final class AuthorizedMicrophonePermission: MicrophonePermissionProviding {
  var currentState: MicrophonePermissionState
  private(set) var requestCount = 0

  init(currentState: MicrophonePermissionState = .authorized) {
    self.currentState = currentState
  }

  func request() async -> MicrophonePermissionState {
    requestCount += 1
    return currentState
  }
}

private final class RecordingPreparationFake: NativeRecordingPreparation, @unchecked Sendable {
  let requiredSources: [NativeMediaSourceKind]
  private(set) var acceptedFirstSample = false
  private(set) var sealed = false
  private(set) var sealedSegmentCount = 0
  private(set) var recordingConfirmCount = 0
  private(set) var interruptionReasons: [NativeSessionInterruptionReason] = []
  private(set) var failedSources: [NativeMediaSourceKind] = []
  private(set) var sourceFailureReasons: [NativeSourceFailureReason] = []
  private var authorizedSourceCount = 0
  var authorizeError: Error?
  var firstSampleDurable = true
  var interruptionError: Error?
  var interruptionEvidenceIsDurable = true
  var sourceFailureEvidenceIsDurable = true
  var sealError: Error?

  init(requiredSources: [NativeMediaSourceKind] = [.microphone]) {
    self.requiredSources = requiredSources
    super.init(noHandle: NoHandle())
  }

  required init(unsafeFromHandle handle: UInt64) {
    requiredSources = [.microphone]
    super.init(unsafeFromHandle: handle)
  }

  override func prepareSessionWithRequiredSources(
    title _: String?,
    requiredSources: [NativeMediaSourceKind]
  ) throws -> NativePreparedSession {
    XCTAssertEqual(requiredSources, self.requiredSources)
    authorizedSourceCount = 0
    return NativePreparedSession(
      sessionId: "session-live",
      schemaVersion: 2,
      journalVersion: 1,
      lastJournalSequence: 1,
      journalDurable: true,
      mediaFilesOpen: false,
      recordingStarted: false
    )
  }

  override func confirmRecording(sessionId: String) throws -> NativeRecordingStartedEvidence {
    recordingConfirmCount += 1
    return NativeRecordingStartedEvidence(
      sessionId: sessionId,
      requiredSources: requiredSources,
      activeSources: requiredSources,
      journalDurable: true,
      mediaFilesOpen: true,
      recordingStarted: true,
      lastJournalSequence: 5
    )
  }

  override func authorizeInitialMedia(
    sessionId: String,
    sourceKind: NativeMediaSourceKind,
    sourceDisplayName _: String
  ) throws -> NativeMediaOpenAuthorization {
    if let authorizeError {
      throw authorizeError
    }
    authorizedSourceCount += 1
    let sourceName = sourceKind == .microphone ? "microphone" : "system-audio"
    return NativeMediaOpenAuthorization(
      sessionId: sessionId,
      sourceId: "source-\(sourceName)",
      trackId: "track-\(sourceName)",
      segmentId: "segment-\(sourceName)",
      openToken: "token-\(sourceName)",
      writerGeneration: 1,
      relativePath: "audio/\(sourceName)/segment-live.caf",
      absolutePath: "/tmp/segment-\(sourceName).caf",
      channels: sourceKind == .microphone ? 1 : 2,
      sampleRateHz: nativeCapturePolicy().sampleRateHz,
      mappedStartNanoseconds: 0
    )
  }

  override func acceptMediaOpen(receipt: NativeMediaOpenReceipt) throws
    -> NativeMediaOpenEvidence
  {
    NativeMediaOpenEvidence(
      sessionId: receipt.sessionId,
      segmentId: receipt.segmentId,
      journalDurable: true,
      mediaFilesOpen: authorizedSourceCount == requiredSources.count,
      recordingStarted: false,
      lastJournalSequence: 3
    )
  }

  override func acceptFirstSample(receipt: NativeFirstSampleReceipt) throws
    -> NativeFirstSampleEvidence
  {
    acceptedFirstSample = true
    return NativeFirstSampleEvidence(
      sessionId: receipt.sessionId,
      segmentId: receipt.segmentId,
      firstSampleSessionNanoseconds: 0,
      journalDurable: true,
      mediaFilesOpen: true,
      firstSampleDurable: firstSampleDurable,
      recordingStarted: false,
      lastJournalSequence: 4
    )
  }

  override func sealSegment(receipt: NativeSealSegmentReceipt) throws
    -> NativeSealedSegmentEvidence
  {
    if let sealError {
      throw sealError
    }
    sealed = true
    sealedSegmentCount += 1
    return NativeSealedSegmentEvidence(
      sessionId: receipt.sessionId,
      segmentId: receipt.segmentId,
      finalSampleCount: receipt.finalSampleCount,
      finalByteLength: receipt.finalByteLength,
      digestSha256: String(repeating: "a", count: 64),
      segmentSealed: true,
      recordingStarted: false,
      lastJournalSequence: 5
    )
  }

  override func interruptSession(
    sessionId: String,
    reason: NativeSessionInterruptionReason
  ) throws -> NativeSessionInterruptionEvidence {
    if let interruptionError {
      throw interruptionError
    }
    interruptionReasons.append(reason)
    return NativeSessionInterruptionEvidence(
      sessionId: sessionId,
      reason: reason,
      journalDurable: interruptionEvidenceIsDurable,
      sessionInterrupted: interruptionEvidenceIsDurable,
      recordingStarted: false,
      lastJournalSequence: 5
    )
  }

  override func recorderAction(sessionId: String, action _: NativeRecorderAction) throws
    -> NativeRecorderDetail
  {
    // The double has no Rust handle. Restore actions must not reach UniFFI.
    try recorderDetail(sessionId: sessionId)
  }

  override func recorderDetail(sessionId _: String) throws -> NativeRecorderDetail {
    // This double has no Rust handle. The generated clone would fault.
    NativeRecorderDetail(
      lifecycle: .recording,
      capturedNanoseconds: 0,
      storageLevel: .unchecked,
      events: []
    )
  }

  override func recordSourceFailure(
    sessionId: String,
    sourceKind: NativeMediaSourceKind,
    reason: NativeSourceFailureReason
  ) throws -> NativeSourceFailureEvidence {
    failedSources.append(sourceKind)
    sourceFailureReasons.append(reason)
    return NativeSourceFailureEvidence(
      sessionId: sessionId,
      sourceKind: sourceKind,
      reason: reason,
      journalDurable: sourceFailureEvidenceIsDurable,
      sourceFailed: sourceFailureEvidenceIsDurable,
      sessionDegraded: sourceFailureEvidenceIsDurable,
      sessionInterrupted: false,
      recordingContinues: sourceFailureEvidenceIsDurable,
      lastJournalSequence: 7
    )
  }
}

private final class SystemAudioCaptureFake: SystemAudioCapturing, @unchecked Sendable {
  let liveAudio = LiveAudioListenerSlot()
  private var firstSampleHandler: SystemAudioFirstSampleHandler?
  private var failureHandler: SystemAudioFailureHandler?
  var lastHostTime: UInt64? = 53_000
  var startError: Error?
  var stopError: Error?
  var startGate: SystemAudioStopGate?
  var stopGate: SystemAudioStopGate?
  private(set) var stopCount = 0

  func start(
    onFirstSample: @escaping SystemAudioFirstSampleHandler,
    onFailure: @escaping SystemAudioFailureHandler
  ) async throws {
    if let startGate { await startGate.wait() }
    if let startError {
      throw startError
    }
    firstSampleHandler = onFirstSample
    failureHandler = onFailure
  }

  func stop() async throws -> UInt64? {
    stopCount += 1
    if let stopGate {
      await stopGate.wait()
    }
    if let stopError {
      throw stopError
    }
    return lastHostTime
  }

  func emitFirstSample(_ receipt: NativeFirstSampleReceipt) {
    firstSampleHandler?(receipt)
  }

  func emitFailure(_ error: SystemAudioCaptureAdapterError) {
    failureHandler?(error)
  }
}

private actor SystemAudioStopGate {
  nonisolated let entered = XCTestExpectation(description: "System audio stop suspended")
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var released = false

  func wait() async {
    guard !released else { return }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
      if waiters.count == 1 { entered.fulfill() }
    }
  }

  func release() {
    released = true
    let pending = waiters
    waiters = []
    for continuation in pending { continuation.resume() }
  }
}

private final class SegmentWriterFake: ManagedSegmentWriting, @unchecked Sendable {
  private(set) var pendingAudioFlushes = 0

  func synchronizePendingAudio() throws { pendingAudioFlushes += 1 }

  let authorization: NativeMediaOpenAuthorization

  init(authorization: NativeMediaOpenAuthorization) {
    self.authorization = authorization
  }

  func writeCapturedBuffer(_ input: AVAudioPCMBuffer) throws -> AVAudioFrameCount {
    input.frameLength
  }

  func firstSampleReceipt(hostTime: UInt64, frameCount: UInt64) throws
    -> NativeFirstSampleReceipt
  {
    NativeFirstSampleReceipt(
      sessionId: authorization.sessionId,
      trackId: authorization.trackId,
      segmentId: authorization.segmentId,
      openToken: authorization.openToken,
      writerGeneration: authorization.writerGeneration,
      relativePath: authorization.relativePath,
      firstSampleHostTime: hostTime,
      firstSampleFrameCount: frameCount,
      observedByteLength: 512
    )
  }

  func receipt() throws -> NativeMediaOpenReceipt {
    NativeMediaOpenReceipt(
      sessionId: authorization.sessionId,
      trackId: authorization.trackId,
      segmentId: authorization.segmentId,
      openToken: authorization.openToken,
      writerGeneration: authorization.writerGeneration,
      relativePath: authorization.relativePath,
      channels: authorization.channels,
      initialByteLength: 128
    )
  }

  func sealSegmentReceipt(finalSampleHostTime: UInt64) throws -> NativeSealSegmentReceipt {
    NativeSealSegmentReceipt(
      sessionId: authorization.sessionId,
      trackId: authorization.trackId,
      segmentId: authorization.segmentId,
      openToken: authorization.openToken,
      writerGeneration: authorization.writerGeneration,
      relativePath: authorization.relativePath,
      finalSampleHostTime: finalSampleHostTime,
      finalSampleCount: 4_800,
      finalByteLength: 9_728
    )
  }
}

private final class MicrophoneCaptureFake: MicrophoneCapturing, @unchecked Sendable {
  let liveAudio = LiveAudioListenerSlot()
  private var firstSampleHandler: MicrophoneFirstSampleHandler?
  private var healthHandler: MicrophoneHealthHandler?
  private var failureHandler: MicrophoneFailureHandler?
  private(set) var startCount = 0
  private(set) var failureHandlers: [MicrophoneFailureHandler] = []
  var lastHostTime: UInt64? = 52_000
  var startError: Error?
  private(set) var stopCount = 0

  func start(
    onFirstSample: @escaping MicrophoneFirstSampleHandler,
    onObservation: @escaping MicrophoneHealthHandler,
    onFailure: @escaping MicrophoneFailureHandler
  ) throws {
    startCount += 1
    if let startError {
      throw startError
    }
    firstSampleHandler = onFirstSample
    healthHandler = onObservation
    failureHandler = onFailure
    failureHandlers.append(onFailure)
  }

  func stop() -> UInt64? {
    stopCount += 1
    return lastHostTime
  }

  func emitFirstSample(_ receipt: NativeFirstSampleReceipt) {
    firstSampleHandler?(receipt)
  }

  func emitFailure(_ error: MicrophoneCaptureAdapterError) {
    failureHandler?(error)
  }

  func emitObservation(_ observation: MicrophoneSourceHealthObservation) {
    healthHandler?(observation)
  }
}

private enum CaptureFakeError: Error {
  case authorizationFailed
  case interruptionFailed
  case startFailed
  case sealFailed
}

/// Stands in for the launch recovery scan's phase.
@MainActor
private final class LaunchScanFlag {
  var pending = true
}

private final class InvocationCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  func increment() {
    lock.withLock {
      count += 1
    }
  }

  var value: Int {
    lock.withLock { count }
  }
}

private final class CaptureHealthTelemetryBox: @unchecked Sendable {
  private let lock = NSLock()
  private var records: [CaptureSourceHealthTelemetryRecord] = []

  func append(_ record: CaptureSourceHealthTelemetryRecord) {
    lock.withLock {
      records.append(record)
    }
  }

  func snapshot() -> [CaptureSourceHealthTelemetryRecord] {
    lock.withLock { records }
  }
}

private final class SegmentWriterHolder: @unchecked Sendable {
  private let lock = NSLock()
  private var storedWriter: SegmentWriterFake?

  var writer: SegmentWriterFake? {
    lock.withLock { storedWriter }
  }

  func store(_ writer: SegmentWriterFake) {
    lock.withLock {
      storedWriter = writer
    }
  }
}

private final class SegmentWriterMap: @unchecked Sendable {
  private let lock = NSLock()
  private var writers: [NativeMediaSourceKind: SegmentWriterFake] = [:]

  func store(_ writer: SegmentWriterFake) {
    let source: NativeMediaSourceKind =
      writer.authorization.relativePath.contains("system-audio") ? .systemAudio : .microphone
    lock.withLock {
      writers[source] = writer
    }
  }

  func writer(for source: NativeMediaSourceKind) -> SegmentWriterFake? {
    lock.withLock { writers[source] }
  }
}

@MainActor
final class LiveMicrophoneRecordingControllerTests: XCTestCase {
  func testProductionRequiresExplicitComputerAudioSelection() {
    let controller = LiveMicrophoneRecordingController(
      environment: .production(managedRoot: nil))
    XCTAssertEqual(controller.requiredSources, [.microphone])
    XCTAssertNil(controller.captureSelection.kind)
    controller.selectCaptureSource(.system)
    XCTAssertEqual(controller.requiredSources, [.microphone, .systemAudio])
    controller.selectCaptureSource(.microphoneOnly)
    XCTAssertEqual(controller.requiredSources, [.microphone])
  }

  func testCaptionBacklogRefusesNewCopiesUntilCapacityReturns() {
    let backlog = LiveCaptionBacklog(capacity: 2)
    XCTAssertTrue(backlog.tryReserve())
    XCTAssertTrue(backlog.tryReserve())
    XCTAssertFalse(backlog.tryReserve())
    backlog.release()
    XCTAssertTrue(backlog.tryReserve())
    XCTAssertFalse(backlog.tryReserve())
    backlog.release()
    backlog.release()
  }

  func testLateCaptionsCannotEnterAnotherConversationOrReappearAsPartialAfterStop() {
    let partial = LiveCaptionLine(
      id: "old-partial", source: .microphone, speaker: "You", text: "Old",
      startNanoseconds: 0, endNanoseconds: 1, isFinal: false)
    let settled = LiveCaptionLine(
      id: "old-settled", source: .microphone, speaker: "You", text: "Old",
      startNanoseconds: 0, endNanoseconds: 1, isFinal: true)
    let phrase = LiveCaptionPhrase(text: "Old", startNanoseconds: 0, endNanoseconds: 1, words: [])
    XCTAssertTrue(LiveCaptionModel.admitsCaptionEvent(
      .volatile(partial), sourceSession: "first", currentSession: "first", span: 7,
      activeSpan: 7, settlingSpan: nil))
    XCTAssertFalse(LiveCaptionModel.admitsCaptionEvent(
      .volatile(partial), sourceSession: "first", currentSession: "first", span: 7,
      activeSpan: 8, settlingSpan: 7))
    XCTAssertTrue(LiveCaptionModel.admitsCaptionEvent(
      .settled(settled, phrase), sourceSession: "first", currentSession: "first", span: 7,
      activeSpan: 8, settlingSpan: 7))
    XCTAssertFalse(LiveCaptionModel.admitsCaptionEvent(
      .settled(settled, phrase), sourceSession: "first", currentSession: "second", span: 7,
      activeSpan: 8, settlingSpan: 7))
    XCTAssertFalse(LiveCaptionModel.admitsCaptionEvent(
      .settled(settled, phrase), sourceSession: "first", currentSession: "first", span: 7,
      activeSpan: 8, settlingSpan: nil))
  }

  func testRevokedMicrophoneWithoutAdapterCallbackRetiresOnlyItsTrack() async throws {
    let fixture = try await permissionFixture()
    fixture.permission.currentState = .denied
    // No route/error/progress callback follows the TCC observation.
    await waitForPermissionResult { fixture.controller.isMicrophoneRetired }
    XCTAssertEqual(fixture.controller.phase, .capturing)
    XCTAssertEqual(fixture.preparation.failedSources, [.microphone])
    XCTAssertEqual(fixture.preparation.sourceFailureReasons, [.permissionRevoked])
    XCTAssertTrue(fixture.preparation.interruptionReasons.isEmpty)
    XCTAssertEqual(fixture.preparation.sealedSegmentCount, 1)
    XCTAssertEqual(fixture.microphone.stopCount, 1)
    XCTAssertEqual(fixture.systemAudio.stopCount, 0)
    XCTAssertEqual(fixture.controller.failureCode, "permission-revoked")
    XCTAssertEqual(
      fixture.controller.errorMessage,
      "Microphone access was withdrawn. System audio is still recording.")
    XCTAssertTrue(fixture.controller.showsReconnect)
    XCTAssertFalse(fixture.controller.showsUseThisMicrophone)
    XCTAssertEqual(fixture.permission.requestCount, 1, "observation never requests permission")
    fixture.permission.currentState = .authorized
    try await Task.sleep(for: .milliseconds(2_100))
    XCTAssertEqual(fixture.microphone.startCount, 1, "restoration never restarts a retired source")
    XCTAssertEqual(fixture.preparation.failedSources, [.microphone])
    await fixture.controller.stop()
  }

  func testRevokedPermissionOwnsTheRouteInterruptionReason() async throws {
    let fixture = try await permissionFixture()
    fixture.permission.currentState = .denied
    let writer = try XCTUnwrap(fixture.writers.writer(for: .microphone))
    fixture.microphone.emitObservation(
      MicrophoneSourceHealthObservation(
        identity: MicrophoneCaptureIdentity(authorization: writer.authorization),
        sequence: 1, event: .routeInterrupted, callbackCount: 2,
        successfullyWrittenFrameCount: 480, lastProgressMonotonicNanoseconds: 1_000))
    await waitForPermissionResult { fixture.controller.isMicrophoneRetired }
    XCTAssertEqual(fixture.preparation.sourceFailureReasons, [.permissionRevoked])
    XCTAssertEqual(fixture.controller.phase, .capturing)
    XCTAssertEqual(fixture.systemAudio.stopCount, 0)
    await fixture.controller.stop()
  }

  func testRevokingTheLastSourceInterruptsWithoutCallbacksOrAutomaticRestoration() async throws {
    let fixture = try await permissionFixture(dualSource: false)
    fixture.permission.currentState = .denied
    await waitForPermissionResult { fixture.controller.phase == .failed }
    XCTAssertEqual(fixture.preparation.interruptionReasons, [.permissionRevoked])
    XCTAssertTrue(fixture.preparation.failedSources.isEmpty)
    XCTAssertFalse(fixture.controller.isCapturing)
    XCTAssertEqual(fixture.microphone.stopCount, 1)
    XCTAssertEqual(fixture.controller.failureCode, "permission-revoked")
    XCTAssertEqual(
      fixture.controller.errorMessage,
      "The microphone stopped and the recording was preserved.")
    XCTAssertFalse(fixture.controller.showsReconnect)
    fixture.permission.currentState = .authorized
    try await Task.sleep(for: .milliseconds(2_100))
    XCTAssertEqual(fixture.microphone.startCount, 1)
    XCTAssertEqual(fixture.controller.phase, .failed)
    XCTAssertEqual(fixture.permission.requestCount, 1)
  }

  func testPermissionLossDuringStartingCannotBecomeAllSourceRecording() async throws {
    let fixture = try await permissionFixture(recording: false)
    fixture.permission.currentState = .denied
    await waitForPermissionResult { fixture.controller.phase == .failed }
    XCTAssertEqual(fixture.preparation.recordingConfirmCount, 0)
    XCTAssertEqual(fixture.preparation.interruptionReasons, [.permissionRevoked])
    XCTAssertEqual(fixture.microphone.stopCount, 1)
    XCTAssertEqual(fixture.systemAudio.stopCount, 1)
  }

  func testLostPermissionRejectsFirstSampleBeforeRecordingConfirmation() async throws {
    for state in [MicrophonePermissionState.denied, .restricted, .notDetermined] {
      let fixture = try await permissionFixture(recording: false)
      fixture.permission.currentState = state
      let writer = try XCTUnwrap(fixture.writers.writer(for: .microphone))
      fixture.microphone.emitFirstSample(
        try writer.firstSampleReceipt(hostTime: 42_000, frameCount: 480))
      await waitForPermissionResult { fixture.controller.phase == .failed }
      XCTAssertFalse(fixture.preparation.acceptedFirstSample)
      XCTAssertEqual(fixture.preparation.recordingConfirmCount, 0)
      XCTAssertEqual(fixture.preparation.interruptionReasons, [.permissionRevoked])
    }
  }

  func testPermissionLossDuringSuspendedSystemStartupNeverStartsMicrophone() async throws {
    let permission = AuthorizedMicrophonePermission()
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    let microphone = MicrophoneCaptureFake()
    let system = SystemAudioCaptureFake()
    let gate = SystemAudioStopGate()
    system.startGate = gate
    let captureEnvironment = CaptureEnvironment(
      permission: permission, preparationFactory: { preparation },
      writerFactory: { SegmentWriterFake(authorization: $0) },
      captureFactory: { _ in microphone }, requiredSources: [.microphone, .systemAudio],
      systemCaptureFactory: { _, _ in system })
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
    let start = Task { await controller.start() }
    await fulfillment(of: [gate.entered], timeout: 2)
    permission.currentState = .denied
    await gate.release()
    await start.value
    XCTAssertEqual(controller.phase, .failed)
    XCTAssertEqual(microphone.startCount, 0)
    XCTAssertEqual(preparation.recordingConfirmCount, 0)
    XCTAssertEqual(preparation.interruptionReasons, [.permissionRevoked])
  }

  func testRefusedDurablePermissionDegradationCannotClaimContinuedRecording() async throws {
    let fixture = try await permissionFixture()
    fixture.preparation.sourceFailureEvidenceIsDurable = false
    fixture.permission.currentState = .denied
    let writer = try XCTUnwrap(fixture.writers.writer(for: .microphone))
    fixture.microphone.emitObservation(
      MicrophoneSourceHealthObservation(
        identity: MicrophoneCaptureIdentity(authorization: writer.authorization),
        sequence: 1, event: .routeInterrupted, callbackCount: 2,
        successfullyWrittenFrameCount: 480, lastProgressMonotonicNanoseconds: 1_000))
    await waitForPermissionResult { fixture.controller.phase == .failed }
    XCTAssertFalse(fixture.controller.isCapturing)
    XCTAssertEqual(fixture.preparation.interruptionReasons, [.permissionRevoked])
    XCTAssertGreaterThan(fixture.systemAudio.stopCount, 0)
  }

  private func permissionFixture(recording: Bool = true, dualSource: Bool = true) async throws -> (
    controller: LiveMicrophoneRecordingController, preparation: RecordingPreparationFake,
    permission: AuthorizedMicrophonePermission, writers: SegmentWriterMap,
    microphone: MicrophoneCaptureFake, systemAudio: SystemAudioCaptureFake
  ) {
    let sources: [NativeMediaSourceKind] = dualSource ? [.microphone, .systemAudio] : [.microphone]
    let preparation = RecordingPreparationFake(requiredSources: sources)
    let permission = AuthorizedMicrophonePermission()
    let writers = SegmentWriterMap()
    let microphone = MicrophoneCaptureFake()
    let systemAudio = SystemAudioCaptureFake()
    let captureEnvironment = CaptureEnvironment(
      permission: permission, preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writers.store(writer)
        return writer
      }, captureFactory: { _ in microphone }, requiredSources: sources,
      systemCaptureFactory: { _, _ in systemAudio })
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
    await controller.start()
    if recording {
      let writer = try XCTUnwrap(writers.writer(for: .microphone))
      microphone.emitFirstSample(try writer.firstSampleReceipt(hostTime: 42_000, frameCount: 480))
      if dualSource {
        let writer = try XCTUnwrap(writers.writer(for: .systemAudio))
        systemAudio.emitFirstSample(
          try writer.firstSampleReceipt(hostTime: 43_000, frameCount: 480))
      }
      await waitForPermissionResult { controller.phase == .capturing }
    }
    return (controller, preparation, permission, writers, microphone, systemAudio)
  }

  private func waitForPermissionResult(
    file: StaticString = #filePath, line: UInt = #line,
    _ predicate: @MainActor () -> Bool
  ) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    while !predicate(), ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(predicate(), "Expected capture permission transition", file: file, line: line)
  }

  func testInertPreparationDetailStaysOffTheRustHandle() throws {
    let preparation = RecordingPreparationFake()
    let detail = try preparation.recorderDetail(sessionId: "session-live")
    XCTAssertEqual(detail.lifecycle, .recording)
    XCTAssertEqual(detail.storageLevel, .unchecked)
    XCTAssertTrue(detail.events.isEmpty)
  }

  func testLateFailureFromPreviousAttemptCannotInterruptNewRecording() async throws {
    let capture = MicrophoneCaptureFake()
    capture.lastHostTime = nil
    let controller = makeController(capture: capture)
    await controller.start()
    let oldFailure = try XCTUnwrap(capture.failureHandlers.first)
    await controller.stop()
    XCTAssertEqual(controller.phase, .failed)
    await controller.start()
    XCTAssertEqual(controller.phase, .starting)
    oldFailure(.writerFailed)
    for _ in 0..<20 { await Task.yield() }
    XCTAssertEqual(controller.phase, .starting)
    XCTAssertNil(controller.errorMessage)
    capture.emitFailure(.writerFailed)
    for _ in 0..<100 where controller.phase != .failed { await Task.yield() }
    XCTAssertEqual(controller.phase, .failed)
  }

  func testStopDuringSystemStartCannotStartMicrophoneAfterCancellation() async throws {
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    let microphone = MicrophoneCaptureFake()
    microphone.lastHostTime = nil
    let system = SystemAudioCaptureFake()
    system.lastHostTime = nil
    let gate = SystemAudioStopGate()
    system.startGate = gate
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(), preparationFactory: { preparation },
      writerFactory: { SegmentWriterFake(authorization: $0) }, captureFactory: { _ in microphone },
      requiredSources: [.microphone, .systemAudio], systemCaptureFactory: { _, _ in system }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
    let starting = Task { await controller.start() }
    await fulfillment(of: [gate.entered], timeout: 2)
    await controller.stop()
    await gate.release()
    await starting.value
    XCTAssertEqual(microphone.startCount, 0)
    XCTAssertEqual(controller.phase, .failed)
    XCTAssertTrue(controller.canStart)
  }

  func testUserStoppedSystemCaptureSealsBothTracksWithoutContinuingMicrophone() async throws {
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    let microphone = MicrophoneCaptureFake()
    let system = SystemAudioCaptureFake()
    let writers = SegmentWriterMap()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(), preparationFactory: { preparation },
      writerFactory: {
        let writer = SegmentWriterFake(authorization: $0)
        writers.store(writer)
        return writer
      }, captureFactory: { _ in microphone }, requiredSources: [.microphone, .systemAudio],
      systemCaptureFactory: { _, _ in system }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
    await controller.start()
    microphone.emitFirstSample(
      try XCTUnwrap(writers.writer(for: .microphone))
        .firstSampleReceipt(hostTime: 42_000, frameCount: 480))
    system.emitFirstSample(
      try XCTUnwrap(writers.writer(for: .systemAudio))
        .firstSampleReceipt(hostTime: 43_000, frameCount: 480))
    for _ in 0..<100 where controller.phase != .capturing { await Task.yield() }
    XCTAssertEqual(controller.phase, .capturing)
    system.emitFailure(.userStopped)
    for _ in 0..<100 where controller.phase != .saved { await Task.yield() }
    XCTAssertEqual(controller.phase, .saved)
    XCTAssertEqual(preparation.sealedSegmentCount, 2)
    XCTAssertTrue(preparation.failedSources.isEmpty)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(system.stopCount, 1)
  }

  func testDualSourceRecordingWaitsForBothDurableFirstSamplesAndSealsBothTracks() async throws {
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    let writers = SegmentWriterMap()
    let microphone = MicrophoneCaptureFake()
    let systemAudio = SystemAudioCaptureFake()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writers.store(writer)
        return writer
      },
      captureFactory: { _ in microphone },
      requiredSources: [.microphone, .systemAudio],
      systemCaptureFactory: { _, _ in systemAudio }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)

    await controller.start()
    XCTAssertEqual(controller.phase, .starting)

    let microphoneWriter = try XCTUnwrap(writers.writer(for: .microphone))
    microphone.emitFirstSample(
      try microphoneWriter.firstSampleReceipt(hostTime: 42_000, frameCount: 480)
    )
    for _ in 0..<10 {
      await Task.yield()
    }
    XCTAssertEqual(controller.phase, .starting)
    XCTAssertEqual(preparation.recordingConfirmCount, 0)

    let systemWriter = try XCTUnwrap(writers.writer(for: .systemAudio))
    systemAudio.emitFirstSample(
      try systemWriter.firstSampleReceipt(hostTime: 43_000, frameCount: 480)
    )
    for _ in 0..<10 where controller.phase != .capturing {
      await Task.yield()
    }

    XCTAssertEqual(controller.phase, .capturing)
    XCTAssertEqual(preparation.recordingConfirmCount, 1)

    await controller.stop()

    XCTAssertEqual(controller.phase, .saved)
    XCTAssertEqual(preparation.sealedSegmentCount, 2)
    XCTAssertEqual(controller.savedPaths.count, 2)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(systemAudio.stopCount, 1)
  }

  func testSystemAudioFailureAfterRecordingSealsOnlyThatSourceAndKeepsMicrophoneCapturing()
    async throws
  {
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    let writers = SegmentWriterMap()
    let microphone = MicrophoneCaptureFake()
    let systemAudio = SystemAudioCaptureFake()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writers.store(writer)
        return writer
      },
      captureFactory: { _ in microphone },
      requiredSources: [.microphone, .systemAudio],
      systemCaptureFactory: { _, _ in systemAudio }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)

    await controller.start()
    let microphoneWriter = try XCTUnwrap(writers.writer(for: .microphone))
    let systemWriter = try XCTUnwrap(writers.writer(for: .systemAudio))
    microphone.emitFirstSample(
      try microphoneWriter.firstSampleReceipt(hostTime: 42_000, frameCount: 480)
    )
    systemAudio.emitFirstSample(
      try systemWriter.firstSampleReceipt(hostTime: 43_000, frameCount: 480)
    )
    for _ in 0..<10 where controller.phase != .capturing {
      await Task.yield()
    }
    XCTAssertEqual(controller.phase, .capturing)

    systemAudio.emitFailure(.writerFailed)
    for _ in 0..<10 where preparation.failedSources.isEmpty {
      await Task.yield()
    }

    XCTAssertEqual(controller.phase, .capturing)
    XCTAssertEqual(
      controller.errorMessage,
      "Mac system audio stopped. Remaining audio is still recording. writerFailed"
    )
    XCTAssertEqual(controller.statusText, "Recording continues with remaining audio")
    XCTAssertEqual(controller.failureCode, "system-audio-writerFailed")
    XCTAssertEqual(preparation.failedSources, [.systemAudio])
    XCTAssertEqual(preparation.sourceFailureReasons, [.captureFailed])
    XCTAssertTrue(preparation.interruptionReasons.isEmpty)
    XCTAssertEqual(preparation.sealedSegmentCount, 1)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(systemAudio.stopCount, 1)

    systemAudio.emitFailure(.writerFailed)
    for _ in 0..<10 {
      await Task.yield()
    }

    XCTAssertEqual(controller.phase, .capturing)
    XCTAssertEqual(preparation.failedSources, [.systemAudio])
    XCTAssertTrue(preparation.interruptionReasons.isEmpty)
    XCTAssertEqual(preparation.sealedSegmentCount, 1)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(systemAudio.stopCount, 1)

    await controller.stop()

    XCTAssertEqual(controller.phase, .saved)
    XCTAssertEqual(preparation.sealedSegmentCount, 2)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(systemAudio.stopCount, 1)
    XCTAssertEqual(controller.savedPaths.count, 2)
  }

  func testStopWaitsForSuspendedSystemAudioRetirement() async throws {
    try await checkSuspendedSourceRetirement(requestStop: true)
  }

  func testSecondSourceFailureWaitsForSuspendedSystemAudioRetirement() async throws {
    try await checkSuspendedSourceRetirement(requestStop: false)
  }

  private func checkSuspendedSourceRetirement(requestStop: Bool) async throws {
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    let writers = SegmentWriterMap()
    let microphone = MicrophoneCaptureFake()
    let systemAudio = SystemAudioCaptureFake()
    let gate = SystemAudioStopGate()
    systemAudio.stopGate = gate
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writers.store(writer)
        return writer
      },
      captureFactory: { _ in microphone },
      requiredSources: [.microphone, .systemAudio],
      systemCaptureFactory: { _, _ in systemAudio }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
    await controller.start()
    let microphoneWriter = try XCTUnwrap(writers.writer(for: .microphone))
    let systemWriter = try XCTUnwrap(writers.writer(for: .systemAudio))
    microphone.emitFirstSample(
      try microphoneWriter.firstSampleReceipt(hostTime: 42_000, frameCount: 480)
    )
    systemAudio.emitFirstSample(
      try systemWriter.firstSampleReceipt(hostTime: 43_000, frameCount: 480)
    )
    for _ in 0..<100 where controller.phase != .capturing {
      await Task.yield()
    }
    XCTAssertEqual(controller.phase, .capturing)
    systemAudio.emitFailure(.writerFailed)
    await fulfillment(of: [gate.entered], timeout: 3)

    let stopTask: Task<Void, Never>?
    if requestStop {
      stopTask = Task { @MainActor in await controller.stop() }
    } else {
      stopTask = nil
      microphone.emitFailure(.writerFailed)
    }
    for _ in 0..<20 { await Task.yield() }
    XCTAssertEqual(systemAudio.stopCount, 1)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(preparation.sealedSegmentCount, 0)

    await gate.release()
    await stopTask?.value
    for _ in 0..<100 where controller.phase == .capturing || controller.phase == .stopping {
      await Task.yield()
    }
    XCTAssertEqual(controller.phase, requestStop ? .saved : .failed)
    XCTAssertEqual(systemAudio.stopCount, 1)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(preparation.failedSources, [.systemAudio])
    XCTAssertEqual(preparation.sealedSegmentCount, requestStop ? 2 : 1)
    XCTAssertEqual(preparation.interruptionReasons, requestStop ? [] : [.captureFailed])
    XCTAssertTrue(controller.canStart)
  }

  func testFailureOfLastContinuingSourceInterruptsTheDegradedSession() async throws {
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    let writers = SegmentWriterMap()
    let microphone = MicrophoneCaptureFake()
    let systemAudio = SystemAudioCaptureFake()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writers.store(writer)
        return writer
      },
      captureFactory: { _ in microphone },
      requiredSources: [.microphone, .systemAudio],
      systemCaptureFactory: { _, _ in systemAudio }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)

    await controller.start()
    let microphoneWriter = try XCTUnwrap(writers.writer(for: .microphone))
    let systemWriter = try XCTUnwrap(writers.writer(for: .systemAudio))
    microphone.emitFirstSample(
      try microphoneWriter.firstSampleReceipt(hostTime: 42_000, frameCount: 480)
    )
    systemAudio.emitFirstSample(
      try systemWriter.firstSampleReceipt(hostTime: 43_000, frameCount: 480)
    )
    for _ in 0..<10 where controller.phase != .capturing {
      await Task.yield()
    }

    systemAudio.emitFailure(.writerFailed)
    for _ in 0..<10 where preparation.failedSources.isEmpty {
      await Task.yield()
    }
    microphone.emitFailure(.writerFailed)
    for _ in 0..<10 where controller.phase != .failed {
      await Task.yield()
    }

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertEqual(preparation.failedSources, [.systemAudio])
    XCTAssertEqual(preparation.interruptionReasons, [.captureFailed])
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(systemAudio.stopCount, 1)
  }

  func testInvalidSourceFailureEvidenceFallsBackToFullInterruption() async throws {
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    preparation.sourceFailureEvidenceIsDurable = false
    let writers = SegmentWriterMap()
    let microphone = MicrophoneCaptureFake()
    let systemAudio = SystemAudioCaptureFake()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writers.store(writer)
        return writer
      },
      captureFactory: { _ in microphone },
      requiredSources: [.microphone, .systemAudio],
      systemCaptureFactory: { _, _ in systemAudio }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)

    await controller.start()
    let microphoneWriter = try XCTUnwrap(writers.writer(for: .microphone))
    let systemWriter = try XCTUnwrap(writers.writer(for: .systemAudio))
    microphone.emitFirstSample(
      try microphoneWriter.firstSampleReceipt(hostTime: 42_000, frameCount: 480)
    )
    systemAudio.emitFirstSample(
      try systemWriter.firstSampleReceipt(hostTime: 43_000, frameCount: 480)
    )
    for _ in 0..<10 where controller.phase != .capturing {
      await Task.yield()
    }

    systemAudio.emitFailure(.writerFailed)
    for _ in 0..<10 where controller.phase != .failed {
      await Task.yield()
    }

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertEqual(controller.failureCode, "system-audio-writerFailed")
    XCTAssertEqual(
      controller.errorMessage,
      "The failed source was sealed, but continued recording could not be confirmed. Rust did not confirm degraded source-failure evidence."
    )
    XCTAssertEqual(preparation.interruptionReasons, [.captureFailed])
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(systemAudio.stopCount, 1)
  }

  func testDualSourceStopWithoutSystemSamplePreservesRecoveryAndSealsNothing() async {
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    let microphone = MicrophoneCaptureFake()
    let systemAudio = SystemAudioCaptureFake()
    systemAudio.lastHostTime = nil
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { SegmentWriterFake(authorization: $0) },
      captureFactory: { _ in microphone },
      requiredSources: [.microphone, .systemAudio],
      systemCaptureFactory: { _, _ in systemAudio }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)

    await controller.start()
    await controller.stop()

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertEqual(controller.failureCode, "no-durable-sample")
    XCTAssertEqual(preparation.sealedSegmentCount, 0)
    XCTAssertEqual(preparation.interruptionReasons, [.stopWithoutDurableSample])
  }

  func testDelayedRequiredSourceStaysOutOfRecordingAndKeepsTheWrittenSample() async throws {
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    let writers = SegmentWriterMap()
    let microphone = MicrophoneCaptureFake()
    let systemAudio = SystemAudioCaptureFake()
    systemAudio.lastHostTime = nil
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writers.store(writer)
        return writer
      },
      captureFactory: { _ in microphone },
      requiredSources: [.microphone, .systemAudio],
      systemCaptureFactory: { _, _ in systemAudio }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)

    await controller.start()
    let microphoneWriter = try XCTUnwrap(writers.writer(for: .microphone))
    let writtenPath = microphoneWriter.authorization.absolutePath
    microphone.emitFirstSample(
      try microphoneWriter.firstSampleReceipt(hostTime: 42_000, frameCount: 480)
    )
    for _ in 0..<20 where !preparation.acceptedFirstSample {
      await Task.yield()
    }

    XCTAssertTrue(preparation.acceptedFirstSample)
    XCTAssertEqual(controller.phase, .starting)
    XCTAssertEqual(preparation.recordingConfirmCount, 0)

    await controller.stop()

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertEqual(controller.failureCode, "no-durable-sample")
    XCTAssertEqual(
      controller.errorMessage,
      "A required source produced no durable sample. Recovery state was preserved."
    )
    XCTAssertEqual(preparation.recordingConfirmCount, 0)
    XCTAssertEqual(preparation.sealedSegmentCount, 0)
    XCTAssertEqual(preparation.interruptionReasons, [.stopWithoutDurableSample])
    XCTAssertEqual(microphoneWriter.authorization.absolutePath, writtenPath)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(systemAudio.stopCount, 1)
  }

  func testStartupDeadlineNamesMissingAudioAndFencesLateCallbacks() async throws {
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    let writers = SegmentWriterMap()
    let microphone = MicrophoneCaptureFake()
    let system = SystemAudioCaptureFake()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(), preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writers.store(writer)
        return writer
      },
      captureFactory: { _ in microphone }, requiredSources: [.microphone, .systemAudio],
      systemCaptureFactory: { _, _ in system })
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)

    await controller.start()
    let attempt = try XCTUnwrap(controller.activeAttempt)
    let microphoneWriter = try XCTUnwrap(writers.writer(for: .microphone))
    let systemWriter = try XCTUnwrap(writers.writer(for: .systemAudio))
    microphone.emitFirstSample(try microphoneWriter.firstSampleReceipt(hostTime: 42_000, frameCount: 480))
    for _ in 0..<100 where !preparation.acceptedFirstSample { await Task.yield() }
    XCTAssertTrue(preparation.acceptedFirstSample)
    XCTAssertEqual(controller.phase, .starting)

    await controller.startupDeadlineReached(attempt: attempt)
    system.emitFirstSample(try systemWriter.firstSampleReceipt(hostTime: 53_000, frameCount: 480))
    for _ in 0..<20 { await Task.yield() }

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertEqual(controller.failureCode, "startup-audio-timeout")
    XCTAssertTrue(try XCTUnwrap(controller.errorMessage).contains(controller.captureSelection.name))
    XCTAssertTrue(controller.canStart)
    XCTAssertEqual(preparation.recordingConfirmCount, 0)
    XCTAssertEqual(preparation.interruptionReasons, [.captureStartFailed])
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(system.stopCount, 1)
  }

  func testSystemAudioStopFailureInterruptsPostRecordingSessionAndSealsNothing() async throws {
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    let writers = SegmentWriterMap()
    let microphone = MicrophoneCaptureFake()
    let systemAudio = SystemAudioCaptureFake()
    systemAudio.stopError = CaptureFakeError.startFailed
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writers.store(writer)
        return writer
      },
      captureFactory: { _ in microphone },
      requiredSources: [.microphone, .systemAudio],
      systemCaptureFactory: { _, _ in systemAudio }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)

    await controller.start()
    let microphoneWriter = try XCTUnwrap(writers.writer(for: .microphone))
    let systemWriter = try XCTUnwrap(writers.writer(for: .systemAudio))
    microphone.emitFirstSample(
      try microphoneWriter.firstSampleReceipt(hostTime: 42_000, frameCount: 480)
    )
    systemAudio.emitFirstSample(
      try systemWriter.firstSampleReceipt(hostTime: 43_000, frameCount: 480)
    )
    for _ in 0..<10 where controller.phase != .capturing {
      await Task.yield()
    }
    XCTAssertEqual(controller.phase, .capturing)

    await controller.stop()

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertEqual(controller.failureCode, "system-audio-stop")
    XCTAssertEqual(microphoneWriter.pendingAudioFlushes, 1)
    XCTAssertEqual(systemWriter.pendingAudioFlushes, 0)
    XCTAssertEqual(preparation.sealedSegmentCount, 0)
    XCTAssertEqual(preparation.interruptionReasons, [.captureFailed])
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(systemAudio.stopCount, 1)
  }

  func testCaptureAppearsOnlyAfterDurableFirstSampleAndStopSealsTheSegment() async throws {
    let preparation = RecordingPreparationFake()
    let writerHolder = SegmentWriterHolder()
    let capture = MicrophoneCaptureFake()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { authorization in
        let created = SegmentWriterFake(authorization: authorization)
        writerHolder.store(created)
        return created
      },
      captureFactory: { _ in capture }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)

    await controller.start()
    XCTAssertEqual(controller.phase, .starting)
    XCTAssertFalse(controller.isCapturing)

    let createdWriter = try XCTUnwrap(writerHolder.writer)
    capture.emitFirstSample(
      try createdWriter.firstSampleReceipt(hostTime: 42_000, frameCount: 480)
    )
    for _ in 0..<10 where !controller.isCapturing {
      await Task.yield()
    }
    XCTAssertEqual(controller.phase, .capturing)
    XCTAssertTrue(preparation.acceptedFirstSample)

    await controller.stop()
    XCTAssertEqual(controller.phase, .saved)
    XCTAssertTrue(preparation.sealed)
  }

  func testCurrentGenerationRouteInterruptionDurablyFailsOnlyTheMicrophone() async throws {
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    let writers = SegmentWriterMap()
    let microphone = MicrophoneCaptureFake()
    let systemAudio = SystemAudioCaptureFake()
    let telemetry = CaptureHealthTelemetryBox()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writers.store(writer)
        return writer
      },
      captureFactory: { _ in microphone },
      requiredSources: [.microphone, .systemAudio],
      systemCaptureFactory: { _, _ in systemAudio },
      captureHealthTelemetry: { telemetry.append($0) }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
    await controller.start()
    let microphoneWriter = try XCTUnwrap(writers.writer(for: .microphone))
    let systemWriter = try XCTUnwrap(writers.writer(for: .systemAudio))
    let authorization = microphoneWriter.authorization
    let identity = MicrophoneCaptureIdentity(authorization: authorization)
    microphone.emitFirstSample(
      try microphoneWriter.firstSampleReceipt(hostTime: 42_000, frameCount: 480)
    )
    systemAudio.emitFirstSample(
      try systemWriter.firstSampleReceipt(hostTime: 43_000, frameCount: 480)
    )
    for _ in 0..<10 where controller.phase != .capturing {
      await Task.yield()
    }
    XCTAssertEqual(controller.phase, .capturing)

    microphone.emitObservation(
      MicrophoneSourceHealthObservation(
        identity: identity,
        sequence: 1,
        event: .routeInterrupted,
        callbackCount: 4,
        successfullyWrittenFrameCount: 128,
        lastProgressMonotonicNanoseconds: 1_000
      )
    )
    for _ in 0..<20 where preparation.failedSources.isEmpty {
      await Task.yield()
    }

    XCTAssertEqual(controller.phase, .capturing)
    XCTAssertEqual(
      controller.microphoneSourceHealth?.event, .routeInterrupted,
      "route interruption remains as durable health reason after mic retirement")
    XCTAssertTrue(controller.isMicrophoneRetired)
    XCTAssertEqual(controller.statusText, "Recording continues with remaining audio")
    XCTAssertEqual(preparation.failedSources, [.microphone])
    XCTAssertEqual(preparation.sourceFailureReasons, [.captureFailed])
    XCTAssertTrue(preparation.interruptionReasons.isEmpty)
    XCTAssertEqual(preparation.sealedSegmentCount, 1)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(systemAudio.stopCount, 0)

    microphone.emitObservation(
      MicrophoneSourceHealthObservation(
        identity: identity,
        sequence: 2,
        event: .routeInterrupted,
        callbackCount: 5,
        successfullyWrittenFrameCount: 192,
        lastProgressMonotonicNanoseconds: 2_000
      )
    )
    for _ in 0..<10 {
      await Task.yield()
    }

    XCTAssertEqual(controller.phase, .capturing)
    XCTAssertEqual(preparation.failedSources, [.microphone])
    XCTAssertEqual(preparation.sealedSegmentCount, 1)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(systemAudio.stopCount, 0)
    XCTAssertEqual(telemetry.snapshot().map(\.observation.event), [.routeInterrupted])

    microphone.emitFailure(.writerFailed)
    for _ in 0..<10 {
      await Task.yield()
    }

    XCTAssertEqual(controller.phase, .capturing)
    XCTAssertEqual(preparation.failedSources, [.microphone])
    XCTAssertTrue(preparation.interruptionReasons.isEmpty)
    XCTAssertEqual(preparation.sealedSegmentCount, 1)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(systemAudio.stopCount, 0)

    await controller.stop()
    XCTAssertEqual(controller.phase, .saved)
    XCTAssertEqual(preparation.sealedSegmentCount, 2)
    XCTAssertEqual(systemAudio.stopCount, 1)
  }

  func testMicrophoneFailureThenObservationIsIdempotentForCurrentAuthorization() async throws {
    let preparation = RecordingPreparationFake(requiredSources: [.microphone, .systemAudio])
    let writers = SegmentWriterMap()
    let microphone = MicrophoneCaptureFake()
    let systemAudio = SystemAudioCaptureFake()
    let telemetry = CaptureHealthTelemetryBox()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writers.store(writer)
        return writer
      },
      captureFactory: { _ in microphone },
      requiredSources: [.microphone, .systemAudio],
      systemCaptureFactory: { _, _ in systemAudio },
      captureHealthTelemetry: { telemetry.append($0) }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
    await controller.start()
    let microphoneWriter = try XCTUnwrap(writers.writer(for: .microphone))
    let systemWriter = try XCTUnwrap(writers.writer(for: .systemAudio))
    let identity = MicrophoneCaptureIdentity(authorization: microphoneWriter.authorization)
    microphone.emitFirstSample(
      try microphoneWriter.firstSampleReceipt(hostTime: 42_000, frameCount: 480)
    )
    systemAudio.emitFirstSample(
      try systemWriter.firstSampleReceipt(hostTime: 43_000, frameCount: 480)
    )
    for _ in 0..<10 where controller.phase != .capturing {
      await Task.yield()
    }

    microphone.emitFailure(.writerFailed)
    for _ in 0..<20 where preparation.failedSources.isEmpty {
      await Task.yield()
    }
    microphone.emitObservation(
      MicrophoneSourceHealthObservation(
        identity: identity,
        sequence: 1,
        event: .routeInterrupted,
        callbackCount: 4,
        successfullyWrittenFrameCount: 128,
        lastProgressMonotonicNanoseconds: 1_000
      )
    )
    for _ in 0..<10 {
      await Task.yield()
    }

    XCTAssertEqual(controller.phase, .capturing)
    XCTAssertEqual(preparation.failedSources, [.microphone])
    XCTAssertTrue(preparation.interruptionReasons.isEmpty)
    XCTAssertEqual(preparation.sealedSegmentCount, 1)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(systemAudio.stopCount, 0)
    XCTAssertNil(controller.microphoneSourceHealth)
    XCTAssertTrue(telemetry.snapshot().isEmpty)
  }

  func testStaleGenerationAndStoppedCaptureCannotMutateHealthOrTelemetry() async throws {
    let preparation = RecordingPreparationFake()
    let writerHolder = SegmentWriterHolder()
    let capture = MicrophoneCaptureFake()
    let telemetry = CaptureHealthTelemetryBox()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writerHolder.store(writer)
        return writer
      },
      captureFactory: { _ in capture },
      captureHealthTelemetry: { telemetry.append($0) }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
    await controller.start()
    let authorization = try XCTUnwrap(writerHolder.writer?.authorization)
    let staleIdentity = MicrophoneCaptureIdentity(
      sessionId: authorization.sessionId,
      trackId: authorization.trackId,
      writerGeneration: authorization.writerGeneration + 1
    )
    let staleObservation = MicrophoneSourceHealthObservation(
      identity: staleIdentity,
      sequence: 1,
      event: .routeInterrupted,
      callbackCount: 1,
      successfullyWrittenFrameCount: 0,
      lastProgressMonotonicNanoseconds: 1_000
    )

    capture.emitObservation(staleObservation)
    for _ in 0..<10 {
      await Task.yield()
    }

    XCTAssertNil(controller.microphoneSourceHealth)
    XCTAssertTrue(telemetry.snapshot().isEmpty)

    await controller.stop()
    capture.emitObservation(
      MicrophoneSourceHealthObservation(
        identity: MicrophoneCaptureIdentity(authorization: authorization),
        sequence: 2,
        event: .routeRecovered,
        callbackCount: 2,
        successfullyWrittenFrameCount: 64,
        lastProgressMonotonicNanoseconds: 2_000
      )
    )
    for _ in 0..<10 {
      await Task.yield()
    }

    XCTAssertNil(controller.microphoneSourceHealth)
    XCTAssertTrue(telemetry.snapshot().isEmpty)
  }

  /// G2: the app holds recording while launch recovery scans the library off
  /// the main actor. Nothing is prepared or selected until that scan publishes.
  func testRecordingWaitsWhileLaunchRecoveryIsPending() async {
    let preparationCalls = InvocationCounter()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: {
        preparationCalls.increment()
        return RecordingPreparationFake()
      },
      writerFactory: { SegmentWriterFake(authorization: $0) },
      captureFactory: { _ in MicrophoneCaptureFake() }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
    let scan = LaunchScanFlag()
    controller.isLaunchRecoveryPending = { scan.pending }

    XCTAssertFalse(controller.canStart)
    XCTAssertEqual(controller.statusText, "Checking recordings from the last session…")
    await controller.start()
    controller.selectCaptureSource(.microphoneOnly)
    XCTAssertEqual(controller.phase, .idle)
    XCTAssertNil(controller.captureSelection.kind)
    XCTAssertEqual(preparationCalls.value, 0)

    scan.pending = false
    XCTAssertTrue(controller.canStart)
    XCTAssertEqual(controller.statusText, "Ready to record microphone")
    await controller.start()
    XCTAssertEqual(controller.phase, .starting)
    XCTAssertEqual(preparationCalls.value, 1)
  }

  #if DEBUG
    func testCaptureProofDispatchWaitsForSuccessfulCaptureSafetyRecovery() async throws {
      let actions: [LaunchConfiguration.Action] = [
        .injected(.storageWarning), .microphone, .forcedCapture, .drift(1),
      ]
      for action in actions {
        let preparation = RecoveryPreparationFake()
        let recovery = RecoveredSessionController(
          recoveryFactory: { preparation }, player: RecoveredAudioPlayerFake())
        let captureEnvironment = CaptureEnvironment(
          permission: AuthorizedMicrophonePermission(),
          preparationFactory: { RecordingPreparationFake() },
          writerFactory: { SegmentWriterFake(authorization: $0) },
          captureFactory: { _ in MicrophoneCaptureFake() })
        let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
        controller.isLaunchRecoveryPending = { !recovery.captureSafetyComplete }
        let runtime = RuntimeLibraryStore(
          snapshotProvider: {
            NativeRuntimeLibrarySnapshot(currentSession: nil, savedSessions: [])
          },
          startsPolling: false)
        let defaults = UserDefaults(suiteName: "OpenScribe.Proof.Dispatch.\(UUID())")!
        let configuration = LaunchConfiguration(
          mode: .synthetic, action: action,
          libraryRoot: testFixtureDirectory, proofRoot: nil,
          mediaRoot: nil, preferences: defaults)
        var dispatched = false
        XCTAssertFalse(controller.canStart)
        await ProofLaunchRunner.start(
          configuration: configuration, injected: nil, controller: controller,
          runtime: runtime, recovery: recovery,
          captureProof: { observed in
            XCTAssertEqual(observed, action)
            XCTAssertTrue(recovery.captureSafetyComplete)
            XCTAssertTrue(controller.canStart)
            dispatched = true
          }
        ).value
        XCTAssertTrue(dispatched)
        XCTAssertEqual(preparation.recoveredOnMainThread, false)
        XCTAssertEqual(controller.phase, .idle, "dispatch test never requests audio or permissions")
      }
    }

    func testCaptureProofDoesNotDispatchAfterUnsafeRecovery() async {
      let preparation = RecoveryPreparationFake()
      preparation.recoveryError = CocoaError(.fileReadCorruptFile)
      let recovery = RecoveredSessionController(
        recoveryFactory: { preparation }, player: RecoveredAudioPlayerFake())
      let captureEnvironment = CaptureEnvironment(
        permission: AuthorizedMicrophonePermission(),
        preparationFactory: { RecordingPreparationFake() },
        writerFactory: { SegmentWriterFake(authorization: $0) },
        captureFactory: { _ in MicrophoneCaptureFake() })
      let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
      controller.isLaunchRecoveryPending = { !recovery.captureSafetyComplete }
      let runtime = RuntimeLibraryStore(
        snapshotProvider: { NativeRuntimeLibrarySnapshot(currentSession: nil, savedSessions: []) },
        startsPolling: false)
      let configuration = LaunchConfiguration(
        mode: .synthetic, action: .injected(.storageWarning),
        libraryRoot: testFixtureDirectory, proofRoot: nil,
        mediaRoot: nil, preferences: UserDefaults(suiteName: "OpenScribe.Proof.Dispatch.\(UUID())")!
      )
      var dispatched = false
      await ProofLaunchRunner.start(
        configuration: configuration, injected: nil, controller: controller,
        runtime: runtime, recovery: recovery, captureProof: { _ in dispatched = true }
      ).value
      XCTAssertFalse(dispatched)
      XCTAssertFalse(recovery.captureSafetyComplete)
      XCTAssertFalse(controller.canStart)
      XCTAssertEqual(recovery.phase, .failed)
    }
  #endif

  /// G7: status text names only the audio the selection records. Broad
  /// capture is an explicit choice, never a launch default.
  func testStatusTextNamesOnlyTheSelectedAudio() async throws {
    let writerHolder = SegmentWriterHolder()
    let capture = MicrophoneCaptureFake()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { RecordingPreparationFake() },
      writerFactory: { authorization in
        let created = SegmentWriterFake(authorization: authorization)
        writerHolder.store(created)
        return created
      },
      captureFactory: { _ in capture }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
    XCTAssertEqual(controller.statusText, "Ready to record microphone")
    controller.selectCaptureSource(.system)
    XCTAssertEqual(controller.statusText, "Ready to record microphone + system audio")
    controller.selectCaptureSource(
      RecorderCaptureSelection(
        kind: .applicationAudio, identity: "com.example.call:42", name: "Example Call",
        filter: nil, processId: nil))
    XCTAssertEqual(controller.statusText, "Ready to record microphone + Example Call")

    controller.selectCaptureSource(.microphoneOnly)
    XCTAssertEqual(controller.statusText, "Ready to record microphone")
    await controller.start()
    XCTAssertEqual(controller.statusText, "Starting microphone…")
    capture.emitFirstSample(
      try XCTUnwrap(writerHolder.writer).firstSampleReceipt(hostTime: 42_000, frameCount: 480))
    for _ in 0..<10 where !controller.isCapturing { await Task.yield() }
    XCTAssertEqual(controller.phase, .capturing)
    XCTAssertEqual(controller.statusText, "Recording microphone")
    await controller.stop()
    XCTAssertEqual(controller.phase, .saved)
  }

  func testDeniedPermissionFailsBeforePreparationAndCanRetryAfterAuthorization() async {
    let preparationCalls = InvocationCounter()
    let permission = AuthorizedMicrophonePermission(currentState: .denied)
    let captureEnvironment = CaptureEnvironment(
      permission: permission,
      preparationFactory: {
        preparationCalls.increment()
        return RecordingPreparationFake()
      },
      writerFactory: { SegmentWriterFake(authorization: $0) },
      captureFactory: { _ in MicrophoneCaptureFake() }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)

    await controller.start()

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertNotEqual(controller.phase, .capturing)
    XCTAssertEqual(controller.failureCode, "permission-denied")
    XCTAssertEqual(
      controller.errorMessage,
      "Microphone access is denied. Enable it in System Settings.")
    XCTAssertEqual(controller.statusText, "Couldn't record")
    XCTAssertTrue(controller.canStart)
    XCTAssertEqual(preparationCalls.value, 0)

    permission.currentState = .authorized
    await controller.start()

    XCTAssertEqual(controller.phase, .starting)
    XCTAssertEqual(preparationCalls.value, 1)
    XCTAssertNil(controller.errorMessage)
    XCTAssertNil(controller.failureCode)
  }

  func testCaptureStartFailureDoesNotClaimCapture() async {
    let preparation = RecordingPreparationFake()
    let capture = MicrophoneCaptureFake()
    capture.startError = CaptureFakeError.startFailed
    let controller = makeController(preparation: preparation, capture: capture)

    await controller.start()

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertNotEqual(controller.phase, .capturing)
    XCTAssertFalse(controller.isCapturing)
    XCTAssertEqual(controller.statusText, "Couldn't record")
    XCTAssertFalse(controller.statusText.hasPrefix("Recording "))
    XCTAssertEqual(preparation.interruptionReasons, [.captureStartFailed])
    XCTAssertTrue(
      preparation.sourceFailureReasons.isEmpty, "start-abort is not mid-session source_failed")
  }

  func testPostPreparationSetupFailureRecordsInterruptedState() async {
    let preparation = RecordingPreparationFake()
    preparation.authorizeError = CaptureFakeError.authorizationFailed
    let controller = makeController(
      preparation: preparation,
      capture: MicrophoneCaptureFake()
    )

    await controller.start()

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertEqual(preparation.interruptionReasons, [.captureStartFailed])
  }

  func testInterruptionWriteFailureRetainsPreparedSessionAndBlocksRestart() async {
    let preparation = RecordingPreparationFake()
    preparation.authorizeError = CaptureFakeError.authorizationFailed
    preparation.interruptionError = CaptureFakeError.interruptionFailed
    let controller = makeController(
      preparation: preparation,
      capture: MicrophoneCaptureFake()
    )

    await controller.start()

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertFalse(controller.canStart)
    XCTAssertTrue(
      controller.errorMessage?.contains("Recovery state could not be confirmed") == true)
  }

  func testInvalidInterruptionEvidenceRetainsPreparedSessionAndBlocksRestart() async {
    let preparation = RecordingPreparationFake()
    preparation.authorizeError = CaptureFakeError.authorizationFailed
    preparation.interruptionEvidenceIsDurable = false
    let controller = makeController(
      preparation: preparation,
      capture: MicrophoneCaptureFake()
    )

    await controller.start()

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertFalse(controller.canStart)
    XCTAssertTrue(
      controller.errorMessage?.contains("Recovery state could not be confirmed") == true)
  }

  func testCaptureFailureStopsCaptureAndLeavesControllerFailed() async {
    let preparation = RecordingPreparationFake()
    let capture = MicrophoneCaptureFake()
    let controller = makeController(preparation: preparation, capture: capture)
    await controller.start()
    XCTAssertEqual(controller.phase, .starting)

    capture.emitFailure(.writerFailed)
    for _ in 0..<10 where controller.phase != .failed {
      await Task.yield()
    }

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertEqual(controller.failureCode, "capture-writerFailed")
    XCTAssertTrue(controller.canStart)
    XCTAssertFalse(controller.isCapturing)
    XCTAssertEqual(capture.stopCount, 1)
    XCTAssertEqual(preparation.interruptionReasons, [.captureFailed])
  }

  func testStopBeforeFirstSampleFailsWithoutSealing() async {
    let preparation = RecordingPreparationFake()
    let capture = MicrophoneCaptureFake()
    capture.lastHostTime = nil
    let controller = makeController(preparation: preparation, capture: capture)
    await controller.start()
    XCTAssertEqual(controller.phase, .starting)

    await controller.stop()

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertFalse(preparation.sealed)
    XCTAssertTrue(controller.errorMessage?.contains("No microphone sample") == true)
    XCTAssertEqual(preparation.interruptionReasons, [.stopWithoutDurableSample])
  }

  func testQuitRefusesWhenRustCannotConfirmTheActiveSessionInterruption() async throws {
    let preparation = RecordingPreparationFake()
    preparation.interruptionError = CaptureFakeError.interruptionFailed
    let capture = MicrophoneCaptureFake()
    capture.lastHostTime = nil
    let controller = makeController(preparation: preparation, capture: capture)
    await controller.start()
    let sessionId = try XCTUnwrap(controller.activeSessionId)

    let didReply = expectation(description: "Quit refused")
    XCTAssertEqual(controller.requestTermination { allowed in
      XCTAssertFalse(allowed)
      didReply.fulfill()
    }, .terminateLater)
    await fulfillment(of: [didReply], timeout: 4)
    XCTAssertEqual(controller.phase, .failed)
    XCTAssertEqual(controller.activeSessionId, sessionId)
    XCTAssertFalse(controller.canStart)
    XCTAssertFalse(preparation.sealed)
    XCTAssertEqual(controller.requestTermination { _ in XCTFail("Synchronous cancellation") }, .terminateCancel)
    XCTAssertEqual(controller.requestTermination(confirmRecoveryQuit: { true }) { _ in
      XCTFail("A confirmed recovery quit is synchronous")
    }, .terminateNow)
    XCTAssertEqual(controller.activeSessionId, sessionId)
    XCTAssertEqual(capture.stopCount, 1)
  }

  func testRejectedFirstSampleRecordsInterruptedState() async throws {
    let preparation = RecordingPreparationFake()
    preparation.firstSampleDurable = false
    let writerHolder = SegmentWriterHolder()
    let capture = MicrophoneCaptureFake()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writerHolder.store(writer)
        return writer
      },
      captureFactory: { _ in capture }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
    await controller.start()

    let writer = try XCTUnwrap(writerHolder.writer)
    capture.emitFirstSample(try writer.firstSampleReceipt(hostTime: 42_000, frameCount: 480))
    for _ in 0..<10 where controller.phase != .failed {
      await Task.yield()
    }

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertEqual(preparation.interruptionReasons, [.firstSampleRejected])
  }

  func testSealFailureRecordsInterruptedState() async throws {
    let preparation = RecordingPreparationFake()
    preparation.sealError = CaptureFakeError.sealFailed
    let writerHolder = SegmentWriterHolder()
    let capture = MicrophoneCaptureFake()
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { authorization in
        let writer = SegmentWriterFake(authorization: authorization)
        writerHolder.store(writer)
        return writer
      },
      captureFactory: { _ in capture }
    )
    let controller = LiveMicrophoneRecordingController(environment: captureEnvironment)
    await controller.start()
    let writer = try XCTUnwrap(writerHolder.writer)
    capture.emitFirstSample(try writer.firstSampleReceipt(hostTime: 42_000, frameCount: 480))
    for _ in 0..<10 where controller.phase != .capturing {
      await Task.yield()
    }

    await controller.stop()

    XCTAssertEqual(controller.phase, .failed)
    XCTAssertEqual(preparation.interruptionReasons, [.segmentSealFailed])
  }

  private func makeController(
    preparation: RecordingPreparationFake = RecordingPreparationFake(),
    capture: MicrophoneCaptureFake
  ) -> LiveMicrophoneRecordingController {
    let captureEnvironment = CaptureEnvironment(
      permission: AuthorizedMicrophonePermission(),
      preparationFactory: { preparation },
      writerFactory: { SegmentWriterFake(authorization: $0) },
      captureFactory: { _ in capture }
    )
    return LiveMicrophoneRecordingController(environment: captureEnvironment)
  }
}
