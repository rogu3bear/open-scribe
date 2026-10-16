import Foundation
import XCTest

@testable import OpenScribeApp

/// UX Proof efe2d75 F1/F2: the header, sidebar, notice and controls must agree
/// from the first frame. Each check reads state in the same main-actor turn as
/// the triggering change, with no snapshot read in between.
@MainActor
final class CaptureFirstFrameTests: XCTestCase {
  private func healthyRecording(id: String = "first-frame") -> NativeRuntimeSessionSnapshot {
    NativeRuntimeSessionSnapshot(
      sessionId: id, title: "Meeting", lifecycle: "recording", health: "healthy",
      elapsedSeconds: 1, journalDurable: true, mediaFilesOpen: true,
      interruptionReason: nil, recovered: false, hasCaptureTimeline: true,
      sources: [
        NativeRuntimeSourceSnapshot(
          kind: .microphone, displayName: "Mac microphone", lifecycle: "capturing"),
        NativeRuntimeSourceSnapshot(
          kind: .systemAudio, displayName: "Mac system audio", lifecycle: "capturing"),
      ], playableMedia: nil)
  }

  /// F1: once the recorder reports the journaled source loss, the projection
  /// every surface reads says degraded in that same turn — never "Recording".
  func testF1SourceLossDegradesTheSessionInTheSameTurnAsTheNotice() async throws {
    let snapshot = healthyRecording()
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        NativeRuntimeLibrarySnapshot(currentSession: snapshot, savedSessions: [])
      },
      announce: { _ in }, startsPolling: false)
    try await waitFor { store.appliedRead >= 1 }
    XCTAssertEqual(store.currentSession?.statusText, "Recording")

    store.noteLiveSourceLoss(sessionId: snapshot.sessionId)
    // No await: this is the frame the notice first appears in.
    XCTAssertEqual(store.currentSession?.statusText, "Recording — degraded")
    XCTAssertEqual(store.currentSession?.isRecording, false)

    // A later snapshot that still predates the loss must not flip it back.
    let read = store.requestFreshSnapshot()
    try await waitFor { store.appliedRead >= read }
    XCTAssertEqual(store.currentSession?.statusText, "Recording — degraded")
  }

  func testF1SourceLossForAnotherSessionDoesNotTouchTheCurrentOne() async throws {
    let snapshot = healthyRecording()
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        NativeRuntimeLibrarySnapshot(currentSession: snapshot, savedSessions: [])
      },
      announce: { _ in }, startsPolling: false)
    try await waitFor { store.appliedRead >= 1 }
    store.noteLiveSourceLoss(sessionId: "other")
    XCTAssertEqual(store.currentSession?.statusText, "Recording")
  }

  /// F2: Stop and Save never appears while the window still reads
  /// "No conversation is open".
  func testF2StopAndSaveWaitsForTheConversationWhileStarting() {
    XCTAssertFalse(
      MainWorkspaceActions.showsStopAndSave(
        liveCanStop: true, liveIsStarting: true, currentSessionId: nil))
    XCTAssertTrue(
      MainWorkspaceActions.showsStopAndSave(
        liveCanStop: true, liveIsStarting: true, currentSessionId: "s"))
    XCTAssertTrue(
      MainWorkspaceActions.showsStopAndSave(
        liveCanStop: true, liveIsStarting: false, currentSessionId: nil))
    XCTAssertFalse(
      MainWorkspaceActions.showsStopAndSave(
        liveCanStop: false, liveIsStarting: false, currentSessionId: "s"))
  }

  private func waitFor(_ predicate: () -> Bool) async throws {
    for _ in 0..<500 {
      if predicate() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("condition timed out")
  }
}
