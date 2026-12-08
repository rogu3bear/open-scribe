import AVFoundation
import Darwin
import XCTest

@testable import OpenScribeApp

/// A bounded APFS disk image. Filling it cannot write the host volume because
/// the mount is a different device, and the filler stops at the image size.
private final class DedicatedExhaustionVolume {
  let host: URL
  let volume: URL
  let mediaRoot: URL
  private let image: URL
  private var mounted = false

  init() throws {
    host = FileManager.default.temporaryDirectory.appendingPathComponent(
      "open-scribe-exhaust-\(UUID().uuidString)", isDirectory: true)
    volume = host.appendingPathComponent("volume", isDirectory: true)
    mediaRoot = volume.appendingPathComponent("media", isDirectory: true)
    image = host.appendingPathComponent("pressure.sparseimage")
    try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
    try Self.run(
      "/usr/bin/hdiutil",
      [
        "create", "-size", "96m", "-fs", "APFS", "-type", "SPARSE", "-volname",
        "OpenScribeExhaustion",
        host.appendingPathComponent("pressure").path,
      ])
    try Self.run(
      "/usr/bin/hdiutil",
      ["attach", "-nobrowse", "-mountpoint", volume.path, image.path])
    mounted = true
    let volumeDevice = try Self.deviceIdentifier(volume.path)
    let hostDevice = try Self.deviceIdentifier(host.path)
    guard volumeDevice != hostDevice else {
      throw CocoaError(.fileWriteOutOfSpace)
    }
  }

  func close() {
    if mounted {
      _ = try? Self.run("/usr/bin/hdiutil", ["detach", "-force", volume.path])
      mounted = false
    }
    try? FileManager.default.removeItem(at: host)
  }

  func fillUntilNoSpaceRemains() throws {
    let volumeDevice = try Self.deviceIdentifier(volume.path)
    let hostDevice = try Self.deviceIdentifier(host.path)
    guard volumeDevice != hostDevice else {
      throw CocoaError(.fileWriteOutOfSpace)
    }
    let filler = volume.appendingPathComponent("owned-pressure-fill")
    FileManager.default.createFile(atPath: filler.path, contents: nil)
    let handle = try FileHandle(forWritingTo: filler)
    defer { try? handle.close() }
    var written = 0
    let limit = 96 * 1024 * 1024
    var sawNoSpace = false
    for size in [1024 * 1024, 64 * 1024, 4096] {
      let chunk = Data(repeating: 0x5A, count: size)
      while written < limit {
        do {
          try handle.write(contentsOf: chunk)
          written += size
        } catch let error as NSError {
          guard Self.isNoSpace(error) else { throw error }
          sawNoSpace = true
          break
        }
      }
    }
    guard sawNoSpace else {
      throw CocoaError(.fileWriteUnknown)
    }
  }

  private static func isNoSpace(_ error: NSError) -> Bool {
    if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC) { return true }
    if error.code == NSFileWriteOutOfSpaceError { return true }
    if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
      return isNoSpace(underlying)
    }
    return false
  }

  private static func deviceIdentifier(_ path: String) throws -> Int32 {
    let descriptor = Darwin.open(path, O_RDONLY)
    guard descriptor >= 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
    }
    defer { Darwin.close(descriptor) }
    let info = UnsafeMutablePointer<Darwin.stat>.allocate(capacity: 1)
    defer { info.deallocate() }
    memset(info, 0, MemoryLayout<Darwin.stat>.size)
    guard fstat(descriptor, info) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return info.pointee.st_dev
  }

  @discardableResult
  private static func run(_ launchPath: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: launchPath)
    process.arguments = arguments
    let output = Pipe()
    let errors = Pipe()
    process.standardOutput = output
    process.standardError = errors
    try process.run()
    process.waitUntilExit()
    let text =
      String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let errorText =
      String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    guard process.terminationStatus == 0 else {
      throw CocoaError(
        .fileWriteUnknown,
        userInfo: [NSLocalizedDescriptionKey: errorText.isEmpty ? text : errorText])
    }
    return text
  }
}

/// Real journal/SQLite, UniFFI, segmented CAF writers and controller; injected
/// sources supply PCM instead of requesting TCC or opening audio devices.
@MainActor
final class RecorderPauseResumeTests: XCTestCase {
  func testQuitDuringDurablePreparationWaitsForSourceSetupAndRecordsInterruption() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let recorder = harness.controller
    let gate = PauseStartGate(description: "Durable writers opened, source factory pending")
    harness.captures.systemFactoryGate = gate
    let starting = Task { await recorder.start() }
    await fulfillment(of: [gate.entered], timeout: 4)
    XCTAssertEqual(recorder.phase, .preparing)
    let id = try XCTUnwrap(recorder.activeSessionId)
    let didReply = expectation(description: "Quit replied after journaled interruption")
    var replied = false
    XCTAssertEqual(recorder.requestTermination { allowed in
      replied = true
      XCTAssertTrue(allowed)
      XCTAssertEqual(recorder.phase, .failed)
      didReply.fulfill()
    }, .terminateLater)
    await Task.yield()
    XCTAssertFalse(replied)
    await gate.release()
    await starting.value
    await fulfillment(of: [didReply], timeout: 4)
    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    XCTAssertEqual(try reopened.recorderDetail(sessionId: id).lifecycle, .interrupted)
  }

  func testQuitJoinsAnInFlightPauseOrStopBeforeReplyingOnce() async throws {
    for pausing in [false, true] {
      let harness = try PauseHarness()
      defer { harness.removeFiles() }
      let recorder = harness.controller
      await recorder.start()
      try await harness.capture()
      let id = try XCTUnwrap(recorder.activeSessionId)
      let system = try XCTUnwrap(harness.captures.systems.last)
      let gate = PauseStartGate(description: "Existing source drain")
      system.stopGate = gate
      let stopping = Task { await recorder.stop(pausing: pausing) }
      await fulfillment(of: [gate.entered], timeout: 4)
      XCTAssertEqual(recorder.phase, pausing ? .pausing : .stopping)
      let didReply = expectation(description: "One AppKit reply")
      var replies = 0
      XCTAssertEqual(recorder.requestTermination { allowed in
        replies += 1
        XCTAssertTrue(allowed)
        XCTAssertEqual(recorder.phase, .saved)
        didReply.fulfill()
      }, .terminateLater)
      XCTAssertEqual(recorder.requestTermination { _ in XCTFail("Duplicate quit reply") }, .terminateLater)
      await Task.yield()
      XCTAssertEqual(replies, 0)
      await gate.release()
      await stopping.value
      await fulfillment(of: [didReply], timeout: 4)
      XCTAssertEqual(replies, 1)
      XCTAssertEqual(system.stopCount, 1)
      let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
      XCTAssertEqual(try reopened.recorderDetail(sessionId: id).lifecycle, .readyForReview)
      await harness.waitForMixdown()
    }
  }

  func testQuitDuringResumePermissionSealsPausedAudioAndIgnoresLatePermission() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let recorder = harness.controller
    try await harness.captureAndPause()
    let id = try XCTUnwrap(recorder.activeSessionId)
    let gate = PauseStartGate(description: "Permission request pending")
    harness.permission.requestGate = gate
    harness.permission.currentState = .notDetermined
    let resuming = Task { await recorder.start(resuming: true) }
    await fulfillment(of: [gate.entered], timeout: 4)
    XCTAssertEqual(recorder.phase, .requestingPermission)
    let didReply = expectation(description: "Paused session finished")
    XCTAssertEqual(recorder.requestTermination { allowed in
      XCTAssertTrue(allowed)
      XCTAssertEqual(recorder.phase, .saved)
      didReply.fulfill()
    }, .terminateLater)
    await fulfillment(of: [didReply], timeout: 4)
    harness.permission.currentState = .authorized
    await gate.release()
    await resuming.value
    XCTAssertEqual(recorder.phase, .saved)
    XCTAssertEqual(harness.captures.systems.count, 1)
    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    XCTAssertEqual(try reopened.playbackTimeline(sessionId: id).reduce(0) { $0 + $1.sampleCount }, 96_000)
    await harness.waitForMixdown()
  }

  private static func byteCount(_ path: String) throws -> UInt64 {
    let size = try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber
    return try XCTUnwrap(size).uint64Value
  }

  func testQuitSealsSurvivingAudioWhileReconnectPermissionIsPending() async throws {
    let device = MicrophoneDeviceIdentity(uniqueID: "selected-microphone", localizedName: "Mic")
    let harness = try PauseHarness(microphoneDeviceProbe: { device })
    defer { harness.removeFiles() }
    let recorder = harness.controller
    _ = try await captureAndRetireMicrophone(harness)
    let id = try XCTUnwrap(recorder.activeSessionId)
    let gate = PauseStartGate(description: "Reconnect permission sheet")
    harness.permission.currentState = .notDetermined
    harness.permission.requestGate = gate
    recorder.reconnectMicrophone()
    await fulfillment(of: [gate.entered], timeout: 4)
    let didReply = expectation(description: "Sealed without waiting for permission")
    XCTAssertEqual(recorder.requestTermination { allowed in
      XCTAssertTrue(allowed)
      XCTAssertEqual(recorder.phase, .saved)
      didReply.fulfill()
    }, .terminateLater)
    await fulfillment(of: [didReply], timeout: 4)
    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    XCTAssertEqual(try reopened.recorderDetail(sessionId: id).lifecycle, .readyForReview)
    XCTAssertEqual(try reopened.playbackTimeline(sessionId: id).reduce(0) { $0 + $1.sampleCount }, 96_000)
    harness.permission.currentState = .authorized
    await gate.release()
    await settle()
    XCTAssertEqual(recorder.phase, .saved)
    XCTAssertEqual(harness.captures.microphones.count, 1)
    await harness.waitForMixdown()
  }

  func testRestoreFailureBeforeFirstSampleLeavesReconnectAvailable() async throws {
    for failure in [MicrophoneSourceHealthEvent.routeInterrupted, .writerFailed] {
      let device = MicrophoneDeviceIdentity(uniqueID: "selected-microphone", localizedName: "Mic")
      let harness = try PauseHarness(microphoneDeviceProbe: { device })
      defer { harness.removeFiles() }
      _ = try await captureAndRetireMicrophone(harness)
      let system = try XCTUnwrap(harness.captures.systems.last)
      let restored = try await reconnectMicrophone(harness)
      if failure == .routeInterrupted {
        restored.observe(
          failure,
          identity: MicrophoneCaptureIdentity(authorization: restored.writer.authorization),
          sequence: 1)
      } else {
        restored.failMicrophone(.writerFailed)
      }
      await settle()
      XCTAssertTrue(harness.controller.isMicrophoneRetired)
      XCTAssertTrue(harness.controller.showsReconnect)
      XCTAssertEqual(
        harness.controller.errorMessage,
        "The microphone could not be restored. System audio is still recording.")
      XCTAssertEqual(system.stopCount, 0)

      let retry = try await reconnectMicrophone(harness)
      try retry.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
      try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
      await settle()
      XCTAssertFalse(harness.controller.isMicrophoneRetired)
      await finishRestoredRecording(harness)
    }
  }

  func testReplacementMicrophoneRestartsObservationSequenceAndCanRecoverAgain() async throws {
    let device = MicrophoneDeviceIdentity(uniqueID: "selected-microphone", localizedName: "Mic")
    let harness = try PauseHarness(microphoneDeviceProbe: { device })
    defer { harness.removeFiles() }
    let original = try await captureAndRetireMicrophone(harness, sequence: 100)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let restored = try await reconnectMicrophone(harness)
    try restored.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await settle()
    XCTAssertFalse(harness.controller.isMicrophoneRetired)

    restored.observe(
      .routeInterrupted,
      identity: MicrophoneCaptureIdentity(authorization: restored.writer.authorization),
      sequence: 1)
    await settle()
    XCTAssertTrue(harness.controller.isMicrophoneRetired, "sequence 1 belongs to the new adapter")
    XCTAssertTrue(harness.controller.showsReconnect)
    XCTAssertEqual(restored.stopCount, 1)
    XCTAssertEqual(system.stopCount, 0)
    XCTAssertEqual(harness.controller.microphoneSourceHealth?.sequence, 1)

    let second = try await reconnectMicrophone(harness)
    // Late callbacks from the previous adapter cannot cancel this new restore.
    restored.failMicrophone(.writerFailed)
    restored.repeatFirstCallback()
    original.observe(
      .routeInterrupted,
      identity: MicrophoneCaptureIdentity(authorization: original.writer.authorization),
      sequence: 101)
    await settle()
    XCTAssertEqual(second.stopCount, 0)
    harness.clock.advance(seconds: 1)
    try second.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await settle()
    XCTAssertFalse(harness.controller.isMicrophoneRetired)
    XCTAssertEqual(harness.captures.microphones.count, 3)
    await finishRestoredRecording(harness)
  }

  func testWriterFailureAfterRestoreRetiresTheMicrophoneAndAllowsAnotherAttempt() async throws {
    let device = MicrophoneDeviceIdentity(uniqueID: "selected-microphone", localizedName: "Mic")
    let harness = try PauseHarness(microphoneDeviceProbe: { device })
    defer { harness.removeFiles() }
    _ = try await captureAndRetireMicrophone(harness)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let restored = try await reconnectMicrophone(harness)
    try restored.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await settle()
    XCTAssertFalse(harness.controller.isMicrophoneRetired)
    restored.failMicrophone(.writerFailed)
    await settle()
    XCTAssertTrue(harness.controller.isMicrophoneRetired)
    XCTAssertTrue(harness.controller.showsReconnect)
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(restored.stopCount, 1)
    XCTAssertEqual(system.stopCount, 0)

    let retry = try await reconnectMicrophone(harness)
    harness.clock.advance(seconds: 1)
    try retry.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await settle()
    XCTAssertFalse(harness.controller.isMicrophoneRetired)
    await finishRestoredRecording(harness)
  }

  func testConfirmingMicrophoneBRequiresFreshConfirmationWhenInputChangesToC() async throws {
    let microphoneA = MicrophoneDeviceIdentity(uniqueID: "microphone-a", localizedName: "A")
    let microphoneB = MicrophoneDeviceIdentity(uniqueID: "microphone-b", localizedName: "B")
    let microphoneC = MicrophoneDeviceIdentity(uniqueID: "microphone-c", localizedName: " ")
    var currentDevice = microphoneA
    let harness = try PauseHarness(microphoneDeviceProbe: { currentDevice })
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    microphone.observe(
      .routeInterrupted,
      identity: MicrophoneCaptureIdentity(authorization: microphone.writer.authorization),
      sequence: 1)
    await settle()
    XCTAssertTrue(harness.controller.isMicrophoneRetired)
    let originalAudioURL = URL(fileURLWithPath: microphone.writer.authorization.absolutePath)
    let originalAudio = try Data(contentsOf: originalAudioURL)

    currentDevice = microphoneB
    harness.controller.reconnectMicrophone()
    await settle()
    XCTAssertTrue(harness.controller.showsUseThisMicrophone)
    XCTAssertEqual(harness.controller.replacementMicrophoneName, "B")
    XCTAssertEqual(harness.captures.microphones.count, 1)

    // The displayed choice concerned B. The later asynchronous probe sees C.
    harness.controller.confirmDifferentMicrophone()
    currentDevice = microphoneC
    await settle()
    XCTAssertTrue(harness.controller.showsUseThisMicrophone, "C needs its own confirmation")
    XCTAssertEqual(harness.controller.replacementMicrophoneName, "Microphone")
    XCTAssertEqual(
      harness.controller.errorMessage,
      "This is a different microphone. System audio is still recording.")
    XCTAssertEqual(harness.captures.microphones.count, 1, "confirming B must not start C")
    XCTAssertEqual(system.stopCount, 0)
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertFalse(
      try harness.preparation.recorderDetail(sessionId: sessionId).events.contains {
        $0.kind == .microphoneRestoreRequested
      }, "no restore may be journaled for unapproved C")

    // Fresh approval for C permits exactly one new microphone in this session.
    harness.controller.confirmDifferentMicrophone()
    await settle()
    XCTAssertEqual(harness.captures.microphones.count, 2)
    let restored = try XCTUnwrap(harness.captures.microphones.last)
    XCTAssertEqual(restored.writer.authorization.sessionId, sessionId)
    try restored.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    await settle()
    XCTAssertFalse(harness.controller.isMicrophoneRetired)
    XCTAssertFalse(harness.controller.showsUseThisMicrophone)
    XCTAssertNil(harness.controller.replacementMicrophoneName)
    XCTAssertEqual(harness.captures.systems.count, 1)
    XCTAssertEqual(system.stopCount, 0)
    XCTAssertEqual(
      try Data(contentsOf: URL(fileURLWithPath: microphone.writer.authorization.absolutePath)),
      originalAudio)
    harness.clock.advance(seconds: 1)
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    await harness.waitForMixdown()
  }

  func testPausedRestoreRejectsDeviceChangeDuringSuspendedSystemStartup() async throws {
    let microphoneC = MicrophoneDeviceIdentity(uniqueID: "microphone-c", localizedName: "C")
    for order in [PausedRestoreSampleOrder.beforeStartupReturns, .afterStartupReturns] {
      try await assertPausedRestoreDoesNotStartAnUnapprovedMicrophone(
        sampleArrives: order, replacement: microphoneC)
    }
  }

  func testPausedRestoreRejectsMissingDeviceDuringSuspendedSystemStartup() async throws {
    for order in [PausedRestoreSampleOrder.beforeStartupReturns, .afterStartupReturns] {
      try await assertPausedRestoreDoesNotStartAnUnapprovedMicrophone(
        sampleArrives: order, replacement: nil)
    }
  }

  func testPausedRestoreCaptureFailureBeforeMicrophoneSampleConfirmsTheSurvivingSource()
    async throws
  {
    for order in [PausedRestoreSampleOrder.beforeStartupReturns, .afterStartupReturns] {
      try await assertApprovedPausedRestoreFailsBeforeMicrophoneSample(
        sampleArrives: order, failure: .captureFailed)
    }
  }

  func testPausedRestorePermissionWithdrawalBeforeMicrophoneSampleConfirmsTheSurvivingSource()
    async throws
  {
    for order in [PausedRestoreSampleOrder.beforeStartupReturns, .afterStartupReturns] {
      try await assertApprovedPausedRestoreFailsBeforeMicrophoneSample(
        sampleArrives: order, failure: .permissionWithdrawn)
    }
  }

  /// Fail the paused restore while opening the replacement microphone, before
  /// that adapter starts and before the resumed system writer is accepted.
  /// Both orders of the surviving system sample are covered. A sample that
  /// confirms Recording while system startup is still suspended must leave
  /// that source running when startup returns. Until Rust confirms, Starting
  /// says the recording is resuming.
  func testPausedRestoreMediaOpenFailureBeforeResumedSystemSampleKeepsResumingWording()
    async throws
  {
    for order in [PausedRestoreSampleOrder.beforeStartupReturns, .afterStartupReturns] {
      try await assertPausedRestoreMediaOpenFailure(sampleArrives: order)
    }
  }

  /// Ordinary resume of a retired microphone starts only system audio. That
  /// start shares the post-await guard. A first sample can confirm the span
  /// before startup returns, and that return must not stop the survivor.
  func testRetiredMicrophoneResumeKeepsConfirmedSystemWhenStartupReturnsLater() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let sessionId = microphone.writer.authorization.sessionId
    let originalURL = URL(fileURLWithPath: microphone.writer.authorization.absolutePath)
    microphone.observe(
      .routeInterrupted,
      identity: MicrophoneCaptureIdentity(authorization: microphone.writer.authorization),
      sequence: 1)
    await settle()
    XCTAssertTrue(harness.controller.isMicrophoneRetired)
    let originalAudio = try Data(contentsOf: originalURL)
    await harness.controller.stop(pausing: true)
    XCTAssertEqual(harness.controller.phase, .paused)
    harness.clock.advance(seconds: 1)

    let gate = PauseStartGate()
    harness.captures.nextSystemStartGate = gate
    let microphonesBeforeResume = harness.captures.microphones.count
    let startupReturned = XCTestExpectation(description: "Retired microphone resume returned")
    Task { @MainActor in
      await harness.controller.start(resuming: true)
      startupReturned.fulfill()
    }
    await fulfillment(of: [gate.entered], timeout: 2)
    let resumedSystem = try XCTUnwrap(harness.captures.systems.last)
    XCTAssertEqual(harness.captures.systems.count, 2)
    XCTAssertEqual(harness.captures.microphones.count, microphonesBeforeResume)
    XCTAssertEqual(microphone.microphoneStartCount, 1)
    XCTAssertEqual(harness.controller.phase, .starting)
    XCTAssertEqual(resumedSystem.stopCount, 0)

    let samplesBeforeResume = try journalCount(
      harness, sessionId: sessionId, event: "first_sample_captured")
    try resumedSystem.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await waitUntil {
      harness.controller.phase == .capturing
        && harness.controller.statusText == "Recording continues with remaining audio"
        && (try? journalCount(harness, sessionId: sessionId, event: "first_sample_captured"))
          == samplesBeforeResume + 1
        && (try? harness.preparation.recorderDetail(sessionId: sessionId).lifecycle) == .recording
    }
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(resumedSystem.stopCount, 0)
    XCTAssertEqual(harness.captures.microphones.count, microphonesBeforeResume)
    XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)

    await gate.release()
    await fulfillment(of: [startupReturned], timeout: 2)
    XCTAssertEqual(
      resumedSystem.stopCount, 0,
      "ordinary resume must not stop a survivor confirmed before startup returns")
    guard resumedSystem.stopCount == 0 else { return }
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(
      harness.controller.statusText, "Recording continues with remaining audio")
    XCTAssertEqual(harness.captures.microphones.count, microphonesBeforeResume)
    XCTAssertEqual(microphone.microphoneStartCount, 1)
    XCTAssertEqual(harness.controller.contextBinding?.sessionId, sessionId)
    XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)
    let resumed = try harness.preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(resumed.lifecycle, .recording)

    harness.clock.advance(seconds: 1)
    try resumedSystem.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await settle()
    XCTAssertEqual(resumedSystem.stopCount, 0)
    XCTAssertEqual(harness.controller.phase, .capturing)
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    await harness.waitForMixdown()
    XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)
    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    let saved = try reopened.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(saved.lifecycle, .readyForReview)
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(plan.reduce(0) { $0 + $1.sampleCount }, 192_000)
  }

  func testObservedPermissionRevocationPersistsAndNeverRestartsTheRetiredMicrophone() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    harness.permission.currentState = .denied
    // No capture callback: the production permission watch must discover loss.
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    while !harness.controller.isMicrophoneRetired, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(harness.controller.isMicrophoneRetired, harness.controller.errorMessage ?? "")
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(
      harness.controller.errorMessage,
      "Microphone access was withdrawn. System audio is still recording.")
    XCTAssertTrue(harness.controller.showsReconnect)
    XCTAssertFalse(harness.controller.showsUseThisMicrophone)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(system.stopCount, 0)
    let detail = try harness.preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .recording)
    let failure = try XCTUnwrap(detail.events.first { $0.kind == .sourceFailed })
    let microphoneURL = URL(fileURLWithPath: microphone.writer.authorization.absolutePath)
    let sealedMicrophone = try Data(contentsOf: microphoneURL)

    await harness.controller.stop(pausing: true)
    XCTAssertEqual(harness.controller.phase, .paused)
    XCTAssertTrue(harness.controller.showsReconnect)
    XCTAssertEqual(
      harness.controller.errorMessage,
      "Microphone access was withdrawn. System audio is still recording.")
    // An obsolete watch cannot interrupt a paused session. Permission restoration
    // still requires an explicit start and cannot revive this retired source.
    try await Task.sleep(for: .milliseconds(2_100))
    XCTAssertEqual(harness.controller.phase, .paused)
    harness.permission.currentState = .authorized
    harness.clock.advance(seconds: 600)
    await harness.controller.start(resuming: true)
    XCTAssertEqual(harness.captures.microphones.count, 1)
    XCTAssertEqual(harness.captures.systems.count, 2)
    let resumed = try XCTUnwrap(harness.captures.systems.last)
    try resumed.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await settle()
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertTrue(harness.controller.showsReconnect)
    XCTAssertEqual(harness.captures.microphones.count, 1)
    XCTAssertEqual(
      harness.controller.errorMessage,
      "The microphone stopped. System audio is still recording.")
    harness.clock.advance(seconds: 1)
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    await harness.waitForMixdown()
    XCTAssertEqual(try Data(contentsOf: microphoneURL), sealedMicrophone)

    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    let restored = try reopened.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(restored.lifecycle, .readyForReview)
    XCTAssertEqual(restored.events.filter { $0.kind == .sourceFailed }, [failure])
    let journalURL = harness.root.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let records = try String(contentsOf: journalURL, encoding: .utf8).split(separator: "\n").map {
      try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
    let failures = records.filter { $0["event_kind"] as? String == "source_failed" }
    XCTAssertEqual(failures.count, 1)
    let payload = try XCTUnwrap(failures.first?["payload"] as? [String: Any])
    XCTAssertEqual(payload["reason"] as? String, "permission_revoked")
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(plan.count, 3, "one sealed microphone segment and two continuing system spans")
    let reader = try TimelinePCMReader(segments: plan)
    defer { reader.close() }
    var frames: UInt64 = 0
    while let buffer = try reader.read(maximumFrames: 4096) { frames += UInt64(buffer.frameLength) }
    XCTAssertEqual(frames, 96_000)
    XCTAssertEqual(try Data(contentsOf: microphoneURL), sealedMicrophone)
  }

  func testRepeatedPauseResumeDrainsSourcesAndPreservesContiguousPlayback() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    var sealedBytes: [String: Data] = [:]

    for cycle in 0..<2 {
      let microphone = try XCTUnwrap(harness.captures.microphones.last)
      let system = try XCTUnwrap(harness.captures.systems.last)
      let sessionId = microphone.writer.authorization.sessionId
      if cycle > 0 {
        let previous = harness.captures.microphones[cycle - 1]
        XCTAssertEqual(
          microphone.writer.authorization.sessionId, previous.writer.authorization.sessionId)
        XCTAssertEqual(
          microphone.writer.authorization.trackId, previous.writer.authorization.trackId)
        XCTAssertEqual(
          microphone.writer.authorization.writerGeneration,
          previous.writer.authorization.writerGeneration + 1)
        XCTAssertNotEqual(
          microphone.writer.authorization.absolutePath, previous.writer.authorization.absolutePath)
        previous.repeatFirstCallback()
        harness.captures.systems[cycle - 1].repeatFirstCallback()
        await settle()
        XCTAssertEqual(harness.controller.phase, .starting)
      }
      try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
      await settle()
      XCTAssertEqual(
        harness.controller.phase, .starting, "resuming requires fresh samples from both sources")
      try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
      await settle()
      XCTAssertEqual(harness.controller.phase, .capturing)
      XCTAssertTrue(harness.controller.canPause)
      microphone.pendingDrain = (harness.clock.now + AVAudioTime.hostTime(forSeconds: 1), 12288)
      system.pendingDrain = (harness.clock.now + AVAudioTime.hostTime(forSeconds: 1), 20480)
      harness.clock.advance(seconds: 1.01)
      await harness.controller.stop(pausing: true)

      XCTAssertEqual(harness.controller.phase, .paused)
      XCTAssertFalse(harness.controller.canPause)
      XCTAssertFalse(harness.controller.canStart)
      XCTAssertTrue(harness.controller.canResume)
      XCTAssertTrue(harness.controller.canStop)
      XCTAssertEqual(microphone.stopCount, 1)
      XCTAssertEqual(system.stopCount, 1)
      let paused = try harness.preparation.recorderDetail(sessionId: sessionId)
      XCTAssertEqual(paused.lifecycle, .paused)
      XCTAssertEqual(paused.capturedNanoseconds, Int64(cycle + 1) * 1_010_000_000)
      for path in harness.controller.savedPaths {
        sealedBytes[path] = try Data(contentsOf: URL(fileURLWithPath: path))
      }
      harness.clock.advance(seconds: 600)
      XCTAssertEqual(
        try harness.preparation.recorderDetail(sessionId: sessionId).capturedNanoseconds,
        paused.capturedNanoseconds)
      XCTAssertEqual(harness.controller.statusText, "Paused")
      if cycle == 0 { await harness.controller.start(resuming: true) }
    }

    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    XCTAssertTrue(harness.controller.canStart)
    XCTAssertEqual(harness.captures.microphones.count, 2)
    XCTAssertEqual(harness.captures.systems.count, 2)
    for (path, bytes) in sealedBytes {
      XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes)
    }
    let sessionId = try XCTUnwrap(harness.captures.microphones.first).writer.authorization.sessionId
    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(plan.count, 4)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    for segment in plan {
      XCTAssertEqual(segment.sampleCount, 48_480)
      XCTAssertEqual(segment.startNanoseconds, Int64(segment.sequence) * 1_010_000_000)
      XCTAssertEqual(segment.gapNanoseconds, 0)
    }
    let reader = try TimelinePCMReader(segments: plan)
    defer { reader.close() }
    var frame: Int64 = 0
    while let buffer = try reader.read(maximumFrames: 4096) {
      for index in 0..<Int(buffer.frameLength) {
        let expected: Float = (frame + Int64(index)) % 48_480 < 48_000 ? 0.375 : 0.5
        XCTAssertEqual(buffer.floatChannelData![0][index], expected, accuracy: 0.0001)
      }
      frame += Int64(buffer.frameLength)
    }
    XCTAssertEqual(
      frame, 96_960, "idle time adds no playback silence and drained samples appear exactly once")
  }

  func testDeniedResumeKeepsPausedSessionAndAllowsExplicitRetry() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    try await harness.captureAndPause()
    let paths = harness.controller.savedPaths
    let sessionId = try XCTUnwrap(harness.captures.microphones.first).writer.authorization.sessionId
    harness.permission.currentState = .denied
    await harness.controller.start(resuming: true)
    XCTAssertEqual(harness.controller.phase, .paused)
    XCTAssertEqual(harness.controller.savedPaths, paths)
    XCTAssertEqual(harness.captures.microphones.count, 1)
    XCTAssertEqual(try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .paused)
    XCTAssertFalse(
      try harness.preparation.recorderDetail(sessionId: sessionId).events.contains {
        $0.kind == .captureResumed
      })
    harness.permission.currentState = .authorized
    harness.clock.advance(seconds: 600)
    await harness.controller.start(resuming: true)
    try await harness.capture()
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    _ = try harness.preparation.recoverPlayableSessions()
    XCTAssertEqual(try harness.preparation.playbackTimeline(sessionId: sessionId).count, 4)
  }

  func testSystemSleepPausesThroughTheSealedPathAndWakeNeverResumes() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    let sessionId = try XCTUnwrap(harness.captures.microphones.first).writer.authorization.sessionId

    await harness.controller.systemWillSleep()
    XCTAssertEqual(harness.controller.phase, .paused)
    XCTAssertTrue(harness.controller.canResume)
    XCTAssertEqual(try XCTUnwrap(harness.captures.microphones.last).stopCount, 1)
    XCTAssertEqual(try XCTUnwrap(harness.captures.systems.last).stopCount, 1)
    XCTAssertTrue(harness.controller.errorMessage?.contains("went to sleep") == true)

    harness.clock.advance(seconds: 600)
    harness.controller.systemDidWake()
    XCTAssertEqual(harness.controller.phase, .paused, "wake never resumes capture")
    let kinds = try harness.preparation.recorderDetail(sessionId: sessionId).events.map(
      \.kind.description)
    XCTAssertEqual(
      kinds.filter { $0.hasPrefix("system_") }, ["system_sleep_observed", "system_wake_observed"])
    XCTAssertLessThan(
      try XCTUnwrap(kinds.firstIndex(of: "system_sleep_observed")),
      try XCTUnwrap(kinds.firstIndex(of: "capture_paused")))
    XCTAssertEqual(harness.controller.recorderDetail?.events.last?.kind, .systemWakeObserved)

    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
  }

  func testPauseDrainsAcrossThirtySecondRotation() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    for source in [microphone, system] {
      try source.emit(frames: 1_439_760, hostTime: harness.clock.now, value: 8192)
      source.pendingDrain = (harness.clock.now + AVAudioTime.hostTime(forSeconds: 29.995), 8192)
    }
    for _ in 0..<30 { await Task.yield() }
    XCTAssertEqual(harness.controller.phase, .capturing)
    harness.clock.advance(seconds: 30.005)
    await harness.controller.stop(pausing: true)
    XCTAssertEqual(harness.controller.phase, .paused)
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    let sessionId = microphone.writer.authorization.sessionId
    _ = try harness.preparation.recoverPlayableSessions()
    let plan = try harness.preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(plan.count, 4)
    XCTAssertEqual(plan.filter { $0.sequence == 0 }.map(\.sampleCount), [1_440_000, 1_440_000])
    XCTAssertEqual(plan.filter { $0.sequence == 1 }.map(\.sampleCount), [240, 240])
    XCTAssertTrue(plan.allSatisfy { $0.gapNanoseconds == 0 })
  }

  func testPauseDrainFailureIsInterruptedAndSourceAudioRemainsRecoverable() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = system.writer.authorization.sessionId
    system.failStop = true
    await harness.controller.stop(pausing: true)
    XCTAssertEqual(harness.controller.phase, .failed)
    XCTAssertFalse(harness.controller.canResume)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .interrupted)
    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    XCTAssertEqual(try reopened.playbackTimeline(sessionId: sessionId).count, 2)
  }

  func testResumeStartupFailurePreservesPreviouslySealedAudio() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    try await harness.captureAndPause()
    let sessionId = try XCTUnwrap(harness.captures.microphones.first).writer.authorization.sessionId
    let bytes = try harness.controller.savedPaths.map {
      try Data(contentsOf: URL(fileURLWithPath: $0))
    }
    let paths = harness.controller.savedPaths
    harness.captures.failNextSystemStart = true
    harness.clock.advance(seconds: 600)
    await harness.controller.start(resuming: true)
    XCTAssertEqual(harness.controller.phase, .failed)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .interrupted)
    for (path, expected) in zip(paths, bytes) {
      XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), expected)
    }
    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    XCTAssertEqual(try reopened.playbackTimeline(sessionId: sessionId).count, 2)
  }

  /// F1: the adapter binds its identity when capture starts, but every 30 s
  /// rotation advances the segment generation. Route loss reported after the
  /// first rotation must still degrade the microphone instead of being dropped.
  func testRouteInterruptionAfterRotationDegradesMicrophoneCapture() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    let boundIdentity = MicrophoneCaptureIdentity(authorization: microphone.writer.authorization)
    try await harness.capture()
    try microphone.emit(frames: 1_440_000, hostTime: harness.clock.now, value: 8192)
    XCTAssertEqual(
      microphone.writer.authorization.writerGeneration, boundIdentity.writerGeneration + 1,
      "the microphone rotated into its second segment")
    harness.clock.advance(seconds: 30)

    microphone.observe(.routeInterrupted, identity: boundIdentity, sequence: 1)
    await settle()

    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(harness.controller.microphoneSourceHealth?.event, .routeInterrupted)
    XCTAssertEqual(harness.controller.failureCode, "capture-route-interrupted")
    XCTAssertEqual(harness.controller.statusText, "Recording continues with remaining audio")
    XCTAssertTrue(
      harness.controller.recorderDetail?.events.contains { $0.kind == .sourceFailed } == true,
      "the durable failure must reach the native recorder event list")
    XCTAssertEqual(harness.telemetry.snapshot().map(\.observation.event), [.routeInterrupted])
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(system.stopCount, 0)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .recording)

    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .readyForReview)
    _ = try harness.preparation.recoverPlayableSessions()
    let plan = try harness.preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(plan.count, 3, "two sealed microphone segments and one system segment")
    XCTAssertEqual(plan.filter { $0.sequence == 1 }.map(\.sampleCount), [48_000])
  }

  /// F5: after degraded continuation the failed source leaves the required
  /// set. Resume authorizes only the continuing source and stop finalizes.
  func testResumeAfterSourceFailureContinuesOnTheRemainingSource() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    try await harness.capture()

    system.fail(.streamStopped)
    await settle()
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(harness.controller.statusText, "Recording continues with remaining audio")
    XCTAssertEqual(system.stopCount, 1)

    await harness.controller.stop(pausing: true)
    XCTAssertEqual(harness.controller.phase, .paused)
    XCTAssertEqual(microphone.stopCount, 1)
    harness.clock.advance(seconds: 600)

    await harness.controller.start(resuming: true)
    XCTAssertEqual(harness.controller.phase, .starting, harness.controller.errorMessage ?? "")
    XCTAssertEqual(harness.captures.systems.count, 1, "the failed source is not restarted")
    XCTAssertEqual(harness.captures.microphones.count, 2)
    let resumedMicrophone = try XCTUnwrap(harness.captures.microphones.last)
    try resumedMicrophone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    await settle()
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(harness.controller.statusText, "Recording continues with remaining audio")
    harness.clock.advance(seconds: 1)

    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .readyForReview)
    _ = try harness.preparation.recoverPlayableSessions()
    let plan = try harness.preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(plan.count, 3, "one system segment plus two microphone segments")
  }

  /// N1 (F11's stated scenario): a first sample followed at once by a
  /// host-time gap rotates segment 0 before the main-actor first-sample task
  /// runs. Startup must still succeed with the receipt on the right segment.
  func testEarlyRotationBeforeRecordingConfirmationStillStartsCapture() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    let start = harness.clock.now
    try microphone.emit(frames: 480, hostTime: start, value: 8192)
    // Before the controller's task can replay the receipt, a gap forces a rotation.
    try microphone.emit(
      frames: 480, hostTime: start + AVAudioTime.hostTime(forSeconds: 2), value: 8192)
    XCTAssertEqual(microphone.writer.authorization.writerGeneration, 2)
    try system.emit(frames: 480, hostTime: start, value: 16384)
    await settle()
    XCTAssertEqual(harness.controller.phase, .capturing, harness.controller.errorMessage ?? "")
    harness.clock.advance(seconds: 3)
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .readyForReview)
    _ = try harness.preparation.recoverPlayableSessions()
    let plan = try harness.preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(plan.count, 3, "two microphone segments around the gap plus one system segment")
    XCTAssertEqual(plan.filter { $0.sequence == 1 }.map(\.gapNanoseconds), [1_990_000_000])
  }

  /// F6: a resume that fails its storage-reserve preflight must return to Paused
  /// with Resume and Stop available and an explanation, and Rust must stay paused.
  func testResumeBelowStorageReserveReturnsToPausedWithControls() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    try await harness.captureAndPause()
    let sessionId = try XCTUnwrap(harness.captures.microphones.first).writer.authorization.sessionId
    let paths = harness.controller.savedPaths
    XCTAssertEqual(try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .paused)

    // Free space falls below the reserve before the resume attempt.
    harness.storage.set(64 * 1024 * 1024)
    harness.clock.advance(seconds: 600)
    await harness.controller.start(resuming: true)

    XCTAssertEqual(harness.controller.phase, .paused)
    XCTAssertTrue(harness.controller.canResume)
    XCTAssertTrue(harness.controller.canStop)
    XCTAssertFalse(harness.controller.canStart)
    XCTAssertEqual(harness.controller.savedPaths, paths)
    XCTAssertTrue(
      harness.controller.errorMessage?.contains("Not enough free space") == true,
      harness.controller.errorMessage ?? "no message")
    XCTAssertEqual(harness.captures.microphones.count, 1, "no new span started")
    XCTAssertEqual(try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .paused)
    XCTAssertFalse(
      try harness.preparation.recorderDetail(sessionId: sessionId).events.contains {
        $0.kind == .captureResumed
      })

    // With space restored, the explicit retry resumes and finalizes.
    harness.storage.set(nil)
    await harness.controller.start(resuming: true)
    try await harness.capture()
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .readyForReview)
    _ = try harness.preparation.recoverPlayableSessions()
    XCTAssertEqual(try harness.preparation.playbackTimeline(sessionId: sessionId).count, 4)
  }

  /// A warning observation stays on the live surface while capture continues.
  /// Crossing the reserve still stops and explains that stop.
  func testStorageWarningIsVisibleWhileCaptureContinues() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    harness.storage.set(4 * 1024 * 1024 * 1024)
    await harness.controller.start()
    try await harness.capture()
    let sessionId = try XCTUnwrap(harness.captures.microphones.last).writer.authorization
      .sessionId
    XCTAssertNil(harness.controller.storagePressureNotice)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).storageLevel, .normal)

    harness.storage.set(768 * 1024 * 1024)
    await harness.controller.checkStorage()
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertEqual(harness.controller.recorderDetail?.storageLevel, .warning)
    let notice = try XCTUnwrap(harness.controller.storagePressureNotice)
    XCTAssertTrue(notice.contains("Storage is low"))
    XCTAssertTrue(notice.contains("Recording continues"))
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        NativeRuntimeLibrarySnapshot(currentSession: nil, savedSessions: [])
      },
      announce: { _ in },
      startsPolling: false
    )
    let live = CompactLiveView(store: store, liveRecording: harness.controller)
    XCTAssertEqual(live.storagePressureNotice, notice)
    XCTAssertTrue(live.accessibilityStatus.contains(notice))

    await harness.controller.checkStorage()
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(harness.controller.storagePressureNotice, notice)

    harness.storage.set(4 * 1024 * 1024 * 1024)
    await harness.controller.checkStorage()
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(harness.controller.recorderDetail?.storageLevel, .normal)
    XCTAssertNil(harness.controller.storagePressureNotice)

    harness.storage.set(64 * 1024 * 1024)
    await harness.controller.checkStorage()
    XCTAssertEqual(harness.controller.phase, .saved)
    XCTAssertNil(harness.controller.storagePressureNotice)
    XCTAssertEqual(
      harness.controller.errorMessage,
      "Recording stopped at the storage reserve. Existing audio is preserved.")
    let detail = try harness.preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.storageLevel, .critical)
    XCTAssertEqual(
      detail.events.filter { $0.kind == .storageObserved }.map(\.label),
      ["normal", "warning", "normal", "critical"])
  }

  /// A storage warning leaves capture running. Stop then runs the shipped mixdown.
  /// The verified stereo file is added beside the source tracks, which stay intact.
  func testStorageWarningThenStopKeepsSourcesAndValidatesTheStereoMix() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    harness.storage.set(4 * 1024 * 1024 * 1024)
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    let microphonePath = microphone.writer.authorization.absolutePath
    let systemPath = system.writer.authorization.absolutePath

    harness.storage.set(768 * 1024 * 1024)
    await harness.controller.checkStorage()
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertEqual(harness.controller.recorderDetail?.storageLevel, .warning)
    let notice = try XCTUnwrap(harness.controller.storagePressureNotice)
    XCTAssertTrue(notice.contains("Storage is low"))
    XCTAssertTrue(notice.contains("Recording continues"))
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        NativeRuntimeLibrarySnapshot(currentSession: nil, savedSessions: [])
      },
      announce: { _ in },
      startsPolling: false
    )
    let live = CompactLiveView(store: store, liveRecording: harness.controller)
    XCTAssertEqual(live.storagePressureNotice, notice)

    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertNil(harness.controller.storagePressureNotice)
    XCTAssertEqual(harness.controller.lastSavedSessionId, sessionId)
    let microphoneBytes = try Self.byteCount(microphonePath)
    let systemBytes = try Self.byteCount(systemPath)
    XCTAssertGreaterThan(microphoneBytes, 0)
    XCTAssertGreaterThan(systemBytes, 0)

    var settled = false
    for _ in 0..<1_000 {
      let status = harness.controller.mixdownStatus
      if status == RecorderSavedNote.mixed
        || status == RecorderSavedNote.mixUnavailable
      {
        settled = true
        break
      }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(settled, "mixdown did not finish: \(harness.controller.mixdownStatus ?? "nil")")
    XCTAssertEqual(
      harness.controller.mixdownStatus, RecorderSavedNote.mixed)
    XCTAssertEqual(harness.controller.statusText, RecorderSavedNote.mixed)

    let mix = try XCTUnwrap(try harness.preparation.validatedMixdown(sessionId: sessionId))
    XCTAssertEqual(mix.sessionId, sessionId)
    XCTAssertEqual(mix.digestSha256.count, 64)
    XCTAssertTrue(mix.digestSha256.allSatisfy(\.isHexDigit))
    XCTAssertFalse(mix.sourceDigestSha256.isEmpty)
    XCTAssertGreaterThan(mix.byteLength, 32)
    XCTAssertGreaterThan(mix.decodedFrameCount, 0)
    let frameDifference =
      mix.decodedFrameCount > mix.expectedFrameCount
      ? mix.decodedFrameCount - mix.expectedFrameCount
      : mix.expectedFrameCount - mix.decodedFrameCount
    XCTAssertLessThanOrEqual(frameDifference, 1_024)
    let mixURL =
      harness.root
      .appendingPathComponent("Sessions", isDirectory: true)
      .appendingPathComponent(sessionId, isDirectory: true)
      .appendingPathComponent(mix.relativePath)
    XCTAssertNotEqual(mixURL.path, microphonePath)
    XCTAssertNotEqual(mixURL.path, systemPath)
    let decoded = try AVAudioFile(forReading: mixURL)
    XCTAssertEqual(decoded.fileFormat.channelCount, 2)
    XCTAssertEqual(decoded.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
    XCTAssertGreaterThan(decoded.length, 0)

    XCTAssertEqual(try Self.byteCount(microphonePath), microphoneBytes)
    XCTAssertEqual(try Self.byteCount(systemPath), systemBytes)
    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    XCTAssertEqual(
      try reopened.validatedMixdown(sessionId: sessionId)?.digestSha256, mix.digestSha256)
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertTrue(plan.allSatisfy { $0.sampleCount > 0 })
    let detail = try reopened.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    XCTAssertEqual(detail.storageLevel, .warning)
    XCTAssertEqual(
      detail.events.filter { $0.kind == .storageObserved }.map(\.label),
      ["normal", "warning"])
  }

  /// A marker taken during capture remains after a storage warning, and stop
  /// still validates the stereo mix without changing the source tracks.
  func testStorageWarningKeepsTheDurableMarkerAndValidatesTheStereoMix() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    harness.storage.set(4 * 1024 * 1024 * 1024)
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    let microphonePath = microphone.writer.authorization.absolutePath
    let systemPath = system.writer.authorization.absolutePath

    harness.controller.addMarker(label: "Boundary")
    XCTAssertNil(harness.controller.errorMessage)
    let liveMarker = try XCTUnwrap(
      harness.controller.recorderDetail?.events.last { $0.kind == .markerAdded })
    XCTAssertEqual(liveMarker.label, "Boundary")
    XCTAssertGreaterThan(liveMarker.sessionNanoseconds, 0)

    harness.storage.set(768 * 1024 * 1024)
    await harness.controller.checkStorage()
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(harness.controller.recorderDetail?.storageLevel, .warning)
    XCTAssertEqual(
      harness.controller.recorderDetail?.events.last { $0.kind == .markerAdded }?.label,
      "Boundary")
    let microphoneBytes = try Self.byteCount(microphonePath)
    let systemBytes = try Self.byteCount(systemPath)
    XCTAssertGreaterThan(microphoneBytes, 0)
    XCTAssertGreaterThan(systemBytes, 0)

    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved, harness.controller.errorMessage ?? "")
    var settled = false
    for _ in 0..<1_000 {
      if harness.controller.mixdownStatus == RecorderSavedNote.mixed {
        settled = true
        break
      }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(settled, "mixdown did not finish: \(harness.controller.mixdownStatus ?? "nil")")

    let mix = try XCTUnwrap(try harness.preparation.validatedMixdown(sessionId: sessionId))
    XCTAssertEqual(mix.digestSha256.count, 64)
    XCTAssertGreaterThan(mix.decodedFrameCount, 0)
    let mixURL =
      harness.root
      .appendingPathComponent("Sessions", isDirectory: true)
      .appendingPathComponent(sessionId, isDirectory: true)
      .appendingPathComponent(mix.relativePath)
    let decoded = try AVAudioFile(forReading: mixURL)
    XCTAssertEqual(decoded.fileFormat.channelCount, 2)
    XCTAssertEqual(decoded.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
    XCTAssertEqual(try Self.byteCount(microphonePath), microphoneBytes)
    XCTAssertEqual(try Self.byteCount(systemPath), systemBytes)

    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    let detail = try reopened.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    XCTAssertEqual(detail.storageLevel, .warning)
    XCTAssertEqual(
      detail.events.filter { $0.kind == .markerAdded }.map(\.label), ["Boundary"])
    XCTAssertEqual(
      try reopened.validatedMixdown(sessionId: sessionId)?.digestSha256, mix.digestSha256)
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertTrue(plan.allSatisfy { $0.sampleCount > 0 })
  }

  /// A real CAF write on a dedicated full volume journals critical storage
  /// before recovery, and the source audio already written stays in place.
  func testFullVolumeWriteJournalsCriticalStorageAndKeepsSourceAudio() async throws {
    let volume = try DedicatedExhaustionVolume()
    defer { volume.close() }
    let harness = try PauseHarness(managedRoot: volume.mediaRoot)
    defer { harness.removeFiles() }
    // The 96 MiB image is below the reserve, so start uses an injected reading.
    // The later write and the failure observation use the mounted volume itself.
    harness.storage.set(2 * 1024 * 1024 * 1024)
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let sessionId = microphone.writer.authorization.sessionId
    let microphonePath = microphone.writer.authorization.absolutePath
    let systemPath = try XCTUnwrap(harness.captures.systems.last).writer.authorization.absolutePath
    let microphoneBytes = try Self.byteCount(microphonePath)
    let systemBytes = try Self.byteCount(systemPath)
    XCTAssertGreaterThan(microphoneBytes, 0)
    XCTAssertGreaterThan(systemBytes, 0)

    try volume.fillUntilNoSpaceRemains()
    harness.storage.set(nil)
    let available = try RecorderStorage.availableBytes(at: volume.volume.path)
    XCTAssertLessThan(available, 512 * 1024 * 1024)
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    var terminal = false
    for _ in 0..<1_000 {
      let phase = harness.controller.phase
      if (phase == .saved || phase == .failed), harness.controller.errorMessage != nil {
        terminal = true
        break
      }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(
      terminal,
      "phase \(harness.controller.phase.rawValue) message \(harness.controller.errorMessage ?? "nil")"
    )
    XCTAssertEqual(
      harness.controller.errorMessage,
      "Recording stopped because storage reached its reserve. Existing audio was preserved.")
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: harness.root.appendingPathComponent(".capture-journal-reserve-v1").path))
    XCTAssertGreaterThanOrEqual(try Self.byteCount(microphonePath), microphoneBytes)
    XCTAssertEqual(try Self.byteCount(systemPath), systemBytes)

    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    let detail = try reopened.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.storageLevel, .critical)
    XCTAssertEqual(
      detail.events.filter { $0.kind == .storageObserved }.map(\.label).last, "critical")
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertTrue(plan.allSatisfy { $0.sampleCount > 0 })
    XCTAssertGreaterThanOrEqual(try Self.byteCount(microphonePath), microphoneBytes)
    XCTAssertEqual(try Self.byteCount(systemPath), systemBytes)
  }

  /// Segment rotation reads the real volume, not the injected probe. Below the
  /// reserve it journals critical storage and refuses the successor. The first
  /// segment stays in place.
  func testSegmentRotationBelowTheReserveRefusesTheSuccessorAndKeepsAudio() async throws {
    let volume = try DedicatedExhaustionVolume()
    defer { volume.close() }
    let harness = try PauseHarness(managedRoot: volume.mediaRoot)
    defer { harness.removeFiles() }
    harness.storage.set(2 * 1024 * 1024 * 1024)
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let sessionId = microphone.writer.authorization.sessionId
    let microphonePath = microphone.writer.authorization.absolutePath
    let systemPath = try XCTUnwrap(harness.captures.systems.last).writer.authorization.absolutePath
    let microphoneBytes = try Self.byteCount(microphonePath)
    let systemBytes = try Self.byteCount(systemPath)
    let generation = microphone.writer.authorization.writerGeneration
    XCTAssertGreaterThan(microphoneBytes, 0)
    XCTAssertGreaterThan(systemBytes, 0)
    XCTAssertEqual(generation, 1)

    harness.storage.set(nil)
    let available = try RecorderStorage.availableBytes(at: volume.volume.path)
    XCTAssertLessThan(available, 512 * 1024 * 1024)
    harness.clock.advance(seconds: 2)
    try microphone.emit(frames: 480, hostTime: harness.clock.now, value: 4096)
    var terminal = false
    for _ in 0..<1_000 {
      let phase = harness.controller.phase
      if (phase == .saved || phase == .failed), harness.controller.errorMessage != nil {
        terminal = true
        break
      }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(
      terminal,
      "phase \(harness.controller.phase.rawValue) message \(harness.controller.errorMessage ?? "nil")"
    )
    XCTAssertEqual(
      harness.controller.errorMessage,
      "Recording stopped because storage reached its reserve. Existing audio was preserved.")
    XCTAssertEqual(microphone.writer.authorization.writerGeneration, generation)
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: harness.root.appendingPathComponent(".capture-journal-reserve-v1").path))
    XCTAssertGreaterThanOrEqual(try Self.byteCount(microphonePath), microphoneBytes)
    XCTAssertGreaterThanOrEqual(try Self.byteCount(systemPath), systemBytes)

    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    let detail = try reopened.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.storageLevel, .critical)
    XCTAssertEqual(
      detail.events.filter { $0.kind == .storageObserved }.map(\.label).last, "critical")
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(plan.count, 2, "rotation must not open a successor segment")
    XCTAssertTrue(plan.allSatisfy { $0.sampleCount > 0 })
    XCTAssertEqual(microphone.writer.authorization.writerGeneration, generation)
  }

  func testSelectedApplicationExitDuringStartupPreservesAnyAvailableAudio() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    harness.controller.selectCaptureSource(
      RecorderCaptureSelection(
        kind: .applicationAudio, identity: "com.example.call:4242", name: "Proof App",
        filter: nil, processId: 4242))
    await harness.controller.start()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let sessionId = microphone.writer.authorization.sessionId
    try microphone.emit(frames: 2_048, hostTime: harness.clock.now, value: 4_096)
    await settle()
    XCTAssertEqual(harness.controller.phase, .starting)
    await harness.controller.selectedApplicationExited(processId: 4243)
    XCTAssertEqual(harness.controller.phase, .starting)

    await harness.controller.selectedApplicationExited(processId: 4242)

    XCTAssertEqual(harness.controller.phase, .failed)
    XCTAssertEqual(harness.controller.failureCode, "application-exited")
    XCTAssertTrue(harness.controller.canStart)
    XCTAssertEqual(try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .interrupted)
    XCTAssertGreaterThan(try Self.byteCount(microphone.writer.authorization.absolutePath), 0)
  }

  /// An unrelated process exit leaves capture alone. The selected application's
  /// exit seals that source, journals the failure, and keeps the microphone.
  func testSelectedApplicationExitKeepsTheMicrophoneAndRejectsAnotherProcess() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    harness.controller.selectCaptureSource(
      RecorderCaptureSelection(
        kind: .applicationAudio, identity: "com.example.call:4242", name: "Proof App",
        filter: nil, processId: 4242))
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let application = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    let microphonePath = microphone.writer.authorization.absolutePath
    let microphoneBytes = try Self.byteCount(microphonePath)
    XCTAssertGreaterThan(microphoneBytes, 0)
    XCTAssertEqual(harness.controller.captureSelection.processId, 4242)

    await harness.controller.selectedApplicationExited(processId: 4243)
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertEqual(application.stopCount, 0)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertFalse(
      harness.controller.recorderDetail?.events.contains { $0.kind == .sourceFailed } == true)

    await harness.controller.selectedApplicationExited(processId: 4242)
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(
      harness.controller.errorMessage,
      "Selected application audio stopped. Remaining audio is still recording. The selected application exited."
    )
    XCTAssertEqual(harness.controller.failureCode, "application-exited")
    XCTAssertEqual(application.stopCount, 1)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .recording)
    XCTAssertTrue(
      try harness.preparation.recorderDetail(sessionId: sessionId).events.contains {
        $0.kind == .sourceFailed
      })

    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 4096)
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    XCTAssertGreaterThanOrEqual(try Self.byteCount(microphonePath), microphoneBytes)
    _ = try harness.preparation.recoverPlayableSessions()
    let plan = try harness.preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertTrue(plan.allSatisfy { $0.sampleCount > 0 })
  }

  /// A microphone writer failure during capture seals that source, keeps system
  /// audio recording, and leaves both tracks playable after stop.
  func testMicrophoneWriterFailureKeepsSystemAudioAndTheSealedMicrophone() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    let microphonePath = microphone.writer.authorization.absolutePath
    let microphoneBytes = try Self.byteCount(microphonePath)
    XCTAssertGreaterThan(microphoneBytes, 0)
    XCTAssertGreaterThan(try Self.byteCount(system.writer.authorization.absolutePath), 0)

    microphone.failMicrophone(.writerFailed)
    await settle()

    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(
      harness.controller.errorMessage,
      "The microphone stopped. System audio is still recording.")
    XCTAssertEqual(harness.controller.failureCode, "capture-writerFailed")
    XCTAssertTrue(harness.controller.showsReconnect)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(system.stopCount, 0)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .recording)
    XCTAssertTrue(
      try harness.preparation.recorderDetail(sessionId: sessionId).events.contains {
        $0.kind == .sourceFailed
      })
    XCTAssertGreaterThanOrEqual(try Self.byteCount(microphonePath), microphoneBytes)

    harness.clock.advance(seconds: 1)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved, harness.controller.errorMessage ?? "")
    XCTAssertGreaterThanOrEqual(try Self.byteCount(microphonePath), microphoneBytes)

    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    let detail = try reopened.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    XCTAssertTrue(detail.events.contains { $0.kind == .sourceFailed })
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertTrue(plan.allSatisfy { $0.sampleCount > 0 })
  }

  /// An application-audio stream stop seals that source and keeps the microphone.
  /// A later process exit does not interrupt the recording again.
  func testApplicationAudioStreamStopKeepsTheMicrophone() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    harness.controller.selectCaptureSource(
      RecorderCaptureSelection(
        kind: .applicationAudio, identity: "com.example.call:4242", name: "Proof App",
        filter: nil, processId: 4242))
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let application = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    let microphonePath = microphone.writer.authorization.absolutePath
    let applicationPath = application.writer.authorization.absolutePath
    let microphoneBytes = try Self.byteCount(microphonePath)
    let applicationBytes = try Self.byteCount(applicationPath)
    XCTAssertGreaterThan(microphoneBytes, 0)
    XCTAssertGreaterThan(applicationBytes, 0)
    XCTAssertEqual(harness.controller.captureSelection.kind, .applicationAudio)

    application.fail(.streamStopped)
    await settle()

    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(
      harness.controller.errorMessage,
      "Selected application audio stopped. Remaining audio is still recording. streamStopped")
    XCTAssertEqual(harness.controller.failureCode, "system-audio-streamStopped")
    XCTAssertEqual(harness.controller.statusText, "Recording continues with remaining audio")
    XCTAssertFalse(harness.controller.showsReconnect)
    XCTAssertEqual(application.stopCount, 1)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .recording)
    XCTAssertTrue(
      try harness.preparation.recorderDetail(sessionId: sessionId).events.contains {
        $0.kind == .sourceFailed && $0.label == "Proof App"
      })
    XCTAssertGreaterThanOrEqual(try Self.byteCount(applicationPath), applicationBytes)

    await harness.controller.selectedApplicationExited(processId: 4242)
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(harness.controller.failureCode, "system-audio-streamStopped")
    XCTAssertEqual(application.stopCount, 1)
    XCTAssertEqual(microphone.stopCount, 0)

    harness.clock.advance(seconds: 1)
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 4096)
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved, harness.controller.errorMessage ?? "")
    XCTAssertGreaterThanOrEqual(try Self.byteCount(microphonePath), microphoneBytes)
    XCTAssertGreaterThanOrEqual(try Self.byteCount(applicationPath), applicationBytes)

    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    let detail = try reopened.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    XCTAssertTrue(detail.events.contains { $0.kind == .sourceFailed && $0.label == "Proof App" })
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertTrue(plan.allSatisfy { $0.sampleCount > 0 })
  }

  /// A system-audio writer failure during capture names that source, keeps the
  /// microphone recording, and leaves the sealed system track shorter.
  func testSystemAudioWriterFailureNamesTheStoppedSourceAndKeepsTheMicrophone() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    let microphonePath = microphone.writer.authorization.absolutePath
    let systemPath = system.writer.authorization.absolutePath
    XCTAssertGreaterThan(try Self.byteCount(microphonePath), 0)
    XCTAssertGreaterThan(try Self.byteCount(systemPath), 0)

    system.fail(.writerFailed)
    await settle()

    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(
      harness.controller.errorMessage,
      "Mac system audio stopped. Remaining audio is still recording. writerFailed")
    XCTAssertEqual(harness.controller.statusText, "Recording continues with remaining audio")
    XCTAssertEqual(harness.controller.failureCode, "system-audio-writerFailed")
    XCTAssertFalse(harness.controller.showsReconnect)
    XCTAssertFalse(harness.controller.isMicrophoneRetired)
    XCTAssertEqual(system.stopCount, 1)
    XCTAssertEqual(microphone.stopCount, 0)
    let loss = try XCTUnwrap(
      try harness.preparation.recorderDetail(sessionId: sessionId).events.first {
        $0.kind == .sourceFailed
      })
    XCTAssertEqual(loss.label, "Mac system audio")
    XCTAssertGreaterThan(loss.sessionNanoseconds, 0)
    let systemBytes = try Self.byteCount(systemPath)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .recording)

    harness.clock.advance(seconds: 1)
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 4096)
    let lossAfterMoreMicrophone = try XCTUnwrap(
      try harness.preparation.recorderDetail(sessionId: sessionId).events.first {
        $0.kind == .sourceFailed
      })
    XCTAssertEqual(lossAfterMoreMicrophone.sessionNanoseconds, loss.sessionNanoseconds)
    XCTAssertEqual(lossAfterMoreMicrophone.label, loss.label)
    XCTAssertEqual(try Self.byteCount(systemPath), systemBytes)
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(microphone.stopCount, 0)

    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved, harness.controller.errorMessage ?? "")
    XCTAssertEqual(try Self.byteCount(systemPath), systemBytes)
    XCTAssertGreaterThan(try Self.byteCount(microphonePath), 0)

    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    let detail = try reopened.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    let savedLoss = try XCTUnwrap(detail.events.first { $0.kind == .sourceFailed })
    XCTAssertEqual(savedLoss.label, "Mac system audio")
    XCTAssertEqual(savedLoss.sessionNanoseconds, loss.sessionNanoseconds)
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    let covered = { (track: String) -> UInt64 in
      plan.filter { $0.trackId == track }.reduce(UInt64(0)) { $0 + $1.sampleCount }
    }
    let failedSamples = covered(system.writer.authorization.trackId)
    let continuedSamples = covered(microphone.writer.authorization.trackId)
    XCTAssertGreaterThan(continuedSamples, failedSamples)
    XCTAssertGreaterThan(failedSamples, 0)
    XCTAssertEqual(try Self.byteCount(systemPath), systemBytes)
  }

  /// A denied microphone permission never opens a recording. The message names
  /// the microphone and System Settings, and a later grant can start capture.
  func testDeniedMicrophonePermissionNamesTheBlockAndAllowsRetry() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    harness.permission.currentState = .denied

    await harness.controller.start()

    XCTAssertEqual(harness.controller.phase, .failed)
    XCTAssertFalse(harness.controller.isCapturing)
    XCTAssertEqual(harness.controller.failureCode, "permission-denied")
    XCTAssertEqual(
      harness.controller.errorMessage,
      "Microphone access is denied. Enable it in System Settings.")
    XCTAssertEqual(harness.controller.statusText, "Couldn't record")
    XCTAssertFalse(harness.controller.statusText.hasPrefix("Recording "))
    XCTAssertTrue(harness.controller.canStart)
    XCTAssertEqual(harness.captures.microphones.count, 0)
    XCTAssertEqual(harness.captures.systems.count, 0)
    XCTAssertNil(try harness.preparation.runtimeLibrarySnapshot().currentSession)

    harness.permission.currentState = .authorized
    await harness.controller.start()
    try await harness.capture()
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertNil(harness.controller.failureCode)
    XCTAssertEqual(harness.controller.statusText, "Recording microphone + system audio")
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved, harness.controller.errorMessage ?? "")
  }

  /// Screen-capture permission loss during recording names Mac system audio,
  /// keeps the microphone, and does not open a replacement source.
  func testSystemAudioPermissionWithdrawalNamesTheSourceAndKeepsTheMicrophone() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    let microphonePath = microphone.writer.authorization.absolutePath
    let systemPath = system.writer.authorization.absolutePath
    XCTAssertGreaterThan(try Self.byteCount(microphonePath), 0)
    XCTAssertGreaterThan(try Self.byteCount(systemPath), 0)
    XCTAssertEqual(harness.controller.captureSelection.kind, .systemAudio)

    system.fail(.permissionDenied)
    await settle()

    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(
      harness.controller.errorMessage,
      "Mac system audio permission was withdrawn. Remaining audio is still recording.")
    XCTAssertEqual(harness.controller.statusText, "Recording continues with remaining audio")
    XCTAssertEqual(harness.controller.failureCode, "system-audio-permissionDenied")
    XCTAssertFalse(harness.controller.showsReconnect)
    XCTAssertFalse(harness.controller.isMicrophoneRetired)
    XCTAssertEqual(harness.controller.captureSelection.kind, .systemAudio)
    XCTAssertEqual(system.stopCount, 1)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(harness.captures.systems.count, 1)
    XCTAssertEqual(harness.captures.microphones.count, 1)
    let loss = try XCTUnwrap(
      try harness.preparation.recorderDetail(sessionId: sessionId).events.first {
        $0.kind == .sourceFailed
      })
    XCTAssertEqual(loss.label, "Mac system audio")
    XCTAssertGreaterThan(loss.sessionNanoseconds, 0)
    let systemBytes = try Self.byteCount(systemPath)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .recording)

    harness.clock.advance(seconds: 1)
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 4096)
    let lossAfterMoreMicrophone = try XCTUnwrap(
      try harness.preparation.recorderDetail(sessionId: sessionId).events.first {
        $0.kind == .sourceFailed
      })
    XCTAssertEqual(lossAfterMoreMicrophone.sessionNanoseconds, loss.sessionNanoseconds)
    XCTAssertEqual(lossAfterMoreMicrophone.label, loss.label)
    XCTAssertEqual(try Self.byteCount(systemPath), systemBytes)
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(harness.captures.systems.count, 1)

    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved, harness.controller.errorMessage ?? "")
    XCTAssertEqual(try Self.byteCount(systemPath), systemBytes)

    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    let detail = try reopened.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    let savedLoss = try XCTUnwrap(detail.events.first { $0.kind == .sourceFailed })
    XCTAssertEqual(savedLoss.label, "Mac system audio")
    XCTAssertEqual(savedLoss.sessionNanoseconds, loss.sessionNanoseconds)
    let journalURL = harness.root.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let records = try String(contentsOf: journalURL, encoding: .utf8).split(separator: "\n").map {
      try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
    let failures = records.filter { $0["event_kind"] as? String == "source_failed" }
    XCTAssertEqual(failures.count, 1)
    let payload = try XCTUnwrap(failures.first?["payload"] as? [String: Any])
    XCTAssertEqual(payload["reason"] as? String, "permission_revoked")
    XCTAssertEqual(payload["source_kind"] as? String, "system_audio")
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    let covered = { (track: String) -> UInt64 in
      plan.filter { $0.trackId == track }.reduce(UInt64(0)) { $0 + $1.sampleCount }
    }
    XCTAssertGreaterThan(
      covered(microphone.writer.authorization.trackId),
      covered(system.writer.authorization.trackId))
    XCTAssertGreaterThan(covered(system.writer.authorization.trackId), 0)
    XCTAssertEqual(try Self.byteCount(systemPath), systemBytes)
  }

  /// System audio fails through the live controller, then the controller is
  /// released without stop. Launch recovery discovers both tracks, keeps the
  /// failed source, and a second launch repeats that result.
  func testSourceLossThenForcedTerminationRecoversThroughLaunch() async throws {
    let abandoned = try await abandonRecordingAfterSystemAudioLoss()
    defer { try? FileManager.default.removeItem(at: abandoned.root) }
    let systemBytes = try Self.byteCount(abandoned.systemPath)
    let microphoneBytes = try Self.byteCount(abandoned.microphonePath)
    XCTAssertGreaterThan(systemBytes, 0)
    XCTAssertGreaterThan(microphoneBytes, 0)

    let first = RecoveredSessionController(managedRoot: abandoned.root)
    first.recoverOnLaunch()
    await first.waitForLaunchRecovery()
    XCTAssertEqual(first.phase, .available, first.errorMessage ?? "launch recovery failed")
    XCTAssertTrue(first.captureSafetyComplete)
    XCTAssertNil(first.errorMessage)
    XCTAssertTrue(
      first.recoveryFindings.contains {
        $0.sessionId == abandoned.sessionId && $0.disposition == .playableMediaRecovered
      })
    let recoveredMicrophone = first.sessions.filter { $0.sourceKind == .microphone }
    let recoveredSystem = first.sessions.filter { $0.sourceKind == .systemAudio }
    XCTAssertFalse(recoveredMicrophone.isEmpty)
    XCTAssertFalse(recoveredSystem.isEmpty)
    XCTAssertTrue(recoveredMicrophone.allSatisfy(\.mediaPreserved))
    XCTAssertTrue(recoveredSystem.allSatisfy(\.mediaPreserved))
    XCTAssertTrue(recoveredMicrophone.allSatisfy(\.readyForReview))
    XCTAssertTrue(recoveredSystem.allSatisfy(\.readyForReview))
    XCTAssertTrue(recoveredSystem.allSatisfy { $0.sourceDisplayName == "Mac system audio" })
    XCTAssertGreaterThan(
      recoveredMicrophone.reduce(UInt64(0)) { $0 + $1.sampleCount },
      recoveredSystem.reduce(UInt64(0)) { $0 + $1.sampleCount })
    XCTAssertEqual(try Self.byteCount(abandoned.systemPath), systemBytes)
    XCTAssertEqual(try Self.byteCount(abandoned.microphonePath), microphoneBytes)

    let loss = try recoveredSourceLoss(abandoned)
    XCTAssertEqual(loss.label, "Mac system audio")
    XCTAssertGreaterThan(loss.sessionNanoseconds, 0)
    XCTAssertEqual(loss.lifecycle, .readyForReview)
    XCTAssertEqual(loss.health, .degraded)

    let second = RecoveredSessionController(managedRoot: abandoned.root)
    second.recoverOnLaunch()
    await second.waitForLaunchRecovery()
    XCTAssertEqual(second.phase, .available, second.errorMessage ?? "second launch failed")
    XCTAssertEqual(
      second.sessions.map(\.segmentId).sorted(), first.sessions.map(\.segmentId).sorted())
    XCTAssertEqual(
      second.sessions.map(\.sampleCount).sorted(), first.sessions.map(\.sampleCount).sorted())
    let lossAfter = try recoveredSourceLoss(abandoned)
    XCTAssertEqual(lossAfter.label, loss.label)
    XCTAssertEqual(lossAfter.sessionNanoseconds, loss.sessionNanoseconds)
    XCTAssertEqual(lossAfter.failureCount, 1)
    XCTAssertEqual(try Self.byteCount(abandoned.systemPath), systemBytes)
    XCTAssertEqual(try Self.byteCount(abandoned.microphonePath), microphoneBytes)
  }

  private struct AbandonedCapture {
    let root: URL
    let sessionId: String
    let microphonePath: String
    let systemPath: String
  }

  private struct RecoveredSourceLoss {
    let label: String
    let sessionNanoseconds: Int64
    let lifecycle: NativeSessionLifecycle
    let health: NativeSessionHealth
    let failureCount: Int
  }

  private func abandonRecordingAfterSystemAudioLoss() async throws -> AbandonedCapture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    let harness = try PauseHarness(managedRoot: root)
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    system.fail(.writerFailed)
    await settle()
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(
      harness.controller.errorMessage,
      "Mac system audio stopped. Remaining audio is still recording. writerFailed")
    XCTAssertEqual(system.stopCount, 1)
    XCTAssertEqual(microphone.stopCount, 0)
    harness.clock.advance(seconds: 1)
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 4096)
    XCTAssertEqual(microphone.stopCount, 0)
    return AbandonedCapture(
      root: root, sessionId: sessionId,
      microphonePath: microphone.writer.authorization.absolutePath,
      systemPath: system.writer.authorization.absolutePath)
  }

  private func recoveredSourceLoss(_ abandoned: AbandonedCapture) throws -> RecoveredSourceLoss {
    let preparation = try NativeRecordingPreparation.open(managedRoot: abandoned.root.path)
    let detail = try preparation.recorderDetail(sessionId: abandoned.sessionId)
    let snapshot = try preparation.runtimeLibrarySnapshot()
    let session = try XCTUnwrap(
      snapshot.savedSessions.first { $0.sessionId == abandoned.sessionId } ?? snapshot.currentSession
    )
    let system = try XCTUnwrap(session.sources.first { $0.kind == .systemAudio })
    XCTAssertEqual(system.lifecycle, .failed)
    XCTAssertEqual(system.displayName, "Mac system audio")
    let failures = detail.events.filter { $0.kind == .sourceFailed }
    let loss = try XCTUnwrap(failures.first)
    return RecoveredSourceLoss(
      label: loss.label, sessionNanoseconds: loss.sessionNanoseconds,
      lifecycle: session.lifecycle, health: session.health, failureCount: failures.count)
  }

  /// Two saved recordings reopen from the library. Each can be found, named,
  /// and played, and the rows show date, duration, source status, and
  /// transcript status.
  func testSavedConversationsReopenWithDateDurationSourcesAndTranscriptStatus() async throws {
    let saved = try await saveTwoConversations()
    defer { try? FileManager.default.removeItem(at: saved.root) }
    let microphoneBytes = try saved.microphonePaths.map(Self.byteCount)
    let systemBytes = try saved.systemPaths.map(Self.byteCount)

    let first = try await reopenLibrary(saved)
    XCTAssertNil(first.store.currentSession)
    XCTAssertEqual(first.store.savedSessions.map(\.sessionId).sorted(), saved.sessionIds.sorted())
    let shorter = try XCTUnwrap(first.store.savedSessions.min { $0.elapsedSeconds < $1.elapsedSeconds })
    let longer = try XCTUnwrap(first.store.savedSessions.max { $0.elapsedSeconds < $1.elapsedSeconds })
    XCTAssertNotEqual(shorter.sessionId, longer.sessionId)
    XCTAssertGreaterThan(longer.elapsedSeconds, shorter.elapsedSeconds)
    XCTAssertNotEqual(shorter.timerText, longer.timerText)
    for session in [shorter, longer] {
      XCTAssertEqual(session.lifecycle, .readyForReview)
      XCTAssertTrue(session.title.hasPrefix("Conversation "))
      XCTAssertNotEqual(ConversationIdentityPresentation.title(for: session), session.title)
      XCTAssertGreaterThan(session.elapsedSeconds, 0)
      XCTAssertFalse(session.timerText.isEmpty)
      XCTAssertEqual(
        Set(session.sources.map(\.name)), ["Mac microphone", "Mac system audio"])
      XCTAssertTrue(session.sources.allSatisfy { $0.stateText == "Saved" })
      XCTAssertEqual(session.transcript.statusText, "No transcript yet")
      XCTAssertEqual(session.statusText, "Saved")
      XCTAssertTrue(session.hasCaptureTimeline)
      XCTAssertNil(session.playableMedia)
      let timeline = try first.preparation.playbackTimeline(sessionId: session.sessionId)
      XCTAssertEqual(Set(timeline.map(\.trackId)).count, 2)
      XCTAssertTrue(timeline.allSatisfy { $0.sampleCount > 0 })
    }
    let playableSamples = try saved.sessionIds.map { sessionId in
      try first.preparation.playbackTimeline(sessionId: sessionId).map(\.sampleCount)
    }

    let renamed = await first.store.rename(sessionId: longer.sessionId, title: "Reviewed meeting")
    XCTAssertEqual(renamed, "Reviewed meeting")
    for _ in 0..<50 where first.store.savedSessions.first(where: { $0.sessionId == longer.sessionId })?.title
      != "Reviewed meeting"
    {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(
      first.store.savedSessions.first { $0.sessionId == longer.sessionId }?.title,
      "Reviewed meeting")
    XCTAssertEqual(
      first.store.savedSessions.first { $0.sessionId == shorter.sessionId }?.title,
      shorter.title)
    XCTAssertEqual(
      try saved.sessionIds.map { sessionId in
        try first.preparation.playbackTimeline(sessionId: sessionId).map(\.sampleCount)
      },
      playableSamples)
    XCTAssertEqual(try saved.microphonePaths.map(Self.byteCount), microphoneBytes)
    XCTAssertEqual(try saved.systemPaths.map(Self.byteCount), systemBytes)

    let second = try await reopenLibrary(saved)
    XCTAssertEqual(
      second.store.savedSessions.map(\.sessionId).sorted(), saved.sessionIds.sorted())
    XCTAssertEqual(
      second.store.savedSessions.first { $0.sessionId == longer.sessionId }?.title,
      "Reviewed meeting")
    XCTAssertEqual(
      second.store.savedSessions.first { $0.sessionId == shorter.sessionId }?.title,
      shorter.title)
    XCTAssertEqual(
      try saved.sessionIds.map { sessionId in
        try second.preparation.playbackTimeline(sessionId: sessionId).map(\.sampleCount)
      },
      playableSamples)
    XCTAssertEqual(try saved.microphonePaths.map(Self.byteCount), microphoneBytes)
    XCTAssertEqual(try saved.systemPaths.map(Self.byteCount), systemBytes)
  }

  private struct SavedLibrary {
    let root: URL
    let sessionIds: [String]
    let microphonePaths: [String]
    let systemPaths: [String]
  }

  private struct ReopenedLibrary {
    let preparation: NativeRecordingPreparation
    let store: RuntimeLibraryStore
  }

  private func saveTwoConversations() async throws -> SavedLibrary {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    let harness = try PauseHarness(managedRoot: root)
    var sessionIds: [String] = []
    var microphonePaths: [String] = []
    var systemPaths: [String] = []
    for repeats in 1...2 {
      await harness.controller.start()
      for _ in 0..<repeats {
        try await harness.capture()
      }
      let microphone = try XCTUnwrap(harness.captures.microphones.last)
      let system = try XCTUnwrap(harness.captures.systems.last)
      sessionIds.append(microphone.writer.authorization.sessionId)
      microphonePaths.append(microphone.writer.authorization.absolutePath)
      systemPaths.append(system.writer.authorization.absolutePath)
      await harness.controller.stop()
      XCTAssertEqual(harness.controller.phase, .saved, harness.controller.errorMessage ?? "")
      await harness.waitForMixdown(timeout: .seconds(5))
      XCTAssertTrue(harness.controller.canStart)
    }
    return SavedLibrary(
      root: root, sessionIds: sessionIds, microphonePaths: microphonePaths,
      systemPaths: systemPaths)
  }

  private func reopenLibrary(_ saved: SavedLibrary) async throws -> ReopenedLibrary {
    let preparation = try NativeRecordingPreparation.open(managedRoot: saved.root.path)
    let store = RuntimeLibraryStore(
      snapshotProvider: { try preparation.runtimeLibrarySnapshot() },
      renameProvider: { sessionId, title in
        try preparation.renameSession(sessionId: sessionId, title: title)
      },
      announce: { _ in },
      startsPolling: false)
    for _ in 0..<50 where store.savedSessions.count < saved.sessionIds.count {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    return ReopenedLibrary(preparation: preparation, store: store)
  }

  /// A missing permission is explained and requested only for the source that
  /// needs it. Microphone-only capture does not ask for Screen Recording.
  func testMissingPermissionsAreExplainedOnlyForTheSelectedSource() async throws {
    let microphoneOnly = try PauseHarness(screenCaptureAuthorized: { false })
    defer { microphoneOnly.removeFiles() }
    microphoneOnly.controller.selectCaptureSource(.microphoneOnly)
    XCTAssertEqual(
      microphoneOnly.controller.sourceSelectionPresentation.summary, "Microphone only")
    microphoneOnly.permission.currentState = .notDetermined
    let microphoneGate = PauseStartGate()
    microphoneOnly.permission.requestGate = microphoneGate
    let microphoneStart = Task { await microphoneOnly.controller.start() }
    await fulfillment(of: [microphoneGate.entered], timeout: 2)

    XCTAssertEqual(microphoneOnly.permission.requestCount, 1)
    XCTAssertEqual(microphoneOnly.controller.phase, .requestingPermission)
    XCTAssertEqual(
      microphoneOnly.controller.statusText,
      LiveMicrophoneRecordingController.microphonePermissionExplanation)
    let microphoneMenu = MenuBarLabel.presentation(
      session: nil,
      snapshotStale: false,
      livePhase: microphoneOnly.controller.phase,
      liveStatus: microphoneOnly.controller.statusText)
    XCTAssertEqual(microphoneMenu.text, microphoneOnly.controller.statusText)
    XCTAssertEqual(microphoneMenu.accessibilityText, microphoneMenu.text)
    XCTAssertFalse(microphoneMenu.text.contains("Screen Recording"))
    XCTAssertFalse(microphoneMenu.text.contains("Calendar"))
    XCTAssertFalse(microphoneMenu.text.contains("Contacts"))
    XCTAssertEqual(microphoneOnly.captures.systems.count, 0)
    XCTAssertEqual(microphoneOnly.captures.microphones.count, 0)

    microphoneOnly.permission.currentState = .authorized
    await microphoneGate.release()
    await microphoneStart.value
    XCTAssertEqual(microphoneOnly.permission.requestCount, 1)
    XCTAssertEqual(microphoneOnly.captures.systems.count, 0)
    XCTAssertEqual(microphoneOnly.captures.microphones.count, 1)
    XCTAssertEqual(microphoneOnly.captures.microphones[0].microphoneStartCount, 1)
    XCTAssertEqual(microphoneOnly.controller.phase, .starting)
    XCTAssertEqual(microphoneOnly.controller.statusText, "Starting microphone…")
    XCTAssertFalse(microphoneOnly.controller.statusText.contains("Screen Recording"))

    let screenOnly = try PauseHarness(screenCaptureAuthorized: { false })
    defer { screenOnly.removeFiles() }
    XCTAssertEqual(screenOnly.permission.currentState, .authorized)
    let screenGate = PauseStartGate()
    screenOnly.captures.systemFactoryGate = screenGate
    let screenStart = Task { await screenOnly.controller.start() }
    await fulfillment(of: [screenGate.entered], timeout: 2)

    let screenExplanation = LiveMicrophoneRecordingController.screenRecordingPermissionExplanation(
      sourceName: "Mac system audio")
    XCTAssertEqual(screenOnly.permission.requestCount, 1)
    XCTAssertEqual(screenOnly.controller.phase, .requestingPermission)
    XCTAssertEqual(screenOnly.controller.statusText, screenExplanation)
    XCTAssertNotEqual(
      screenOnly.controller.statusText,
      LiveMicrophoneRecordingController.microphonePermissionExplanation)
    XCTAssertFalse(screenOnly.controller.statusText.contains("Calendar"))
    XCTAssertFalse(screenOnly.controller.statusText.contains("Contacts"))
    XCTAssertEqual(screenOnly.captures.systems.count, 0)
    XCTAssertEqual(screenOnly.captures.microphones.first?.microphoneStartCount ?? 0, 0)
    let prepared = try XCTUnwrap(screenOnly.preparation.runtimeLibrarySnapshot().currentSession)
    let preparedSession = RuntimeSessionPresentation(native: prepared)
    XCTAssertEqual(preparedSession.sources.map(\.name), ["Mac microphone", "Mac system audio"])
    let screenMenu = MenuBarLabel.presentation(
      session: preparedSession,
      snapshotStale: false,
      livePhase: screenOnly.controller.phase,
      liveStatus: screenOnly.controller.statusText)
    XCTAssertEqual(screenMenu.text, screenExplanation)
    XCTAssertEqual(screenMenu.accessibilityText, screenExplanation)
    XCTAssertFalse(screenMenu.text.hasPrefix("Recording"))
    XCTAssertFalse(screenMenu.text.hasPrefix("Preparing"))

    await screenGate.release()
    await screenStart.value
    XCTAssertEqual(screenOnly.permission.requestCount, 1)
    XCTAssertEqual(screenOnly.captures.systems.count, 1)
    XCTAssertEqual(screenOnly.captures.microphones.count, 1)
    XCTAssertEqual(screenOnly.captures.microphones[0].microphoneStartCount, 1)
    XCTAssertEqual(screenOnly.controller.phase, .starting)
    XCTAssertEqual(screenOnly.controller.statusText, "Starting microphone + system audio…")
    XCTAssertFalse(screenOnly.controller.statusText.contains("Screen Recording"))

    let both = try PauseHarness(screenCaptureAuthorized: { false })
    defer { both.removeFiles() }
    both.permission.currentState = .notDetermined
    let bothMicrophone = PauseStartGate()
    let bothScreen = PauseStartGate()
    both.permission.requestGate = bothMicrophone
    both.captures.systemFactoryGate = bothScreen
    let bothStart = Task { await both.controller.start() }
    await fulfillment(of: [bothMicrophone.entered], timeout: 2)
    XCTAssertEqual(
      both.controller.statusText, LiveMicrophoneRecordingController.microphonePermissionExplanation)
    XCTAssertEqual(both.captures.systems.count, 0)
    XCTAssertEqual(both.permission.requestCount, 1)
    both.permission.currentState = .authorized
    await bothMicrophone.release()
    await fulfillment(of: [bothScreen.entered], timeout: 2)
    XCTAssertEqual(both.controller.statusText, screenExplanation)
    XCTAssertEqual(both.captures.systems.count, 0)
    XCTAssertEqual(both.permission.requestCount, 1)
    await bothScreen.release()
    await bothStart.value
    XCTAssertEqual(both.captures.systems.count, 1)
    XCTAssertEqual(both.captures.microphones[0].microphoneStartCount, 1)
    XCTAssertEqual(both.controller.statusText, "Starting microphone + system audio…")
    XCTAssertEqual(both.permission.requestCount, 1)
  }

  /// An idle menu with permission already available has one Record control.
  /// Starting it prepares both selected sources and keeps their names visible.
  func testIdleMenuStartBeginsPreparationWithBothSourcesVisible() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    XCTAssertEqual(harness.controller.phase, .idle)
    XCTAssertEqual(harness.permission.currentState, .authorized)
    XCTAssertTrue(harness.controller.canStart)
    XCTAssertFalse(harness.controller.canStop)
    XCTAssertTrue(
      MainWorkspaceActions.canRecord(
        liveCanStart: harness.controller.canStart, importIsBusy: false))
    XCTAssertEqual(
      harness.controller.readinessText, "Ready to record microphone + system audio")
    XCTAssertEqual(
      harness.controller.sourceSelectionPresentation.summary, "Microphone + Mac system audio")
    XCTAssertEqual(
      MenuBarContent.recordTitle(
        lifecycle: nil, summary: harness.controller.sourceSelectionPresentation.summary),
      "Record — Microphone + Mac system audio")
    let idleMenu = MenuBarLabel.presentation(
      session: nil,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertEqual(idleMenu.text, "Open Scribe")
    XCTAssertEqual(idleMenu.accessibilityText, "Ready to record microphone + system audio")
    XCTAssertFalse(idleMenu.accessibilityText.hasPrefix("Recording"))

    await harness.controller.start()
    await settle()

    XCTAssertEqual(harness.permission.requestCount, 1)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertEqual(harness.controller.phase, .starting, harness.controller.errorMessage ?? "")
    XCTAssertEqual(harness.controller.statusText, "Starting microphone + system audio…")
    XCTAssertEqual(
      harness.controller.sourceSelectionPresentation.summary, "Microphone + Mac system audio")
    XCTAssertFalse(harness.controller.canStart)
    XCTAssertTrue(harness.controller.canStop)
    let current = try XCTUnwrap(harness.preparation.runtimeLibrarySnapshot().currentSession)
    XCTAssertEqual(current.lifecycle, .preparing)
    let session = RuntimeSessionPresentation(native: current)
    XCTAssertEqual(session.sources.map(\.name), ["Mac microphone", "Mac system audio"])
    XCTAssertEqual(session.sources.map(\.stateText), ["Ready", "Ready"])
    let preparingMenu = MenuBarLabel.presentation(
      session: session,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertEqual(preparingMenu.text, "Starting…")
    XCTAssertFalse(preparingMenu.text.hasPrefix("Recording"))
    XCTAssertFalse(preparingMenu.accessibilityText.hasPrefix("Recording"))
    XCTAssertEqual(harness.captures.microphones.count, 1)
    XCTAssertEqual(harness.captures.systems.count, 1)
  }

  /// Recording stays unclaimed until both required sources have durable media.
  /// The microphone's file remains, and the later system sample is what enters
  /// Recording.
  func testRecordingWaitsUntilEveryRequiredSourceHasDurableMedia() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    XCTAssertEqual(
      harness.controller.sourceSelectionPresentation.summary, "Microphone + Mac system audio")

    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    await settle()
    let microphoneBytes = try Self.byteCount(microphone.writer.authorization.absolutePath)
    XCTAssertGreaterThan(microphoneBytes, 0)
    XCTAssertEqual(harness.controller.phase, .starting)
    XCTAssertEqual(harness.controller.statusText, "Starting microphone + system audio…")
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .preparing)
    let waiting = try XCTUnwrap(
      harness.preparation.runtimeLibrarySnapshot().currentSession)
    XCTAssertEqual(waiting.lifecycle, .preparing)
    let waitingMenu = MenuBarLabel.presentation(
      session: RuntimeSessionPresentation(native: waiting),
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertFalse(waitingMenu.text.hasPrefix("Recording"))
    XCTAssertFalse(waitingMenu.accessibilityText.hasPrefix("Recording"))
    XCTAssertEqual(
      harness.controller.sourceSelectionPresentation.summary, "Microphone + Mac system audio")

    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await settle()
    XCTAssertEqual(harness.controller.phase, .capturing, harness.controller.errorMessage ?? "")
    XCTAssertEqual(harness.controller.statusText, "Recording microphone + system audio")
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .recording)
    let recording = try XCTUnwrap(
      harness.preparation.runtimeLibrarySnapshot().currentSession)
    XCTAssertEqual(recording.lifecycle, .recording)
    XCTAssertTrue(recording.journalDurable)
    XCTAssertTrue(recording.mediaFilesOpen)
    let recordingMenu = MenuBarLabel.presentation(
      session: RuntimeSessionPresentation(native: recording),
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertTrue(recordingMenu.text.hasPrefix("Recording"))
    XCTAssertTrue(recordingMenu.accessibilityText.hasPrefix("Recording"))
    XCTAssertGreaterThanOrEqual(
      try Self.byteCount(microphone.writer.authorization.absolutePath), microphoneBytes)
    XCTAssertGreaterThan(try Self.byteCount(system.writer.authorization.absolutePath), 0)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(system.stopCount, 0)
  }

  /// Add Marker uses the session clock. The saved recording still has the marker
  /// and its source tracks.
  func testAddMarkerStaysOnTheSessionClockAfterTheRecordingIsSaved() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    let sessionId = try XCTUnwrap(harness.captures.microphones.last).writer.authorization.sessionId
    XCTAssertTrue(harness.controller.canMark)

    harness.controller.addMarker(label: "Decision")
    XCTAssertNil(harness.controller.errorMessage)
    let live = try XCTUnwrap(
      harness.controller.recorderDetail?.events.last { $0.kind == .markerAdded })
    XCTAssertEqual(live.label, "Decision")
    XCTAssertGreaterThan(live.sessionNanoseconds, 0)

    await harness.controller.stop(pausing: true)
    XCTAssertEqual(harness.controller.phase, .paused)
    XCTAssertTrue(harness.controller.canMark)
    harness.controller.addMarker(label: "While paused")
    XCTAssertNil(harness.controller.errorMessage)

    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    let detail = try harness.preparation.recorderDetail(sessionId: sessionId)
    let markers = detail.events.filter { $0.kind == .markerAdded }
    XCTAssertEqual(markers.map(\.label), ["Decision", "While paused"])
    XCTAssertGreaterThan(markers[0].sessionNanoseconds, 0)
    XCTAssertGreaterThanOrEqual(markers[1].sessionNanoseconds, markers[0].sessionNanoseconds)
    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    XCTAssertEqual(
      try reopened.recorderDetail(sessionId: sessionId).events.filter { $0.kind == .markerAdded }
        .map(\.label),
      ["Decision", "While paused"])
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertTrue(plan.allSatisfy { $0.sampleCount > 0 })
  }

  /// F7: rotation reserves the successor before opening and sealing. A failure at
  /// any of those steps must abandon the reserved successor durably so the
  /// remaining source keeps recording and Stop still finalizes; the UI never
  /// shows Saved before Rust reaches ready_for_review.
  func testRotationStepFailureDegradesAndStopStillFinalizes() async throws {
    for step in RotationFailureStep.allCases {
      let harness = try PauseHarness(rotationInjection: true)
      defer { harness.removeFiles() }
      await harness.controller.start()
      let microphone = try XCTUnwrap(harness.captures.microphones.last)
      let system = try XCTUnwrap(harness.captures.systems.last)
      let sessionId = microphone.writer.authorization.sessionId
      try await harness.capture()
      XCTAssertEqual(harness.controller.phase, .capturing, "\(step)")

      // Arm the injected failure, then force the microphone to rotate with a
      // host-time gap. The rotation reserves the successor, then fails.
      harness.rotationInjector!.arm(step)
      try microphone.emit(
        frames: 480, hostTime: harness.clock.now + AVAudioTime.hostTime(forSeconds: 2), value: 8192)
      await settle()

      XCTAssertEqual(
        harness.controller.phase, .capturing,
        "the remaining source keeps recording after \(step): \(harness.controller.errorMessage ?? "")"
      )
      XCTAssertEqual(
        harness.controller.statusText, "Recording continues with remaining audio", "\(step)")
      XCTAssertEqual(microphone.stopCount, 1, "\(step)")
      XCTAssertEqual(system.stopCount, 0, "\(step)")
      XCTAssertEqual(
        try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .recording,
        "\(step)")

      harness.clock.advance(seconds: 1)
      await harness.controller.stop()

      XCTAssertEqual(harness.controller.phase, .saved, "\(step)")
      // The degrade left an informational note; the recording still saved and
      // the stereo mix settles to a terminal saved status.
      await harness.waitForMixdown(timeout: .seconds(5))
      XCTAssertTrue(
        [
          RecorderSavedNote.mixed,
          RecorderSavedNote.mixUnavailable,
        ].contains(harness.controller.statusText),
        "\(step): \(harness.controller.statusText)")
      XCTAssertEqual(
        try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .readyForReview,
        "\(step)")
      let saved = try harness.preparation.runtimeLibrarySnapshot().savedSessions.first {
        $0.sessionId == sessionId
      }
      XCTAssertEqual(saved?.mediaFilesOpen, false, "media files are closed after \(step)")
      _ = try harness.preparation.recoverPlayableSessions()
      XCTAssertEqual(
        try harness.preparation.playbackTimeline(sessionId: sessionId).count, 2,
        "the microphone predecessor and the system segment remain playable after \(step)")
    }
  }

  /// G8: a rotation sealed the predecessor, then the successor's first sample
  /// was rejected. The successor never became a real segment, so the failure
  /// retires only that source; the recording continues and saves.
  func testFirstSampleFailureAfterRotationDegradesAndStopStillFinalizes() async throws {
    let harness = try PauseHarness(rotationInjection: true)
    defer { harness.removeFiles() }
    await harness.controller.start()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    try await harness.capture()

    // A host-time gap rotates the microphone; its successor's first sample fails.
    harness.rotationInjector!.rejectNextFirstSample()
    try microphone.emit(
      frames: 480, hostTime: harness.clock.now + AVAudioTime.hostTime(forSeconds: 2), value: 8192)
    await settle()

    XCTAssertEqual(microphone.writer.authorization.writerGeneration, 2, "the rotation completed")
    XCTAssertEqual(harness.controller.phase, .capturing, harness.controller.errorMessage ?? "")
    XCTAssertEqual(harness.controller.statusText, "Recording continues with remaining audio")
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(system.stopCount, 0)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .recording)

    harness.clock.advance(seconds: 1)
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved, harness.controller.errorMessage ?? "")
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .readyForReview)
    _ = try harness.preparation.recoverPlayableSessions()
    XCTAssertEqual(
      try harness.preparation.playbackTimeline(sessionId: sessionId).count, 2,
      "the sealed microphone predecessor and the system segment stay playable")
  }

  /// G1: a source that failed while recording can be selected again while
  /// paused. Resume starts it as a new source instead of interrupting.
  func testReselectingAFailedSourceWhilePausedResumesItAsANewSource() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    try await harness.capture()
    system.fail(.streamStopped)
    await settle()
    XCTAssertEqual(harness.controller.phase, .capturing)
    await harness.controller.stop(pausing: true)
    XCTAssertEqual(harness.controller.phase, .paused)
    XCTAssertEqual(harness.controller.sourceSelectionPresentation.summary, "Microphone only")
    XCTAssertTrue(
      harness.controller.sourceSelectionPresentation.unavailableNotice?.contains(
        "Mac system audio stopped earlier") == true)
    harness.clock.advance(seconds: 60)

    harness.controller.selectCaptureSource(.system)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertEqual(
      harness.controller.sourceSelectionPresentation.summary, "Microphone + Mac system audio")
    XCTAssertNil(harness.controller.sourceSelectionPresentation.unavailableNotice)
    await harness.controller.start(resuming: true)
    XCTAssertEqual(harness.controller.phase, .starting, harness.controller.errorMessage ?? "")
    XCTAssertEqual(harness.captures.systems.count, 2, "the reselected source starts again")
    try XCTUnwrap(harness.captures.microphones.last)
      .emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try XCTUnwrap(harness.captures.systems.last)
      .emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await settle()
    XCTAssertEqual(harness.controller.phase, .capturing, harness.controller.errorMessage ?? "")
    XCTAssertEqual(harness.controller.statusText, "Recording microphone + system audio")
    harness.clock.advance(seconds: 1)

    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved, harness.controller.errorMessage ?? "")
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .readyForReview)
    _ = try harness.preparation.recoverPlayableSessions()
    XCTAssertEqual(
      try harness.preparation.playbackTimeline(sessionId: sessionId).count, 4,
      "both microphone spans, the failed system source, and its replacement")
  }

  /// G5: after the microphone failed, a microphone-only scope would record
  /// nothing. Both layers refuse it and the paused session still resumes.
  func testMicrophoneOnlyIsRefusedAfterTheMicrophoneFailed() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let sessionId = microphone.writer.authorization.sessionId
    let boundIdentity = MicrophoneCaptureIdentity(authorization: microphone.writer.authorization)
    try await harness.capture()
    microphone.observe(.routeInterrupted, identity: boundIdentity, sequence: 1)
    await settle()
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertTrue(harness.controller.isMicrophoneRetired)
    await harness.controller.stop(pausing: true)
    XCTAssertEqual(harness.controller.phase, .paused)
    XCTAssertEqual(harness.controller.sourceSelectionPresentation.summary, "Mac system audio")
    XCTAssertTrue(
      harness.controller.sourceSelectionPresentation.unavailableNotice?.contains(
        "Microphone stopped earlier") == true)
    XCTAssertFalse(
      harness.controller.sourceSelectionPresentation.help.contains("Microphone audio is included"))
    harness.clock.advance(seconds: 60)

    harness.controller.selectCaptureSource(.microphoneOnly)
    XCTAssertEqual(harness.controller.captureSelection.kind, .systemAudio)
    XCTAssertTrue(
      harness.controller.errorMessage?.contains("Microphone only has nothing to record") == true,
      harness.controller.errorMessage ?? "")
    XCTAssertThrowsError(
      try harness.preparation.recorderAction(
        sessionId: sessionId,
        action: .selectAudio(kind: nil, identity: "microphone-only", displayName: "Microphone only")
      ),
      "Rust refuses a scope with no source that can capture")

    harness.permission.currentState = .denied
    await harness.controller.start(resuming: true)
    XCTAssertEqual(harness.controller.phase, .starting, harness.controller.errorMessage ?? "")
    XCTAssertEqual(harness.captures.microphones.count, 1, "the retired microphone stays stopped")
    XCTAssertEqual(harness.controller.statusText, "Starting the remaining audio…")
    try XCTUnwrap(harness.captures.systems.last)
      .emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await settle()
    XCTAssertEqual(harness.controller.phase, .capturing, harness.controller.errorMessage ?? "")
    harness.clock.advance(seconds: 1)
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved, harness.controller.errorMessage ?? "")
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .readyForReview)
  }

  /// F13: the storage probe reports important-usage capacity, which includes
  /// purgeable APFS space, so the reserve preflight is not tripped while space
  /// is available. When CacheDelete cannot answer, the plain free size is the
  /// lower bound; a volume reporting neither is unknown, never unlimited.
  func testStorageProbeReportsImportantUsageIncludingPurgeableSpace() throws {
    XCTAssertEqual(try RecorderStorage.availableBytes(importantUsage: 9_000, free: 4_000), 9_000)
    XCTAssertEqual(try RecorderStorage.availableBytes(importantUsage: nil, free: 4_000), 4_000)
    XCTAssertEqual(try RecorderStorage.availableBytes(importantUsage: -1, free: 4_000), 0)
    XCTAssertThrowsError(try RecorderStorage.availableBytes(importantUsage: nil, free: nil))
    let live = try RecorderStorage.availableBytes(at: FileManager.default.temporaryDirectory.path)
    XCTAssertGreaterThan(live, 0)
  }

  /// F13: a volume that cannot report capacity is unknown under the reserve
  /// policy. It surfaces as an error the callers treat conservatively, never as
  /// unlimited space.
  func testStorageProbeTreatsAnUnreadableVolumeAsUnknownNotUnlimited() {
    XCTAssertThrowsError(
      try RecorderStorage.availableBytes(at: "/does-not-exist-\(UUID().uuidString)/audio"))
  }

  func testACapturedConversationOpensFromAPortablePackageInAnotherLibrary() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    let sessionId = try XCTUnwrap(harness.captures.microphones.first).writer.authorization.sessionId
    let sourcePlan = try harness.preparation.playbackTimeline(sessionId: sessionId)
    let exchange = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: exchange, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: exchange) }
    let package = exchange.appendingPathComponent("Call.openscribe", isDirectory: true)
    _ = try NativeTranscriptLibrary.open(managedRoot: harness.root.path)
      .exportPortablePackage(sessionId: sessionId, destinationPath: package.path)

    // The other Mac opens it through the same path the toolbar uses.
    let otherRoot = exchange.appendingPathComponent("Other Mac", isDirectory: true)
    let runtime = RuntimeLibraryStore(managedRoot: otherRoot)
    let adapter = ImportedMediaAuthorityAdapter(
      startSecurityScope: { _ in true },
      stopSecurityScope: { _ in },
      importer: { _, _ in throw CancellationError() },
      packagePicker: { package },
      packageOpener: { try runtime.openPortablePackage(packageURL: $0) }
    )
    adapter.chooseAndOpenPackage()
    for _ in 0..<500 where adapter.phase == .importing {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(adapter.phase, .succeeded, adapter.statusMessage ?? "no status")
    let restoredId = try XCTUnwrap(adapter.importedSessionId)
    XCTAssertNotEqual(restoredId, sessionId)
    XCTAssertTrue(adapter.statusMessage?.contains("2 audio files") == true)

    let other = try NativeRecordingPreparation.open(managedRoot: otherRoot.path)
    let restoredPlan = try other.playbackTimeline(sessionId: restoredId)
    XCTAssertEqual(
      restoredPlan.map { [$0.sequence, $0.sampleCount, UInt64($0.startNanoseconds)] },
      sourcePlan.map { [$0.sequence, $0.sampleCount, UInt64($0.startNanoseconds)] })
    func samples(_ plan: [NativeTimelineSegment]) throws -> [Float] {
      let reader = try TimelinePCMReader(segments: plan)
      defer { reader.close() }
      var values: [Float] = []
      while let buffer = try reader.read(maximumFrames: 4096) {
        values += UnsafeBufferPointer(
          start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
      }
      return values
    }
    let restoredSamples = try samples(restoredPlan)
    XCTAssertEqual(restoredSamples.count, 48_000)
    XCTAssertEqual(restoredSamples, try samples(sourcePlan))
    for _ in 0..<500 where !runtime.savedSessions.contains(where: { $0.sessionId == restoredId }) {
      try await Task.sleep(for: .milliseconds(10))
    }
    let saved = try XCTUnwrap(runtime.savedSessions.first { $0.sessionId == restoredId })
    XCTAssertTrue(saved.hasCaptureTimeline)

    // The same package cannot be opened once a file inside it changes.
    let media = try XCTUnwrap(
      FileManager.default.enumerator(at: package, includingPropertiesForKeys: nil)?
        .compactMap { $0 as? URL }.first { $0.pathExtension == "caf" })
    var bytes = try Data(contentsOf: media)
    bytes[bytes.count - 1] ^= 0x01
    try bytes.write(to: media)
    adapter.chooseAndOpenPackage()
    for _ in 0..<500 where adapter.phase == .importing {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(adapter.phase, .failed)
    XCTAssertTrue(adapter.statusMessage?.contains("couldn't be opened") == true)
  }

  func testTheDriftRunNeverSleepsOnAnExpiredDeadline() async throws {
    try await assertDriftDeadline(terminalUptime: 1)
  }

  func testTheDriftRunStopsNormallyWhenTheClockCrossesItsDeadline() async throws {
    try await assertDriftDeadline(terminalUptime: 1.1)
  }

  func testTheDriftRunRoundsAPositiveSubnanosecondWaitUp() async throws {
    try await assertDriftDeadline(terminalUptime: 1, lastWaitUptime: Double(1).nextDown)
  }

  private func assertDriftDeadline(
    terminalUptime: TimeInterval, lastWaitUptime: TimeInterval = 0.9
  ) async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let root = harness.root.appendingPathComponent("drift-outcome", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    // The clock reaches the deadline between successive reads. A second
    // read for the same wait used to produce zero (or a trapping negative).
    let clockReads: [TimeInterval] = [0, lastWaitUptime, terminalUptime]
    var readIndex = 0
    var recordingWaits: [UInt64] = []
    let outcome = await DriftRunProof.run(
      controller: harness.controller, root: root, seconds: 1,
      uptime: {
        defer { readIndex += 1 }
        return clockReads[min(readIndex, clockReads.count - 1)]
      },
      sleep: { nanoseconds in
        if harness.controller.phase == .capturing {
          recordingWaits.append(nanoseconds)
        } else if harness.controller.phase == .starting {
          try? await harness.capture()
        }
        for _ in 0..<30 { await Task.yield() }
      })
    XCTAssertEqual(recordingWaits.count, 1)
    XCTAssertTrue(recordingWaits.allSatisfy { $0 > 0 && $0 <= 1_000_000_000 })
    XCTAssertEqual(outcome.result, "saved", outcome.detail)
    XCTAssertEqual(outcome.recordedSeconds, terminalUptime)
    let sessionId = try XCTUnwrap(outcome.sessionId)
    let detail = try harness.preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    XCTAssertEqual(harness.captures.microphones.last?.stopCount, 1)
    XCTAssertEqual(harness.captures.systems.last?.stopCount, 1)
    let timeline = try harness.preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(timeline.map(\.trackId)).count, 2)
    let written = try XCTUnwrap(
      JSONSerialization.jsonObject(
        with: Data(contentsOf: root.appendingPathComponent(DriftRunProof.outcomeName)))
        as? [String: Any])
    XCTAssertEqual(written["result"] as? String, "saved")
    XCTAssertEqual(written["session_id"] as? String, sessionId)
  }

  func testTheDriftRunRecordsBothSourcesUntilItsDeadlineAndRefusesUnboundedRuns() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for seconds: UInt64 in [0, DriftRunProof.maximumSeconds + 1] {
      let refused = await DriftRunProof.run(
        controller: harness.controller, root: root, seconds: seconds)
      XCTAssertEqual(refused.result, "refused")
      XCTAssertEqual(harness.controller.phase, .idle)
      XCTAssertTrue(harness.captures.microphones.isEmpty, "an unbounded run never opens a source")
    }

    var uptime: TimeInterval = 0
    let outcome = await DriftRunProof.run(
      controller: harness.controller, root: root, seconds: 3,
      uptime: { uptime },
      sleep: { nanoseconds in
        // Every wait delivers that interval's audio from both sources.
        let interval = Double(nanoseconds) / 1_000_000_000
        if let microphone = harness.captures.microphones.last,
          let system = harness.captures.systems.last
        {
          let frames = AVAudioFrameCount(interval * 48_000)
          try? microphone.emit(frames: frames, hostTime: harness.clock.now, value: 8192)
          try? system.emit(frames: frames, hostTime: harness.clock.now, value: 16384)
        }
        for _ in 0..<30 { await Task.yield() }
        uptime += interval
        harness.clock.advance(seconds: interval)
      })
    XCTAssertEqual(outcome.result, "saved", outcome.detail)
    XCTAssertEqual(outcome.recordedSeconds, 3, accuracy: 0.001)
    let sessionId = try XCTUnwrap(outcome.sessionId)
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: root.appendingPathComponent(DriftRunProof.startedName).path))
    let written = try XCTUnwrap(
      JSONSerialization.jsonObject(
        with: Data(contentsOf: root.appendingPathComponent(DriftRunProof.outcomeName)))
        as? [String: Any])
    XCTAssertEqual(written["result"] as? String, "saved")
    XCTAssertEqual(written["session_id"] as? String, sessionId)
    let plan = try harness.preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2, "both sources are on the saved timeline")
  }

  private func captureAndRetireMicrophone(
    _ harness: PauseHarness, sequence: UInt64 = 1
  ) async throws -> PauseSource {
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    microphone.observe(
      .routeInterrupted,
      identity: MicrophoneCaptureIdentity(authorization: microphone.writer.authorization),
      sequence: sequence)
    await settle()
    XCTAssertTrue(harness.controller.isMicrophoneRetired)
    return microphone
  }

  private func reconnectMicrophone(_ harness: PauseHarness) async throws -> PauseSource {
    let count = harness.captures.microphones.count
    harness.controller.reconnectMicrophone()
    await settle()
    XCTAssertEqual(harness.captures.microphones.count, count + 1)
    return try XCTUnwrap(harness.captures.microphones.last)
  }

  private func finishRestoredRecording(_ harness: PauseHarness) async {
    harness.clock.advance(seconds: 1)
    await harness.controller.stop()
    XCTAssertEqual(harness.controller.phase, .saved)
    await harness.waitForMixdown()
  }

  /// The replacement microphone's media open fails before its adapter starts.
  /// The resumed system sample either confirms Recording while that startup is
  /// suspended, or arrives only after startup returns. The early confirmation
  /// is Rust's. Startup returning later must not stop that survivor.
  private func assertPausedRestoreMediaOpenFailure(
    sampleArrives order: PausedRestoreSampleOrder
  ) async throws {
    let microphoneA = MicrophoneDeviceIdentity(uniqueID: "microphone-a", localizedName: "A")
    let harness = try PauseHarness(
      rotationInjection: true, microphoneDeviceProbe: { microphoneA })
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let sessionId = microphone.writer.authorization.sessionId
    let originalURL = URL(fileURLWithPath: microphone.writer.authorization.absolutePath)
    microphone.observe(
      .routeInterrupted,
      identity: MicrophoneCaptureIdentity(authorization: microphone.writer.authorization),
      sequence: 1)
    await settle()
    XCTAssertTrue(harness.controller.isMicrophoneRetired)
    let originalAudio = try Data(contentsOf: originalURL)
    await harness.controller.stop(pausing: true)
    XCTAssertEqual(harness.controller.phase, .paused)
    harness.clock.advance(seconds: 1)

    let injector = try XCTUnwrap(harness.rotationInjector)
    injector.arm(.acceptMediaOpen)
    let gate = PauseStartGate()
    harness.captures.nextSystemStartGate = gate
    let microphonesBeforeReconnect = harness.captures.microphones.count
    harness.controller.reconnectMicrophone()
    await fulfillment(of: [gate.entered], timeout: 2)
    let resumedSystem = try XCTUnwrap(harness.captures.systems.last)
    XCTAssertEqual(harness.captures.systems.count, 2)
    XCTAssertEqual(harness.captures.microphones.count, microphonesBeforeReconnect)
    XCTAssertEqual(microphone.microphoneStartCount, 1)
    XCTAssertEqual(harness.controller.phase, .starting)
    XCTAssertEqual(
      harness.controller.errorMessage, microphoneCouldNotBeRestoredResumingSentence)
    XCTAssertFalse(
      harness.controller.errorMessage?.contains("still recording") == true,
      "Starting must not claim the other source is recording")
    XCTAssertFalse(harness.controller.showsReconnect)
    XCTAssertFalse(harness.controller.showsUseThisMicrophone)
    XCTAssertEqual(resumedSystem.stopCount, 0)
    XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)

    let samplesBeforeResume = try journalCount(
      harness, sessionId: sessionId, event: "first_sample_captured")
    if order == .beforeStartupReturns {
      try resumedSystem.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
      await waitUntil {
        harness.controller.phase == .capturing
          && harness.controller.errorMessage == microphoneCouldNotBeRestoredContinuingSentence
          && (try? journalCount(harness, sessionId: sessionId, event: "first_sample_captured"))
            == samplesBeforeResume + 1
          && (try? harness.preparation.recorderDetail(sessionId: sessionId).lifecycle)
            == .recording
      }
      XCTAssertEqual(harness.controller.phase, .capturing)
      XCTAssertEqual(
        harness.controller.errorMessage, microphoneCouldNotBeRestoredContinuingSentence)
      XCTAssertEqual(
        resumedSystem.stopCount, 0, "\(order) confirmation happens before startup returns")
      XCTAssertTrue(harness.controller.showsReconnect)
      XCTAssertFalse(harness.controller.showsUseThisMicrophone)
      XCTAssertEqual(harness.captures.microphones.count, microphonesBeforeReconnect)
      XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)
    }

    await gate.release()
    if order == .afterStartupReturns {
      await settle()
      XCTAssertEqual(harness.controller.phase, .starting)
      XCTAssertEqual(
        harness.controller.errorMessage, microphoneCouldNotBeRestoredResumingSentence)
      XCTAssertFalse(
        harness.controller.errorMessage?.contains("still recording") == true,
        "a pending system sample must not make the open failure claim recording")
      XCTAssertEqual(harness.captures.microphones.count, microphonesBeforeReconnect)
      try resumedSystem.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
      await waitUntil {
        harness.controller.phase == .capturing
          && harness.controller.errorMessage == microphoneCouldNotBeRestoredContinuingSentence
      }
    }

    // Cancellation is durable before the explicit retry. Counting it later
    // would include the retry's own restore request.
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(
      harness.controller.errorMessage, microphoneCouldNotBeRestoredContinuingSentence)
    XCTAssertTrue(harness.controller.isMicrophoneRetired)
    XCTAssertTrue(harness.controller.showsReconnect)
    XCTAssertFalse(harness.controller.showsUseThisMicrophone)
    XCTAssertEqual(harness.controller.contextBinding?.sessionId, sessionId)
    XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)
    XCTAssertEqual(microphone.microphoneStartCount, 1)
    XCTAssertEqual(harness.captures.microphones.count, microphonesBeforeReconnect)
    let rejected = try harness.preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(rejected.lifecycle, .recording)
    XCTAssertEqual(
      rejected.events.filter { $0.kind == .microphoneRestoreRequested }.count, 1)
    XCTAssertEqual(
      rejected.events.filter { $0.kind == .microphoneRestoreCancelled }.count, 1)

    // Explicit retry waits until the suspended start returns and clears its
    // task. That return is where a confirmed survivor used to be stopped.
    let microphonesBeforeRetry = harness.captures.microphones.count
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    var retryStarted = false
    while ContinuousClock.now < deadline {
      if harness.captures.microphones.count == microphonesBeforeRetry {
        harness.controller.reconnectMicrophone()
      }
      if harness.captures.microphones.count == microphonesBeforeRetry + 1,
        harness.captures.microphones.last?.microphoneStartCount == 1
      {
        retryStarted = true
        break
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(
      retryStarted,
      "\(order) startup did not return; phase \(harness.controller.phase) "
        + "stop \(resumedSystem.stopCount) \(harness.controller.errorMessage ?? "nil")")
    guard retryStarted else { return }
    let retry = try XCTUnwrap(harness.captures.microphones.last)
    XCTAssertEqual(retry.writer.authorization.sessionId, sessionId)
    XCTAssertEqual(microphone.microphoneStartCount, 1)
    XCTAssertEqual(
      harness.controller.contextBinding?.sessionId, sessionId)
    XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)
    XCTAssertEqual(
      resumedSystem.stopCount, 0,
      "\(order) must not stop a survivor confirmed before or after startup returns")
    guard resumedSystem.stopCount == 0 else { return }

    harness.clock.advance(seconds: 1)
    try retry.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try resumedSystem.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await settle()
    XCTAssertFalse(harness.controller.isMicrophoneRetired)
    XCTAssertEqual(resumedSystem.stopCount, 0)
    XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)
    await finishRestoredRecording(harness)
    XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)
    let sessions = try FileManager.default.contentsOfDirectory(
      at: harness.root.appendingPathComponent("Sessions"), includingPropertiesForKeys: nil
    ).map(\.lastPathComponent).filter { !$0.hasPrefix(".") }
    XCTAssertEqual(sessions, [sessionId])
    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    let saved = try reopened.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(saved.lifecycle, .readyForReview)
    XCTAssertGreaterThanOrEqual(
      saved.events.filter { $0.kind == .microphoneRestoreCancelled }.count, 1)
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    XCTAssertGreaterThanOrEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertEqual(plan.reduce(0) { $0 + $1.sampleCount }, 240_000)
  }

  /// Suspend resumed system startup after B is approved. A change to C, or a
  /// disappearance, must not start that microphone. Paused preflight does not
  /// claim the other source is recording. Starting does not either. Once Rust
  /// confirms capture, the existing continuing-source notice appears, and C
  /// still needs its own confirmation.
  private func assertPausedRestoreDoesNotStartAnUnapprovedMicrophone(
    sampleArrives order: PausedRestoreSampleOrder,
    replacement: MicrophoneDeviceIdentity?
  ) async throws {
    let microphoneA = MicrophoneDeviceIdentity(uniqueID: "microphone-a", localizedName: "A")
    let microphoneB = MicrophoneDeviceIdentity(uniqueID: "microphone-b", localizedName: "B")
    let probe = DeviceProbeBox(device: microphoneA)
    let harness = try PauseHarness(microphoneDeviceProbe: { probe.device })
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let sessionId = microphone.writer.authorization.sessionId
    let originalURL = URL(fileURLWithPath: microphone.writer.authorization.absolutePath)
    microphone.observe(
      .routeInterrupted,
      identity: MicrophoneCaptureIdentity(authorization: microphone.writer.authorization),
      sequence: 1)
    await settle()
    XCTAssertTrue(harness.controller.isMicrophoneRetired)
    let originalAudio = try Data(contentsOf: originalURL)
    await harness.controller.stop(pausing: true)
    XCTAssertEqual(harness.controller.phase, .paused)
    // Resume must anchor after the pause boundary. This is the test clock,
    // not a wall-time sleep.
    harness.clock.advance(seconds: 1)

    let microphonesBeforeApproval = harness.captures.microphones.count
    probe.device = nil
    harness.controller.reconnectMicrophone()
    await waitUntil { harness.controller.errorMessage == unavailableMicrophonePausedSentence }
    XCTAssertEqual(harness.controller.phase, .paused)
    XCTAssertEqual(harness.controller.errorMessage, unavailableMicrophonePausedSentence)
    XCTAssertFalse(
      harness.controller.errorMessage?.contains("still recording") == true,
      "paused preflight must not claim the other source is recording")
    XCTAssertFalse(harness.controller.showsUseThisMicrophone)
    XCTAssertTrue(harness.controller.showsReconnect)

    probe.device = microphoneB
    harness.controller.reconnectMicrophone()
    await waitUntil { harness.controller.errorMessage == differentMicrophonePausedSentence }
    XCTAssertEqual(harness.controller.phase, .paused)
    XCTAssertEqual(harness.controller.errorMessage, differentMicrophonePausedSentence)
    XCTAssertFalse(
      harness.controller.errorMessage?.contains("still recording") == true,
      "paused preflight must not claim the other source is recording")
    XCTAssertTrue(harness.controller.showsUseThisMicrophone)
    XCTAssertEqual(harness.captures.microphones.count, microphonesBeforeApproval)
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).events.filter {
        $0.kind == .microphoneRestoreRequested
      }.count, 0, "paused preflight must not journal a microphone restore")

    let gate = PauseStartGate()
    harness.captures.nextSystemStartGate = gate
    harness.controller.confirmDifferentMicrophone()
    await fulfillment(of: [gate.entered], timeout: 2)
    let resumedSystem = try XCTUnwrap(harness.captures.systems.last)
    let unstarted = try XCTUnwrap(harness.captures.microphones.last)
    XCTAssertEqual(harness.captures.systems.count, 2)
    XCTAssertEqual(unstarted.microphoneStartCount, 0)
    let samplesBeforeResume = try journalCount(
      harness, sessionId: sessionId, event: "first_sample_captured")
    if order == .beforeStartupReturns {
      try resumedSystem.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
      await waitUntil {
        (try? journalCount(harness, sessionId: sessionId, event: "first_sample_captured"))
          == samplesBeforeResume + 1
      }
    }

    probe.device = replacement
    await gate.release()
    let continuing =
      replacement == nil ? unavailableMicrophoneSentence : differentMicrophoneSentence
    let resuming =
      replacement == nil
      ? unavailableMicrophoneResumingSentence : differentMicrophoneResumingSentence
    await waitUntil {
      unstarted.microphoneStartCount > 0
        || harness.controller.errorMessage == resuming
        || harness.controller.errorMessage == continuing
    }
    XCTAssertEqual(
      unstarted.microphoneStartCount, 0,
      "a device change during suspended startup must not start the microphone")
    guard unstarted.microphoneStartCount == 0 else { return }
    XCTAssertEqual(resumedSystem.stopCount, 0)
    XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)
    if order == .afterStartupReturns {
      XCTAssertEqual(harness.controller.phase, .starting)
      XCTAssertEqual(harness.controller.errorMessage, resuming)
      XCTAssertFalse(
        harness.controller.errorMessage?.contains("still recording") == true,
        "Starting must not claim the other source is recording")
      XCTAssertFalse(harness.controller.showsUseThisMicrophone)
      XCTAssertFalse(harness.controller.showsReconnect)
      try resumedSystem.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
      await waitUntil { harness.controller.phase == .capturing }
    }
    await waitUntil {
      harness.controller.phase == .capturing && harness.controller.errorMessage == continuing
    }
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(harness.controller.errorMessage, continuing)
    XCTAssertTrue(harness.controller.isMicrophoneRetired)
    XCTAssertEqual(harness.controller.contextBinding?.sessionId, sessionId)
    let rejected = try harness.preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(rejected.lifecycle, .recording)
    XCTAssertEqual(
      rejected.events.filter { $0.kind == .microphoneRestoreRequested }.count, 1)
    XCTAssertEqual(
      rejected.events.filter { $0.kind == .microphoneRestoreCancelled }.count, 1)
    if let replacement {
      XCTAssertTrue(harness.controller.showsUseThisMicrophone)
      probe.device = replacement
      harness.controller.confirmDifferentMicrophone()
    } else {
      XCTAssertFalse(harness.controller.showsUseThisMicrophone)
      XCTAssertTrue(harness.controller.showsReconnect)
      probe.device = MicrophoneDeviceIdentity(uniqueID: "microphone-c", localizedName: "C")
      harness.controller.reconnectMicrophone()
      await waitUntil { harness.controller.showsUseThisMicrophone }
      XCTAssertEqual(unstarted.microphoneStartCount, 0)
      XCTAssertEqual(harness.captures.microphones.count, 2)
      harness.controller.confirmDifferentMicrophone()
    }
    await waitUntil {
      harness.captures.microphones.count == 3
        && harness.captures.microphones.last?.microphoneStartCount == 1
    }
    XCTAssertEqual(unstarted.microphoneStartCount, 0)
    let restored = try XCTUnwrap(harness.captures.microphones.last)
    XCTAssertEqual(restored.writer.authorization.sessionId, sessionId)
    harness.clock.advance(seconds: 1)
    try restored.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try resumedSystem.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await settle()
    XCTAssertFalse(harness.controller.isMicrophoneRetired)
    XCTAssertEqual(resumedSystem.stopCount, 0)
    await finishRestoredRecording(harness)
    XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)
    let sessions = try FileManager.default.contentsOfDirectory(
      at: harness.root.appendingPathComponent("Sessions"), includingPropertiesForKeys: nil
    ).map(\.lastPathComponent).filter { !$0.hasPrefix(".") }
    XCTAssertEqual(sessions, [sessionId])
    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    let saved = try reopened.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(saved.lifecycle, .readyForReview)
    XCTAssertGreaterThanOrEqual(
      saved.events.filter { $0.kind == .microphoneRestoreCancelled }.count, 1)
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    XCTAssertGreaterThanOrEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertEqual(plan.reduce(0) { $0 + $1.sampleCount }, 240_000)
  }

  /// Approve the paused microphone, let its adapter start, and fail it before
  /// any microphone sample. A system sample already accepted must leave
  /// Starting. A sample still pending stays Starting with resuming wording
  /// until that sample confirms Recording. Permission withdrawal is the
  /// injected observation, not a TCC change or another device.
  private func assertApprovedPausedRestoreFailsBeforeMicrophoneSample(
    sampleArrives order: PausedRestoreSampleOrder,
    failure: PausedRestoreUnstartedFailure
  ) async throws {
    let microphoneA = MicrophoneDeviceIdentity(uniqueID: "microphone-a", localizedName: "A")
    let probe = DeviceProbeBox(device: microphoneA)
    let harness = try PauseHarness(microphoneDeviceProbe: { probe.device })
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let sessionId = microphone.writer.authorization.sessionId
    let originalURL = URL(fileURLWithPath: microphone.writer.authorization.absolutePath)
    microphone.observe(
      .routeInterrupted,
      identity: MicrophoneCaptureIdentity(authorization: microphone.writer.authorization),
      sequence: 1)
    await settle()
    XCTAssertTrue(harness.controller.isMicrophoneRetired)
    let originalAudio = try Data(contentsOf: originalURL)
    await harness.controller.stop(pausing: true)
    XCTAssertEqual(harness.controller.phase, .paused)
    harness.clock.advance(seconds: 1)

    let gate = PauseStartGate()
    harness.captures.nextSystemStartGate = gate
    harness.controller.reconnectMicrophone()
    await fulfillment(of: [gate.entered], timeout: 2)
    let resumedSystem = try XCTUnwrap(harness.captures.systems.last)
    let restored = try XCTUnwrap(harness.captures.microphones.last)
    XCTAssertEqual(harness.captures.systems.count, 2)
    XCTAssertEqual(harness.captures.microphones.count, 2)
    XCTAssertEqual(restored.microphoneStartCount, 0)
    XCTAssertNotEqual(restored.writer.authorization.absolutePath, originalURL.path)
    let samplesBeforeResume = try journalCount(
      harness, sessionId: sessionId, event: "first_sample_captured")
    if order == .beforeStartupReturns {
      try resumedSystem.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
      await waitUntil {
        (try? journalCount(harness, sessionId: sessionId, event: "first_sample_captured"))
          == samplesBeforeResume + 1
      }
      await settle()
    }

    await gate.release()
    await waitUntil { restored.microphoneStartCount == 1 }
    XCTAssertEqual(
      restored.microphoneStartCount, 1,
      "\(order) \(failure) must start the approved microphone adapter")
    guard restored.microphoneStartCount == 1 else { return }
    if failure == .permissionWithdrawn {
      harness.permission.currentState = .denied
    }
    restored.failMicrophone(.writerFailed)
    await waitUntil { harness.controller.isMicrophoneRetired }
    XCTAssertTrue(harness.controller.isMicrophoneRetired)
    XCTAssertEqual(restored.stopCount, 1, "\(order) \(failure) must stop the failed adapter")
    XCTAssertEqual(
      resumedSystem.stopCount, 0, "\(order) \(failure) must leave system audio running")
    XCTAssertEqual(
      try journalCount(harness, sessionId: sessionId, event: "first_sample_captured"),
      samplesBeforeResume + (order == .beforeStartupReturns ? 1 : 0),
      "\(order) \(failure) must not accept a microphone sample")
    XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)
    XCTAssertEqual(harness.controller.contextBinding?.sessionId, sessionId)

    let resuming =
      failure == .permissionWithdrawn
      ? microphonePermissionWithdrawnResumingSentence
      : microphoneCouldNotBeRestoredResumingSentence
    let continuing =
      failure == .permissionWithdrawn
      ? microphonePermissionWithdrawnContinuingSentence
      : microphoneCouldNotBeRestoredContinuingSentence
    if order == .beforeStartupReturns {
      await waitUntil { harness.controller.phase == .capturing }
      XCTAssertEqual(
        harness.controller.phase, .capturing,
        "\(order) \(failure) left \(harness.controller.phase) "
          + "\(harness.controller.errorMessage ?? "nil")")
      XCTAssertEqual(harness.controller.errorMessage, continuing)
      guard harness.controller.phase == .capturing,
        harness.controller.errorMessage == continuing
      else { return }
    } else {
      await waitUntil {
        harness.controller.errorMessage == resuming
          || harness.controller.errorMessage == continuing
      }
      XCTAssertEqual(harness.controller.phase, .starting)
      XCTAssertEqual(
        harness.controller.errorMessage, resuming,
        "\(order) \(failure) left \(harness.controller.phase) "
          + "\(harness.controller.errorMessage ?? "nil")")
      XCTAssertFalse(
        harness.controller.errorMessage?.contains("still recording") == true,
        "Starting must not claim the other source is recording")
      XCTAssertFalse(harness.controller.showsReconnect)
      XCTAssertFalse(harness.controller.showsUseThisMicrophone)
      guard harness.controller.phase == .starting, harness.controller.errorMessage == resuming
      else { return }
      try resumedSystem.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
      await waitUntil {
        harness.controller.phase == .capturing && harness.controller.errorMessage == continuing
      }
    }
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(harness.controller.errorMessage, continuing)
    XCTAssertTrue(harness.controller.isMicrophoneRetired)
    XCTAssertTrue(
      harness.controller.showsReconnect, "explicit retry becomes available after Recording")
    XCTAssertFalse(harness.controller.showsUseThisMicrophone)
    XCTAssertEqual(resumedSystem.stopCount, 0)
    XCTAssertEqual(harness.controller.contextBinding?.sessionId, sessionId)
    let rejected = try harness.preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(rejected.lifecycle, .recording)
    XCTAssertEqual(
      rejected.events.filter { $0.kind == .microphoneRestoreRequested }.count, 1)
    XCTAssertEqual(
      rejected.events.filter { $0.kind == .microphoneRestoreCancelled }.count, 1)

    if failure == .permissionWithdrawn {
      harness.permission.currentState = .authorized
    }
    let retry = try await reconnectMicrophone(harness)
    XCTAssertEqual(retry.writer.authorization.sessionId, sessionId)
    XCTAssertEqual(restored.microphoneStartCount, 1)
    harness.clock.advance(seconds: 1)
    try retry.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try resumedSystem.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    await settle()
    XCTAssertFalse(harness.controller.isMicrophoneRetired)
    XCTAssertEqual(resumedSystem.stopCount, 0)
    XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)
    await finishRestoredRecording(harness)
    XCTAssertEqual(try Data(contentsOf: originalURL), originalAudio)
    let sessions = try FileManager.default.contentsOfDirectory(
      at: harness.root.appendingPathComponent("Sessions"), includingPropertiesForKeys: nil
    ).map(\.lastPathComponent).filter { !$0.hasPrefix(".") }
    XCTAssertEqual(sessions, [sessionId])
    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    _ = try reopened.recoverPlayableSessions()
    let saved = try reopened.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(saved.lifecycle, .readyForReview)
    XCTAssertGreaterThanOrEqual(
      saved.events.filter { $0.kind == .microphoneRestoreCancelled }.count, 1)
    let plan = try reopened.playbackTimeline(sessionId: sessionId)
    XCTAssertGreaterThanOrEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertEqual(plan.reduce(0) { $0 + $1.sampleCount }, 240_000)
  }

  private func journalCount(_ harness: PauseHarness, sessionId: String, event: String) throws
    -> Int
  {
    let journalURL = harness.root.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let text = try String(contentsOf: journalURL, encoding: .utf8)
    return text.components(separatedBy: event).count - 1
  }

  private func waitUntil(
    file: StaticString = #filePath, line: UInt = #line,
    _ predicate: @MainActor () throws -> Bool
  ) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    var matched = false
    while ContinuousClock.now < deadline {
      matched = (try? predicate()) == true
      if matched { break }
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(matched, file: file, line: line)
  }

  private func settle() async {
    for _ in 0..<30 { await Task.yield() }
  }
}
