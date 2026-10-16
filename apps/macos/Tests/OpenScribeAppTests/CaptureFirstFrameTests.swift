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

  /// Critique R11: Stop appears on the first frame the conversation exists,
  /// in the same turn the library publishes it, with no extra wait.
  func testF2StopAppearsInTheSameTurnTheConversationIsPublished() async throws {
    let snapshot = NativeRuntimeSessionSnapshot(
      sessionId: "starting", title: "Meeting", lifecycle: "preparing", health: "healthy",
      elapsedSeconds: 0, journalDurable: true, mediaFilesOpen: false,
      interruptionReason: nil, recovered: false, hasCaptureTimeline: false,
      sources: [], playableMedia: nil)
    let published = SnapshotSwitch()
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        NativeRuntimeLibrarySnapshot(
          currentSession: published.isOn ? snapshot : nil, savedSessions: [])
      },
      announce: { _ in }, startsPolling: false)
    try await waitFor { store.appliedRead >= 1 }
    let shows = {
      MainWorkspaceActions.showsStopAndSave(
        liveCanStop: true, liveIsStarting: true,
        currentSessionId: store.currentSession?.sessionId)
    }
    XCTAssertFalse(shows())
    published.turnOn()
    let read = store.requestFreshSnapshot()
    try await waitFor { store.appliedRead >= read }
    XCTAssertEqual(store.currentSession?.sessionId, "starting")
    XCTAssertTrue(shows())
    // The conversation it appears over is labeled, never blank.
    XCTAssertEqual(store.currentSession?.statusText, "Preparing to record…")
  }

  /// Critique R12: a fully recovered session keeps "Recovered and ready" and
  /// Review Preserved Audio stays reachable from the menu bar handoff.
  func testFullyRecoveredSessionKeepsReviewPreservedAudioReachable() {
    let session = RuntimeSessionPresentation(
      native: NativeRuntimeSessionSnapshot(
        sessionId: "recovered", title: "Meeting", lifecycle: "ready_for_review",
        health: "healthy", elapsedSeconds: 30, journalDurable: true, mediaFilesOpen: false,
        interruptionReason: nil, recovered: true, hasCaptureTimeline: true,
        sources: [
          NativeRuntimeSourceSnapshot(
            kind: .microphone, displayName: "Mac microphone", lifecycle: "sealed"),
          NativeRuntimeSourceSnapshot(
            kind: .systemAudio, displayName: "Mac system audio", lifecycle: "sealed"),
        ], playableMedia: nil))
    let media = NativeRecoveredPlayableSession(
      sessionId: "recovered", sourceId: "source-mic", trackId: "track-mic",
      sourceKind: .microphone, sourceDisplayName: "Mac microphone", segmentId: "seg",
      relativePath: "audio/seg.caf", sampleCount: 48_000,
      durationNanoseconds: 1_000_000_000, byteLength: 96_068,
      digestSha256: String(repeating: "a", count: 64), mediaPreserved: true,
      readyForReview: true, recordingStarted: false, lastJournalSequence: 12)
    XCTAssertEqual(session.statusText, "Recovered and ready")
    XCTAssertEqual(session.recoveryText, "Recovered")
    XCTAssertTrue(session.hasVerifiedPreservedAudio(from: [media]))
    XCTAssertEqual(
      MenuBarContent.preservedConversation(in: [session], media: [media])?.sessionId,
      "recovered")
  }

  /// Critique R11a/R11b: every phase between Record and the conversation
  /// existing labels the empty main window with that phase's exact status
  /// line, and Stop stays hidden. Idle keeps the plain empty state.
  func testR11bEveryPreConversationPhaseLabelsTheEmptyWindow() {
    let audio = RecorderCaptureSelection.system.recordedAudio
    let expected: [LiveMicrophoneRecordingPhase: String] = [
      .requestingPermission: "Requesting microphone access…",
      .preparing: "Preparing to record…",
      .starting: LiveMicrophoneRecordingController.startingText(
        recordedAudio: audio, resumingAfterSourceLoss: false),
    ]
    XCTAssertEqual(Set(LiveMicrophoneRecordingController.preConversationPhases), Set(expected.keys))
    for phase in LiveMicrophoneRecordingController.preConversationPhases {
      let text = LiveMicrophoneRecordingController.preConversationText(
        phase, recordedAudio: audio, resumingAfterSourceLoss: false)
      XCTAssertEqual(text, expected[phase], "\(phase)")
      let label = MainWorkspaceActions.emptyStateStatusText(
        livePhase: phase, liveStatusText: text ?? "", currentSessionId: nil)
      XCTAssertEqual(label, expected[phase], "\(phase)")
      XCTAssertFalse(label?.isEmpty ?? true, "\(phase) is blank")
      XCTAssertFalse(
        MainWorkspaceActions.showsStopAndSave(
          liveCanStop: phase == .starting, liveIsStarting: phase == .starting,
          currentSessionId: nil),
        "Stop shown in \(phase)")
      XCTAssertNil(
        MainWorkspaceActions.emptyStateStatusText(
          livePhase: phase, liveStatusText: text ?? "", currentSessionId: "s"))
    }
    XCTAssertTrue(
      LiveMicrophoneRecordingController.startingText(
        recordedAudio: audio, resumingAfterSourceLoss: false).hasPrefix("Starting "))
    for phase in [LiveMicrophoneRecordingPhase.idle, .saved, .failed] {
      XCTAssertNil(
        MainWorkspaceActions.emptyStateStatusText(
          livePhase: phase, liveStatusText: "Ready to record", currentSessionId: nil),
        "\(phase) must keep the plain empty state")
    }
  }

  /// Critique R12a: "Recovered and ready" drops the sidebar's attention marker,
  /// so the main window keeps Review Preserved Audio for that session.
  func testR12aRecoveredAndReadyKeepsReviewPreservedAudioInTheMainWindow() {
    let session = RuntimeSessionPresentation(
      native: NativeRuntimeSessionSnapshot(
        sessionId: "recovered", title: "Meeting", lifecycle: "ready_for_review",
        health: "healthy", elapsedSeconds: 30, journalDurable: true, mediaFilesOpen: false,
        interruptionReason: nil, recovered: true, hasCaptureTimeline: true,
        sources: [], playableMedia: nil))
    XCTAssertEqual(session.statusText, "Recovered and ready")
    XCTAssertFalse(session.needsAttention, "sidebar marker is gone at Recovered and ready")
    XCTAssertTrue(session.offersReviewPreservedAudio(hasPreservedAudio: true))
    XCTAssertFalse(session.offersReviewPreservedAudio(hasPreservedAudio: false))
    let saved = RuntimeSessionPresentation(
      native: NativeRuntimeSessionSnapshot(
        sessionId: "saved", title: "Meeting", lifecycle: "ready_for_review",
        health: "healthy", elapsedSeconds: 30, journalDurable: true, mediaFilesOpen: false,
        interruptionReason: nil, recovered: false, hasCaptureTimeline: true,
        sources: [], playableMedia: nil))
    XCTAssertFalse(saved.offersReviewPreservedAudio(hasPreservedAudio: true))
  }

  private func waitFor(_ predicate: () -> Bool) async throws {
    for _ in 0..<500 {
      if predicate() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("condition timed out")
  }
}

private final class SnapshotSwitch: @unchecked Sendable {
  private let lock = NSLock()
  private var on = false
  var isOn: Bool { lock.withLock { on } }
  func turnOn() { lock.withLock { on = true } }
}
