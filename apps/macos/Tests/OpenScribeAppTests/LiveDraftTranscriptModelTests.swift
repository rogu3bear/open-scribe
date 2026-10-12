import AVFoundation
import XCTest

@testable import OpenScribeApp

/// Stands in for Rust's live session: records what the consumer pushed and
/// serves a scripted snapshot. Never a recognizer.
private final class FakeLiveDraftSession: NativeLiveDraftSessionProtocol, @unchecked Sendable {
  struct Push: Equatable {
    let source: NativeTranscriptSource
    let sampleRateHz: UInt32
    let channels: UInt32
    let sampleCount: Int
    let hostNanoseconds: Int64
    let droppedFramesTotal: UInt64
  }

  private let lock = NSLock()
  private var pushesStorage: [Push] = []
  private var firstSamples: [Float] = []
  private var finishedStorage = false
  private var cancelledStorage = false
  private var windows: Int
  private var scripted: NativeLiveDraftSnapshot
  private var revision: UInt64 = 0

  init(windows: Int, snapshot: NativeLiveDraftSnapshot) {
    self.windows = windows
    scripted = snapshot
  }

  var pushes: [Push] { lock.withLock { pushesStorage } }
  var firstPushSamples: [Float] { lock.withLock { firstSamples } }
  var finished: Bool { lock.withLock { finishedStorage } }
  var cancelled: Bool { lock.withLock { cancelledStorage } }

  func pushAudio(
    source: NativeTranscriptSource, sampleRateHz: UInt32, channels: UInt32, interleaved: [Float],
    hostNanoseconds: Int64, droppedFramesTotal: UInt64
  ) {
    lock.withLock {
      if pushesStorage.isEmpty { firstSamples = interleaved }
      pushesStorage.append(
        Push(
          source: source, sampleRateHz: sampleRateHz, channels: channels,
          sampleCount: interleaved.count, hostNanoseconds: hostNanoseconds,
          droppedFramesTotal: droppedFramesTotal))
    }
  }

  func finishInput() { lock.withLock { finishedStorage = true } }

  func pendingWindows() -> UInt32 { lock.withLock { UInt32(windows) } }

  func recognizePending() throws -> Bool {
    lock.withLock {
      guard windows > 0 else { return false }
      windows -= 1
      revision += 1
      return true
    }
  }

  func snapshot() -> NativeLiveDraftSnapshot {
    lock.withLock {
      NativeLiveDraftSnapshot(
        revision: revision, pendingWindows: UInt32(windows),
        segments: revision > 0 ? scripted.segments : [])
    }
  }

  func cancel() { lock.withLock { cancelledStorage = true } }
}

@MainActor
final class LiveDraftTranscriptModelTests: XCTestCase {
  private static let second: Int64 = 1_000_000_000

  private func defaults() throws -> UserDefaults {
    let suite = "live-draft-tests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
    return defaults
  }

  private func waitUntil(
    _ condition: @escaping @MainActor () -> Bool, timeout: Duration = .seconds(5),
    file: StaticString = #filePath, line: UInt = #line
  ) async {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition(), clock.now < deadline {
      try? await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertTrue(condition(), "condition not met in time", file: file, line: line)
  }

  private static func buffer(rate: Double, channels: AVAudioChannelCount, frames: AVAudioFrameCount)
    throws -> AVAudioPCMBuffer
  {
    let format = try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    for channel in 0..<Int(channels) {
      let samples = try XCTUnwrap(buffer.floatChannelData?[channel])
      for frame in 0..<Int(frames) {
        samples[frame] = (channel == 0 ? 0.25 : -0.25) + Float(frame) / 100_000
      }
    }
    return buffer
  }

  private static func scriptedSnapshot() -> NativeLiveDraftSnapshot {
    NativeLiveDraftSnapshot(
      revision: 1, pendingWindows: 0,
      segments: [
        NativeLiveDraftSegment(
          source: .microphone, kind: .speech, startNanoseconds: 10 * second,
          endNanoseconds: 12 * second, text: "hello from the microphone"),
        NativeLiveDraftSegment(
          source: .microphone, kind: .gap, startNanoseconds: 13 * second,
          endNanoseconds: 15 * second, text: "[audio dropped]"),
        NativeLiveDraftSegment(
          source: .systemAudio, kind: .speech, startNanoseconds: 20 * second,
          endNanoseconds: 22 * second, text: "and from the other side"),
      ])
  }

  // MARK: - Tap chunks reach Rust with their source, rate, layout, and time

  func testPendingChunksArePushedPerSourceInNativeFormatWithHostTimeAndDrops() throws {
    let tap = LiveAudioTap(capacityFrames: 10_000, capacityChunks: 8)
    tap.setEnabled(true)
    tap.microphone.offer(try Self.buffer(rate: 44_100, channels: 2, frames: 441), hostTime: 1_000)
    tap.microphone.offer(try Self.buffer(rate: 44_100, channels: 2, frames: 441), hostTime: 2_000)
    tap.systemAudio.offer(try Self.buffer(rate: 48_000, channels: 1, frames: 480), hostTime: 3_000)
    // An oversized chunk is refused and counted so the next push reports it.
    tap.systemAudio.offer(
      try Self.buffer(rate: 48_000, channels: 1, frames: 20_000), hostTime: 4_000)
    let session = FakeLiveDraftSession(windows: 0, snapshot: Self.scriptedSnapshot())

    LiveDraftTranscriptModel.pushPending(from: tap, into: session)

    XCTAssertEqual(
      session.pushes,
      [
        .init(
          source: .microphone, sampleRateHz: 44_100, channels: 2, sampleCount: 882,
          hostNanoseconds: HostClock.nanoseconds(hostTime: 1_000), droppedFramesTotal: 0),
        .init(
          source: .microphone, sampleRateHz: 44_100, channels: 2, sampleCount: 882,
          hostNanoseconds: HostClock.nanoseconds(hostTime: 2_000), droppedFramesTotal: 0),
        .init(
          source: .systemAudio, sampleRateHz: 48_000, channels: 1, sampleCount: 480,
          hostNanoseconds: HostClock.nanoseconds(hostTime: 3_000), droppedFramesTotal: 20_000),
      ])
    let first = session.firstPushSamples
    XCTAssertEqual(first[0], 0.25, "frame 0, left")
    XCTAssertEqual(first[1], -0.25, "frame 0, right")
    XCTAssertEqual(first[2], 0.25 + 1 / 100_000, accuracy: 1e-6, "frame 1, left")
    XCTAssertTrue(tap.readPending(from: .microphone).isEmpty, "the ring was drained")
    XCTAssertGreaterThan(HostClock.nanoseconds(hostTime: 1_000), 0)
  }

  func testInt16AndInterleavedBuffersConvertToInterleavedFloat() throws {
    let interleaved = try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: interleaved, frameCapacity: 2))
    buffer.frameLength = 2
    let data = try XCTUnwrap(buffer.int16ChannelData?[0])
    data[0] = 16_384
    data[1] = -16_384
    data[2] = 32_767
    data[3] = 0
    let samples = try XCTUnwrap(LiveDraftTranscriptModel.interleavedSamples(buffer))
    XCTAssertEqual(samples.count, 4)
    XCTAssertEqual(samples[0], 0.5)
    XCTAssertEqual(samples[1], -0.5)
    XCTAssertEqual(samples[2], 32_767 / 32_768, accuracy: 1e-6)
    XCTAssertEqual(samples[3], 0)
  }

  // MARK: - Draft is on by default; opting out keeps the tap off; lines carry names and the marker

  func testDraftIsOnByDefaultAndOptingOutKeepsTheTapOff() async throws {
    let tap = LiveAudioTap()
    let session = FakeLiveDraftSession(windows: 1, snapshot: Self.scriptedSnapshot())
    let model = LiveDraftTranscriptModel(
      sessionFactory: { _ in session }, installedModel: { "whisper-small.en-q5_1" },
      defaults: try defaults(), pollInterval: .milliseconds(20))
    XCTAssertTrue(model.isEnabled, "draft while recording is on by default")

    model.isEnabled = false
    model.start(tap: tap, sessionId: "session-a")
    XCTAssertFalse(model.isActive)
    XCTAssertFalse(tap.microphone.isEnabled)
    XCTAssertFalse(tap.systemAudio.isEnabled)
    XCTAssertTrue(session.pushes.isEmpty)

    model.isEnabled = true
    model.start(tap: tap, sessionId: "session-a")
    XCTAssertTrue(model.isActive)
    await waitUntil { tap.microphone.isEnabled && tap.systemAudio.isEnabled }
    await waitUntil { model.lines.count == 3 }
    XCTAssertEqual(model.sessionId, "session-a")
    XCTAssertNil(model.statusText)

    let lines = model.lines
    XCTAssertEqual(lines.map(\.source), [.microphone, .microphone, .systemAudio])
    XCTAssertEqual(lines.map(\.kind), [.speech, .gap, .speech])
    XCTAssertEqual(lines.map(\.offsetNanoseconds), [0, 3 * Self.second, 10 * Self.second])
    XCTAssertEqual(lines[1].text, "[audio dropped]")
    XCTAssertEqual(lines.map { LiveDraftPane.title($0, speakers: []) }, ["You", "You", "Others"])
    let renamed = [
      NativeSessionSpeaker(
        trackId: "mic", sourceKind: "microphone", label: "Dana", namedByUser: true),
      NativeSessionSpeaker(
        trackId: "app", sourceKind: "application_audio", label: "Others", namedByUser: false),
    ]
    XCTAssertEqual(
      lines.map { LiveDraftPane.title($0, speakers: renamed) }, ["Dana", "Dana", "Others"])
    XCTAssertEqual(LiveDraftTranscriptModel.notFinalText, "Live — not final")

    model.stop()
    XCTAssertFalse(tap.microphone.isEnabled)
    XCTAssertFalse(tap.systemAudio.isEnabled)
    await waitUntil { !model.isActive }
    XCTAssertTrue(session.finished)
    XCTAssertFalse(session.cancelled, "the queue drained before the deadline")
    XCTAssertEqual(model.lines.count, 3, "lines remain until the final transcript replaces them")

    // A different session clears the draft; the same session keeps it.
    model.start(tap: tap, sessionId: "session-b")
    XCTAssertEqual(model.lines, [])
    XCTAssertEqual(model.sessionId, "session-b")
    model.stop()
    await waitUntil { !model.isActive }
  }

  func testWithoutAVerifiedModelNothingStartsAndTheReasonIsShown() throws {
    let tap = LiveAudioTap()
    let defaults = try defaults()
    defaults.set(true, forKey: LiveDraftTranscriptModel.preferenceKey)
    let model = LiveDraftTranscriptModel(
      sessionFactory: { _ in
        XCTFail("no model, no session")
        throw NativeSpeechError.ModelNotInstalled
      },
      installedModel: { nil }, defaults: defaults)
    XCTAssertTrue(model.isEnabled, "the preference is read from defaults")
    model.start(tap: tap, sessionId: "session-c")
    XCTAssertFalse(model.isActive)
    XCTAssertFalse(tap.microphone.isEnabled)
    XCTAssertEqual(model.statusText, "Live draft needs a verified local speech model.")
  }

  // MARK: - The live path never reaches the committing transcript calls

  func testTheLivePathDoesNotNameAnyCommittingTranscriptCall() throws {
    let source = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Sources/OpenScribeApp/Stores/LiveDraftTranscriptModel.swift")
    let text = try String(contentsOf: source, encoding: .utf8)
    for forbidden in [
      "NativeTranscriptLibrary", "transcribeSession", "correctSegment", "renameSpeaker",
      "commit", "revision_id", "transcription_run",
    ] {
      XCTAssertFalse(text.contains(forbidden), "live draft must not reach \(forbidden)")
    }
  }
}
