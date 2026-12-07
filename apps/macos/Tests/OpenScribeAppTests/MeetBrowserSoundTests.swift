import AppKit
import AVFoundation
import CryptoKit
import Darwin
import SwiftUI
import XCTest

@testable import OpenScribeApp

extension MeetTabRecordingTests {
  func testUnattendedBrowserSoundCheck() async throws {
    guard let directory = ProcessInfo.processInfo.environment["OPEN_SCRIBE_MEET_BRIDGE_DIR"] else {
      throw XCTSkip("Run the disposable browser and provide OPEN_SCRIBE_MEET_BRIDGE_DIR.")
    }
    let bridge = try BrowserMeetTestBridge(directory)
    do {
      try await verifyUnattendedBrowserSoundCheck(bridge)
    } catch {
      try? bridge.publish("failed", ["reason": String(describing: error)])
      throw error
    }
  }

  private func verifyUnattendedBrowserSoundCheck(_ bridge: BrowserMeetTestBridge) async throws {
    guard #available(macOS 26.0, *),
      await LiveCaptionTranscriber.installedLocale(closestTo: .current) != nil else {
      throw BrowserMeetTestFailure("The test process cannot access the installed Apple Speech asset.")
    }
    let milestones = [
      BrowserMeetCheckpoint(name: "before", micWord: "apples", meetWord: "harbor"),
      BrowserMeetCheckpoint(name: "after", micWord: "pumpkins", meetWord: "lantern"),
    ]
    let phrases = try milestones.map { milestone in
      let bytes = try Data(contentsOf: bridge.root.appendingPathComponent("mic-\(milestone.name).s16le"))
      guard bytes.count > 96_000, bytes.count.isMultiple(of: 2) else {
        throw BrowserMeetTestFailure("The \(milestone.name) microphone fixture is absent or malformed.")
      }
      return bytes
    }

    // The owner of the disposable run retains this isolated library for
    // independent audio measurements after XCTest exits.
    let libraryRoot = bridge.root.appendingPathComponent("recording-library", isDirectory: true)
    let harness = try PauseHarness(managedRoot: libraryRoot)
    let suite = "app.open-scribe.test.browser-bridge.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let captions = LiveCaptionModel(defaults: defaults, suspended: false)
    let injection = SpokenMicrophoneFactory()
    let chosenInput = MicrophoneDeviceIdentity(uniqueID: "test-synthetic-microphone", localizedName: "Synthetic chosen microphone")
    var environment = harness.controller.environment
    environment.captureFactory = { injection.make($0) }
    environment.liveCaptions = captions
    environment.hostTime = { mach_absolute_time() }
    environment.microphoneDeviceProbe = { chosenInput }
    environment.systemCaptureFactory = { writer, selection in
      guard let connection = selection.meetConnection else { throw SystemAudioCaptureAdapterError.streamStopped }
      return MeetTabCaptureAdapter(writer: writer, connection: connection)
    }
    environment.screenCaptureAuthorized = { XCTFail("Meet must not query screen access"); return false }
    let recorder = LiveMicrophoneRecordingController(environment: environment)
    recorder.selectCaptureSource(.microphoneOnly)
    let workspace = await BrowserMeetWorkspace(root: libraryRoot, recorder: recorder, defaults: defaults)
    let window = workspace.mount(defaults: defaults)
    defer { window.close() }
    var presented: String?
    let coordinator = MeetRecordingCoordinator(recorder: recorder, busy: { false },
      showTranscript: { sessionId in
        presented = sessionId
        workspace.navigation.followRecording(sessionId, visibleSessionId: workspace.store.currentSession?.sessionId)
      }, refresh: { workspace.store.refresh() })
    defer { withExtendedLifetime(coordinator) {} }

    let listener = try bridge.open()
    defer { try? listener.close() }
    try bridge.publish("listening", ["protocol": 1, "socketPath": bridge.socketPath])
    let connection = try await bridge.accept(clientFrom: listener.fileDescriptor)
    coordinator.accept(connection)
    try await waitForSpokenFixture("Meet connection selected its own transcript") { presented != nil }
    let sessionId = try XCTUnwrap(presented)
    let microphone = try XCTUnwrap(injection.source)
    guard recorder.selectedMicrophoneDevice == chosenInput else {
      throw BrowserMeetTestFailure("The recorder did not bind the synthetic microphone selected for this test.")
    }

    let blockBytes = 4_800
    let silence = Data(repeating: 0, count: blockBytes)
    let clock = ContinuousClock()
    let start = clock.now
    let microphoneStart = mach_absolute_time()
    var recordingReported = false
    var firstSpokenAt: [Int?] = [nil, nil]
    var noted: Set<String> = []
    for packetIndex in 0..<3_200 {
      try await clock.sleep(until: start.advanced(by: .milliseconds((packetIndex + 1) * 50)))
      if recorder.phase == .saved { break }
      if recorder.phase == .stopping { continue }
      guard recorder.phase == .starting || recorder.phase == .capturing else {
        throw BrowserMeetTestFailure("Capture ended during the browser run: \(recorder.errorMessage ?? String(describing: recorder.phase))")
      }
      if !recordingReported, recorder.phase == .capturing, captions.isListening,
        workspace.navigation.selectedSessionId == sessionId, workspace.store.currentSession?.sessionId == sessionId {
        try bridge.publish("recording", [
          "sessionId": sessionId, "speechListening": true, "micTrackId": microphone.trackId,
        ])
        recordingReported = true
      }
      for index in milestones.indices where firstSpokenAt[index] == nil {
        let milestone = milestones[index]
        if bridge.cued(milestone.name) {
          guard recordingReported, index == 0 || noted.contains(milestones[index - 1].name) else {
            throw BrowserMeetTestFailure("The browser cued \(milestone.name) before its prerequisite milestone.")
          }
          firstSpokenAt[index] = packetIndex
        }
      }
      let latest = firstSpokenAt.lastIndex { $0 != nil }
      let pcm = latest.map { index in
        spokenFixturePacket(phrases[index], packetIndex - (firstSpokenAt[index] ?? packetIndex), blockBytes)
      } ?? silence
      try microphone.emit(pcm, at: microphoneStart + AVAudioTime.hostTime(forSeconds: Double(packetIndex) * 0.05))
      let liveRows = captions.lines + captions.current.values
      for (index, milestone) in milestones.enumerated() where firstSpokenAt[index] != nil && !noted.contains(milestone.name) {
        if let micRow = liveRows.first(where: {
          $0.source == .microphone && $0.speaker == "You" && milestone.contains($0.text, milestone.micWord)
        }), let meetRow = liveRows.first(where: {
          $0.source == .computer && $0.speaker == "Others" && milestone.contains($0.text, milestone.meetWord)
        }) {
          try bridge.publish(milestone.name, ["sessionId": sessionId, "mic": micRow.text, "meet": meetRow.text])
          noted.insert(milestone.name)
        }
      }
      if packetIndex.isMultiple(of: 100) {
        XCTAssertTrue(window.isVisible)
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
      }
    }
    guard recorder.phase == .saved, noted.count == milestones.count else {
      throw BrowserMeetTestFailure("The browser did not stop after both live speech milestones.")
    }

    let library = try NativeTranscriptLibrary.open(managedRoot: libraryRoot.path)
    let rows = try library.document(sessionId: sessionId).filter { $0.finality == .draft }
    for milestone in milestones {
      guard rows.contains(where: { $0.trackId == microphone.trackId && $0.speakerLabel == "You" && milestone.contains($0.effectiveText, milestone.micWord) }),
        rows.contains(where: { $0.trackId != microphone.trackId && $0.speakerLabel == "Others" && milestone.contains($0.effectiveText, milestone.meetWord) }),
        rows.allSatisfy({ row in
          let unexpected = row.trackId == microphone.trackId ? milestone.meetWord : milestone.micWord
          return !milestone.contains(row.effectiveText, unexpected) && row.endNanoseconds > row.startNanoseconds
        }) else { throw BrowserMeetTestFailure("Saved drafts have missing or cross-source words for \(milestone.name).") }
    }
    let timeline = try harness.preparation.playbackTimeline(sessionId: sessionId)
    let trackIds = Set(timeline.map(\.trackId))
    guard trackIds.count == 2, trackIds.contains(microphone.trackId), Set(rows.map(\.trackId)) == trackIds else {
      throw BrowserMeetTestFailure("Saved transcript and audio do not share the two expected tracks.")
    }
    let remoteId = try XCTUnwrap(trackIds.first { $0 != microphone.trackId })
    let trackEvidence: [[String: Any]] = try [("mic", "You", microphone.trackId), ("meet", "Others", remoteId)].map {
      source, speaker, trackId in
      let segments = timeline.filter { $0.trackId == trackId }.sorted { $0.sequence < $1.sequence }
      let saved = try segments.map { try bridge.save($0, source: source) }
      let drafts = rows.filter { $0.trackId == trackId }.map { row in
        ["text": row.effectiveText, "startNanoseconds": row.startNanoseconds, "endNanoseconds": row.endNanoseconds] as [String: Any]
      }
      return ["source": source, "speaker": speaker, "trackId": trackId, "drafts": drafts, "segments": saved]
    }

    window.close()
    let reopened = await BrowserMeetWorkspace(root: libraryRoot, recorder: recorder, defaults: defaults)
    let reopenedWindow = reopened.mount(defaults: defaults)
    defer { reopenedWindow.close() }
    try await waitForSpokenFixture("the reopened window found the saved recording") {
      reopened.store.savedSessions.contains { $0.sessionId == sessionId }
    }
    reopened.navigation.select(sessionId)
    let reopenedBoth = await waitUntil(timeoutNanoseconds: 10_000_000_000) {
      let reopenedRows = reopened.transcripts.loaded(sessionId)?.segments ?? []
      return Set(reopenedRows.filter { $0.finality == .draft }.map(\.trackId)) == trackIds
    }
    guard reopenedBoth, reopenedWindow.isVisible else {
      throw BrowserMeetTestFailure("Reopened native window did not load both exact Draft tracks.")
    }
    reopenedWindow.displayIfNeeded()
    try bridge.publish("saved", ["sessionId": sessionId, "trackCount": 2, "draftCount": rows.count,
      "segmentCount": timeline.count, "tracks": trackEvidence, "reopened": true])
    print("BROWSER_SOUND_CHECK_SAVED \(timeline.count) segments, \(rows.count) Draft rows")
  }
}

private struct BrowserMeetCheckpoint {
  let name: String
  let micWord: String
  let meetWord: String

  func contains(_ phrase: String, _ word: String) -> Bool {
    let words = phrase.lowercased().split { !$0.isLetter }
    return words.contains(Substring(word)) || (word == "harbor" && words.contains("harbour"))
  }
}
