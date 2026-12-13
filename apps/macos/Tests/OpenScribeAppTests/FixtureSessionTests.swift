import SwiftUI
import XCTest

@testable import OpenScribeApp

private final class SnapshotFailureSwitch: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false

  func setFailure(_ failed: Bool) {
    lock.withLock { value = failed }
  }

  func isEnabled() -> Bool {
    lock.withLock { value }
  }
}

@MainActor
final class FixtureSessionTests: XCTestCase {
  func testSelectableLivePhraseExposesCurrentLabelWithoutSwiftUIOverrides() throws {
    func row(_ words: String, final: Bool, second: Int64 = 0) -> LiveLineRow {
      LiveLineRow(
        line: LiveCaptionLine(
          id: "phrase", source: .microphone, speaker: "You", text: words,
          startNanoseconds: second * 1_000_000_000, endNanoseconds: (second + 1) * 1_000_000_000, isFinal: final),
        startsTurn: !final)
    }
    let host = NSHostingView(rootView: row("In progress", final: false))
    host.frame = NSRect(x: 0, y: 0, width: 420, height: 160)
    for final in [false, true] {
      if final { host.rootView = row("Finished", final: true) }
      host.layoutSubtreeIfNeeded()
      let field = try XCTUnwrap(host.firstHostedView(of: HostedTextView.self) { _ in true })
      XCTAssertTrue(field.isSelectable)
      XCTAssertFalse(field.isEditable)
      XCTAssertEqual(field.stringValue, final ? "Finished" : "YOU  In progress")
      XCTAssertEqual(field.accessibilityHelp(), "At \(transcriptClock(nanoseconds: 0))")
      for _ in 0..<32 {
        XCTAssertEqual(field.accessibilityLabel(),
          final ? "You: Finished" : "You: In progress. Still listening.")
      }
    }
    for i in 1...100 {
      let final = i.isMultiple(of: 4)
      host.rootView = row("Update \(i)", final: final, second: Int64(i))
      host.layoutSubtreeIfNeeded()
      _ = host.accessibilityChildren()
      let field = try XCTUnwrap(host.firstHostedView(of: HostedTextView.self) { _ in true })
      XCTAssertEqual(field.accessibilityLabel(), "You: Update \(i)" + (final ? "" : ". Still listening."))
      XCTAssertEqual(field.accessibilityHelp(), "At \(transcriptClock(nanoseconds: Int64(i) * 1_000_000_000))")
    }
  }

  func testConversationIdentityFormatsOnlyCanonicalGeneratedTitles() {
    let locale = Locale(identifier: "en_US")
    let zone = TimeZone(secondsFromGMT: -4 * 3600)!
    let generated = "Conversation 2026-10-06T17:20:28Z"
    // Rust recognizes the placeholder and names its capture time; the title
    // reads as the local time of day, and the library's date section carries
    // the day.
    let displayed = ConversationIdentityPresentation.title(
      generated, placeholderAtMs: 1_791_307_228_000, locale: locale, timeZone: zone)
    XCTAssertTrue(displayed.hasPrefix("Conversation at 1:20"), displayed)
    XCTAssertTrue(displayed.hasSuffix("PM"), displayed)
    XCTAssertFalse(displayed.contains("2026"), displayed)
    XCTAssertFalse(displayed.contains("17:20"), displayed)
    XCTAssertEqual(
      ConversationIdentityPresentation.title(
        generated, placeholderAtMs: 1_791_307_228_000, locale: locale,
        timeZone: TimeZone(secondsFromGMT: 0)!),
      displayed.replacingOccurrences(of: "1:20", with: "5:20"),
      "the same placeholder reads in the reader's own time zone")
    for title in [
      "Troy and James", "Conversation about 2026", "Conversation 2026-10-06T17:20:28Z notes",
    ] {
      XCTAssertEqual(ConversationIdentityPresentation.title(title, placeholderAtMs: nil), title)
    }
  }

  func testConversationReferencesDistinguishCollidingRowsWithoutChangingTitles() {
    func session(_ id: String, seconds: UInt64 = 3) -> RuntimeSessionPresentation {
      RuntimeSessionPresentation(
        native: NativeRuntimeSessionSnapshot(
          sessionId: id, title: "speech48", titleSource: .person, lifecycle: .readyForReview,
          health: .healthy,
          elapsedSeconds: seconds, journalDurable: true, mediaFilesOpen: false,
          interruptionReason: nil, recovered: false, hasCaptureTimeline: false,
          sources: [], playableMedia: nil
        ))
    }
    let first = session("first-aaaaaa")
    let second = session("second-aaaaaa")
    let distinct = session("different-aaaaaa", seconds: 9)
    let references = ConversationIdentityPresentation.references(for: [
      first, second, distinct, first,
    ])
    XCTAssertEqual(references.count, 2)
    XCTAssertNotEqual(references[first.sessionId], references[second.sessionId])
    XCTAssertGreaterThan(references[first.sessionId]!.count, 6)
    XCTAssertNil(references[distinct.sessionId])
    XCTAssertTrue(ConversationIdentityPresentation.references(for: [first, first]).isEmpty)
    XCTAssertEqual(first.title, "speech48")
  }

  func testEvidenceReferencesSurviveReorderingDuplicatesAndSuffixCollisions() {
    let ids = ["first-aaaaaa", "second-aaaaaa", "short", "first-aaaaaa"]
    let references = ShortIdentityReference.references(for: ids)
    XCTAssertEqual(references, ShortIdentityReference.references(for: Array(ids.reversed())))
    XCTAssertEqual(references.count, 3)
    XCTAssertEqual(Set(references.values).count, 3)
    XCTAssertGreaterThan(references["first-aaaaaa"]!.count, 6)
    XCTAssertEqual(references["short"], "short")
    XCTAssertTrue(ShortIdentityReference.references(for: []).isEmpty)
  }

  func testRuntimeCaptureAnnouncementsRequireDurableTruthAndIgnoreTicks() {
    var announcements = RuntimeCaptureAnnouncements()
    XCTAssertTrue(announcements.update(current: captureSession(.preparing), saved: []).isEmpty)
    XCTAssertTrue(
      announcements.update(
        current: captureSession(.recording, durable: false), saved: []
      ).isEmpty
    )
    XCTAssertTrue(
      announcements.update(
        current: captureSession(.recording, durable: false, mediaOpen: true), saved: []
      ).isEmpty
    )
    XCTAssertTrue(
      announcements.update(
        current: captureSession(.recording, mediaOpen: false), saved: []
      ).isEmpty
    )
    XCTAssertEqual(
      announcements.update(current: captureSession(.recording), saved: []),
      ["Recording Mac microphone and Mac system audio."]
    )
    XCTAssertTrue(
      announcements.update(current: captureSession(.recording, seconds: 900), saved: []).isEmpty
    )
    XCTAssertEqual(
      announcements.update(current: captureSession(.paused), saved: []),
      ["Paused. Capture is suspended."]
    )
    XCTAssertTrue(announcements.update(current: captureSession(.paused), saved: []).isEmpty)
    XCTAssertTrue(
      announcements.update(
        current: captureSession(.paused, sourceLifecycle: .sealed), saved: []
      ).isEmpty
    )
    XCTAssertEqual(announcements.update(current: captureSession(.recording), saved: []).count, 1)
  }

  func testRuntimeSourceFailureNamesFailureAndActualContinuationOnce() {
    var announcements = RuntimeCaptureAnnouncements()
    _ = announcements.update(current: captureSession(.recording), saved: [])
    let degraded = captureSession(.recording, health: .degraded, microphoneFailed: true)
    let messages = announcements.update(current: degraded, saved: [])
    XCTAssertEqual(messages.count, 1)
    XCTAssertTrue(messages[0].contains("Mac microphone failed."))
    XCTAssertTrue(messages[0].contains("Capture continues on Mac system audio."))
    XCTAssertTrue(announcements.update(current: degraded, saved: []).isEmpty)
    let revoked = captureSession(
      .interrupted, health: .degraded, reason: .permissionRevoked, microphoneFailed: true
    )
    let permission = announcements.update(current: revoked, saved: [])
    XCTAssertEqual(permission.count, 1)
    XCTAssertTrue(permission[0].contains("Capture permission was withdrawn."))
    XCTAssertTrue(permission[0].contains("Mac microphone failed."))
    XCTAssertTrue(permission[0].contains("No source is confirmed capturing."))
    XCTAssertTrue(permission[0].contains("Recovery required."))
    XCTAssertFalse(permission[0].contains("Capture continues"))
    XCTAssertTrue(announcements.update(current: revoked, saved: []).isEmpty)
  }

  func testRecordingNeedsDurableMediaAndACapturingSourceOnEverySurface() {
    for health in [NativeSessionHealth.healthy, .degraded] {
      for journal in [false, true] {
        for files in [false, true] {
          for active in [false, true] {
            let session = captureSession(
              .recording, health: health, durable: journal, mediaOpen: files,
              microphoneFailed: health == .degraded, sourceLifecycle: active ? .capturing : .open)
            let status = session.captureStatus
            let menu = MenuBarLabel.presentation(
              session: session, snapshotStale: false, livePhase: .capturing,
              liveStatus: "Recording")
            var announcements = RuntimeCaptureAnnouncements()
            let spoken = announcements.update(current: session, saved: [])
            let expected = journal && files && active
            let context = "\(health) journal=\(journal) files=\(files) active=\(active)"
            XCTAssertEqual(status.text.hasPrefix("Recording"), expected, context)
            XCTAssertEqual(status.timer != nil, expected, context)
            XCTAssertEqual(menu.text.hasPrefix("Recording"), expected, context)
            XCTAssertEqual(menu.accessibilityText.hasPrefix("Recording"), expected, context)
            XCTAssertEqual(!spoken.isEmpty, expected, context)
            let claimsCapture = session.sources.contains { $0.stateText == "Capturing" }
            XCTAssertEqual(claimsCapture, expected, context)
            if active && !expected {
              XCTAssertEqual(session.sources.last?.stateText, "Unconfirmed", context)
            }
            XCTAssertNil(session.interruptionText, context)
          }
        }
      }
    }
  }

  func testRecoveryAnnouncementsSeedHistoryAndAnnounceNewPartialRecoveryOnce() {
    var announcements = RuntimeCaptureAnnouncements()
    let recovered = captureSession(.readyForReview, health: .degraded, recovered: true)
    XCTAssertTrue(announcements.update(current: nil, saved: [recovered]).isEmpty)
    XCTAssertTrue(announcements.update(current: nil, saved: [recovered]).isEmpty)

    var emptyLibrary = RuntimeCaptureAnnouncements()
    _ = emptyLibrary.update(current: nil, saved: [])
    let messages = emptyLibrary.update(current: nil, saved: [recovered])
    XCTAssertEqual(messages.count, 1)
    XCTAssertTrue(messages[0].hasPrefix("Recovery required for Meeting."))
    XCTAssertTrue(emptyLibrary.update(current: nil, saved: [recovered]).isEmpty)

    var movingRecovery = RuntimeCaptureAnnouncements()
    XCTAssertEqual(movingRecovery.update(current: recovered, saved: []).count, 1)
    XCTAssertTrue(movingRecovery.update(current: nil, saved: [recovered]).isEmpty)
  }

  func testCopySoFarTellsTheTruthOnPauseAndKeepsBothVoicesAfterSave() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    await harness.controller.start()
    try await harness.capture()
    let mic = try XCTUnwrap(harness.captures.microphones.first).writer.authorization
    let mac = try XCTUnwrap(harness.captures.systems.first).writer.authorization
    for (source, words) in [(mic, "I can send it."), (mac, "By Friday?")] {
      let draft = LiveDraftCommitter(
        preparation: harness.preparation, sessionId: mic.sessionId, trackId: source.trackId,
        identity: LiveCaptionEngineIdentity(localeIdentifier: "en-US", preset: "fixture"))
      draft.commit(
        LiveCaptionPhrase(
          text: words, startNanoseconds: 0, endNanoseconds: 900_000_000, words: []))
      await draft.drain()
      XCTAssertEqual(draft.refusedWindows, 0)
    }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    await harness.controller.stop(pausing: true)
    let paused = try XCTUnwrap(harness.preparation.runtimeLibrarySnapshot().currentSession)
    let model = TranscriptLibraryModel(managedRoot: harness.root)
    let note = await model.copyConversation(RuntimeSessionPresentation(native: paused), to: board)
    XCTAssertEqual(note, "Copied 2 turns · Draft")
    let text = try XCTUnwrap(board.string(forType: .string))
    XCTAssertTrue(text.contains("Paused"), text)
    XCTAssertFalse(text.contains("Recording in progress"), text)
    XCTAssertTrue(text.contains("Draft transcript"))
    XCTAssertTrue(text.contains("[0:00]"))

    await harness.controller.stop()
    await harness.waitForMixdown()
    let saved = try XCTUnwrap(harness.preparation.runtimeLibrarySnapshot().savedSessions.first)
    let reopened = TranscriptLibraryModel(managedRoot: harness.root)
    let copied = await reopened.copyConversation(
      RuntimeSessionPresentation(native: saved), timestamps: false, to: board)
    XCTAssertEqual(copied, note)
    let result = try XCTUnwrap(board.string(forType: .string))
    XCTAssertTrue(result.contains("You: I can send it."), result)
    XCTAssertTrue(result.contains("Others: By Friday?"), result)
    XCTAssertFalse(result.contains("[0:00]"))
    XCTAssertFalse(result.contains("Paused"))
  }

  func testRuntimeStoreDispatchesWithoutViewAndDoesNotAnnounceReadFailures() async {
    let native = NativeRuntimeSessionSnapshot(
      sessionId: "announcement-session", title: "Meeting", titleSource: .person,
      lifecycle: .recording,
      health: .healthy, elapsedSeconds: 1, journalDurable: true, mediaFilesOpen: true,
      interruptionReason: nil, recovered: false, hasCaptureTimeline: true,
      sources: [
        NativeRuntimeSourceSnapshot(
          kind: .microphone, displayName: "Mac microphone", lifecycle: .capturing
        )
      ], playableMedia: nil
    )
    let failure = SnapshotFailureSwitch()
    var messages: [String] = []
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        if failure.isEnabled() { throw CocoaError(.fileReadUnknown) }
        return NativeRuntimeLibrarySnapshot(currentSession: native, savedSessions: [])
      },
      announce: { messages.append($0) }, startsPolling: false
    )
    await assertEventually { store.currentSession?.isRecording == true }
    XCTAssertEqual(messages, ["Recording Mac microphone."])
    failure.setFailure(true)
    store.refresh()
    await assertEventually { store.isSnapshotStale }
    XCTAssertNil(store.currentSession)
    XCTAssertEqual(messages.count, 1)
  }

  func testRuntimeStoreSeedsEmptySnapshotBeforeNewRecoveryArrives() async {
    let partial = NativeRuntimeSessionSnapshot(
      sessionId: "partial-session", title: "Meeting", titleSource: .person,
      lifecycle: .readyForReview,
      health: .degraded, elapsedSeconds: 5, journalDurable: true, mediaFilesOpen: false,
      interruptionReason: .captureFailed, recovered: true, hasCaptureTimeline: true,
      sources: [], playableMedia: nil
    )
    let counter = SnapshotInvocationCounter()
    var messages: [String] = []
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        NativeRuntimeLibrarySnapshot(
          currentSession: nil, savedSessions: counter.next() == 1 ? [] : [partial]
        )
      },
      announce: { messages.append($0) }, startsPolling: false
    )
    store.refresh()
    await assertEventually { store.savedSessions.count == 1 }
    XCTAssertEqual(messages.count, 1)
    XCTAssertTrue(messages[0].hasPrefix("Recovery required for Meeting."))
  }

  func testPausedGlyphAgreesAcrossLiveMenuAndStatusItem() async {
    let paused = captureSession(.paused)
    let native = NativeRuntimeSessionSnapshot(
      sessionId: paused.sessionId, title: paused.title, titleSource: .person, lifecycle: .paused,
      health: .healthy,
      elapsedSeconds: 1, journalDurable: true, mediaFilesOpen: true, interruptionReason: nil,
      recovered: false, hasCaptureTimeline: true, sources: [], playableMedia: nil
    )
    let store = RuntimeLibraryStore(
      snapshotProvider: { NativeRuntimeLibrarySnapshot(currentSession: native, savedSessions: []) },
      announce: { _ in }, startsPolling: false
    )
    await assertEventually { store.currentSession?.lifecycle == .paused }
    let live = CompactLiveView(
      store: store, liveRecording: LiveMicrophoneRecordingController(managedRoot: nil)
    )
    let symbol = SymbolResolver.pausedCaptureSymbolName
    XCTAssertFalse(symbol.isEmpty)
    XCTAssertEqual(
      symbol, SymbolResolver.resolve(primary: "pause.circle.fill", fallback: "pause.fill"))
    XCTAssertEqual(live.statusSymbol, symbol)
    XCTAssertEqual(paused.captureStatus.symbolName, symbol)
    for current in [Optional(paused), nil] {
      XCTAssertEqual(
        MenuBarLabel.presentation(
          session: current, snapshotStale: false, livePhase: .paused, liveStatus: "Paused"
        ).symbolName, symbol
      )
    }
    let pausedWithElapsedTime = MenuBarLabel.presentation(
      session: captureSession(.paused, seconds: 3661, sourceLifecycle: .sealed),
      snapshotStale: false, livePhase: .paused, liveStatus: "Paused"
    )
    XCTAssertEqual(pausedWithElapsedTime.text, "Paused · 1:01:01")
    XCTAssertEqual(pausedWithElapsedTime.accessibilityText, "Paused, 1 hr, 1 min")
    XCTAssertEqual(
      captureSession(.interrupted, health: .degraded).captureStatus.symbolName,
      SymbolResolver.captureSymbol(for: .recoveryRequired)
    )
  }

  func testCaptureSymbolsUseDocumentedFallbacksWithoutInventingGlyphs() {
    let contract: [(SymbolResolver.CaptureState, String, String)] = [
      (.idle, "waveform", "circle"),
      (.ready, "waveform.circle", "waveform"),
      (.starting, "ellipsis.circle", "ellipsis"),
      (.recording, "record.circle.fill", "circle.fill"),
      (.paused, "pause.circle.fill", "pause.fill"),
      (.degraded, "exclamationmark.triangle.fill", "exclamationmark.triangle"),
      (.recoveryRequired, "clock.arrow.circlepath", "clock"),
    ]
    XCTAssertEqual(contract.count, SymbolResolver.CaptureState.allCases.count)
    for (state, primary, fallback) in contract {
      XCTAssertEqual(SymbolResolver.captureSymbol(for: state, isAvailable: { _ in true }), primary)
      XCTAssertEqual(
        SymbolResolver.captureSymbol(for: state, isAvailable: { $0 == fallback }), fallback)
      XCTAssertEqual(SymbolResolver.captureSymbol(for: state, isAvailable: { _ in false }), "")
      XCTAssertFalse(SymbolResolver.captureSymbol(for: state).isEmpty)
    }
  }

  func testSessionAndControllerMenuSymbolsAgreeWithoutPrematureRecording() {
    let sessions: [(RuntimeSessionPresentation, SymbolResolver.CaptureState)] = [
      (captureSession(.preparing), .starting),
      (captureSession(.recording, durable: false), .starting),
      (captureSession(.recording), .recording),
      (captureSession(.paused), .paused),
      (captureSession(.recording, health: .degraded, microphoneFailed: true), .degraded),
      (captureSession(.paused, health: .degraded, microphoneFailed: true), .degraded),
      (captureSession(.interrupted, health: .degraded), .recoveryRequired),
      (captureSession(.readyForReview, health: .degraded, recovered: true), .recoveryRequired),
    ]
    for (session, state) in sessions {
      let symbol = SymbolResolver.captureSymbol(for: state)
      XCTAssertEqual(session.captureStatus.symbolName, symbol)
      XCTAssertEqual(
        MenuBarLabel.presentation(
          session: session, snapshotStale: false, livePhase: .capturing, liveStatus: "Recording"
        ).symbolName, symbol)
    }
    for phase in [
      LiveMicrophoneRecordingPhase.requestingPermission, .preparing, .starting,
      .capturing, .pausing, .stopping,
    ] {
      XCTAssertEqual(
        MenuBarLabel.presentation(
          session: nil, snapshotStale: false, livePhase: phase, liveStatus: "Working…"
        ).symbolName, SymbolResolver.captureSymbol(for: .starting))
    }
    XCTAssertEqual(
      MenuBarLabel.presentation(
        session: nil, snapshotStale: false, livePhase: .idle, liveStatus: "Ready to record"
      ).symbolName, SymbolResolver.captureSymbol(for: .ready))
    XCTAssertEqual(
      MenuBarLabel.presentation(
        session: captureSession(.recording), snapshotStale: true,
        livePhase: .capturing, liveStatus: "Recording"
      ).accessibilityText, "Recording status unavailable")
  }

  /// A durable recording names Recording, the elapsed time, and each capturing
  /// source in words. The symbol is not the status.
  func testRecordingMenuNamesElapsedTimeAndEachSourceInWords() {
    let session = captureSession(.recording, seconds: 125)
    XCTAssertEqual(session.sources.map(\.stateText), ["Capturing", "Capturing"])
    let presented = MenuBarLabel.presentation(
      session: session, snapshotStale: false, livePhase: .capturing, liveStatus: "Recording")
    XCTAssertEqual(presented.text, "Recording · 2:05")
    XCTAssertEqual(
      presented.accessibilityText,
      "Recording Mac microphone and Mac system audio, 2 min")
    XCTAssertTrue(session.sources.allSatisfy { presented.accessibilityText.contains($0.name) })
    XCTAssertFalse(presented.symbolName.isEmpty)
    XCTAssertFalse(presented.text.contains(presented.symbolName))
    XCTAssertFalse(presented.accessibilityText.contains(presented.symbolName))
  }

  func testSourceSelectionPresentationNamesOnlyEligibleSources() {
    let microphoneOnly = RecorderSourceSelectionPresentation(
      selection: .microphoneOnly, microphoneRetired: false)
    XCTAssertEqual(microphoneOnly.summary, "Microphone only")
    XCTAssertNil(microphoneOnly.unavailableNotice)
    let retiredMicrophone = RecorderSourceSelectionPresentation(
      selection: .system, microphoneRetired: true)
    XCTAssertEqual(retiredMicrophone.summary, "Mac system audio")
    XCTAssertTrue(
      retiredMicrophone.unavailableNotice?.contains("Microphone stopped earlier") == true)
    XCTAssertFalse(retiredMicrophone.help.contains("Microphone audio is included"))
    XCTAssertEqual(retiredMicrophone.systemAudioOptionTitle, "All computer audio")
    let retiredAudio = RecorderSourceSelectionPresentation(
      selection: .system, microphoneRetired: false, selectedAudioRetired: true)
    XCTAssertEqual(retiredAudio.summary, "Microphone only")
    XCTAssertTrue(
      retiredAudio.unavailableNotice?.contains("Mac system audio stopped earlier") == true)
    let noSource = RecorderSourceSelectionPresentation(
      selection: .microphoneOnly, microphoneRetired: true)
    XCTAssertEqual(noSource.summary, "No available source for resume")
    let name = String(repeating: "音声 Åudio ", count: 15)
    let application = RecorderCaptureSelection(
      kind: .applicationAudio, identity: "presentation-only", name: name,
      filter: nil, processId: nil)
    XCTAssertEqual(
      RecorderSourceSelectionPresentation(selection: application, microphoneRetired: false).summary,
      "Microphone + \(name)")
    XCTAssertEqual(
      RecorderSourceSelectionPresentation(selection: application, microphoneRetired: true).summary,
      name)
  }

  private func captureSession(
    _ lifecycle: NativeSessionLifecycle, health: NativeSessionHealth = .healthy,
    durable: Bool = true, mediaOpen: Bool? = nil, seconds: UInt64 = 1,
    reason: NativeSessionInterruptionReason? = nil, microphoneFailed: Bool = false,
    recovered: Bool = false, sourceLifecycle: NativeSourceLifecycle = .capturing,
    preservedAudio: Bool = true
  ) -> RuntimeSessionPresentation {
    RuntimeSessionPresentation(
      native: NativeRuntimeSessionSnapshot(
        sessionId: "announcement-session", title: "Meeting", titleSource: .person,
        lifecycle: lifecycle,
        health: health, elapsedSeconds: seconds, journalDurable: durable,
        mediaFilesOpen: mediaOpen ?? durable, interruptionReason: reason, recovered: recovered,
        hasCaptureTimeline: true,
        sources: [
          NativeRuntimeSourceSnapshot(
            kind: .microphone, displayName: "Mac microphone",
            lifecycle: microphoneFailed ? .failed : sourceLifecycle
          ),
          NativeRuntimeSourceSnapshot(
            kind: .systemAudio, displayName: "Mac system audio", lifecycle: sourceLifecycle
          ),
        ], playableMedia: nil, preservedAudio: preservedAudio
      )
    )
  }

  func testMainWorkspacePrefersTheActiveConversation() {
    XCTAssertEqual(
      MainWorkspaceSelection.resolve(
        selectedSessionId: "saved-2",
        currentSessionId: "active",
        savedSessionIds: ["saved-1", "saved-2"],
        preferCurrentSession: true
      ),
      "active"
    )
  }

  func testMainWorkspaceKeepsAValidSavedSelectionAcrossLibraryRefresh() {
    XCTAssertEqual(
      MainWorkspaceSelection.resolve(
        selectedSessionId: "saved-2",
        currentSessionId: nil,
        savedSessionIds: ["saved-1", "saved-2"],
        preferCurrentSession: false
      ),
      "saved-2"
    )
  }

  func testMainWorkspaceKeepsAChosenSavedConversationWhenALiveSessionAppears() {
    XCTAssertEqual(
      MainWorkspaceSelection.resolve(
        selectedSessionId: "saved-2",
        currentSessionId: "active",
        savedSessionIds: ["saved-1", "saved-2"],
        preferCurrentSession: false
      ),
      "saved-2"
    )
  }

  func testMainWorkspaceFallsBackWhenTheSelectedConversationDisappears() {
    XCTAssertEqual(
      MainWorkspaceSelection.resolve(
        selectedSessionId: "missing",
        currentSessionId: nil,
        savedSessionIds: ["saved-1", "saved-2"],
        preferCurrentSession: false
      ),
      "saved-1"
    )
  }

  func testWorkspaceFollowsTheRecordingAfterItsSnapshotArrives() {
    let navigation = MainWorkspaceNavigation()
    navigation.select("saved")
    navigation.followRecording("new", visibleSessionId: "previous")
    navigation.synchronize(
      currentSessionId: "previous", savedSessionIds: ["saved"], preferCurrentSession: false)
    XCTAssertEqual(navigation.selectedSessionId, "saved")
    navigation.synchronize(
      currentSessionId: "new", savedSessionIds: ["saved"], preferCurrentSession: false)
    XCTAssertEqual(navigation.selectedSessionId, "new")
  }

  func testWorkspaceRespectsAnExplicitSelectionWhileWaitingForTheRecording() {
    let navigation = MainWorkspaceNavigation()
    navigation.select("saved")
    navigation.followRecording("new", visibleSessionId: nil)
    navigation.select("saved")
    navigation.synchronize(
      currentSessionId: "new", savedSessionIds: ["saved"], preferCurrentSession: false)
    XCTAssertEqual(navigation.selectedSessionId, "saved")

    navigation.followRecording("new", visibleSessionId: "new")
    XCTAssertEqual(navigation.selectedSessionId, "new")
  }

  func testMainWorkspaceOpensTheExactConversationCreatedByImport() {
    XCTAssertEqual(
      MainWorkspaceSelection.reconcileImportedConversation(
        pendingImportedSessionId: "imported-session",
        selectedSessionId: "older-session",
        savedSessionIds: ["older-session", "imported-session"]
      ),
      MainWorkspaceSelection.ImportedConversationResolution(
        selectedSessionId: "imported-session",
        pendingImportedSessionId: nil
      )
    )
  }

  func testMainWorkspaceRetainsImportIntentUntilTheConversationIsVisible() {
    XCTAssertEqual(
      MainWorkspaceSelection.reconcileImportedConversation(
        pendingImportedSessionId: "imported-session",
        selectedSessionId: "older-session",
        savedSessionIds: ["older-session"]
      ),
      MainWorkspaceSelection.ImportedConversationResolution(
        selectedSessionId: "older-session",
        pendingImportedSessionId: "imported-session"
      )
    )
    XCTAssertEqual(
      MainWorkspaceSelection.reconcileImportedConversation(
        pendingImportedSessionId: nil,
        selectedSessionId: "older-session",
        savedSessionIds: ["older-session"]
      ),
      MainWorkspaceSelection.ImportedConversationResolution(
        selectedSessionId: "older-session",
        pendingImportedSessionId: nil
      )
    )
  }

  func testMainWorkspaceNavigationClearsPendingImportOnCancelOrFailure() {
    let navigation = MainWorkspaceNavigation()
    navigation.select("older-session")
    navigation.acceptImportedConversation(
      "imported-session",
      savedSessionIds: ["older-session"]
    )
    XCTAssertEqual(navigation.pendingImportedSessionId, "imported-session")

    navigation.acceptImportedConversation(nil, savedSessionIds: ["older-session"])

    XCTAssertEqual(navigation.selectedSessionId, "older-session")
    XCTAssertNil(navigation.pendingImportedSessionId)
  }

  func testPreservedAudioReviewKeepsExactDestinationAndCanBeRequestedAgain() {
    let navigation = MainWorkspaceNavigation()
    navigation.select("older-session")
    navigation.reviewPreservedAudio(sessionId: "recovered-session")
    let firstRequest = navigation.audioReviewRequest
    navigation.synchronize(
      currentSessionId: "live-session",
      savedSessionIds: ["older-session", "recovered-session"],
      preferCurrentSession: false
    )
    XCTAssertEqual(navigation.selectedSessionId, "recovered-session")
    XCTAssertEqual(navigation.audioReviewRequest?.sessionId, "recovered-session")
    navigation.reviewPreservedAudio(sessionId: "recovered-session")
    XCTAssertNotEqual(firstRequest, navigation.audioReviewRequest)
    navigation.select("older-session")
    XCTAssertNil(navigation.audioReviewRequest)
  }

  func testMenuRecoveryHandoffRequiresMediaForTheExactConversation() {
    let unavailable = recoveredSessionPresentation(sessionId: "unavailable-session")
    let preserved = recoveredSessionPresentation(sessionId: "preserved-session")
    let media = recoveredTrack(
      sessionId: preserved.sessionId, segmentId: "preserved-segment",
      sampleCount: 48_000, durationNanoseconds: 1_000_000_000, byteLength: 96_068
    )
    XCTAssertNil(LibraryPresentation.preservedConversation(in: [unavailable], media: [media]))
    XCTAssertNil(LibraryPresentation.preservedConversation(in: [preserved], media: []))
    XCTAssertEqual(
      LibraryPresentation.preservedConversation(in: [unavailable, preserved], media: [media])?.sessionId,
      preserved.sessionId
    )
  }

  func testMainWorkspaceStopsPlaybackThatBelongsToAnotherConversation() {
    XCTAssertTrue(
      MainWorkspaceSelection.shouldStopDetachedPlayback(
        activePlaybackSessionId: "conversation-a",
        selectedSessionId: "conversation-b"
      )
    )
    XCTAssertFalse(
      MainWorkspaceSelection.shouldStopDetachedPlayback(
        activePlaybackSessionId: "conversation-a",
        selectedSessionId: "conversation-a"
      )
    )
    XCTAssertFalse(
      MainWorkspaceSelection.shouldStopDetachedPlayback(
        activePlaybackSessionId: nil,
        selectedSessionId: "conversation-b"
      )
    )
  }

  func testPlaybackControlActionDistinguishesPendingCancelFromPlayingStop() {
    XCTAssertEqual(PlaybackControlAction.resolve(isPending: false, isPlaying: false), .play)
    XCTAssertEqual(PlaybackControlAction.resolve(isPending: true, isPlaying: false), .cancel)
    XCTAssertEqual(PlaybackControlAction.resolve(isPending: false, isPlaying: true), .stop)
    XCTAssertEqual(PlaybackControlAction.resolve(isPending: true, isPlaying: true), .stop)
    XCTAssertTrue(PlaybackControlAction.play.isEnabled(hasActivePlayback: false))
    XCTAssertFalse(PlaybackControlAction.play.isEnabled(hasActivePlayback: true))
    XCTAssertTrue(PlaybackControlAction.cancel.isEnabled(hasActivePlayback: true))
    XCTAssertTrue(PlaybackControlAction.stop.isEnabled(hasActivePlayback: true))
  }

  func testRecordActionIsUnavailableEverywhereWhileImportOwnsTheFileFlow() {
    XCTAssertTrue(MainWorkspaceActions.canRecord(liveCanStart: true, importIsBusy: false))
    XCTAssertFalse(MainWorkspaceActions.canRecord(liveCanStart: true, importIsBusy: true))
    XCTAssertFalse(MainWorkspaceActions.canRecord(liveCanStart: false, importIsBusy: false))
  }

  func testPlaybackNoticeStaysWithItsConversation() {
    XCTAssertTrue(
      MainWorkspacePlaybackNotice.shouldPresent(
        errorSessionId: nil,
        selectedSessionId: "conversation-b"
      )
    )
    XCTAssertTrue(
      MainWorkspacePlaybackNotice.shouldPresent(
        errorSessionId: "conversation-a",
        selectedSessionId: "conversation-a"
      )
    )
    XCTAssertFalse(
      MainWorkspacePlaybackNotice.shouldPresent(
        errorSessionId: "conversation-a",
        selectedSessionId: "conversation-b"
      )
    )
  }

  func testImportedPlaybackEligibilityAllowsVerifiedLargeMedia() {
    func media(byteLength: UInt64) -> RuntimePlayableMediaPresentation {
      RuntimePlayableMediaPresentation(
        native: NativeRuntimePlayableMediaSnapshot(
          sourceDisplayName: "meeting.caf",
          availability: .available,
          absolutePath: "/managed/meeting.caf",
          durationNanoseconds: 1_000_000_000,
          sampleCount: 48_000,
          byteLength: byteLength
        )
      )
    }

    let exactCap = media(byteLength: 268_435_456)
    XCTAssertTrue(exactCap.isPlayable)
    XCTAssertEqual(exactCap.statusText, "Ready to play")
    XCTAssertEqual(exactCap.durationText, "1 sec")

    let overCap = media(byteLength: 268_435_457)
    XCTAssertTrue(overCap.isPlayable)
    XCTAssertEqual(overCap.statusText, "Ready to play")
  }

  func testEveryRustFixtureMapsIntoSwift() {
    let fixtures = FixtureCatalog.load()

    XCTAssertEqual(fixtures.count, 10)
    XCTAssertEqual(Set(fixtures.map(\.fixtureName)).count, 10)
    XCTAssertTrue(fixtures.allSatisfy { !$0.accessibilityValue.isEmpty })
  }

  func testReadyAndStartingCannotPresentAsRecording() {
    let ready = SessionPresentation(native: nativeFixture(fixture: .ready))
    let starting = SessionPresentation(native: nativeFixture(fixture: .starting))

    for presentation in [ready, starting] {
      XCTAssertFalse(presentation.isDurableRecording)
      XCTAssertEqual(presentation.timerBehavior, .hidden)
      XCTAssertNil(presentation.timerText)
      XCTAssertNotEqual(presentation.resolvedSymbolName, "record.circle.fill")
    }
    XCTAssertEqual(starting.lifecycle, "ready")
    XCTAssertEqual(starting.label, "Starting…")
  }

  func testEveryReviewedSymbolOrFallbackResolves() {
    for fixture in FixtureCatalog.load() {
      if fixture.primarySymbol != nil || fixture.fallbackSymbol != nil {
        XCTAssertNotNil(fixture.resolvedSymbolName, fixture.fixtureName)
      }
    }
  }

  func testIllegalCommandReturnsStableNativeError() {
    XCTAssertThrowsError(
      try nativeApplyFixtureCommand(
        fixture: .idle,
        command: NativeCommand(
          kind: .pause,
          journalDurable: false,
          mediaFilesOpen: false,
          mediaSafe: false,
          elapsedSeconds: 0
        )
      )
    ) { error in
      XCTAssertEqual(error as? NativeSessionError, .IllegalTransition)
    }
  }

  func testTimerAdvancesOnlyForAdvancingFixtures() {
    let recording = FixtureSessionStore(fixture: .recording)
    let paused = FixtureSessionStore(fixture: .paused)
    let ready = FixtureSessionStore(fixture: .ready)

    recording.tick()
    paused.tick()
    ready.tick()

    XCTAssertEqual(recording.displayedTimerText, "00:12:35")
    XCTAssertEqual(recording.displayedLabel, "Recording · 00:12:35")
    XCTAssertEqual(paused.displayedTimerText, "00:12:34")
    XCTAssertNil(ready.displayedTimerText)
  }

  func testMainAndMenuShareOneRustOwnedRuntimeLibrarySnapshot() async {
    let current = NativeRuntimeSessionSnapshot(
      sessionId: "session-live",
      title: "Design review",
      titleSource: .person, lifecycle: .recording,
      health: .healthy,
      elapsedSeconds: 65,
      journalDurable: true,
      mediaFilesOpen: true,
      interruptionReason: nil,
      recovered: false,
      hasCaptureTimeline: false,
      sources: [
        NativeRuntimeSourceSnapshot(
          kind: .microphone,
          displayName: "Mac microphone",
          lifecycle: .capturing
        ),
        NativeRuntimeSourceSnapshot(
          kind: .systemAudio,
          displayName: "Mac system audio",
          lifecycle: .capturing
        ),
      ],
      playableMedia: nil
    )
    let saved = NativeRuntimeSessionSnapshot(
      sessionId: "session-saved",
      title: "Saved conversation",
      titleSource: .person, lifecycle: .readyForReview,
      health: .healthy,
      elapsedSeconds: 120,
      journalDurable: true,
      mediaFilesOpen: false,
      interruptionReason: nil,
      recovered: true,
      hasCaptureTimeline: false,
      sources: current.sources.map {
        NativeRuntimeSourceSnapshot(
          kind: $0.kind,
          displayName: $0.displayName,
          lifecycle: .sealed
        )
      },
      playableMedia: nil
    )
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        NativeRuntimeLibrarySnapshot(currentSession: current, savedSessions: [saved])
      },
      startsPolling: false
    )

    store.refresh()
    await assertEventually { store.currentSession?.sessionId == "session-live" }
    let importAuthority = ImportedMediaAuthorityAdapter(
      picker: { nil },
      importer: { _, _ in throw CocoaError(.fileReadUnknown) }
    )
    let menu = MenuBarContent(store: store, importedMediaAuthority: importAuthority)
    let live = CompactLiveView(
      store: store,
      liveRecording: LiveMicrophoneRecordingController(managedRoot: nil)
    )

    XCTAssertTrue(menu.store === live.store)
    XCTAssertEqual(store.currentSession?.sessionId, "session-live")
    XCTAssertEqual(store.currentSession?.timerText, "1:05")
    XCTAssertEqual(store.currentSession?.sources.map(\.stateText), ["Capturing", "Capturing"])
    XCTAssertEqual(store.savedSessions.map(\.sessionId), ["session-saved"])
    XCTAssertTrue(store.savedSessions[0].recovered)
  }

  func testMenuBarRecordIsUnavailableWhileImportChoosesAndImports() async {
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        NativeRuntimeLibrarySnapshot(currentSession: nil, savedSessions: [])
      },
      startsPolling: false
    )
    let liveRecording = LiveMicrophoneRecordingController(managedRoot: nil)
    let recoveredSessions = RecoveredSessionController(managedRoot: nil)
    let gate = FixtureBlockingGate()
    let selectedURL = URL(fileURLWithPath: "/tmp/meeting.caf")
    let importAuthority = ImportedMediaAuthorityAdapter(
      picker: {
        return selectedURL
      },
      startSecurityScope: { _ in true },
      stopSecurityScope: { _ in },
      importer: { _, _ in
        gate.enterAndWait()
        throw CocoaError(.fileReadCorruptFile)
      }
    )
    let menu = MenuBarContent(
      store: store,
      importedMediaAuthority: importAuthority,
      liveRecording: liveRecording,
      recoveredSessions: recoveredSessions
    )

    XCTAssertTrue(menu.recordActionEnabled)
    importAuthority.chooseAndImport()
    let importEntered = await waitUntil { gate.hasEntered }
    XCTAssertTrue(importEntered)

    XCTAssertFalse(menu.recordActionEnabled)
    XCTAssertEqual(importAuthority.phase, .importing)
    gate.release()
    await assertEventually { importAuthority.phase == .failed }
    XCTAssertEqual(importAuthority.phase, .failed)
  }

  func testInterruptedRuntimeSnapshotNeverPresentsRecordingAndExplainsRecovery() {
    let interrupted = RuntimeSessionPresentation(
      native: NativeRuntimeSessionSnapshot(
        sessionId: "session-interrupted",
        title: "Interrupted conversation",
        titleSource: .person, lifecycle: .interrupted,
        health: .degraded,
        elapsedSeconds: 42,
        journalDurable: true,
        mediaFilesOpen: true,
        interruptionReason: .captureFailed,
        recovered: false,
        hasCaptureTimeline: false,
        sources: [
          NativeRuntimeSourceSnapshot(
            kind: .microphone,
            displayName: "Mac microphone",
            lifecycle: .failed
          ),
          NativeRuntimeSourceSnapshot(
            kind: .systemAudio,
            displayName: "Mac system audio",
            lifecycle: .failed
          ),
        ],
        playableMedia: nil,
        preservedAudio: true
      )
    )

    XCTAssertFalse(interrupted.isRecording)
    XCTAssertTrue(interrupted.needsAttention)
    XCTAssertFalse(interrupted.didNotRecord)
    XCTAssertEqual(interrupted.statusText, "Stopped unexpectedly")
    XCTAssertEqual(interrupted.recoveryText, "Recovery required")
    XCTAssertEqual(interrupted.sources.map(\.stateText), ["Failed", "Failed"])
    XCTAssertEqual(
      interrupted.interruptionText,
      "Recording stopped unexpectedly — the audio up to that point is saved."
    )
  }

  func testDegradedRecordingOutranksHealthyRecordingForVisibleAndVoiceOverStatus() {
    let degraded = RuntimeSessionPresentation(
      native: NativeRuntimeSessionSnapshot(
        sessionId: "session-degraded",
        title: "Degraded conversation",
        titleSource: .person, lifecycle: .recording,
        health: .degraded,
        elapsedSeconds: 42,
        journalDurable: true,
        mediaFilesOpen: true,
        interruptionReason: nil,
        recovered: false,
        hasCaptureTimeline: false,
        sources: [
          NativeRuntimeSourceSnapshot(
            kind: .microphone,
            displayName: "Mac microphone",
            lifecycle: .failed
          ),
          NativeRuntimeSourceSnapshot(
            kind: .systemAudio,
            displayName: "Mac system audio",
            lifecycle: .capturing
          ),
        ],
        playableMedia: nil
      )
    )

    XCTAssertTrue(degraded.isDegradedRecording)
    XCTAssertFalse(degraded.isRecording)
    XCTAssertTrue(degraded.needsAttention)
    XCTAssertEqual(degraded.statusText, "Recording — a source stopped")
    XCTAssertEqual(
      CaptureStatusPresentation.current(
        session: degraded,
        snapshotStale: false,
        livePhase: .capturing,
        liveText: "Recording microphone + system audio"
      ).accessibilityText,
      "Recording Mac system audio; a source stopped, 42 sec"
    )
  }

  /// G7: VoiceOver names the sources this session captures, never system
  /// audio a microphone-and-application recording excluded.
  func testRecordingVoiceOverNamesOnlyTheCapturingSources() {
    let recording = RuntimeSessionPresentation(
      native: NativeRuntimeSessionSnapshot(
        sessionId: "session-application",
        title: "Application call",
        titleSource: .person, lifecycle: .recording,
        health: .healthy,
        elapsedSeconds: 65,
        journalDurable: true,
        mediaFilesOpen: true,
        interruptionReason: nil,
        recovered: false,
        hasCaptureTimeline: true,
        sources: [
          NativeRuntimeSourceSnapshot(
            kind: .microphone,
            displayName: "Mac microphone",
            lifecycle: .capturing
          ),
          NativeRuntimeSourceSnapshot(
            kind: .applicationAudio,
            displayName: "Example Call",
            lifecycle: .capturing
          ),
          NativeRuntimeSourceSnapshot(
            kind: .systemAudio,
            displayName: "Mac system audio",
            lifecycle: .sealed
          ),
        ],
        playableMedia: nil
      )
    )

    XCTAssertTrue(recording.isRecording)
    let spoken = CaptureStatusPresentation.current(
      session: recording,
      snapshotStale: false,
      livePhase: .capturing,
      liveText: "Recording microphone + Example Call"
    ).accessibilityText
    XCTAssertTrue(spoken.hasPrefix("Recording "), spoken)
    XCTAssertTrue(spoken.hasSuffix(", 1 min"), spoken)
    XCTAssertTrue(spoken.contains("Mac microphone"), spoken)
    XCTAssertTrue(spoken.contains("Example Call"), spoken)
    XCTAssertFalse(spoken.localizedCaseInsensitiveContains("system audio"), spoken)
  }

  /// A session a terminated process left recording is not live while launch
  /// recovery scans (capture waits for the scan), so it is never presented as
  /// the current recording until recovery has run.
  func testLaunchRecoveryHidesAnUnrecoveredCurrentSession() async {
    let leftover = NativeRuntimeSessionSnapshot(
      sessionId: "session-left-recording",
      title: "Interrupted conversation",
      titleSource: .person, lifecycle: .recording,
      health: .healthy,
      elapsedSeconds: 65,
      journalDurable: true,
      mediaFilesOpen: true,
      interruptionReason: nil,
      recovered: false,
      hasCaptureTimeline: true,
      sources: [
        NativeRuntimeSourceSnapshot(
          kind: .microphone,
          displayName: "Mac microphone",
          lifecycle: .capturing
        )
      ],
      playableMedia: nil
    )
    let saved = NativeRuntimeSessionSnapshot(
      sessionId: "session-saved",
      title: "Saved conversation",
      titleSource: .person, lifecycle: .readyForReview,
      health: .healthy,
      elapsedSeconds: 120,
      journalDurable: true,
      mediaFilesOpen: false,
      interruptionReason: nil,
      recovered: false,
      hasCaptureTimeline: false,
      sources: [],
      playableMedia: nil
    )
    let scan = RecoveryScanFlag()
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        NativeRuntimeLibrarySnapshot(currentSession: leftover, savedSessions: [saved])
      },
      isLaunchRecoveryPending: { scan.pending },
      startsPolling: false
    )

    store.refresh()
    await assertEventually { store.savedSessions.map(\.sessionId) == ["session-saved"] }
    XCTAssertNil(store.currentSession, "an unrecovered session is not shown as live")

    scan.pending = false
    store.refresh()
    await assertEventually { store.currentSession?.sessionId == "session-left-recording" }
  }

  func testInitialSnapshotRemembersRecoveryAfterItsBarrierCompletes() async {
    let scan = RecoveryScanFlag()
    let firstRead = FixtureBlockingGate()
    defer { firstRead.release() }
    let leftover = NativeRuntimeSessionSnapshot(
      sessionId: "abandoned-recording", title: "Interrupted conversation",
      titleSource: .person, lifecycle: .recording, health: .healthy, elapsedSeconds: 65,
      journalDurable: true, mediaFilesOpen: true, interruptionReason: nil,
      recovered: false, hasCaptureTimeline: true,
      sources: [
        NativeRuntimeSourceSnapshot(
          kind: .microphone, displayName: "Fixture microphone", lifecycle: .capturing)
      ], playableMedia: nil)
    let saved = NativeRuntimeSessionSnapshot(
      sessionId: "saved-after-startup", title: "Saved conversation",
      titleSource: .person, lifecycle: .readyForReview, health: .healthy, elapsedSeconds: 1,
      journalDurable: true, mediaFilesOpen: false, interruptionReason: nil,
      recovered: true, hasCaptureTimeline: false, sources: [], playableMedia: nil)
    var announcements: [String] = []
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        firstRead.enterAndWait()
        return NativeRuntimeLibrarySnapshot(currentSession: leftover, savedSessions: [saved])
      },
      isLaunchRecoveryPending: { scan.pending },
      announce: { announcements.append($0) }, startsPolling: false)
    await assertEventually { firstRead.hasEntered }
    // The initial read still contains the terminated process's recording,
    // even though its result arrives after capture-safety recovery completes.
    scan.pending = false
    firstRead.release()
    await assertEventually { store.savedSessions.map(\.sessionId) == [saved.sessionId] }
    XCTAssertNil(store.currentSession, "the initial read predates capture-safety recovery")
    let menu = MenuBarLabel.presentation(
      session: store.currentSession, snapshotStale: store.isSnapshotStale,
      livePhase: .idle, liveStatus: "Ready to record")
    XCTAssertFalse(menu.text.contains("Recording"))
    XCTAssertFalse(menu.accessibilityText.contains("Recording"))
    XCTAssertTrue(announcements.isEmpty, "an abandoned recording must not be announced as live")
  }

  func testRecoveredPartialSessionRetainsAttentionTruthAndExactSourceDurations() {
    let partial = RuntimeSessionPresentation(
      native: NativeRuntimeSessionSnapshot(
        sessionId: "session-partial",
        title: "Recovered meeting",
        titleSource: .person, lifecycle: .readyForReview,
        health: .degraded,
        elapsedSeconds: 2_425,
        journalDurable: true,
        mediaFilesOpen: false,
        interruptionReason: .captureFailed,
        recovered: true,
        hasCaptureTimeline: false,
        sources: [
          NativeRuntimeSourceSnapshot(
            kind: .microphone,
            displayName: "Mac microphone",
            lifecycle: .sealed
          ),
          NativeRuntimeSourceSnapshot(
            kind: .systemAudio,
            displayName: "Mac system audio",
            lifecycle: .sealed
          ),
        ],
        playableMedia: nil
      )
    )
    let tracks = partial.recoveredTracks(from: [
      recoveredTrack(
        sessionId: partial.sessionId,
        segmentId: "microphone-segment",
        sourceId: "microphone-source",
        trackId: "microphone-track",
        sourceKind: .microphone,
        sourceDisplayName: "Mac microphone",
        sampleCount: 18_536_662,
        durationNanoseconds: 386_180_458_333,
        byteLength: 37_077_420
      ),
      recoveredTrack(
        sessionId: partial.sessionId,
        segmentId: "system-segment",
        sourceId: "system-source",
        trackId: "system-track",
        sourceKind: .systemAudio,
        sourceDisplayName: "Mac system audio",
        sampleCount: 116_433_600,
        durationNanoseconds: 2_425_700_000_000,
        byteLength: 232_871_296
      ),
    ])

    XCTAssertTrue(partial.needsAttention)
    XCTAssertEqual(partial.statusText, "Partly saved")
    XCTAssertEqual(partial.recoveryText, "Recovered partial recording")
    XCTAssertEqual(partial.timerText, "40:25")
    XCTAssertEqual(partial.lengthText, "40 min")
    XCTAssertEqual(tracks.map(\.source.name), ["Mac microphone", "Mac system audio"])
    XCTAssertEqual(tracks.map(\.durationText), ["6 min, 26 sec", "40 min, 25 sec"])
    XCTAssertEqual(
      partial.interruptionText,
      "Part of this recording couldn't be saved. Details lists each source."
    )
  }

  func testRecoveredTrackIdentitySurvivesReversedEqualCountRecords() {
    let session = recoveredSessionPresentation(sessionId: "session-reversed")
    let tracks = session.recoveredTracks(from: [
      recoveredTrack(
        sessionId: session.sessionId,
        segmentId: "system-segment",
        sourceId: "system-source",
        trackId: "system-track",
        sourceKind: .systemAudio,
        sourceDisplayName: "Mac system audio",
        sampleCount: 48_000,
        durationNanoseconds: 1_000_000_000,
        byteLength: 96_068
      ),
      recoveredTrack(
        sessionId: session.sessionId,
        segmentId: "microphone-segment",
        sourceId: "microphone-source",
        trackId: "microphone-track",
        sourceKind: .microphone,
        sourceDisplayName: "Mac microphone",
        sampleCount: 48_000,
        durationNanoseconds: 1_000_000_000,
        byteLength: 96_068
      ),
    ])

    XCTAssertEqual(tracks.map(\.id), ["system-segment", "microphone-segment"])
    XCTAssertEqual(tracks.map(\.source.name), ["Mac system audio", "Mac microphone"])
    XCTAssertEqual(tracks.map(\.playableSession.sourceId), ["system-source", "microphone-source"])
    XCTAssertEqual(tracks.map(\.playableSession.trackId), ["system-track", "microphone-track"])
  }

  func testRecoveredTracksExcludeForeignSessionWithoutRelabelingIdentity() {
    let session = recoveredSessionPresentation(sessionId: "session-owned")
    let tracks = session.recoveredTracks(from: [
      recoveredTrack(
        sessionId: "session-foreign",
        segmentId: "foreign-segment",
        sourceDisplayName: "Foreign microphone",
        sampleCount: 48_000,
        durationNanoseconds: 1_000_000_000,
        byteLength: 96_068
      ),
      recoveredTrack(
        sessionId: session.sessionId,
        segmentId: "owned-segment",
        sourceId: "owned-source",
        trackId: "owned-track",
        sourceKind: .applicationAudio,
        sourceDisplayName: "Window audio",
        sampleCount: 48_000,
        durationNanoseconds: 1_000_000_000,
        byteLength: 96_068
      ),
    ])

    XCTAssertEqual(tracks.map(\.id), ["owned-segment"])
    XCTAssertEqual(tracks.map(\.source.name), ["Window audio"])
    XCTAssertEqual(tracks.map(\.playableSession.sourceId), ["owned-source"])
  }

  func testRecoveredTracksExposeMultipleSegmentsWithStableTrackIdentity() {
    let session = recoveredSessionPresentation(sessionId: "session-multiple")
    let tracks = session.recoveredTracks(from: [
      recoveredTrack(
        sessionId: session.sessionId,
        segmentId: "segment-1",
        sourceId: "microphone-source",
        trackId: "microphone-track",
        sourceDisplayName: "Mac microphone",
        sampleCount: 48_000,
        durationNanoseconds: 1_000_000_000,
        byteLength: 96_068
      ),
      recoveredTrack(
        sessionId: session.sessionId,
        segmentId: "segment-2",
        sourceId: "microphone-source",
        trackId: "microphone-track",
        sourceDisplayName: "Mac microphone",
        sampleCount: 96_000,
        durationNanoseconds: 2_000_000_000,
        byteLength: 192_068
      ),
    ])

    XCTAssertEqual(tracks.map(\.id), ["segment-1", "segment-2"])
    XCTAssertEqual(
      tracks.map(\.playableSession.sourceId),
      ["microphone-source", "microphone-source"]
    )
    XCTAssertEqual(tracks.map(\.playableSession.trackId), ["microphone-track", "microphone-track"])
  }

  func testCompleteHealthyRecoveryRemainsReadyWithoutAttentionWarning() {
    let healthy = RuntimeSessionPresentation(
      native: NativeRuntimeSessionSnapshot(
        sessionId: "session-healthy",
        title: "Recovered conversation",
        titleSource: .person, lifecycle: .readyForReview,
        health: .healthy,
        elapsedSeconds: 120,
        journalDurable: true,
        mediaFilesOpen: false,
        interruptionReason: nil,
        recovered: true,
        hasCaptureTimeline: false,
        sources: [
          NativeRuntimeSourceSnapshot(
            kind: .microphone,
            displayName: "Mac microphone",
            lifecycle: .sealed
          )
        ],
        playableMedia: nil
      )
    )

    XCTAssertFalse(healthy.needsAttention)
    XCTAssertEqual(healthy.statusText, "Recovered")
    XCTAssertEqual(healthy.recoveryText, "Recovered")
    XCTAssertNil(healthy.interruptionText)
  }

  func testSlowSnapshotIsPublishedDespiteRepeatedRefreshes() async {
    let firstRead = FixtureBlockingGate()
    let nextRead = FixtureBlockingGate()
    let counter = SnapshotInvocationCounter()
    defer {
      firstRead.release()
      nextRead.release()
    }
    let saved = recoveredSessionPresentation(sessionId: "slow-saved-session")
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        let invocation = counter.next()
        (invocation == 1 ? firstRead : nextRead).enterAndWait()
        return NativeRuntimeLibrarySnapshot(
          currentSession: nil,
          savedSessions: [
            NativeRuntimeSessionSnapshot(
              sessionId: "slow-saved-session", title: "Slow saved meeting",
              titleSource: .person, lifecycle: .readyForReview, health: .healthy, elapsedSeconds: 2,
              journalDurable: true, mediaFilesOpen: false, interruptionReason: nil,
              recovered: true, hasCaptureTimeline: false, sources: [], playableMedia: nil
            )
          ]
        )
      }, startsPolling: false
    )
    await assertEventually { firstRead.hasEntered }
    store.refresh()
    store.refresh()
    firstRead.release()
    await assertEventually { nextRead.hasEntered }
    XCTAssertEqual(store.savedSessions.map(\.sessionId), [saved.sessionId])
    XCTAssertFalse(store.isSnapshotStale)
  }

  func testUnchangedSlowSnapshotsDoNotFloodDiagnostics() async {
    let saved = NativeRuntimeSessionSnapshot(
      sessionId: "00000000-0000-0000-0000-000000000001", title: "Saved conversation",
      titleSource: .person, lifecycle: .readyForReview, health: .healthy, elapsedSeconds: 2,
      journalDurable: true, mediaFilesOpen: false, interruptionReason: nil,
      recovered: false, hasCaptureTimeline: false, sources: [], playableMedia: nil
    )
    let priorEvents = Set(DiagnosticJournal.shared.recent().map(\.id))
    let counter = SnapshotInvocationCounter()
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        let read = counter.next()
        Thread.sleep(forTimeInterval: 0.1)
        return NativeRuntimeLibrarySnapshot(
          currentSession: nil, savedSessions: read < 3 ? [saved] : [])
      }, startsPolling: false
    )
    await assertEventually { store.savedSessions.count == 1 }
    store.refresh()
    store.refresh()
    await assertEventually { store.savedSessions.isEmpty }

    let entries = DiagnosticJournal.shared.recent().filter { !priorEvents.contains($0.id) }
    XCTAssertEqual(entries.filter { $0.message.hasPrefix("operation=library_snapshot ") }.count, 2)
    XCTAssertEqual(entries.filter { $0.message.hasPrefix("stage=snapshot ") }.count, 2)
  }

  func testRuntimeSnapshotReadFailureInvalidatesLiveAuthorityButPreservesSavedLibrary() async {
    let current = NativeRuntimeSessionSnapshot(
      sessionId: "session-live",
      title: "Live conversation",
      titleSource: .person, lifecycle: .recording,
      health: .healthy,
      elapsedSeconds: 12,
      journalDurable: true,
      mediaFilesOpen: true,
      interruptionReason: nil,
      recovered: false,
      hasCaptureTimeline: false,
      sources: [
        NativeRuntimeSourceSnapshot(
          kind: .microphone,
          displayName: "Mac microphone",
          lifecycle: .capturing
        )
      ],
      playableMedia: nil
    )
    let saved = NativeRuntimeSessionSnapshot(
      sessionId: "session-saved",
      title: "Saved conversation",
      titleSource: .person, lifecycle: .readyForReview,
      health: .healthy,
      elapsedSeconds: 60,
      journalDurable: true,
      mediaFilesOpen: false,
      interruptionReason: nil,
      recovered: false,
      hasCaptureTimeline: false,
      sources: [
        NativeRuntimeSourceSnapshot(
          kind: .microphone,
          displayName: "Mac microphone",
          lifecycle: .sealed
        )
      ],
      playableMedia: nil
    )
    let failure = SnapshotFailureSwitch()
    let store = RuntimeLibraryStore(
      snapshotProvider: {
        if failure.isEnabled() { throw CocoaError(.fileReadUnknown) }
        return NativeRuntimeLibrarySnapshot(currentSession: current, savedSessions: [saved])
      },
      startsPolling: false, refreshesImmediately: false
    )
    var updates = 0
    let observation = store.objectWillChange.sink { updates += 1 }
    defer { observation.cancel() }
    store.refresh()
    await assertEventually { store.currentSession?.isRecording == true }
    XCTAssertEqual(updates, 1, "One successful read should publish once")

    failure.setFailure(true)
    store.refresh()
    await assertEventually { store.isSnapshotStale }

    XCTAssertEqual(updates, 2, "Withdraw the live claim and show the read error together")
    XCTAssertNil(store.currentSession)
    XCTAssertEqual(store.savedSessions.map(\.sessionId), ["session-saved"])
    XCTAssertTrue(store.isSnapshotStale)
    XCTAssertNotNil(store.errorMessage)
    XCTAssertEqual(
      CaptureStatusPresentation.current(
        session: store.currentSession,
        snapshotStale: store.isSnapshotStale,
        livePhase: .capturing,
        liveText: "Recording microphone + system audio"
      ).accessibilityText,
      "Recording status unavailable"
    )
    failure.setFailure(false)
    store.refresh()
    await assertEventually { !store.isSnapshotStale }
    XCTAssertEqual(updates, 3)
    XCTAssertNil(store.errorMessage)
    XCTAssertEqual(store.library.now, store.currentSession)
    XCTAssertEqual(store.library.saved, store.savedSessions)
  }


  private func recoveredSessionPresentation(sessionId: String) -> RuntimeSessionPresentation {
    RuntimeSessionPresentation(
      native: NativeRuntimeSessionSnapshot(
        sessionId: sessionId,
        title: "Recovered meeting",
        titleSource: .person, lifecycle: .readyForReview,
        health: .degraded,
        elapsedSeconds: 2,
        journalDurable: true,
        mediaFilesOpen: false,
        interruptionReason: .captureFailed,
        recovered: true,
        hasCaptureTimeline: false,
        sources: [
          NativeRuntimeSourceSnapshot(
            kind: .microphone,
            displayName: "Mac microphone",
            lifecycle: .sealed
          ),
          NativeRuntimeSourceSnapshot(
            kind: .systemAudio,
            displayName: "Mac system audio",
            lifecycle: .sealed
          ),
        ],
        playableMedia: nil
      )
    )
  }

  private func recoveredTrack(
    sessionId: String,
    segmentId: String,
    sourceId: String? = nil,
    trackId: String? = nil,
    sourceKind: NativeMediaSourceKind = .microphone,
    sourceDisplayName: String = "Synthetic microphone",
    sampleCount: UInt64,
    durationNanoseconds: UInt64,
    byteLength: UInt64
  ) -> NativeRecoveredPlayableSession {
    NativeRecoveredPlayableSession(
      sessionId: sessionId,
      sourceId: sourceId ?? "source-\(segmentId)",
      trackId: trackId ?? "track-\(segmentId)",
      sourceKind: sourceKind,
      sourceDisplayName: sourceDisplayName,
      segmentId: segmentId,
      relativePath: "audio/\(segmentId).caf",
      sampleCount: sampleCount,
      durationNanoseconds: durationNanoseconds,
      byteLength: byteLength,
      digestSha256: String(repeating: "a", count: 64),
      mediaPreserved: true,
      readyForReview: true,
      recordingStarted: false,
      lastJournalSequence: 12
    )
  }
}

private final class SnapshotInvocationCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  func next() -> Int {
    lock.withLock {
      count += 1
      return count
    }
  }
}

private final class FixtureBlockingGate: @unchecked Sendable {
  private let condition = NSCondition()
  private var entered = false
  private var released = false

  var hasEntered: Bool {
    condition.lock()
    defer { condition.unlock() }
    return entered
  }

  func enterAndWait() {
    condition.lock()
    entered = true
    condition.broadcast()
    while !released { condition.wait() }
    condition.unlock()
  }

  func release() {
    condition.lock()
    released = true
    condition.broadcast()
    condition.unlock()
  }
}

/// Stands in for the launch recovery scan's phase.
@MainActor
private final class RecoveryScanFlag {
  var pending = true
}
