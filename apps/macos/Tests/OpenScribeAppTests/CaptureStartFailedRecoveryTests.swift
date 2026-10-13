import XCTest

@testable import OpenScribeApp

final class CaptureStartFailedRecoveryTests: XCTestCase {
  private func session(
    lifecycle: String,
    health: String = "degraded",
    interruptionReason: String?,
    recovered: Bool = true
  ) -> RuntimeSessionPresentation {
    RuntimeSessionPresentation(
      native: NativeRuntimeSessionSnapshot(
        sessionId: "session-start-failed",
        title: "Recovered meeting",
        lifecycle: lifecycle,
        health: health,
        elapsedSeconds: 0,
        journalDurable: true,
        mediaFilesOpen: false,
        interruptionReason: interruptionReason,
        recovered: recovered,
        hasCaptureTimeline: false,
        sources: [],
        playableMedia: nil
      )
    )
  }

  func testRecoveredReadyForReviewStartFailureOffersNewRecording() {
    let recovered = session(lifecycle: "ready_for_review", interruptionReason: "capture_start_failed")
    XCTAssertEqual(
      recovered.interruptionText,
      "Recording could not start. The attempt was kept so it can be reviewed.")
    XCTAssertFalse(recovered.hasVerifiedPreservedAudio(from: []))
    XCTAssertTrue(recovered.offersStartNewRecording(hasPreservedAudio: false))
  }

  func testHealthyRecoveredStartFailureStillOffersNewRecording() {
    let recovered = session(
      lifecycle: "ready_for_review", health: "healthy", interruptionReason: "capture_start_failed")
    XCTAssertFalse(recovered.needsAttention)
    XCTAssertTrue(recovered.offersStartNewRecording(hasPreservedAudio: false))
  }

  func testStartFailureWithSavedMediaDoesNotOfferNewRecording() {
    let withMedia = session(lifecycle: "ready_for_review", interruptionReason: "capture_start_failed")
    XCTAssertFalse(withMedia.offersStartNewRecording(hasPreservedAudio: true))
  }

  func testOtherRecoveredFailuresAreUnchanged() {
    XCTAssertFalse(
      session(lifecycle: "ready_for_review", interruptionReason: "capture_failed")
        .offersStartNewRecording(hasPreservedAudio: false))
    XCTAssertFalse(
      session(lifecycle: "ready_for_review", interruptionReason: "permission_revoked")
        .offersStartNewRecording(hasPreservedAudio: false))
    XCTAssertTrue(
      session(lifecycle: "interrupted", interruptionReason: "capture_failed", recovered: false)
        .offersStartNewRecording(hasPreservedAudio: true))
  }

  func testRecoveredReadyForReviewStartFailureReadsCouldNotStart() {
    let recovered = session(lifecycle: "ready_for_review", interruptionReason: "capture_start_failed")
    XCTAssertEqual(recovered.statusText, "Could not start")
    XCTAssertEqual(recovered.statusText(hasPreservedAudio: false), "Could not start")

    let healthy = session(
      lifecycle: "ready_for_review", health: "healthy", interruptionReason: "capture_start_failed")
    XCTAssertEqual(healthy.statusText(hasPreservedAudio: false), "Could not start")
  }

  func testStartFailureWithPreservedAudioKeepsRecoveredStatus() {
    let withAudio = session(lifecycle: "ready_for_review", interruptionReason: "capture_start_failed")
    XCTAssertEqual(withAudio.statusText(hasPreservedAudio: true), "Recovered partial recording")
  }

  func testOtherRecoveredSessionsKeepTheirStatus() {
    XCTAssertEqual(
      session(lifecycle: "ready_for_review", health: "healthy", interruptionReason: nil).statusText,
      "Recovered and ready")
    XCTAssertEqual(
      session(
        lifecycle: "ready_for_review", health: "healthy", interruptionReason: nil, recovered: false
      ).statusText,
      "Saved locally")
    XCTAssertEqual(
      session(lifecycle: "ready_for_review", interruptionReason: "capture_failed")
        .statusText(hasPreservedAudio: false),
      "Recovered partial recording")
  }
}
