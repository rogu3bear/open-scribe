import AVFoundation
import CoreMedia
import ScreenCaptureKit
import XCTest

@testable import OpenScribeApp

/// Forwards to the real CAF writer and signals after every write so a test can
/// pace emission to the writer queue instead of exhausting the capture pool.
private final class PacedCAFWriter: CapturedAudioWriting, @unchecked Sendable {
  let inner: ManagedCAFWriter
  let wrote = DispatchSemaphore(value: 0)

  init(inner: ManagedCAFWriter) { self.inner = inner }

  func writeCapturedBuffer(_ input: AVAudioPCMBuffer) throws -> AVAudioFrameCount {
    defer { wrote.signal() }
    return try inner.writeCapturedBuffer(input)
  }

  func writeCapturedBuffer(_ input: AVAudioPCMBuffer, hostTime: UInt64) throws
    -> AVAudioFrameCount
  {
    defer { wrote.signal() }
    return try inner.writeCapturedBuffer(input, hostTime: hostTime)
  }

  func firstSampleReceipt(hostTime: UInt64, frameCount: UInt64) throws
    -> NativeFirstSampleReceipt
  {
    try inner.firstSampleReceipt(hostTime: hostTime, frameCount: frameCount)
  }

  func awaitWrite(file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(wrote.wait(timeout: .now() + 5), .success, "write did not land", file: file, line: line)
  }
}

/// Accepts every buffer without touching disk.
private final class AcceptingWriter: CapturedAudioWriting, @unchecked Sendable {
  func writeCapturedBuffer(_ input: AVAudioPCMBuffer) throws -> AVAudioFrameCount {
    input.frameLength
  }

  func firstSampleReceipt(hostTime: UInt64, frameCount: UInt64) throws
    -> NativeFirstSampleReceipt
  {
    NativeFirstSampleReceipt(
      sessionId: "session-tap", trackId: "track-tap", segmentId: "segment-tap",
      openToken: "token-tap", writerGeneration: 1, relativePath: "audio/tap.caf",
      firstSampleHostTime: hostTime, firstSampleFrameCount: frameCount, observedByteLength: 0
    )
  }
}

private struct SegmentRun {
  let bytes: Data
  let finalSampleCount: UInt64
}

final class LiveAudioTapTests: XCTestCase {
  private static let frames: AVAudioFrameCount = 4_096
  private var managedRoots: [URL] = []

  override func tearDownWithError() throws {
    for root in managedRoots { try? FileManager.default.removeItem(at: root) }
    managedRoots.removeAll()
    try super.tearDownWithError()
  }

  // MARK: - Ring

  func testRingIsOffByDefaultAndCopiesNothing() throws {
    let ring = LiveAudioTapRing(source: .microphone, capacityFrames: 1_000, capacityChunks: 4)
    XCTAssertFalse(ring.isEnabled)
    ring.offer(try Self.buffer(frames: 100, seed: 1), hostTime: 1)
    XCTAssertEqual(ring.pendingFrameCount, 0)
    XCTAssertEqual(ring.droppedFrameCount, 0)
    XCTAssertTrue(ring.readPending().isEmpty)
  }

  func testOverflowDropsOldestChunksAndCountsTheirFrames() throws {
    let ring = LiveAudioTapRing(
      source: .systemAudio, capacityFrames: 1_000, capacityChunks: 64, enabled: true)
    for hostTime in UInt64(1)...15 {
      ring.offer(try Self.buffer(frames: 100, seed: Int(hostTime)), hostTime: hostTime)
    }
    XCTAssertEqual(ring.pendingFrameCount, 1_000)
    XCTAssertEqual(ring.droppedFrameCount, 500, "chunks 1...5 are the oldest 500 frames")
    let chunks = ring.readPending()
    XCTAssertEqual(chunks.map(\.hostTime), Array(UInt64(6)...15))
    XCTAssertEqual(chunks.map(\.source), Array(repeating: .systemAudio, count: 10))
    XCTAssertEqual(ring.pendingFrameCount, 0)
    XCTAssertEqual(ring.droppedFrameCount, 500, "reading is not dropping")
    ring.offer(try Self.buffer(frames: 100, seed: 16), hostTime: 16)
    XCTAssertEqual(ring.readPending().map(\.hostTime), [16])
  }

  func testChunkSlotsEvictOldestAndOversizedChunkIsRefused() throws {
    let ring = LiveAudioTapRing(
      source: .microphone, capacityFrames: 10_000, capacityChunks: 3, enabled: true)
    for hostTime in UInt64(1)...5 {
      ring.offer(try Self.buffer(frames: 10, seed: Int(hostTime)), hostTime: hostTime)
    }
    XCTAssertEqual(ring.droppedFrameCount, 20)
    XCTAssertEqual(ring.readPending().map(\.hostTime), [3, 4, 5])
    ring.offer(try Self.buffer(frames: 10_001, seed: 9), hostTime: 9)
    XCTAssertEqual(ring.pendingFrameCount, 0)
    XCTAssertEqual(ring.droppedFrameCount, 20 + 10_001)
  }

  func testChunksAreIndependentCopies() throws {
    let ring = LiveAudioTapRing(source: .microphone, enabled: true)
    let source = try Self.buffer(frames: 8, seed: 3)
    let expected = Array(UnsafeBufferPointer(start: source.floatChannelData![0], count: 8))
    ring.offer(source, hostTime: 7)
    memset(source.floatChannelData![0], 0, 8 * MemoryLayout<Float>.size)
    let chunk = try XCTUnwrap(ring.readPending().first)
    XCTAssertEqual(chunk.frameCount, 8)
    XCTAssertEqual(chunk.buffer.format, source.format)
    XCTAssertEqual(Array(UnsafeBufferPointer(start: chunk.buffer.floatChannelData![0], count: 8)), expected)
  }

  // MARK: - A consumer holding the lock never stalls the producer

  func testOfferRefusedWhileConsumerHoldsLockIsCountedWithoutWaiting() throws {
    let ring = LiveAudioTapRing(
      source: .microphone, capacityFrames: 1_000, capacityChunks: 4, enabled: true)
    // A chunk is the tap's own Sendable box for a buffer crossing to a queue.
    let boxed = LiveAudioTapChunk(
      source: .microphone, hostTime: 0, buffer: try Self.buffer(frames: 100, seed: 1))
    let producer = DispatchQueue(label: "live-tap-producer")
    let offered = DispatchSemaphore(value: 0)
    ring.holdingLock {
      // The writer queue offers while a read holds the lock: it must return
      // at once, before the lock is released, with nothing copied.
      producer.async {
        ring.offer(boxed.buffer, hostTime: 1)
        offered.signal()
      }
      XCTAssertEqual(offered.wait(timeout: .now() + 5), .success, "offer waited on the lock")
    }
    XCTAssertEqual(ring.pendingFrameCount, 0, "a refused chunk is not copied")
    XCTAssertEqual(ring.droppedFrameCount, 100, "the refusal is visible without a later offer")
    XCTAssertEqual(ring.droppedFrameCount, 100, "reading the count is not dropping")
    XCTAssertTrue(ring.readPending().isEmpty)

    ring.holdingLock {
      producer.sync { ring.offer(boxed.buffer, hostTime: 2) }
    }
    ring.offer(boxed.buffer, hostTime: 3)
    XCTAssertEqual(ring.readPending().map(\.hostTime), [3], "a later offer lands normally")
    XCTAssertEqual(ring.droppedFrameCount, 200, "both refusals are counted exactly once")
  }

  func testOfferRefusedWhileDisabledIsNotADrop() throws {
    let ring = LiveAudioTapRing(source: .microphone, capacityFrames: 1_000, capacityChunks: 4)
    let boxed = LiveAudioTapChunk(
      source: .microphone, hostTime: 0, buffer: try Self.buffer(frames: 100, seed: 1))
    let producer = DispatchQueue(label: "live-tap-producer")
    ring.holdingLock { producer.sync { ring.offer(boxed.buffer, hostTime: 1) } }
    XCTAssertEqual(ring.droppedFrameCount, 0, "an off ring would have copied nothing")
    ring.setEnabled(true)
    XCTAssertEqual(ring.droppedFrameCount, 0)
    XCTAssertTrue(ring.readPending().isEmpty)
  }

  func testDisablingClearsPendingChunksButKeepsTheCumulativeDroppedCount() throws {
    let ring = LiveAudioTapRing(
      source: .systemAudio, capacityFrames: 300, capacityChunks: 8, enabled: true)
    for hostTime in UInt64(1)...5 {
      ring.offer(try Self.buffer(frames: 100, seed: Int(hostTime)), hostTime: hostTime)
    }
    XCTAssertEqual(ring.pendingFrameCount, 300)
    XCTAssertEqual(ring.droppedFrameCount, 200)
    let producer = DispatchQueue(label: "live-tap-producer")
    let boxed = LiveAudioTapChunk(
      source: .systemAudio, hostTime: 0, buffer: try Self.buffer(frames: 100, seed: 9))
    ring.holdingLock { producer.sync { ring.offer(boxed.buffer, hostTime: 6) } }

    ring.setEnabled(false)

    XCTAssertFalse(ring.isEnabled)
    XCTAssertEqual(ring.pendingFrameCount, 0, "pending chunks are discarded")
    XCTAssertTrue(ring.readPending().isEmpty)
    XCTAssertEqual(
      ring.droppedFrameCount, 300,
      "evictions and the refusal while enabled survive disabling; discards are not drops")
    ring.offer(boxed.buffer, hostTime: 7)
    XCTAssertEqual(ring.droppedFrameCount, 300, "an off ring drops nothing")

    ring.setEnabled(true)
    for hostTime in UInt64(8)...11 {
      ring.offer(try Self.buffer(frames: 100, seed: Int(hostTime)), hostTime: hostTime)
    }
    XCTAssertEqual(ring.droppedFrameCount, 400, "the count keeps accumulating after re-enable")
    XCTAssertEqual(ring.readPending().map(\.hostTime), [9, 10, 11])
  }

  // MARK: - Writer bytes are untouched by a stalled consumer

  func testStalledConsumerLeavesMicrophoneSegmentBytesIdentical() throws {
    let plain = try recordMicrophoneSegment(tap: nil, buffers: 12)
    let stalled = LiveAudioTapRing(
      source: .microphone, capacityFrames: UInt64(Self.frames) * 2, capacityChunks: 4, enabled: true)
    let tapped = try recordMicrophoneSegment(tap: stalled, buffers: 12)
    XCTAssertGreaterThan(stalled.droppedFrameCount, 0, "the ring must have overflowed")
    XCTAssertEqual(stalled.pendingFrameCount, UInt64(Self.frames) * 2, "nobody read the ring")
    XCTAssertEqual(plain.finalSampleCount, tapped.finalSampleCount)
    XCTAssertEqual(plain.finalSampleCount, 12 * UInt64(Self.frames))
    XCTAssertEqual(plain.bytes, tapped.bytes)
  }

  func testStalledConsumerLeavesSystemAudioSegmentBytesIdentical() async throws {
    let plain = try await recordSystemAudioSegment(tap: nil, buffers: 12)
    let stalled = LiveAudioTapRing(
      source: .systemAudio, capacityFrames: UInt64(Self.frames) * 2, capacityChunks: 4, enabled: true)
    let tapped = try await recordSystemAudioSegment(tap: stalled, buffers: 12)
    XCTAssertGreaterThan(stalled.droppedFrameCount, 0, "the ring must have overflowed")
    XCTAssertEqual(stalled.pendingFrameCount, UInt64(Self.frames) * 2, "nobody read the ring")
    XCTAssertEqual(plain.finalSampleCount, tapped.finalSampleCount)
    XCTAssertEqual(plain.finalSampleCount, 12 * UInt64(Self.frames))
    XCTAssertEqual(plain.bytes, tapped.bytes)
  }

  // MARK: - Source tag, host time, and order through the adapters

  func testMicrophoneChunksCarrySourceTagHostTimeAndOldestDropFirst() throws {
    let format = try Self.inputFormat(channels: 1)
    let backend = FakeMicrophoneBackend(inputFormat: format)
    let ring = LiveAudioTapRing(
      source: .microphone, capacityFrames: UInt64(Self.frames) * 3, capacityChunks: 8, enabled: true)
    let adapter = MicrophoneCaptureAdapter(backend: backend, writer: AcceptingWriter(), liveTap: ring)
    try adapter.start(onFirstSample: { _ in }, onFailure: { _ in XCTFail("capture failed") })
    for index in 1...5 {
      backend.emit(try Self.buffer(frames: Self.frames, format: format, seed: index), hostTime: UInt64(index) * 1_000)
    }
    _ = adapter.stop()
    let chunks = ring.readPending()
    XCTAssertEqual(chunks.map(\.hostTime), [3_000, 4_000, 5_000])
    XCTAssertEqual(chunks.map(\.source), [.microphone, .microphone, .microphone])
    XCTAssertEqual(ring.droppedFrameCount, UInt64(Self.frames) * 2)
    for (chunk, seed) in zip(chunks, 3...5) {
      XCTAssertEqual(chunk.frameCount, Self.frames)
      XCTAssertEqual(chunk.buffer.format, format)
      XCTAssertEqual(chunk.buffer.floatChannelData![0][0], Self.sample(frame: 0, seed: seed))
      XCTAssertEqual(chunk.buffer.floatChannelData![0][4_095], Self.sample(frame: 4_095, seed: seed))
    }
  }

  func testSystemAudioChunksCarrySourceTagAndHostTime() async throws {
    let backend = SystemStreamFake()
    let ring = LiveAudioTapRing(source: .systemAudio, enabled: true)
    let adapter = SystemAudioCaptureAdapter(writer: AcceptingWriter(), stream: backend, liveTap: ring)
    try await adapter.start(onFirstSample: { _ in }, onFailure: { _ in XCTFail("capture failed") })
    let clock = try XCTUnwrap(backend.synchronizationClock)
    var expectedHostTimes: [UInt64] = []
    for index in 1...3 {
      let presentation = CMTime(value: CMTimeValue(index) * 1_000_000_000, timescale: 1_000_000_000)
      backend.emit(try Self.sample(frames: Self.frames, channels: 1, seed: index, presentation: presentation))
      expectedHostTimes.append(
        try XCTUnwrap(SystemAudioCaptureAdapter.hostTime(from: presentation, synchronizationClock: clock)))
    }
    _ = try await adapter.stop()
    let chunks = ring.readPending()
    XCTAssertEqual(chunks.map(\.source), [.systemAudio, .systemAudio, .systemAudio])
    XCTAssertEqual(chunks.map(\.hostTime), expectedHostTimes)
    XCTAssertEqual(chunks.map(\.frameCount), [Self.frames, Self.frames, Self.frames])
    XCTAssertEqual(chunks[1].buffer.floatChannelData![0][5], Self.sample(frame: 5, seed: 2))
    XCTAssertEqual(ring.droppedFrameCount, 0)
  }

  // MARK: - Helpers

  private func openSegment(sourceKind: NativeMediaSourceKind, title: String) throws
    -> (NativeRecordingPreparation, NativeMediaOpenAuthorization, ManagedCAFWriter)
  {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("open-scribe-live-tap-tests", isDirectory: true)
      .appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
    managedRoots.append(root)
    let controller = try NativeRecordingPreparation.open(managedRoot: root.path)
    let prepared = try controller.prepareSessionWithRequiredSources(
      title: title, requiredSources: [sourceKind])
    let authorization = try controller.authorizeInitialMedia(
      sessionId: prepared.sessionId, sourceKind: sourceKind, sourceDisplayName: "Synthetic \(sourceKind)")
    let writer = try ManagedCAFWriter(authorization: authorization)
    _ = try controller.acceptMediaOpen(receipt: writer.receipt())
    return (controller, authorization, writer)
  }

  private func recordMicrophoneSegment(tap: LiveAudioTapRing?, buffers: Int) throws -> SegmentRun {
    let (_, authorization, inner) = try openSegment(sourceKind: .microphone, title: "Live tap microphone")
    let writer = PacedCAFWriter(inner: inner)
    let format = try Self.inputFormat(channels: Int(authorization.channels))
    let backend = FakeMicrophoneBackend(inputFormat: format)
    let adapter = MicrophoneCaptureAdapter(backend: backend, writer: writer, liveTap: tap)
    try adapter.start(onFirstSample: { _ in }, onFailure: { _ in XCTFail("capture failed") })
    var hostTime: UInt64 = 1_000_000
    for index in 0..<buffers {
      backend.emit(try Self.buffer(frames: Self.frames, format: format, seed: index), hostTime: hostTime)
      writer.awaitWrite()
      hostTime += 85_333_333
    }
    let final = adapter.stop()
    let seal = try inner.sealSegmentReceipt(finalSampleHostTime: try XCTUnwrap(final))
    return SegmentRun(
      bytes: try Data(contentsOf: URL(fileURLWithPath: authorization.absolutePath)),
      finalSampleCount: seal.finalSampleCount)
  }

  private func recordSystemAudioSegment(tap: LiveAudioTapRing?, buffers: Int) async throws -> SegmentRun {
    let (_, authorization, inner) = try openSegment(sourceKind: .systemAudio, title: "Live tap system audio")
    let writer = PacedCAFWriter(inner: inner)
    let backend = SystemStreamFake()
    let adapter = SystemAudioCaptureAdapter(writer: writer, stream: backend, liveTap: tap)
    try await adapter.start(onFirstSample: { _ in }, onFailure: { _ in XCTFail("capture failed") })
    for index in 0..<buffers {
      let presentation = CMTime(
        value: 1_000_000_000 + CMTimeValue(index) * 85_333_333, timescale: 1_000_000_000)
      backend.emit(
        try Self.sample(
          frames: Self.frames, channels: Int(authorization.channels), seed: index,
          presentation: presentation))
      writer.awaitWrite()
    }
    let final = try await adapter.stop()
    let seal = try inner.sealSegmentReceipt(finalSampleHostTime: try XCTUnwrap(final))
    return SegmentRun(
      bytes: try Data(contentsOf: URL(fileURLWithPath: authorization.absolutePath)),
      finalSampleCount: seal.finalSampleCount)
  }

  private static func inputFormat(channels: Int) throws -> AVAudioFormat {
    try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
        channels: AVAudioChannelCount(channels), interleaved: false))
  }

  private static func sample(frame: Int, seed: Int) -> Float {
    Float((frame + seed * 7) % 101) / 101
  }

  private static func buffer(
    frames: AVAudioFrameCount, format: AVAudioFormat? = nil, seed: Int
  ) throws -> AVAudioPCMBuffer {
    let format = try format ?? inputFormat(channels: 1)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    for channel in 0..<Int(format.channelCount) {
      let samples = try XCTUnwrap(buffer.floatChannelData?[channel])
      for frame in 0..<Int(frames) { samples[frame] = sample(frame: frame, seed: seed + channel) }
    }
    return buffer
  }

  private static func sample(
    frames: AVAudioFrameCount, channels: Int, seed: Int, presentation: CMTime
  ) throws -> CMSampleBuffer {
    let format = try inputFormat(channels: channels)
    let pcm = try buffer(frames: frames, format: format, seed: seed)
    var timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: 48_000),
      presentationTimeStamp: presentation, decodeTimeStamp: .invalid)
    var sampleBuffer: CMSampleBuffer?
    XCTAssertEqual(
      CMSampleBufferCreate(
        allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
        makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
        sampleCount: CMItemCount(frames), sampleTimingEntryCount: 1, sampleTimingArray: &timing,
        sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sampleBuffer
      ), noErr)
    let result = try XCTUnwrap(sampleBuffer)
    XCTAssertEqual(
      CMSampleBufferSetDataBufferFromAudioBufferList(
        result, blockBufferAllocator: kCFAllocatorDefault,
        blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0,
        bufferList: pcm.audioBufferList
      ), noErr)
    XCTAssertEqual(CMSampleBufferSetDataReady(result), noErr)
    return result
  }
}
