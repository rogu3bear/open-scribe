@preconcurrency import AVFoundation
import SwiftUI
import XCTest

@testable import OpenScribeApp

@objc extension ImportedMediaAuthorityAdapterTests {
  func testHostedEmptyLibraryRecordStartsPreparationWithBothSources() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let view = recordingContent(harness, store: store)
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 720))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.recordConversationButton(in: host) != nil
    }
    let record = try XCTUnwrap(self.recordConversationButton(in: host))
    XCTAssertTrue(ready && window.contentView === host)
    XCTAssertTrue(record.isDescendant(of: host))
    XCTAssertTrue(record.isEnabled)
    XCTAssertEqual(record.title, ConversationControlLabels.record)
    XCTAssertEqual(harness.controller.phase, .idle)
    XCTAssertTrue(harness.controller.canStart)
    XCTAssertEqual(harness.captures.microphones.count, 0)
    XCTAssertEqual(harness.captures.systems.count, 0)
    record.performClick(nil)
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.count == 1
        && harness.captures.systems.count == 1
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertEqual(harness.controller.statusText, "Starting microphone + system audio…")
    XCTAssertEqual(
      harness.controller.sourceSelectionPresentation.summary, "Microphone + Mac system audio")
    XCTAssertFalse(harness.controller.canStart)
    XCTAssertTrue(harness.controller.canStop)
    let current = try XCTUnwrap(harness.preparation.runtimeLibrarySnapshot().currentSession)
    XCTAssertEqual(current.lifecycle, .preparing)
    let session = RuntimeSessionPresentation(native: current)
    XCTAssertEqual(session.sources.map(\.name), ["Mac microphone", "Mac system audio"])
    XCTAssertEqual(session.sources.map(\.stateText), ["Ready", "Ready"])
    let preparingMenu = MenuBarLabel.presentation(
      session: session,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertFalse(preparingMenu.text.hasPrefix("Recording"))
    XCTAssertFalse(preparingMenu.accessibilityText.hasPrefix("Recording"))
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// Pressing Record in the toolbar starts the shipped recorder. The test does
  /// not call `start` and does not press the empty-library Record button.
  func testHostedToolbarRecordStartsPreparationWithBothSources() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let view = recordingContent(harness, store: store)
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 720))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarRecordButton(in: window) != nil
    }
    let record = try XCTUnwrap(self.toolbarRecordButton(in: window))
    let libraryRecord = self.recordConversationButton(in: host)
    XCTAssertTrue(ready && window.contentView === host)
    XCTAssertTrue(record.isEnabled)
    XCTAssertEqual(record.title, "Record — Microphone + Mac system audio")
    XCTAssertEqual(record.accessibilityIdentifier(), "Toolbar record")
    XCTAssertEqual(record.keyEquivalent, "r")
    XCTAssertEqual(record.keyEquivalentModifierMask, [.command, .shift])
    XCTAssertEqual(record.toolTip, "Record microphone + system audio")
    if let libraryRecord {
      XCTAssertFalse(record === libraryRecord)
    }
    XCTAssertEqual(harness.controller.phase, .idle)
    XCTAssertTrue(harness.controller.canStart)
    XCTAssertEqual(harness.captures.microphones.count, 0)
    XCTAssertEqual(harness.captures.systems.count, 0)
    record.performClick(nil)
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.count == 1
        && harness.captures.systems.count == 1
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertEqual(harness.controller.statusText, "Starting microphone + system audio…")
    XCTAssertEqual(
      harness.controller.sourceSelectionPresentation.summary, "Microphone + Mac system audio")
    XCTAssertFalse(harness.controller.canStart)
    XCTAssertTrue(harness.controller.canStop)
    let current = try XCTUnwrap(harness.preparation.runtimeLibrarySnapshot().currentSession)
    XCTAssertEqual(current.lifecycle, .preparing)
    let session = RuntimeSessionPresentation(native: current)
    XCTAssertEqual(session.sources.map(\.name), ["Mac microphone", "Mac system audio"])
    XCTAssertEqual(session.sources.map(\.stateText), ["Ready", "Ready"])
    let preparingMenu = MenuBarLabel.presentation(
      session: session,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertFalse(preparingMenu.text.hasPrefix("Recording"))
    XCTAssertFalse(preparingMenu.accessibilityText.hasPrefix("Recording"))
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// The toolbar Record key equivalent starts the shipped recorder. The test
  /// sends that equivalent through the button. It does not call `start` or
  /// `performClick`. A different shortcut leaves the recorder idle.
  func testHostedToolbarRecordKeyEquivalentStartsPreparationWithBothSources() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let view = recordingContent(harness, store: store)
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 720))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarRecordButton(in: window) != nil
    }
    let record = try XCTUnwrap(self.toolbarRecordButton(in: window))
    XCTAssertTrue(ready && window.contentView === host)
    XCTAssertTrue(record.isEnabled)
    XCTAssertEqual(record.title, "Record — Microphone + Mac system audio")
    XCTAssertEqual(record.accessibilityLabel(), record.title)
    XCTAssertEqual(record.accessibilityIdentifier(), "Toolbar record")
    XCTAssertEqual(record.keyEquivalent, "r")
    XCTAssertEqual(record.keyEquivalentModifierMask, [.command, .shift])
    XCTAssertEqual(harness.controller.phase, .idle)
    XCTAssertEqual(harness.captures.microphones.count, 0)
    XCTAssertEqual(harness.captures.systems.count, 0)
    let other = try XCTUnwrap(
      self.keyDownEvent(
        characters: "s", unmodified: "s", modifiers: [.command, .shift], keyCode: 1, window: window)
    )
    XCTAssertFalse(record.performKeyEquivalent(with: other))
    XCTAssertEqual(harness.controller.phase, .idle)
    XCTAssertEqual(harness.captures.microphones.count, 0)
    XCTAssertEqual(harness.captures.systems.count, 0)
    let event = try XCTUnwrap(
      self.keyDownEvent(
        characters: "R", unmodified: "r", modifiers: [.command, .shift], keyCode: 15, window: window)
    )
    let handled = record.performKeyEquivalent(with: event)
    XCTAssertTrue(
      handled,
      "key=\(window.isKeyWindow) active=\(NSApp.isActive) equivalent=\(record.keyEquivalent)")
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.count == 1
        && harness.captures.systems.count == 1
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertEqual(harness.controller.statusText, "Starting microphone + system audio…")
    XCTAssertEqual(
      harness.controller.sourceSelectionPresentation.summary, "Microphone + Mac system audio")
    XCTAssertFalse(harness.controller.canStart)
    XCTAssertTrue(harness.controller.canStop)
    let current = try XCTUnwrap(harness.preparation.runtimeLibrarySnapshot().currentSession)
    XCTAssertEqual(current.lifecycle, .preparing)
    let session = RuntimeSessionPresentation(native: current)
    XCTAssertEqual(session.sources.map(\.name), ["Mac microphone", "Mac system audio"])
    XCTAssertEqual(session.sources.map(\.stateText), ["Ready", "Ready"])
    let preparingMenu = MenuBarLabel.presentation(
      session: session,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertFalse(preparingMenu.text.hasPrefix("Recording"))
    XCTAssertFalse(preparingMenu.accessibilityText.hasPrefix("Recording"))
    XCTAssertEqual(record.accessibilityLabel(), "Record — Microphone + Mac system audio")
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// Pressing Stop and Save in the toolbar seals both sources into one saved
  /// conversation. The test clicks Record, delivers one durable sample on each
  /// source, then clicks Stop. It does not call `start` or `stop`.
  func testHostedToolbarStopSavesBothSourcesAsOneConversation() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let view = recordingContent(harness, store: store)
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 720))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarRecordButton(in: window) != nil
    }
    let record = try XCTUnwrap(self.toolbarRecordButton(in: window))
    XCTAssertTrue(ready && window.contentView === host)
    XCTAssertEqual(harness.controller.phase, .idle)
    record.performClick(nil)
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.last?.didStart == true
        && harness.captures.systems.last?.didStart == true
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    let capturing = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .capturing
    }
    guard capturing else {
      XCTFail(
        "phase=\(harness.controller.phase.rawValue) code=\(harness.controller.failureCode ?? "none") message=\(harness.controller.errorMessage ?? "none")"
      )
      return
    }
    harness.clock.advance(seconds: 1)
    let current = try XCTUnwrap(harness.preparation.runtimeLibrarySnapshot().currentSession)
    XCTAssertEqual(current.lifecycle, .recording)
    let recording = RuntimeSessionPresentation(native: current)
    XCTAssertEqual(recording.sources.map(\.name), ["Mac microphone", "Mac system audio"])
    XCTAssertEqual(recording.sources.map(\.stateText), ["Capturing", "Capturing"])
    let recordingMenu = MenuBarLabel.presentation(
      session: recording,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertTrue(recordingMenu.text.hasPrefix("Recording"))
    let stopReady = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarStopButton(in: window) != nil
    }
    let stop = try XCTUnwrap(self.toolbarStopButton(in: window))
    XCTAssertTrue(stopReady)
    XCTAssertTrue(stop.isEnabled)
    XCTAssertEqual(stop.title, ConversationControlLabels.stopAndSave)
    XCTAssertEqual(stop.accessibilityIdentifier(), "Toolbar stop")
    XCTAssertEqual(stop.keyEquivalent, "s")
    XCTAssertEqual(stop.keyEquivalentModifierMask, [.command, .shift])
    XCTAssertNil(self.toolbarRecordButton(in: window))
    stop.performClick(nil)
    let saved = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .saved
        && store.savedSessions.contains { $0.sessionId == sessionId }
    }
    XCTAssertTrue(saved, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(system.stopCount, 1)
    XCTAssertTrue(harness.controller.canStart)
    XCTAssertFalse(harness.controller.canStop)
    XCTAssertNil(store.currentSession)
    let conversation = try XCTUnwrap(store.savedSessions.first { $0.sessionId == sessionId })
    XCTAssertEqual(store.savedSessions.count, 1)
    XCTAssertEqual(conversation.lifecycle, .readyForReview)
    XCTAssertEqual(conversation.sources.map(\.name), ["Mac microphone", "Mac system audio"])
    XCTAssertEqual(conversation.sources.map(\.stateText), ["Saved", "Saved"])
    XCTAssertGreaterThan(conversation.elapsedSeconds, 0)
    XCTAssertEqual(conversation.transcript.state, .none)
    let detail = try harness.preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    _ = try harness.preparation.recoverPlayableSessions()
    let plan = try harness.preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertEqual(plan.count, 2)
    for segment in plan {
      XCTAssertEqual(segment.sampleCount, 48_000)
    }
    let savedMenu = MenuBarLabel.presentation(
      session: conversation,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertFalse(savedMenu.text.hasPrefix("Recording"))
    let recordReturns = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarRecordButton(in: window) != nil
        && self.toolbarStopButton(in: window) == nil
    }
    XCTAssertTrue(recordReturns)
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// Add Marker on the live surface shows the stored session time. Stop and Save
  /// then keeps that same marker. The test clicks Record, delivers one durable
  /// sample on each source, clicks Add Marker, reads the live row, then clicks
  /// Stop. It does not call `addMarker`, `start`, or `stop`, and it does not
  /// send the marker key equivalent.
  func testHostedAddMarkerShowsTheStoredTimeThenKeepsItAfterStop() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let view = recordingContent(harness, store: store)
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 1400),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 1400))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarRecordButton(in: window) != nil
    }
    let record = try XCTUnwrap(self.toolbarRecordButton(in: window))
    XCTAssertTrue(ready && window.contentView === host)
    XCTAssertEqual(harness.controller.phase, .idle)
    record.performClick(nil)
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.last?.didStart == true
        && harness.captures.systems.last?.didStart == true
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    let capturing = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .capturing && harness.controller.canMark
        && store.currentSession?.sessionId == sessionId
    }
    guard capturing else {
      XCTFail(
        "phase=\(harness.controller.phase.rawValue) code=\(harness.controller.failureCode ?? "none") message=\(harness.controller.errorMessage ?? "none") current=\(store.currentSession?.sessionId ?? "none")"
      )
      return
    }
    harness.clock.advance(seconds: 1)
    let markerReady = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.recordingShortcutButton("Add marker", in: window) != nil
        && self.liveMarkerStampField(in: host) == nil
    }
    let markerButton = try XCTUnwrap(self.recordingShortcutButton("Add marker", in: window))
    XCTAssertTrue(markerReady)
    XCTAssertTrue(markerButton.isEnabled)
    XCTAssertEqual(markerButton.title, ConversationControlLabels.addMarker)
    XCTAssertEqual(markerButton.accessibilityLabel(), ConversationControlLabels.addMarker)
    XCTAssertEqual(markerButton.accessibilityIdentifier(), "Add marker")
    XCTAssertNil(self.liveMarkerStampField(in: host))
    markerButton.performClick(nil)
    let marked = try self.markerEvents(sessionId: sessionId, harness: harness)
    let marker = try XCTUnwrap(marked.first)
    XCTAssertEqual(marker.label, "")
    XCTAssertGreaterThan(marker.sessionNanoseconds, 0)
    let stamp = transcriptClock(nanoseconds: marker.sessionNanoseconds)
    let spoken = ConversationControlLabels.liveMarkerAccessibility(stamp: stamp, label: "")
    let shown = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      guard let field = host.hostedLabeledField(labeled: spoken) else { return false }
      return field.stringValue == stamp && field.accessibilityIdentifier() == marker.id
    }
    let field = try XCTUnwrap(host.hostedLabeledField(labeled: spoken))
    XCTAssertTrue(shown && window.contentView === host && field.isDescendant(of: host))
    XCTAssertEqual(field.stringValue, stamp)
    XCTAssertEqual(field.accessibilityLabel(), spoken)
    XCTAssertEqual(field.accessibilityIdentifier(), marker.id)
    let name = try XCTUnwrap(host.hostedLabeledField(labeled: "Marker"))
    XCTAssertEqual(name.stringValue, "Marker")
    XCTAssertNil(host.hostedActionButton(labeled: "Play from \(stamp)"))
    let stopReady = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarStopButton(in: window) != nil
    }
    let stop = try XCTUnwrap(self.toolbarStopButton(in: window))
    XCTAssertTrue(stopReady)
    XCTAssertTrue(stop.isEnabled)
    XCTAssertEqual(stop.accessibilityIdentifier(), "Toolbar stop")
    stop.performClick(nil)
    let saved = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .saved
        && store.savedSessions.contains { $0.sessionId == sessionId }
    }
    XCTAssertTrue(saved, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertNil(store.currentSession)
    let detail = try harness.preparation.recorderDetail(sessionId: sessionId)
    let savedMarker = try XCTUnwrap(detail.events.last { $0.kind == .markerAdded })
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    XCTAssertEqual(savedMarker.id, marker.id)
    XCTAssertEqual(savedMarker.label, "")
    XCTAssertEqual(savedMarker.sessionNanoseconds, marker.sessionNanoseconds)
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// A low-space observation while capturing shows on the live surface and leaves
  /// both sources recording. Restoring space hides that notice. Stop and Save
  /// keeps the warning in the journal. The test clicks Record and Stop. The
  /// storage watch performs the observation. The test does not call `start` or `stop`.
  func testHostedStorageWarningShowsWhileCaptureContinues() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    harness.storage.set(4 * 1024 * 1024 * 1024)
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let view = recordingContent(harness, store: store)
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 1400),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 1400))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarRecordButton(in: window) != nil
    }
    let record = try XCTUnwrap(self.toolbarRecordButton(in: window))
    XCTAssertTrue(ready && window.contentView === host)
    record.performClick(nil)
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.last?.didStart == true
        && harness.captures.systems.last?.didStart == true
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    let capturing = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .capturing
        && store.currentSession?.sessionId == sessionId
    }
    guard capturing else {
      XCTFail(
        "phase=\(harness.controller.phase.rawValue) code=\(harness.controller.failureCode ?? "none") message=\(harness.controller.errorMessage ?? "none")"
      )
      return
    }
    let quiet = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return harness.controller.storagePressureNotice == nil
        && host.hostedLabeledField(labeled: "Storage notice") == nil
    }
    XCTAssertTrue(quiet)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(system.stopCount, 0)
    harness.storage.set(768 * 1024 * 1024)
    let warned = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      guard let notice = harness.controller.storagePressureNotice,
        let field = host.hostedLabeledField(labeled: notice)
      else { return false }
      return field.stringValue == notice && harness.controller.phase == .capturing
    }
    let notice = try XCTUnwrap(harness.controller.storagePressureNotice)
    let field = try XCTUnwrap(host.hostedLabeledField(labeled: notice))
    XCTAssertTrue(warned && field.isDescendant(of: host))
    XCTAssertEqual(
      notice, "Storage is low. Recording continues. Free space before the reserve stops capture.")
    XCTAssertEqual(field.stringValue, notice)
    XCTAssertEqual(field.accessibilityLabel(), notice)
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertEqual(harness.controller.recorderDetail?.storageLevel, .warning)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(system.stopCount, 0)
    let warnedLabels = try harness.preparation.recorderDetail(sessionId: sessionId).events.filter {
      $0.kind == .storageObserved
    }.map(\.label)
    XCTAssertEqual(warnedLabels.last, "warning")
    harness.storage.set(4 * 1024 * 1024 * 1024)
    let cleared = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return harness.controller.phase == .capturing
        && harness.controller.storagePressureNotice == nil
        && harness.controller.recorderDetail?.storageLevel == .normal
        && host.hostedLabeledField(labeled: notice) == nil
    }
    XCTAssertTrue(cleared, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(system.stopCount, 0)
    let clearedLabels = try harness.preparation.recorderDetail(sessionId: sessionId).events.filter {
      $0.kind == .storageObserved
    }.map(\.label)
    XCTAssertTrue(clearedLabels.contains("warning"))
    XCTAssertEqual(clearedLabels.last, "normal")
    let stop = try XCTUnwrap(self.toolbarStopButton(in: window))
    XCTAssertTrue(stop.isEnabled)
    stop.performClick(nil)
    let saved = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .saved
        && store.savedSessions.contains { $0.sessionId == sessionId }
    }
    XCTAssertTrue(saved, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertNil(harness.controller.storagePressureNotice)
    let savedLabels = try harness.preparation.recorderDetail(sessionId: sessionId).events.filter {
      $0.kind == .storageObserved
    }.map(\.label)
    XCTAssertTrue(savedLabels.contains("warning"))
    XCTAssertEqual(savedLabels.last, "normal")
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .readyForReview)
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// Critical free space stops capture through the storage watch. The hosted
  /// window shows the reserve sentence, and both source tracks stay playable.
  /// The test clicks Record. It does not call `start`, `stop`, or `checkStorage`.
  func testHostedStorageReserveStopShowsTheSentenceAndKeepsTheAudio() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    harness.storage.set(4 * 1024 * 1024 * 1024)
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let view = recordingContent(harness, store: store)
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 1400),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 1400))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarRecordButton(in: window) != nil
    }
    let record = try XCTUnwrap(self.toolbarRecordButton(in: window))
    XCTAssertTrue(ready && window.contentView === host)
    record.performClick(nil)
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.last?.didStart == true
        && harness.captures.systems.last?.didStart == true
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    let capturing = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .capturing
        && store.currentSession?.sessionId == sessionId
    }
    guard capturing else {
      XCTFail(
        "phase=\(harness.controller.phase.rawValue) code=\(harness.controller.failureCode ?? "none") message=\(harness.controller.errorMessage ?? "none")"
      )
      return
    }
    let reserveSentence = "Recording stopped at the storage reserve. Existing audio is preserved."
    let spoken = "Problem: \(reserveSentence)"
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertNil(host.hostedLabeledField(labeled: spoken))
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(system.stopCount, 0)
    harness.storage.set(64 * 1024 * 1024)
    let stopped = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      guard harness.controller.phase == .saved,
        harness.controller.errorMessage == reserveSentence,
        let field = host.hostedLabeledField(labeled: spoken)
      else { return false }
      return field.stringValue == reserveSentence
    }
    let field = try XCTUnwrap(host.hostedLabeledField(labeled: spoken))
    XCTAssertTrue(stopped && field.isDescendant(of: host))
    XCTAssertEqual(field.stringValue, reserveSentence)
    XCTAssertEqual(field.accessibilityLabel(), spoken)
    XCTAssertEqual(harness.controller.phase, .saved)
    XCTAssertNil(harness.controller.storagePressureNotice)
    XCTAssertEqual(harness.controller.recorderDetail?.storageLevel, .critical)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(system.stopCount, 1)
    let labels = try harness.preparation.recorderDetail(sessionId: sessionId).events.filter {
      $0.kind == .storageObserved
    }.map(\.label)
    XCTAssertEqual(labels.last, "critical")
    _ = try harness.preparation.recoverPlayableSessions()
    let plan = try harness.preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertTrue(plan.allSatisfy { $0.sampleCount >= 48_000 })
    XCTAssertEqual(
      try harness.preparation.recorderDetail(sessionId: sessionId).lifecycle, .readyForReview)
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// The toolbar Stop and Save key equivalent seals both sources into one saved
  /// conversation. The test clicks Record, delivers one durable sample on each
  /// source, then sends that equivalent through the Stop button. It does not
  /// call `start`, `stop`, or `performClick` on Stop. A different shortcut
  /// leaves the recording in place.
  func testHostedToolbarStopKeyEquivalentSavesBothSourcesAsOneConversation() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let view = recordingContent(harness, store: store)
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 720))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarRecordButton(in: window) != nil
    }
    let record = try XCTUnwrap(self.toolbarRecordButton(in: window))
    XCTAssertTrue(ready && window.contentView === host)
    XCTAssertEqual(harness.controller.phase, .idle)
    record.performClick(nil)
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.last?.didStart == true
        && harness.captures.systems.last?.didStart == true
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    let capturing = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .capturing
    }
    guard capturing else {
      XCTFail(
        "phase=\(harness.controller.phase.rawValue) code=\(harness.controller.failureCode ?? "none") message=\(harness.controller.errorMessage ?? "none")"
      )
      return
    }
    harness.clock.advance(seconds: 1)
    let current = try XCTUnwrap(harness.preparation.runtimeLibrarySnapshot().currentSession)
    XCTAssertEqual(current.lifecycle, .recording)
    let recording = RuntimeSessionPresentation(native: current)
    XCTAssertEqual(recording.sources.map(\.name), ["Mac microphone", "Mac system audio"])
    XCTAssertEqual(recording.sources.map(\.stateText), ["Capturing", "Capturing"])
    let stopReady = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarStopButton(in: window) != nil
    }
    let stop = try XCTUnwrap(self.toolbarStopButton(in: window))
    XCTAssertTrue(stopReady)
    XCTAssertTrue(stop.isEnabled)
    XCTAssertEqual(stop.title, ConversationControlLabels.stopAndSave)
    XCTAssertEqual(stop.accessibilityLabel(), ConversationControlLabels.stopAndSave)
    XCTAssertEqual(stop.accessibilityIdentifier(), "Toolbar stop")
    XCTAssertEqual(stop.keyEquivalent, "s")
    XCTAssertEqual(stop.keyEquivalentModifierMask, [.command, .shift])
    XCTAssertNil(self.toolbarRecordButton(in: window))
    let other = try XCTUnwrap(
      self.keyDownEvent(
        characters: "R", unmodified: "r", modifiers: [.command, .shift], keyCode: 15, window: window)
    )
    XCTAssertFalse(stop.performKeyEquivalent(with: other))
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(system.stopCount, 0)
    XCTAssertTrue(store.savedSessions.isEmpty)
    let event = try XCTUnwrap(
      self.keyDownEvent(
        characters: "S", unmodified: "s", modifiers: [.command, .shift], keyCode: 1, window: window)
    )
    let handled = stop.performKeyEquivalent(with: event)
    XCTAssertTrue(
      handled,
      "key=\(window.isKeyWindow) active=\(NSApp.isActive) equivalent=\(stop.keyEquivalent)")
    let saved = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .saved
        && store.savedSessions.contains { $0.sessionId == sessionId }
    }
    XCTAssertTrue(saved, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(system.stopCount, 1)
    XCTAssertTrue(harness.controller.canStart)
    XCTAssertFalse(harness.controller.canStop)
    XCTAssertNil(store.currentSession)
    let conversation = try XCTUnwrap(store.savedSessions.first { $0.sessionId == sessionId })
    XCTAssertEqual(store.savedSessions.count, 1)
    XCTAssertEqual(conversation.lifecycle, .readyForReview)
    XCTAssertEqual(conversation.sources.map(\.name), ["Mac microphone", "Mac system audio"])
    XCTAssertEqual(conversation.sources.map(\.stateText), ["Saved", "Saved"])
    XCTAssertGreaterThan(conversation.elapsedSeconds, 0)
    XCTAssertEqual(conversation.transcript.state, .none)
    let detail = try harness.preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    _ = try harness.preparation.recoverPlayableSessions()
    let plan = try harness.preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertEqual(plan.count, 2)
    for segment in plan {
      XCTAssertEqual(segment.sampleCount, 48_000)
    }
    let savedMenu = MenuBarLabel.presentation(
      session: conversation,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertFalse(savedMenu.text.hasPrefix("Recording"))
    let recordReturns = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarRecordButton(in: window) != nil
        && self.toolbarStopButton(in: window) == nil
    }
    XCTAssertTrue(recordReturns)
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// The Pause key equivalent pauses a capturing conversation. The test clicks
  /// Record and delivers one durable sample on each source, then sends that
  /// equivalent through the Pause button. It does not call `start`, `stop`, or
  /// `performClick` on Pause. A different shortcut leaves the recording running.
  func testHostedPauseKeyEquivalentPausesTheCapturingConversation() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let view = recordingContent(harness, store: store)
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 720))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarRecordButton(in: window) != nil
    }
    let record = try XCTUnwrap(self.toolbarRecordButton(in: window))
    XCTAssertTrue(ready && window.contentView === host)
    record.performClick(nil)
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.last?.didStart == true
        && harness.captures.systems.last?.didStart == true
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    let capturing = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .capturing && harness.controller.canPause
    }
    guard capturing else {
      XCTFail(
        "phase=\(harness.controller.phase.rawValue) code=\(harness.controller.failureCode ?? "none") message=\(harness.controller.errorMessage ?? "none")"
      )
      return
    }
    let pauseReady = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.pauseRecordingButton(in: window) != nil
    }
    let pause = try XCTUnwrap(self.pauseRecordingButton(in: window))
    XCTAssertTrue(pauseReady)
    XCTAssertTrue(pause.isEnabled)
    XCTAssertEqual(pause.title, ConversationControlLabels.pause)
    XCTAssertEqual(pause.accessibilityLabel(), ConversationControlLabels.pause)
    XCTAssertEqual(pause.accessibilityIdentifier(), "Pause recording")
    XCTAssertEqual(pause.keyEquivalent, "p")
    XCTAssertEqual(pause.keyEquivalentModifierMask, [.command, .shift])
    let other = try XCTUnwrap(
      self.keyDownEvent(
        characters: "S", unmodified: "s", modifiers: [.command, .shift], keyCode: 1, window: window)
    )
    XCTAssertFalse(pause.performKeyEquivalent(with: other))
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(system.stopCount, 0)
    microphone.pendingDrain = (harness.clock.now + AVAudioTime.hostTime(forSeconds: 1), 12288)
    system.pendingDrain = (harness.clock.now + AVAudioTime.hostTime(forSeconds: 1), 20480)
    harness.clock.advance(seconds: 1.01)
    let event = try XCTUnwrap(
      self.keyDownEvent(
        characters: "P", unmodified: "p", modifiers: [.command, .shift], keyCode: 35, window: window)
    )
    let handled = pause.performKeyEquivalent(with: event)
    XCTAssertTrue(
      handled,
      "key=\(window.isKeyWindow) active=\(NSApp.isActive) equivalent=\(pause.keyEquivalent)")
    let paused = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .paused && harness.controller.canResume
    }
    XCTAssertTrue(paused, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertFalse(harness.controller.canPause)
    XCTAssertFalse(harness.controller.canStart)
    XCTAssertTrue(harness.controller.canStop)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(system.stopCount, 1)
    XCTAssertEqual(harness.controller.statusText, "Paused")
    let detail = try harness.preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .paused)
    XCTAssertEqual(detail.capturedNanoseconds, 1_010_000_000)
    XCTAssertTrue(store.savedSessions.isEmpty)
    let pauseLeaves = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.pauseRecordingButton(in: window) == nil
    }
    XCTAssertTrue(pauseLeaves)
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// Add Marker and Resume key equivalents act on the shipped buttons. The test
  /// clicks Record to reach a capturing conversation, sends the marker
  /// equivalent, pauses through the Pause key equivalent, then sends the Resume
  /// equivalent. It does not call `addMarker`, `start`, or `stop`, and it does
  /// not click Add Marker or Resume. A different shortcut leaves each control idle.
  func testHostedResumeAndMarkerKeyEquivalentsKeepTheMarkerAcrossPause() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let view = recordingContent(harness, store: store)
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 720))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarRecordButton(in: window) != nil
    }
    let record = try XCTUnwrap(self.toolbarRecordButton(in: window))
    XCTAssertTrue(ready && window.contentView === host)
    record.performClick(nil)
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.last?.didStart == true
        && harness.captures.systems.last?.didStart == true
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    let capturing = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .capturing && harness.controller.canMark
    }
    guard capturing else {
      XCTFail(
        "phase=\(harness.controller.phase.rawValue) code=\(harness.controller.failureCode ?? "none") message=\(harness.controller.errorMessage ?? "none")"
      )
      return
    }
    harness.clock.advance(seconds: 1)
    let markerReady = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.recordingShortcutButton("Add marker", in: window) != nil
        && self.resumeRecordingButton(in: window) == nil
    }
    let marker = try XCTUnwrap(self.recordingShortcutButton("Add marker", in: window))
    XCTAssertTrue(markerReady)
    XCTAssertEqual(marker.title, ConversationControlLabels.addMarker)
    XCTAssertEqual(marker.accessibilityLabel(), ConversationControlLabels.addMarker)
    XCTAssertEqual(marker.accessibilityIdentifier(), "Add marker")
    XCTAssertEqual(marker.keyEquivalent, "m")
    XCTAssertEqual(marker.keyEquivalentModifierMask, [.command, .shift])
    let ignoredMarker = try XCTUnwrap(
      self.keyDownEvent(
        characters: "S", unmodified: "s", modifiers: [.command, .shift], keyCode: 1, window: window)
    )
    XCTAssertFalse(marker.performKeyEquivalent(with: ignoredMarker))
    XCTAssertEqual(try self.markerLabels(sessionId: sessionId, harness: harness), [])
    let markerEvent = try XCTUnwrap(
      self.keyDownEvent(
        characters: "M", unmodified: "m", modifiers: [.command, .shift], keyCode: 46, window: window)
    )
    XCTAssertTrue(marker.performKeyEquivalent(with: markerEvent))
    let marked = try self.markerEvents(sessionId: sessionId, harness: harness)
    XCTAssertEqual(marked.map(\.label), [""])
    XCTAssertGreaterThan(marked[0].sessionNanoseconds, 0)
    let markerTime = marked[0].sessionNanoseconds
    let pause = try XCTUnwrap(self.pauseRecordingButton(in: window))
    microphone.pendingDrain = (harness.clock.now + AVAudioTime.hostTime(forSeconds: 1), 12288)
    system.pendingDrain = (harness.clock.now + AVAudioTime.hostTime(forSeconds: 1), 20480)
    harness.clock.advance(seconds: 1.01)
    let pauseEvent = try XCTUnwrap(
      self.keyDownEvent(
        characters: "P", unmodified: "p", modifiers: [.command, .shift], keyCode: 35, window: window)
    )
    XCTAssertTrue(pause.performKeyEquivalent(with: pauseEvent))
    let paused = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .paused && harness.controller.canResume
    }
    XCTAssertTrue(paused, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertEqual(try self.markerEvents(sessionId: sessionId, harness: harness)[0].sessionNanoseconds, markerTime)
    let resumeReady = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.resumeRecordingButton(in: window) != nil
        && self.pauseRecordingButton(in: window) == nil
    }
    let resume = try XCTUnwrap(self.resumeRecordingButton(in: window))
    XCTAssertTrue(resumeReady)
    XCTAssertEqual(resume.title, "Resume — Microphone + Mac system audio")
    XCTAssertEqual(resume.accessibilityLabel(), resume.title)
    XCTAssertEqual(resume.accessibilityIdentifier(), "Resume recording")
    XCTAssertEqual(resume.keyEquivalent, "p")
    XCTAssertEqual(resume.keyEquivalentModifierMask, [.command, .shift])
    let ignoredResume = try XCTUnwrap(
      self.keyDownEvent(
        characters: "S", unmodified: "s", modifiers: [.command, .shift], keyCode: 1, window: window)
    )
    XCTAssertFalse(resume.performKeyEquivalent(with: ignoredResume))
    XCTAssertEqual(harness.controller.phase, .paused)
    XCTAssertEqual(harness.captures.microphones.count, 1)
    XCTAssertEqual(harness.captures.systems.count, 1)
    harness.clock.advance(seconds: 600)
    let resumeEvent = try XCTUnwrap(
      self.keyDownEvent(
        characters: "P", unmodified: "p", modifiers: [.command, .shift], keyCode: 35, window: window)
    )
    XCTAssertTrue(resume.performKeyEquivalent(with: resumeEvent))
    let resumed = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.count == 2
        && harness.captures.systems.count == 2
    }
    XCTAssertTrue(resumed, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertFalse(harness.controller.canResume)
    XCTAssertEqual(
      harness.captures.microphones.last?.writer.authorization.sessionId, sessionId)
    XCTAssertEqual(
      try self.markerEvents(sessionId: sessionId, harness: harness).map(\.label), [""])
    XCTAssertEqual(
      try self.markerEvents(sessionId: sessionId, harness: harness)[0].sessionNanoseconds, markerTime)
    let resumeLeaves = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.resumeRecordingButton(in: window) == nil
    }
    XCTAssertTrue(resumeLeaves)
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// One durable source is not Recording. Pressing the toolbar Stop control
  /// leaves that written audio in place and does not seal a saved conversation.
  /// The test does not call `start` or `stop`.
  func testHostedDelayedSourceStopKeepsTheWrittenSampleAndDoesNotClaimRecording() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let view = recordingContent(harness, store: store)
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 720))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarRecordButton(in: window) != nil
    }
    let record = try XCTUnwrap(self.toolbarRecordButton(in: window))
    XCTAssertTrue(ready && window.contentView === host)
    record.performClick(nil)
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.last?.didStart == true
        && harness.captures.systems.last?.didStart == true
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    let oneSource = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      guard harness.controller.phase == .starting,
        let current = try? harness.preparation.runtimeLibrarySnapshot().currentSession
      else { return false }
      let session = RuntimeSessionPresentation(native: current)
      let microphoneState = session.sources.first { $0.name == "Mac microphone" }?.lifecycle
      let systemState = session.sources.first { $0.name == "Mac system audio" }?.lifecycle
      return session.lifecycle == .preparing && microphoneState == .capturing
        && systemState == .open && session.isRecording == false
    }
    guard oneSource else {
      let current = try? harness.preparation.runtimeLibrarySnapshot().currentSession
      XCTFail(
        "phase=\(harness.controller.phase.rawValue) code=\(harness.controller.failureCode ?? "none") message=\(harness.controller.errorMessage ?? "none") lifecycle=\(current.map { "\($0.lifecycle)" } ?? "none")"
      )
      return
    }
    let microphoneURL = URL(fileURLWithPath: microphone.writer.authorization.absolutePath)
    let systemURL = URL(fileURLWithPath: system.writer.authorization.absolutePath)
    let microphoneBytes = try Data(contentsOf: microphoneURL)
    let systemBytes = try Data(contentsOf: systemURL)
    XCTAssertGreaterThan(microphoneBytes.count, systemBytes.count)
    let current = try XCTUnwrap(harness.preparation.runtimeLibrarySnapshot().currentSession)
    let waiting = RuntimeSessionPresentation(native: current)
    let waitingMenu = MenuBarLabel.presentation(
      session: waiting,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertFalse(waitingMenu.text.hasPrefix("Recording"))
    XCTAssertFalse(waiting.isRecording)
    XCTAssertNil(waiting.captureStatus.timer)
    store.refresh()
    let live = CompactLiveView(store: store, liveRecording: harness.controller)
    let namesBothSources = await waitUntil(timeoutNanoseconds: 2_000_000_000) {
      let status = live.accessibilityStatus
      return status.hasPrefix("Starting") && status.contains("Mac microphone: Capturing")
        && status.contains("Mac system audio: Ready")
    }
    XCTAssertTrue(namesBothSources, live.accessibilityStatus)
    let stopReady = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.toolbarStopButton(in: window) != nil
        && self.toolbarRecordButton(in: window) == nil
    }
    let stop = try XCTUnwrap(self.toolbarStopButton(in: window))
    XCTAssertTrue(stopReady)
    XCTAssertEqual(stop.title, ConversationControlLabels.stopAndSave)
    XCTAssertEqual(stop.accessibilityIdentifier(), "Toolbar stop")
    stop.performClick(nil)
    let interrupted = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return harness.controller.phase == .failed
        && store.currentSession?.lifecycle == .interrupted
        && self.toolbarStopButton(in: window) == nil
        && self.toolbarRecordButton(in: window) != nil
    }
    XCTAssertTrue(interrupted, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertEqual(harness.controller.failureCode, "no-durable-sample")
    XCTAssertEqual(
      harness.controller.errorMessage,
      "A required source produced no durable sample. Recovery state was preserved.")
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(system.stopCount, 1)
    XCTAssertEqual(try Data(contentsOf: microphoneURL), microphoneBytes)
    XCTAssertEqual(try Data(contentsOf: systemURL), systemBytes)
    let conversation = try XCTUnwrap(store.currentSession)
    XCTAssertEqual(conversation.sessionId, microphone.writer.authorization.sessionId)
    XCTAssertEqual(conversation.lifecycle, .interrupted)
    XCTAssertEqual(conversation.interruptionReason, .stopWithoutDurableSample)
    XCTAssertTrue(conversation.preservedAudio, "the microphone captured audio before Stop")
    XCTAssertFalse(conversation.didNotRecord)
    XCTAssertEqual(
      conversation.interruptionText,
      "Part of this recording couldn't be saved. Details lists each source.")
    XCTAssertFalse(conversation.isRecording)
    XCTAssertEqual(
      conversation.sources.first { $0.name == "Mac microphone" }?.stateText, "Failed")
    XCTAssertEqual(
      conversation.sources.first { $0.name == "Mac system audio" }?.stateText, "Failed")
    XCTAssertTrue(store.savedSessions.isEmpty)
    XCTAssertNotEqual(conversation.lifecycle, .readyForReview)
    let interruptedMenu = MenuBarLabel.presentation(
      session: conversation,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertEqual(interruptedMenu.text, "Stopped unexpectedly")
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// Pressing Record in the idle menu starts the shipped recorder. The test
  /// does not call `start`. Both selected sources stay named while preparation
  /// is still short of Recording.
  func testHostedMenuBarRecordStartsPreparationWithBothSources() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let menu = recordingMenu(harness, store: store)
    let host = NSHostingView(rootView: menu)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 720))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let expectedTitle = MenuBarContent.recordTitle(
      lifecycle: nil, summary: harness.controller.sourceSelectionPresentation.summary)
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.menuBarRecordButton(in: host) != nil
    }
    let record = try XCTUnwrap(self.menuBarRecordButton(in: host))
    XCTAssertTrue(ready && window.contentView === host)
    XCTAssertTrue(record.isDescendant(of: host))
    XCTAssertTrue(record.isEnabled)
    XCTAssertEqual(record.title, expectedTitle)
    XCTAssertEqual(record.keyEquivalent, "r")
    XCTAssertEqual(record.keyEquivalentModifierMask, [.command, .shift])
    XCTAssertEqual(harness.controller.phase, .idle)
    XCTAssertTrue(harness.controller.canStart)
    XCTAssertEqual(harness.captures.microphones.count, 0)
    XCTAssertEqual(harness.captures.systems.count, 0)
    record.performClick(nil)
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.count == 1
        && harness.captures.systems.count == 1
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertEqual(harness.controller.statusText, "Starting microphone + system audio…")
    XCTAssertEqual(
      harness.controller.sourceSelectionPresentation.summary, "Microphone + Mac system audio")
    XCTAssertFalse(harness.controller.canStart)
    XCTAssertTrue(harness.controller.canStop)
    let current = try XCTUnwrap(harness.preparation.runtimeLibrarySnapshot().currentSession)
    XCTAssertEqual(current.lifecycle, .preparing)
    let session = RuntimeSessionPresentation(native: current)
    XCTAssertEqual(session.sources.map(\.name), ["Mac microphone", "Mac system audio"])
    XCTAssertEqual(session.sources.map(\.stateText), ["Ready", "Ready"])
    let preparingMenu = MenuBarLabel.presentation(
      session: session,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertFalse(preparingMenu.text.hasPrefix("Recording"))
    XCTAssertFalse(preparingMenu.accessibilityText.hasPrefix("Recording"))
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(menu) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// Pressing Stop and Save in the menu seals both sources into one saved
  /// conversation. The test clicks the menu Record control, delivers one
  /// durable sample on each source, then clicks Stop. It does not call
  /// `start` or `stop`.
  func testHostedMenuBarStopSavesBothSourcesAsOneConversation() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let menu = recordingMenu(harness, store: store)
    let host = NSHostingView(rootView: menu)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 720))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.menuBarRecordButton(in: host) != nil
    }
    let record = try XCTUnwrap(self.menuBarRecordButton(in: host))
    XCTAssertTrue(ready && window.contentView === host)
    XCTAssertEqual(harness.controller.phase, .idle)
    record.performClick(nil)
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.last?.didStart == true
        && harness.captures.systems.last?.didStart == true
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    let capturing = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .capturing
    }
    guard capturing else {
      XCTFail(
        "phase=\(harness.controller.phase.rawValue) code=\(harness.controller.failureCode ?? "none") message=\(harness.controller.errorMessage ?? "none")"
      )
      return
    }
    harness.clock.advance(seconds: 1)
    let current = try XCTUnwrap(harness.preparation.runtimeLibrarySnapshot().currentSession)
    XCTAssertEqual(current.lifecycle, .recording)
    let recording = RuntimeSessionPresentation(native: current)
    XCTAssertEqual(recording.sources.map(\.stateText), ["Capturing", "Capturing"])
    let recordingMenu = MenuBarLabel.presentation(
      session: recording,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertTrue(recordingMenu.text.hasPrefix("Recording"))
    let stopReady = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.menuBarStopButton(in: host) != nil
    }
    let stop = try XCTUnwrap(self.menuBarStopButton(in: host))
    XCTAssertTrue(stopReady)
    XCTAssertTrue(stop.isEnabled)
    XCTAssertEqual(stop.title, ConversationControlLabels.stopAndSave)
    XCTAssertEqual(stop.accessibilityIdentifier(), "Menu bar stop")
    XCTAssertEqual(stop.keyEquivalent, "s")
    XCTAssertEqual(stop.keyEquivalentModifierMask, [.command, .shift])
    XCTAssertNil(self.menuBarRecordButton(in: host))
    stop.performClick(nil)
    let saved = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .saved
        && store.savedSessions.contains { $0.sessionId == sessionId }
    }
    XCTAssertTrue(saved, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(system.stopCount, 1)
    XCTAssertTrue(harness.controller.canStart)
    XCTAssertFalse(harness.controller.canStop)
    XCTAssertNil(store.currentSession)
    let conversation = try XCTUnwrap(store.savedSessions.first { $0.sessionId == sessionId })
    XCTAssertEqual(store.savedSessions.count, 1)
    XCTAssertEqual(conversation.lifecycle, .readyForReview)
    XCTAssertEqual(conversation.sources.map(\.name), ["Mac microphone", "Mac system audio"])
    XCTAssertEqual(conversation.sources.map(\.stateText), ["Saved", "Saved"])
    XCTAssertGreaterThan(conversation.elapsedSeconds, 0)
    XCTAssertEqual(conversation.transcript.state, .none)
    let detail = try harness.preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    _ = try harness.preparation.recoverPlayableSessions()
    let plan = try harness.preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(plan.count, 2)
    for segment in plan {
      XCTAssertEqual(segment.sampleCount, 48_000)
    }
    let savedMenu = MenuBarLabel.presentation(
      session: conversation,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertFalse(savedMenu.text.hasPrefix("Recording"))
    let recordReturns = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.menuBarRecordButton(in: host) != nil
        && self.menuBarStopButton(in: host) == nil
    }
    XCTAssertTrue(recordReturns)
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(menu) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// The menu-bar Record key equivalent begins preparation with both sources.
  /// A different shortcut leaves the recorder idle. The test does not call
  /// `start` or `performClick` on Record.
  func testHostedMenuBarRecordKeyEquivalentStartsPreparationWithBothSources() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let menu = recordingMenu(harness, store: store)
    let host = NSHostingView(rootView: menu)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 720))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let expectedTitle = MenuBarContent.recordTitle(
      lifecycle: nil, summary: harness.controller.sourceSelectionPresentation.summary)
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.menuBarRecordButton(in: host) != nil
    }
    let record = try XCTUnwrap(self.menuBarRecordButton(in: host))
    XCTAssertTrue(ready && window.contentView === host)
    XCTAssertTrue(record.isDescendant(of: host))
    XCTAssertTrue(record.isEnabled)
    XCTAssertEqual(record.title, expectedTitle)
    XCTAssertEqual(record.keyEquivalent, "r")
    XCTAssertEqual(record.keyEquivalentModifierMask, [.command, .shift])
    XCTAssertEqual(harness.controller.phase, .idle)
    XCTAssertTrue(harness.controller.canStart)
    XCTAssertEqual(harness.captures.microphones.count, 0)
    XCTAssertEqual(harness.captures.systems.count, 0)
    let other = try XCTUnwrap(
      self.keyDownEvent(
        characters: "s", unmodified: "s", modifiers: [.command, .shift], keyCode: 1, window: window)
    )
    XCTAssertFalse(record.performKeyEquivalent(with: other))
    XCTAssertEqual(harness.controller.phase, .idle)
    XCTAssertEqual(harness.captures.microphones.count, 0)
    XCTAssertEqual(harness.captures.systems.count, 0)
    let event = try XCTUnwrap(
      self.keyDownEvent(
        characters: "R", unmodified: "r", modifiers: [.command, .shift], keyCode: 15, window: window)
    )
    let handled = record.performKeyEquivalent(with: event)
    XCTAssertTrue(
      handled,
      "key=\(window.isKeyWindow) active=\(NSApp.isActive) equivalent=\(record.keyEquivalent)")
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.count == 1
        && harness.captures.systems.count == 1
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertEqual(harness.controller.statusText, "Starting microphone + system audio…")
    XCTAssertEqual(
      harness.controller.sourceSelectionPresentation.summary, "Microphone + Mac system audio")
    XCTAssertFalse(harness.controller.canStart)
    XCTAssertTrue(harness.controller.canStop)
    let current = try XCTUnwrap(harness.preparation.runtimeLibrarySnapshot().currentSession)
    XCTAssertEqual(current.lifecycle, .preparing)
    let session = RuntimeSessionPresentation(native: current)
    XCTAssertEqual(session.sources.map(\.name), ["Mac microphone", "Mac system audio"])
    XCTAssertEqual(session.sources.map(\.stateText), ["Ready", "Ready"])
    let preparingMenu = MenuBarLabel.presentation(
      session: session,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertFalse(preparingMenu.text.hasPrefix("Recording"))
    XCTAssertFalse(preparingMenu.accessibilityText.hasPrefix("Recording"))
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(menu) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }

  /// The menu-bar Stop and Save key equivalent seals both sources into one
  /// saved conversation. The test clicks menu Record, delivers one durable
  /// sample on each source, then sends that equivalent through the Stop
  /// button. It does not call `start`, `stop`, or `performClick` on Stop. A
  /// different shortcut leaves the recording in place.
  func testHostedMenuBarStopKeyEquivalentSavesBothSourcesAsOneConversation() async throws {
    let harness = try PauseHarness()
    defer { harness.removeFiles() }
    let store = RuntimeLibraryStore(managedRoot: harness.root, refreshesImmediately: false)
    let menu = recordingMenu(harness, store: store)
    let host = NSHostingView(rootView: menu)
    host.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.setContentSize(NSSize(width: 1100, height: 720))
    host.frame = window.contentLayoutRect
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    defer { window.close() }
    let ready = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.menuBarRecordButton(in: host) != nil
    }
    let record = try XCTUnwrap(self.menuBarRecordButton(in: host))
    XCTAssertTrue(ready && window.contentView === host)
    XCTAssertEqual(harness.controller.phase, .idle)
    record.performClick(nil)
    let started = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .starting
        && harness.captures.microphones.last?.didStart == true
        && harness.captures.systems.last?.didStart == true
    }
    XCTAssertTrue(started, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    let microphone = try XCTUnwrap(harness.captures.microphones.last)
    let system = try XCTUnwrap(harness.captures.systems.last)
    let sessionId = microphone.writer.authorization.sessionId
    try microphone.emit(frames: 48_000, hostTime: harness.clock.now, value: 8192)
    try system.emit(frames: 48_000, hostTime: harness.clock.now, value: 16384)
    let capturing = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .capturing
    }
    guard capturing else {
      XCTFail(
        "phase=\(harness.controller.phase.rawValue) code=\(harness.controller.failureCode ?? "none") message=\(harness.controller.errorMessage ?? "none")"
      )
      return
    }
    harness.clock.advance(seconds: 1)
    let current = try XCTUnwrap(harness.preparation.runtimeLibrarySnapshot().currentSession)
    XCTAssertEqual(current.lifecycle, .recording)
    let recording = RuntimeSessionPresentation(native: current)
    XCTAssertEqual(recording.sources.map(\.stateText), ["Capturing", "Capturing"])
    let stopReady = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.menuBarStopButton(in: host) != nil
    }
    let stop = try XCTUnwrap(self.menuBarStopButton(in: host))
    XCTAssertTrue(stopReady)
    XCTAssertTrue(stop.isEnabled)
    XCTAssertEqual(stop.title, ConversationControlLabels.stopAndSave)
    XCTAssertEqual(stop.accessibilityIdentifier(), "Menu bar stop")
    XCTAssertEqual(stop.keyEquivalent, "s")
    XCTAssertEqual(stop.keyEquivalentModifierMask, [.command, .shift])
    XCTAssertNil(self.menuBarRecordButton(in: host))
    let other = try XCTUnwrap(
      self.keyDownEvent(
        characters: "R", unmodified: "r", modifiers: [.command, .shift], keyCode: 15, window: window)
    )
    XCTAssertFalse(stop.performKeyEquivalent(with: other))
    XCTAssertEqual(harness.controller.phase, .capturing)
    XCTAssertEqual(microphone.stopCount, 0)
    XCTAssertEqual(system.stopCount, 0)
    XCTAssertTrue(store.savedSessions.isEmpty)
    let event = try XCTUnwrap(
      self.keyDownEvent(
        characters: "S", unmodified: "s", modifiers: [.command, .shift], keyCode: 1, window: window)
    )
    let handled = stop.performKeyEquivalent(with: event)
    XCTAssertTrue(
      handled,
      "key=\(window.isKeyWindow) active=\(NSApp.isActive) equivalent=\(stop.keyEquivalent)")
    let saved = await waitUntil(timeoutNanoseconds: 8_000_000_000) {
      host.layoutSubtreeIfNeeded()
      return harness.controller.phase == .saved
        && store.savedSessions.contains { $0.sessionId == sessionId }
    }
    XCTAssertTrue(saved, harness.controller.errorMessage ?? harness.controller.phase.rawValue)
    XCTAssertNil(harness.controller.errorMessage)
    XCTAssertEqual(microphone.stopCount, 1)
    XCTAssertEqual(system.stopCount, 1)
    XCTAssertTrue(harness.controller.canStart)
    XCTAssertFalse(harness.controller.canStop)
    XCTAssertNil(store.currentSession)
    let conversation = try XCTUnwrap(store.savedSessions.first { $0.sessionId == sessionId })
    XCTAssertEqual(store.savedSessions.count, 1)
    XCTAssertEqual(conversation.lifecycle, .readyForReview)
    XCTAssertEqual(conversation.sources.map(\.name), ["Mac microphone", "Mac system audio"])
    XCTAssertEqual(conversation.sources.map(\.stateText), ["Saved", "Saved"])
    XCTAssertGreaterThan(conversation.elapsedSeconds, 0)
    XCTAssertEqual(conversation.transcript.state, .none)
    let detail = try harness.preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    _ = try harness.preparation.recoverPlayableSessions()
    let plan = try harness.preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(plan.count, 2)
    for segment in plan {
      XCTAssertEqual(segment.sampleCount, 48_000)
    }
    let savedMenu = MenuBarLabel.presentation(
      session: conversation,
      snapshotStale: false,
      livePhase: harness.controller.phase,
      liveStatus: harness.controller.statusText)
    XCTAssertFalse(savedMenu.text.hasPrefix("Recording"))
    let recordReturns = await waitUntil(timeoutNanoseconds: 5_000_000_000) {
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      return self.menuBarRecordButton(in: host) != nil
        && self.menuBarStopButton(in: host) == nil
    }
    XCTAssertTrue(recordReturns)
    XCTAssertTrue(window.contentView === host)
    withExtendedLifetime(store) {}
    withExtendedLifetime(menu) {}
    withExtendedLifetime(harness) {}
    withExtendedLifetime(window) {}
  }
}

private extension ImportedMediaAuthorityAdapterTests {
  func recordingContent(_ harness: PauseHarness, store: RuntimeLibraryStore) -> ContentView {
    ContentView(
      store: store,
      importedMediaAuthority: recordingImports(harness, store: store),
      liveRecording: harness.controller,
      recoveredSessions: recordingPlayback(harness),
      transcripts: TranscriptLibraryModel(managedRoot: harness.root),
      speech: SpeechTranscriptionModel(managedRoot: harness.root),
      scheduler: TranscriptionScheduler.inert(),
      pressure: SystemPressureMonitor(libraryRoot: harness.root, samplesAutomatically: false),
      context: idleHostedContext(),
      navigation: MainWorkspaceNavigation()
    )
  }

  func recordingMenu(_ harness: PauseHarness, store: RuntimeLibraryStore) -> MenuBarContent {
    MenuBarContent(
      store: store,
      importedMediaAuthority: recordingImports(harness, store: store),
      liveRecording: harness.controller,
      recoveredSessions: recordingPlayback(harness),
      context: idleHostedContext(),
      navigation: MainWorkspaceNavigation(),
      scheduler: TranscriptionScheduler.inert(),
      speech: SpeechTranscriptionModel(managedRoot: harness.root)
    )
  }

  func recordingImports(_ harness: PauseHarness, store: RuntimeLibraryStore) -> ImportedMediaAuthorityAdapter {
    ImportedMediaAuthorityAdapter(
      canBeginImport: { harness.controller.canStart },
      importer: { title, url in
        try store.importManagedAudio(title: title, sourceURL: url)
      }
    )
  }

  func recordingPlayback(_ harness: PauseHarness) -> RecoveredSessionController {
    RecoveredSessionController(
      recoveryFactory: {
        try NativeRecordingPreparation.open(managedRoot: harness.root.path)
      },
      importedPlaybackLeaseProvider: { sessionId in
        try NativeRecordingPreparation.open(managedRoot: harness.root.path)
          .leaseImportedPlayback(sessionId: sessionId)
      },
      player: RecoveredAudioPlayerFake()
    )
  }

  func markerEvents(sessionId: String, harness: PauseHarness) throws -> [NativeRecorderEvent] {
    try harness.preparation.recorderDetail(sessionId: sessionId).events.filter {
      $0.kind == .markerAdded
    }
  }

  func markerLabels(sessionId: String, harness: PauseHarness) throws -> [String] {
    try markerEvents(sessionId: sessionId, harness: harness).map(\.label)
  }

  func resumeRecordingButton(in window: NSWindow) -> NSButton? {
    recordingShortcutButton("Resume recording", in: window)
  }

  func recordingShortcutButton(_ identifier: String, in window: NSWindow) -> NSButton? {
    guard let root = window.contentView?.superview ?? window.contentView else { return nil }
    return root.firstHostedAction { $0.accessibilityIdentifier() == identifier }
  }

  func pauseRecordingButton(in window: NSWindow) -> NSButton? {
    recordingShortcutButton("Pause recording", in: window)
  }

  func toolbarStopButton(in window: NSWindow) -> NSButton? {
    recordingShortcutButton("Toolbar stop", in: window)
  }

  func keyDownEvent(
    characters: String, unmodified: String, modifiers: NSEvent.ModifierFlags, keyCode: UInt16,
    window: NSWindow
  ) -> NSEvent? {
    NSEvent.keyEvent(
      with: .keyDown,
      location: .zero,
      modifierFlags: modifiers,
      timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: window.windowNumber,
      context: nil,
      characters: characters,
      charactersIgnoringModifiers: unmodified,
      isARepeat: false,
      keyCode: keyCode)
  }

  func toolbarRecordButton(in window: NSWindow) -> NSButton? {
    recordingShortcutButton("Toolbar record", in: window)
  }

  func menuBarStopButton(in root: NSView) -> NSButton? {
    root.firstHostedAction { $0.accessibilityIdentifier() == "Menu bar stop" }
  }

  func menuBarRecordButton(in root: NSView) -> NSButton? {
    root.firstHostedAction { $0.accessibilityIdentifier() == "Menu bar record" }
  }

  func recordConversationButton(in root: NSView) -> NSButton? {
    root.firstHostedAction { $0.accessibilityIdentifier() == "Record conversation" }
  }

  /// The live marker stamp. Its spoken label is "Marker at" or "Marker, … at".
  func liveMarkerStampField(in root: NSView) -> NSTextField? {
    root.firstHostedView(of: NSTextField.self) { field in
      guard let label = field.accessibilityLabel() else { return false }
      return field.isVisibleHostedControl && (label.hasPrefix("Marker at ") || label.hasPrefix("Marker, "))
    }
  }
}
