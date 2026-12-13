import AVFoundation
import Darwin
import Speech
import XCTest

@testable import OpenScribeApp

extension MeetTabRecordingTests {
  /// Opt-in diagnostic: compare exact configurations in the admitted test host.
  /// Querying setup is separate from recognition and does not start a download.
  func testAppleSpeechExactModuleAssetStatus() async throws {
    guard ProcessInfo.processInfo.environment["OPEN_SCRIBE_SPEECH_ASSET_DIAGNOSTIC"] == "1" else {
      throw XCTSkip("Set OPEN_SCRIBE_SPEECH_ASSET_DIAGNOSTIC=1 to inspect speech assets.")
    }
    guard #available(macOS 26.0, *) else { throw XCTSkip("SpeechAnalyzer requires macOS 26.") }
    let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
    let locale = try XCTUnwrap(resolved)
    let live = SpeechTranscriber(locale: locale, transcriptionOptions: [],
      reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange])
    let saved = SpeechTranscriber(locale: locale, transcriptionOptions: [],
      reportingOptions: [], attributeOptions: [.audioTimeRange])
    for (name, module) in [("live", live), ("saved", saved)] {
      let before = await AssetInventory.status(forModules: [module])
      let request = try await AssetInventory.assetInstallationRequest(supporting: [module])
      let after = await AssetInventory.status(forModules: [module])
      let report = "APPLE_SPEECH_ASSET configuration=\(name) locale=\(locale.identifier(.bcp47)) before=\(before) request=\(request == nil ? "nil" : "available") after=\(after)"
      XCTContext.runActivity(named: report) { activity in
        let attachment = XCTAttachment(string: report)
        attachment.lifetime = .keepAlways
        activity.add(attachment)
      }
    }
  }

  /// A synthetic local fixture exercises the adapter without touching a library.
  func testAppleSavedFileAdapterOnSyntheticAudio() async throws {
    guard let path = ProcessInfo.processInfo.environment["OPEN_SCRIBE_SAVED_FILE_FIXTURE"] else {
      throw XCTSkip("Pass OPEN_SCRIBE_SAVED_FILE_FIXTURE to exercise Apple Speech.")
    }
    guard #available(macOS 26.0, *) else { throw XCTSkip("SpeechAnalyzer requires macOS 26.") }
    let file = URL(fileURLWithPath: path)
    let original = try Data(contentsOf: file)
    do {
      _ = try await AppleSavedFileTranscriber.transcribe(
        file: file, locale: Locale(identifier: "zz-ZZ"))
      XCTFail("A missing language must not fall back to a different one")
    } catch AppleSavedFileTranscriber.Failure.languageNotInstalled {}
    let segments = try await AppleSavedFileTranscriber.transcribe(file: file, locale: Locale(identifier: "en-US"))
    XCTAssertFalse(segments.isEmpty)
    XCTAssertTrue(segments.allSatisfy { $0.start >= 0 && $0.end >= $0.start })
    XCTAssertEqual(try Data(contentsOf: file), original)
  }
  /// Opt-in to an installed Apple Speech asset and two generated 48 kHz mono
  /// int16 fixtures. The real Meet socket and Rust store run inside the test;
  /// the microphone backend supplies a spoken fixture without opening a device.
  func testSpokenMeetAndMicrophoneReachLabeledLiveDrafts() async throws {
    guard let path = ProcessInfo.processInfo.environment["OPEN_SCRIBE_SPOKEN_MEET_FIXTURE"] else {
      throw XCTSkip("Pass OPEN_SCRIBE_SPOKEN_MEET_FIXTURE to run the device speech qualification.")
    }
    guard #available(macOS 26.0, *),
      await LiveCaptionTranscriber.installedLocale(closestTo: .current) != nil else {
      throw XCTSkip("This test process cannot access the installed Apple Speech asset.")
    }
    let fixtures = URL(fileURLWithPath: path, isDirectory: true)
    let micPCM = try Data(contentsOf: fixtures.appendingPathComponent("mic.s16le"))
    let meetPCM = try Data(contentsOf: fixtures.appendingPathComponent("meet.s16le"))
    XCTAssertGreaterThan(micPCM.count, 96_000)
    XCTAssertGreaterThan(meetPCM.count, 96_000)

    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let name = "app.open-scribe.test.spoken.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let captions = LiveCaptionModel(defaults: defaults, suspended: false)
    let injection = SpokenMicrophoneFactory()
    var environment = harness.controller.environment
    environment.captureFactory = { injection.make($0) }
    environment.liveCaptions = captions
    environment.hostTime = { mach_absolute_time() }
    environment.systemCaptureFactory = { writer, selection in
      guard let peer = selection.meetConnection else { throw SystemAudioCaptureAdapterError.streamStopped }
      return MeetTabCaptureAdapter(writer: writer, connection: peer)
    }
    environment.screenCaptureAuthorized = { XCTFail("Meet must not query screen access"); return false }
    let recorder = LiveMicrophoneRecordingController(environment: environment)
    recorder.selectCaptureSource(.microphoneOnly)
    var presented: String?
    let coordinator = MeetRecordingCoordinator(recorder: recorder, busy: { false },
      showTranscript: { presented = $0 }, refresh: {})
    defer { withExtendedLifetime(coordinator) {} }
    var sockets: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw POSIXError(.EIO) }
    var timeout = timeval(tv_sec: 4, tv_usec: 0)
    for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
      XCTAssertEqual(setsockopt(sockets[1], SOL_SOCKET, option, &timeout,
        socklen_t(MemoryLayout.size(ofValue: timeout))), 0)
    }
    let wire = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
    defer { try? wire.close() }
    coordinator.accept(MeetTabConnection(fd: sockets[0]))
    try sendSpokenFixtureMessage(["type": "start"], wire)
    try await expectSpokenReply("ready", from: wire)
    try await waitForSpokenFixture("Meet recording prepared") { presented != nil }
    let sessionId = try XCTUnwrap(presented)
    let mic = try XCTUnwrap(injection.source)
    let blockSize = 4_800
    let speechBlocks = (max(micPCM.count, meetPCM.count) + blockSize - 1) / blockSize
    let microphoneStart = mach_absolute_time()
    let start = ContinuousClock.now
    var sequence = 0
    var sawMicrophone = false
    var sawMeet = false

    // The analyzer may start after capture. Keep delivering real-clock silence
    // until it attaches, so the spoken beginning never depends on warm-up time.
    for _ in 0..<160 {
      let silence = Data(repeating: 0, count: blockSize)
      try await writeSpokenFixtureBlock(silence, meet: silence, sequence: sequence,
        microphoneStart: microphoneStart, start: start, mic: mic, wire: wire)
      sequence += 1
      if captions.isListening, recorder.phase == .capturing { break }
    }
    XCTAssertTrue(captions.isListening)
    XCTAssertEqual(recorder.phase, .capturing)
    for cursor in 0..<(speechBlocks + 70) {
      try await writeSpokenFixtureBlock(spokenFixturePacket(micPCM, cursor, blockSize),
        meet: spokenFixturePacket(meetPCM, cursor, blockSize), sequence: sequence,
        microphoneStart: microphoneStart, start: start, mic: mic, wire: wire)
      sequence += 1
      let readable = captions.lines + captions.current.values
      sawMicrophone = sawMicrophone || readable.contains {
        $0.source == .microphone && $0.speaker == "You" && $0.text.localizedCaseInsensitiveContains("apples")
      }
      sawMeet = sawMeet || readable.contains {
        $0.source == .computer && $0.speaker == "Others" && $0.text.localizedCaseInsensitiveContains("harbor")
      }
    }
    XCTAssertTrue(sawMicrophone, "Microphone words never appeared under You while recording")
    XCTAssertTrue(sawMeet, "Meet words never appeared under Others while recording")
    try sendSpokenFixtureMessage(["type": "stop"], wire)
    try await expectSpokenReply("stopped", from: wire)
    try await waitForSpokenFixture("both tracks saved") { recorder.phase == .saved }

    let library = try NativeTranscriptLibrary.open(managedRoot: harness.root.path)
    let drafts = try library.document(sessionId: sessionId).filter { $0.finality == .draft }
    let local = try XCTUnwrap(drafts.first { $0.speakerLabel == "You" && $0.effectiveText.localizedCaseInsensitiveContains("apples") })
    let remote = try XCTUnwrap(drafts.first { $0.speakerLabel == "Others" && $0.effectiveText.localizedCaseInsensitiveContains("harbor") })
    XCTAssertEqual(local.trackId, mic.trackId)
    XCTAssertNotEqual(local.trackId, remote.trackId)
    XCTAssertGreaterThan(local.endNanoseconds, local.startNanoseconds)
    XCTAssertGreaterThan(remote.endNanoseconds, remote.startNanoseconds)
    XCTAssertEqual(Set(try harness.preparation.playbackTimeline(sessionId: sessionId).map(\.trackId)),
      Set([local.trackId, remote.trackId]))
  }

  func spokenFixturePacket(_ pcm: Data, _ sequence: Int, _ blockSize: Int) -> Data {
    let start = min(sequence * blockSize, pcm.count)
    var block = Data(pcm[start..<min(pcm.count, start + blockSize)])
    block.append(Data(repeating: 0, count: blockSize - block.count))
    return block
  }

  private func writeSpokenFixtureBlock(_ microphone: Data, meet: Data, sequence: Int,
    microphoneStart: UInt64, start: ContinuousClock.Instant, mic: SpokenMicrophone,
    wire: FileHandle) async throws {
    try await ContinuousClock().sleep(until: start.advanced(by: .milliseconds(50 * (sequence + 1))))
    try mic.emit(microphone, at: microphoneStart + AVAudioTime.hostTime(forSeconds: Double(sequence) * 0.05))
    try sendSpokenFixtureMessage(["type": "audio", "sequence": sequence, "pcm": meet.base64EncodedString()], wire)
    try await expectSpokenReply("ack", sequence: sequence, from: wire)
  }

  private func expectSpokenReply(_ expected: String, sequence: Int? = nil, from wire: FileHandle) async throws {
    try await Task.detached {
      func readExactly(_ count: Int) throws -> Data {
        var bytes = Data()
        while bytes.count < count {
          guard let part = try wire.read(upToCount: count - bytes.count), !part.isEmpty else {
            throw POSIXError(.ECONNRESET)
          }
          bytes.append(part)
        }
        return bytes
      }
      // The durable first-sample notification may precede an acknowledgment.
      for _ in 0..<2 {
        let size = try readExactly(4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        guard (1...16_384).contains(size) else { throw POSIXError(.EMSGSIZE) }
        let reply = try JSONSerialization.jsonObject(with: readExactly(Int(size))) as? [String: Any]
        if reply?["type"] as? String == "recording" { continue }
        guard reply?["type"] as? String == expected, reply?["sequence"] as? Int == sequence else {
          throw NSError(domain: "MeetSpokenFixture", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Expected \(expected), received \(reply?["message"] ?? reply?["type"] ?? "invalid reply")"
          ])
        }
        return
      }
      throw POSIXError(.EPROTO)
    }.value
  }

  private func sendSpokenFixtureMessage(_ object: [String: Any], _ wire: FileHandle) throws {
    let payload = try JSONSerialization.data(withJSONObject: object)
    var size = UInt32(payload.count).littleEndian
    var frame = withUnsafeBytes(of: &size) { Data($0) }
    frame.append(payload)
    try wire.write(contentsOf: frame)
  }

  @nonobjc func waitForSpokenFixture(_ label: String, _ predicate: @escaping () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(predicate(), label)
  }
}

final class SpokenMicrophoneFactory: @unchecked Sendable {
  private(set) var source: SpokenMicrophone?
  func make(_ writer: ManagedSegmentWriting) -> SpokenMicrophone {
    let next = SpokenMicrophone(writer: writer)
    source = next
    return next
  }
}

final class SpokenMicrophone: MicrophoneCapturing, @unchecked Sendable {
  private let core: CaptureSourceCore
  private let format: AVAudioFormat
  private var firstSample: MicrophoneFirstSampleHandler?
  let trackId: String
  var liveAudio: LiveAudioListenerSlot { core.liveAudio }

  init(writer: ManagedSegmentWriting) {
    core = CaptureSourceCore(writer: writer)
    trackId = writer.authorization.trackId
    format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
      channels: AVAudioChannelCount(writer.authorization.channels), interleaved: false)!
  }

  func start(onFirstSample: @escaping MicrophoneFirstSampleHandler,
    onObservation: @escaping MicrophoneHealthHandler, onFailure: @escaping MicrophoneFailureHandler) throws {
    firstSample = onFirstSample
  }

  func stop() -> UInt64? { core.lastWrittenHostTime }

  func emit(_ bytes: Data, at hostTime: UInt64) throws {
    let samples = AVAudioFrameCount(bytes.count / 2)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: samples))
    buffer.frameLength = samples
    let channels = try XCTUnwrap(buffer.int16ChannelData)
    for channel in 0..<Int(format.channelCount) {
      bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: channels[channel], count: bytes.count))
    }
    if let receipt = try core.write(buffer, hostTime: hostTime).firstSample { firstSample?(receipt) }
  }
}
