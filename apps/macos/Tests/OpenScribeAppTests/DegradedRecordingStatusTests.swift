import Foundation
import XCTest

@testable import OpenScribeApp

/// One source lost while the other keeps recording must read
/// "Recording — degraded": never plain "Recording", never "Recording stopped".
@MainActor
final class DegradedRecordingStatusTests: XCTestCase {
  private func snapshot(lost: NativeMediaSourceKind?) -> NativeRuntimeSessionSnapshot {
    NativeRuntimeSessionSnapshot(
      sessionId: "degraded-session", title: "Meeting", lifecycle: "recording",
      health: lost == nil ? "healthy" : "degraded", elapsedSeconds: 2,
      journalDurable: true, mediaFilesOpen: true, interruptionReason: nil,
      recovered: false, hasCaptureTimeline: true,
      sources: [
        NativeRuntimeSourceSnapshot(
          kind: .microphone, displayName: "Mac microphone",
          lifecycle: lost == .microphone ? "failed" : "capturing"),
        NativeRuntimeSourceSnapshot(
          kind: .systemAudio, displayName: "Mac system audio",
          lifecycle: lost == .systemAudio ? "failed" : "capturing"),
      ], playableMedia: nil)
  }

  func testMicrophoneLostWhileSystemAudioContinuesReadsDegraded() {
    let session = RuntimeSessionPresentation(native: snapshot(lost: .microphone))
    XCTAssertEqual(session.statusText, "Recording — degraded")
    XCTAssertEqual(session.statusText(hasPreservedAudio: true), "Recording — degraded")
  }

  func testSystemAudioLostWhileMicrophoneContinuesReadsDegraded() {
    let session = RuntimeSessionPresentation(native: snapshot(lost: .systemAudio))
    XCTAssertEqual(session.statusText, "Recording — degraded")
    XCTAssertEqual(session.statusText(hasPreservedAudio: true), "Recording — degraded")
  }

  /// The gate read a snapshot already in flight when the source failure was
  /// journaled, so it saw the healthy session. A fresh-snapshot request must
  /// only be satisfied by a read that started after it.
  func testFreshSnapshotAfterSourceLossNeverReportsThePreLossRead() async throws {
    for lost in [NativeMediaSourceKind.microphone, .systemAudio] {
      let state = SourceLossState()
      let healthy = snapshot(lost: nil)
      let degraded = snapshot(lost: lost)
      let store = RuntimeLibraryStore(
        snapshotProvider: {
          let failed = state.readAndHoldFirst()
          return NativeRuntimeLibrarySnapshot(
            currentSession: failed ? degraded : healthy, savedSessions: [])
        },
        announce: { _ in }, startsPolling: false)
      // The first read has sampled the healthy session and is still in flight.
      try await waitFor { state.firstReadHeld }
      state.loseSource()
      let fresh = store.requestFreshSnapshot()
      state.releaseFirstRead()
      // The held read sampled the healthy session; it must not satisfy this.
      XCTAssertEqual(fresh, 2)
      try await waitFor { store.appliedRead >= fresh }
      let status = store.currentSession?.statusText
      XCTAssertEqual(status, "Recording — degraded", "lost \(lost)")
      XCTAssertNotEqual(status, "Recording stopped")
    }
  }

  private func waitFor(_ predicate: () -> Bool) async throws {
    for _ in 0..<500 {
      if predicate() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("condition timed out")
  }
}

private final class SourceLossState: @unchecked Sendable {
  private let lock = NSLock()
  private let gate = DispatchSemaphore(value: 0)
  private var reads = 0
  private var held = false
  private var lost = false

  var firstReadHeld: Bool { lock.withLock { held } }
  func loseSource() { lock.withLock { lost = true } }
  func releaseFirstRead() { gate.signal() }

  /// Samples the source state, then holds only the first read open.
  func readAndHoldFirst() -> Bool {
    let (failed, first) = lock.withLock { () -> (Bool, Bool) in
      reads += 1
      if reads == 1 { held = true }
      return (lost, reads == 1)
    }
    if first { gate.wait() }
    return failed
  }
}
