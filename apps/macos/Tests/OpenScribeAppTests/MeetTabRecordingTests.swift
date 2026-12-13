import AVFoundation
import Darwin
import XCTest

@testable import OpenScribeApp

@MainActor
final class MeetTabRecordingTests: XCTestCase {
  func testMeetTerminalDiagnosticsUseOnlyKnownReasonsAndCounters() {
    XCTAssertEqual(MeetTabConnection.browserEnd(type: "interrupted", reason: "overrun"), .overrun)
    for reason in [nil, "private text", "user", "writeFailure"] {
      XCTAssertEqual(MeetTabConnection.browserEnd(type: "interrupted", reason: reason), .interrupted)
    }
    let record = "stage=meet-terminal detail=meet_end=overrun sequence=528 write_ms=2 sent=528 acked=520 peak=8 ack_gap_ms=401"
    XCTAssertEqual(DiagnosticPrivacy.sanitize(category: "CaptureProof", message: record).message, record)
    XCTAssertEqual(DiagnosticPrivacy.sanitize(category: "CaptureProof",
      message: "meet_end=private sent=secret").message, "meet_end=redacted sent=redacted")
  }

  func testMeetPortRecordsTwoTracksAndRestoresThePreviousSelection() async throws {
    try await recordTwoTracks(ending: "stop")
  }

  func testInterruptedTabSealsBothTracksAndRestoresThePreviousSelection() async throws {
    try await recordTwoTracks(ending: "interrupted")
  }

  func testOrdinaryQuitSealsMeetAndMicrophoneBeforeReplying() async throws {
    try await recordTwoTracks(ending: "quit")
  }

  private func recordTwoTracks(ending: String) async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    var environment = harness.controller.environment
    environment.hostTime = { mach_absolute_time() }
    environment.systemCaptureFactory = { writer, selection in
      guard let peer = selection.meetConnection else { throw SystemAudioCaptureAdapterError.streamStopped }
      return MeetTabCaptureAdapter(writer: writer, connection: peer)
    }
    environment.screenCaptureAuthorized = { XCTFail("Meet should not query screen access"); return false }
    let recorder = LiveMicrophoneRecordingController(environment: environment)
    recorder.selectCaptureSource(.microphoneOnly)
    var presented: String?
    let coordinator = MeetRecordingCoordinator(recorder: recorder, busy: { false },
      showTranscript: { presented = $0 }, refresh: {}, captionsReady: { true })
    var fds = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
    let peer = MeetTabConnection(fd: fds[0])
    let wire = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
    defer { try? wire.close() }
    coordinator.accept(peer)
    try send(["type": "start"], to: wire)
    try await wait { presented != nil }
    XCTAssertEqual(recorder.captureSelection.name, "Google Meet tab")
    XCTAssertEqual(recorder.activeSessionId, presented)
    let mic = try XCTUnwrap(harness.captures.microphones.last)
    try mic.emit(frames: 2_400, hostTime: mach_absolute_time(), value: 8192)
    let pcm = [Int16](repeating: 1664, count: 2400).withUnsafeBytes { Data($0) }
    try send(["type": "audio", "sequence": 0, "pcm": pcm.base64EncodedString()], to: wire)
    try await wait { recorder.phase == .capturing }
    XCTAssertFalse(recorder.canPause)
    if ending == "quit" {
      let didReply = expectation(description: "Quit replied after both tracks sealed")
      XCTAssertEqual(recorder.requestTermination { allowed in
        XCTAssertTrue(allowed)
        XCTAssertEqual(recorder.phase, .saved)
        didReply.fulfill()
      }, .terminateLater)
      await fulfillment(of: [didReply], timeout: 4)
    } else {
      try send(["type": ending], to: wire)
    }
    try await wait { recorder.phase == .saved && recorder.captureSelection.kind == nil }
    let reopened = try NativeRecordingPreparation.open(managedRoot: harness.root.path)
    let tracks = try reopened.playbackTimeline(sessionId: XCTUnwrap(presented))
    XCTAssertEqual(Set(tracks.map(\.trackId)).count, 2)
    XCTAssertEqual(tracks.reduce(0) { $0 + $1.sampleCount }, 4_800)
    try await wait { recorder.mixdownStatus != nil }
    XCTAssertFalse(peer.claimStart())
  }

  func testBusyAppRefusesWithoutStartingOrChangingSources() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let coordinator = MeetRecordingCoordinator(recorder: harness.controller, busy: { true },
      showTranscript: { _ in XCTFail("Busy recorder must stay put") }, refresh: {}, captionsReady: { true })
    var fds = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
    let peer = MeetTabConnection(fd: fds[0])
    let wire = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
    defer { try? wire.close() }
    coordinator.accept(peer)
    try send(["type": "start"], to: wire)
    try await wait { !peer.acceptsStart }
    XCTAssertEqual(harness.controller.phase, .idle)
    XCTAssertEqual(harness.controller.captureSelection.kind, .systemAudio)
    XCTAssertTrue(harness.captures.microphones.isEmpty)
  }

  func testDuplicateStartAndAudioBeforeReadyAreRejected() async throws {
    for invalid in [["type": "start"], ["type": "audio"]] {
      var fds = [Int32](repeating: -1, count: 2)
      XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
      let peer = MeetTabConnection(fd: fds[0])
      let wire = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
      defer { try? wire.close() }
      peer.listen { _ in }
      try send(["type": "start"], to: wire)
      try send(invalid, to: wire)
      try await wait { !peer.acceptsStart }
      XCTAssertFalse(peer.claimStart())
    }
  }

  private func send(_ object: [String: Any], to wire: FileHandle) throws {
    let payload = try JSONSerialization.data(withJSONObject: object)
    var length = UInt32(payload.count).littleEndian
    var frame = withUnsafeBytes(of: &length) { Data($0) }
    frame.append(payload)
    try wire.write(contentsOf: frame)
  }

  private func wait(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(predicate())
  }
}
