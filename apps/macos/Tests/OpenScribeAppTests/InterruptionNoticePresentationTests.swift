import XCTest

@testable import OpenScribeApp

final class InterruptionNoticePresentationTests: XCTestCase {
  private func session(interruptionReason: String?) -> RuntimeSessionPresentation {
    RuntimeSessionPresentation(
      native: NativeRuntimeSessionSnapshot(
        sessionId: "session-notice",
        title: "Interrupted meeting",
        lifecycle: "interrupted",
        health: "degraded",
        elapsedSeconds: 0,
        journalDurable: true,
        mediaFilesOpen: false,
        interruptionReason: interruptionReason,
        recovered: false,
        hasCaptureTimeline: false,
        sources: [],
        playableMedia: nil
      )
    )
  }

  func testEachInterruptionCauseHasItsOwnHeadlineAndSymbol() {
    let expected: [String: (headline: String, symbolName: String)] = [
      "capture_failed": (
        "Recording stopped. A microphone or audio source stopped.", "mic.slash"
      ),
      "permission_revoked": (
        "Recording stopped. Permission to record was turned off.", "hand.raised.slash"
      ),
      "capture_start_failed": (
        "Recording could not start. The attempt was kept so it can be reviewed.",
        "exclamationmark.circle"
      ),
    ]
    for (reason, pair) in expected {
      let notice = session(interruptionReason: reason).interruptionNotice
      XCTAssertEqual(notice?.headline, pair.headline, reason)
      XCTAssertEqual(notice?.symbolName, pair.symbolName, reason)
    }
    let labels = expected.keys.compactMap {
      session(interruptionReason: $0).interruptionNotice?.accessibilityLabel
    }
    XCTAssertEqual(Set(labels).count, expected.count, "VoiceOver reads each state differently")
  }

  func testBodyKeepsTheFactsAndIsNotRepeatedWhenIdenticalToHeadline() {
    let failed = session(interruptionReason: "capture_failed")
    XCTAssertEqual(failed.interruptionNotice?.body, failed.interruptionText)
    XCTAssertEqual(
      failed.interruptionNotice?.accessibilityLabel,
      "Recording stopped. A microphone or audio source stopped. "
        + "An audio source failed; the audio recorded before that was preserved.")

    let startFailed = session(interruptionReason: "capture_start_failed")
    XCTAssertEqual(startFailed.interruptionText, startFailed.interruptionNotice?.headline)
    XCTAssertNil(startFailed.interruptionNotice?.body)
    XCTAssertEqual(
      startFailed.interruptionNotice?.accessibilityLabel,
      "Recording could not start. The attempt was kept so it can be reviewed.")
  }

  func testOtherReasonsKeepTheSingleInterruptionMessage() {
    XCTAssertNil(session(interruptionReason: "segment_seal_failed").interruptionNotice)
    XCTAssertNil(session(interruptionReason: nil).interruptionNotice)
    XCTAssertEqual(session(interruptionReason: "capture_failed").statusText, "Recording interrupted")
  }
}
