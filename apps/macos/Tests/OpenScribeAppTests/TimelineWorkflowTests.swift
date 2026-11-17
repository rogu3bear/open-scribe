import AVFoundation
import XCTest

@testable import OpenScribeApp

final class TimelineWorkflowTests: XCTestCase {
  func testDeletionWaitsForNativeMixdownAndCancellationKeepsTheAcceptedMix() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let capture = try TimelineRuntimeProof.capture(root: root)
    _ = try TimelineRuntimeProof.verify(root: root, sessionId: capture.sessionId)
    let preparation = try NativeRecordingPreparation.open(managedRoot: root.path)
    let library = try NativeTranscriptLibrary.open(managedRoot: root.path)
    let sessionId = capture.sessionId
    let mix = try ValidatedMixdownBuilder.buildIfNeeded(
      preparation: preparation, sessionId: capture.sessionId, storagePath: root.path,
      beforeEncoding: {
        XCTAssertThrowsError(try library.beginDeletion(sessionId: sessionId)) { error in
          XCTAssertEqual(error as? NativeStorageError, .InvalidState)
        }
      })
    let inventory = try library.beginDeletion(sessionId: capture.sessionId)
    XCTAssertGreaterThan(inventory.exportFiles, 0)
    try library.abandonDeletion(sessionId: capture.sessionId)
    XCTAssertEqual(
      try preparation.validatedMixdown(sessionId: capture.sessionId)?.digestSha256, mix.digestSha256
    )
    withExtendedLifetime(capture) {}
  }

  func testFailedNativeMixdownReleasesDeletionAdmissionAfterOutputCleanup() throws {
    enum InjectedFailure: Error { case encoding }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let capture = try TimelineRuntimeProof.capture(root: root)
    _ = try TimelineRuntimeProof.verify(root: root, sessionId: capture.sessionId)
    let preparation = try NativeRecordingPreparation.open(managedRoot: root.path)
    let library = try NativeTranscriptLibrary.open(managedRoot: root.path)
    XCTAssertThrowsError(
      try ValidatedMixdownBuilder.buildIfNeeded(
        preparation: preparation, sessionId: capture.sessionId, storagePath: root.path,
        beforeEncoding: { throw InjectedFailure.encoding })
    ) { error in
      XCTAssertTrue(error is InjectedFailure)
    }
    let inventory = try library.beginDeletion(sessionId: capture.sessionId)
    XCTAssertEqual(inventory.exportFiles, 0, "failed output is removed before releasing activity")
    try library.abandonDeletion(sessionId: capture.sessionId)
    XCTAssertNil(try preparation.validatedMixdown(sessionId: capture.sessionId))
    withExtendedLifetime(capture) {}
  }

  func testTwoSegmentTracksRecoverAndRenderAtTheirOriginalOffsets() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let capture = try TimelineRuntimeProof.capture(root: root)
    let report = try TimelineRuntimeProof.verify(root: root, sessionId: capture.sessionId)
    XCTAssertEqual(report["segments"], 4)
    XCTAssertEqual(report["rendered_frames"], 1_548_000)
    XCTAssertEqual(
      try TimelineRuntimeProof.verify(root: root, sessionId: capture.sessionId), report)
    withExtendedLifetime(capture) {}
  }

  func testTimelineRejectsTimestampFreeCapture() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let capture = try TimelineRuntimeProof.capture(root: root)
    XCTAssertThrowsError(
      try capture.writers[0].writeCapturedBuffer(TimelineRuntimeProof.buffer(frames: 10, value: 1)))
  }

  func testRecoveredSourcesProduceAValidatedStereoMixWithoutReplacingTracks() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let capture = try TimelineRuntimeProof.capture(root: root)
    _ = try TimelineRuntimeProof.verify(root: root, sessionId: capture.sessionId)
    let preparation = try NativeRecordingPreparation.open(managedRoot: root.path)
    let mix = try ValidatedMixdownBuilder.buildIfNeeded(
      preparation: preparation, sessionId: capture.sessionId, storagePath: root.path)
    XCTAssertEqual(mix.expectedFrameCount, 1_548_000)
    XCTAssertEqual(mix.digestSha256.count, 64)
    let reopened = try NativeRecordingPreparation.open(managedRoot: root.path)
    XCTAssertEqual(
      try reopened.validatedMixdown(sessionId: capture.sessionId)?.digestSha256,
      mix.digestSha256)
    let lease = try XCTUnwrap(
      try reopened.leaseValidatedMixdown(sessionId: capture.sessionId))
    XCTAssertEqual(lease.playbackDescriptor().strategy, .chunkedM4a)
    let descriptor = try RecoveredPlaybackDescriptorReceipt(lease.playbackDescriptor())
    let source = try VerifiedDescriptorPlaybackSource.prepare(receipt: descriptor)
    let leasedDecoder = try CallbackCAFDecoder(
      source: source, fileTypeHint: descriptor.fileTypeHint, onClose: {})
    defer { leasedDecoder.close() }
    XCTAssertEqual(try leasedDecoder.read(maximumFrames: 1_024)?.format.channelCount, 2)
    XCTAssertEqual(
      try reopened.playbackTimeline(sessionId: capture.sessionId).count, 4)
    let decoded = try AVAudioFile(
      forReading: root.appendingPathComponent("Sessions")
        .appendingPathComponent(capture.sessionId)
        .appendingPathComponent(mix.relativePath))
    XCTAssertEqual(decoded.fileFormat.channelCount, 2)
    decoded.framePosition = 62_400
    let probe = try XCTUnwrap(
      AVAudioPCMBuffer(
        pcmFormat: decoded.processingFormat, frameCapacity: 1_024))
    try decoded.read(into: probe, frameCount: 1_024)
    XCTAssertEqual(probe.frameLength, 1_024)
    let samples = try XCTUnwrap(probe.floatChannelData)
    XCTAssertGreaterThan(samples[0][512] - samples[1][512], 0.15)
    withExtendedLifetime(capture) {}
  }

  func testSeekingRendersTheSameSamplesAsReadingFromTheStart() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let capture = try TimelineRuntimeProof.capture(root: root)
    _ = try TimelineRuntimeProof.verify(root: root, sessionId: capture.sessionId)
    let plan = try NativeRecordingPreparation.open(managedRoot: root.path)
      .playbackTimeline(sessionId: capture.sessionId)
    let full = try TimelinePCMReader(segments: plan)
    defer { full.close() }
    var left: [Float] = []
    while let buffer = try full.read(maximumFrames: 16_384) {
      left.append(
        contentsOf: UnsafeBufferPointer(
          start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
    // Inside the first segment, inside the second, and just after the start.
    for seconds in [0.5, 20.0, 31.25] {
      let frame = Int(seconds * 48_000)
      let seeked = try TimelinePCMReader(
        segments: plan, startNanoseconds: Int64(seconds * 1_000_000_000))
      defer { seeked.close() }
      let buffer = try XCTUnwrap(try seeked.read(maximumFrames: 4_096))
      let samples = Array(
        UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
      XCTAssertEqual(samples.count, 4_096)
      XCTAssertEqual(samples, Array(left[frame..<frame + samples.count]), "seek \(seconds)s")
    }
    withExtendedLifetime(capture) {}
  }

  /// Recovered microphone and computer audio stay playable together near the
  /// beginning, middle, and end. The boundary gap stays inside the 100 ms
  /// limit. This capture is 32.25 seconds, so it is not a two-hour measurement.
  func testBothChannelsStayPlayableNearTheBeginningMiddleAndEnd() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let capture = try TimelineRuntimeProof.capture(root: root)
    let preparation = try NativeRecordingPreparation.open(managedRoot: root.path)
    XCTAssertEqual(
      try preparation.recoverPlayableSessions().filter { $0.sessionId == capture.sessionId }.count,
      4)
    let plan = try preparation.playbackTimeline(sessionId: capture.sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    let boundaryGap = plan.filter { $0.sequence > 0 }.map { abs($0.gapNanoseconds) }.max()
    let gap = try XCTUnwrap(boundaryGap, "the continued segment is missing")
    XCTAssertLessThanOrEqual(
      gap, 100_000_000, "boundary gap \(gap) ns exceeds the 100 ms synchronization limit")

    let full = try TimelinePCMReader(segments: plan)
    defer { full.close() }
    var left: [Float] = []
    var right: [Float] = []
    while let buffer = try full.read(maximumFrames: 16_384) {
      let count = Int(buffer.frameLength)
      left.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: count))
      right.append(
        contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![1], count: count))
    }
    XCTAssertEqual(left.count, 1_548_000)
    XCTAssertEqual(right.count, left.count)
    XCTAssertLessThan(left.count, 48_000 * 7_200)
    XCTAssertEqual(Int64(left.count) * 1_000_000_000 / 48_000, 32_250_000_000)

    // 1.125s is microphone only, 16s is both sources, 32.125s is computer audio only.
    let moments: [Int64] = [1_125_000_000, 16_000_000_000, 32_125_000_000]
    for start in moments {
      let frame = Int((Double(start) / 1_000_000_000 * 48_000).rounded())
      let seeked = try TimelinePCMReader(segments: plan, startNanoseconds: start)
      defer { seeked.close() }
      XCTAssertEqual(seeked.playbackStartNanoseconds, start)
      let buffer = try XCTUnwrap(try seeked.read(maximumFrames: 4_096))
      let count = Int(buffer.frameLength)
      XCTAssertEqual(count, 4_096)
      let soughtLeft = Array(
        UnsafeBufferPointer(start: buffer.floatChannelData![0], count: count))
      let soughtRight = Array(
        UnsafeBufferPointer(start: buffer.floatChannelData![1], count: count))
      XCTAssertEqual(soughtLeft, Array(left[frame..<frame + count]), "left \(start)")
      XCTAssertEqual(soughtRight, Array(right[frame..<frame + count]), "right \(start)")
    }
    let beginning = Int((1.125 * 48_000).rounded())
    let middle = Int((16.0 * 48_000).rounded())
    let end = Int((32.125 * 48_000).rounded())
    XCTAssertGreaterThan(left[beginning], 0.05)
    XCTAssertEqual(left[beginning], right[beginning])
    XCTAssertGreaterThan(left[middle], right[middle])
    XCTAssertGreaterThan(left[end], 0)
    XCTAssertLessThan(right[end], 0)
    withExtendedLifetime(capture) {}
  }

  func testSourceDiscontinuityIsARealGapInRecoveredPlayback() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let capture = try TimelineRuntimeProof.capture(root: root)
    for (index, writer) in capture.writers.enumerated() {
      let first = try writer.firstSampleReceipt(hostTime: 0, frameCount: 0)
      _ = try writer.writeCapturedBuffer(
        TimelineRuntimeProof.buffer(
          frames: 4_800, value: index == 0 ? 8192 : 16384,
          channels: writer.authorization.channels, rightValue: index == 1 ? -8192 : nil),
        hostTime: first.firstSampleHostTime + AVAudioTime.hostTime(forSeconds: 32)
      )
    }
    let reopened = try NativeRecordingPreparation.open(managedRoot: root.path)
    XCTAssertEqual(try reopened.recoverPlayableSessions().count, 6)
    let plan = try reopened.playbackTimeline(sessionId: capture.sessionId)
    XCTAssertEqual(plan.filter { $0.gapNanoseconds > 900_000_000 }.count, 2)
    let reader = try TimelinePCMReader(segments: plan)
    defer { reader.close() }
    var position: Int64 = 0
    let gapFrame: Int64 = 1_560_000  // 32.5s: both sources have stopped; neither has resumed.
    var checked = false
    while let buffer = try reader.read(maximumFrames: 16_384) {
      if gapFrame >= position && gapFrame < position + Int64(buffer.frameLength) {
        XCTAssertEqual(buffer.floatChannelData![0][Int(gapFrame - position)], 0)
        checked = true
      }
      position += Int64(buffer.frameLength)
    }
    XCTAssertTrue(checked)
    withExtendedLifetime(capture) {}
  }
}
