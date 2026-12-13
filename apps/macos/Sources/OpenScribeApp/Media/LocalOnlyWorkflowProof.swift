// Proof launches exist only in Debug builds; candidates build Debug.
#if DEBUG
import AppKit
import Foundation

/// Explicit process proof that Open Scribe stays useful with networking
/// denied (ADR 0013 Proof; M4 local-only). The harness launches this
/// process under a sandbox profile that refuses every IP connection and
/// listener, then runs record, declare, recover, play back, mix, transcribe
/// with a supplied model copied into the isolated library, correct, search,
/// export, and delete. Screen context is limited to explicit live mode.
/// The report holds identifiers and
/// counts only; the harness then searches every diagnostic surface for the
/// sentinel strings below, which must never appear there.
enum LocalOnlyWorkflowProof {
  // This process is dedicated to one proof. Count even a refused attempt
  // before any transfer plan, partial file or URL loading can be created.
  @MainActor private static var downloadAttempts = 0

  static func deniesDownloads(_ arguments: [String]) -> Bool {
    arguments.contains("--local-only-proof-root")
      || arguments.contains("--local-only-synthetic-proof-root")
  }

  @MainActor
  static func permitCatalogDownload() -> Bool {
    guard deniesDownloads(ProcessInfo.processInfo.arguments) else { return true }
    downloadAttempts += 1
    return false
  }

  enum ContextInput: String { case omitted, liveIfAuthorized }
  static let title = "LocalOnlyTitleSentinel7f3a"
  static let participant = "LocalOnlyParticipantSentinel51c2"
  static let topic = "LocalOnlyTopicSentinel88d0"
  static let contextText = "LocalOnlyContextSentinele41d"
  static let correction = "LocalOnlyCorrectionSentinel2b6e"

  enum ProofError: Error {
    case missingInput(String)
    case step(String)
  }

  @MainActor
  static func run(root: URL, contextInput: ContextInput) async {
    do {
      guard deniesDownloads(ProcessInfo.processInfo.arguments) else { throw ProofError.step("mode") }
      var report = try await perform(root: root, contextInput: contextInput)
      guard downloadAttempts == 0 else { throw ProofError.step("catalog download attempted") }
      report["catalog_download_attempts"] = downloadAttempts
      try ProofFiles.write(report, name: "local-only-verified.json", root: root)
    } catch {
      // Error descriptions carry step names and platform codes, never content.
      ProofFiles.fail(error, root: root)
    }
    NSApp.terminate(nil)
  }

  @MainActor
  private static func perform(root: URL, contextInput: ContextInput) async throws -> [String: Any] {
    let environment = ProcessInfo.processInfo.environment
    guard let modelPath = environment["OPEN_SCRIBE_LOCAL_PROOF_MODEL"] else {
      throw ProofError.missingInput("OPEN_SCRIBE_LOCAL_PROOF_MODEL")
    }
    guard let speechPath = environment["OPEN_SCRIBE_LOCAL_PROOF_SPEECH_CAF"] else {
      throw ProofError.missingInput("OPEN_SCRIBE_LOCAL_PROOF_SPEECH_CAF")
    }
    let library = root.appendingPathComponent("Library", isDirectory: true)
    let exports = root.appendingPathComponent("Exports", isDirectory: true)
    try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
    var report: [String: Any] = [:]
    report["context_input"] = contextInput.rawValue
    report["screen_recording_permission"] = "not_requested"
    report["screen_capture_performed"] = false
    report["context_events_accepted"] = 0
    report["context_frame_pixels"] = 0
    report["context_frame_text_blocks"] = 0
    report["model_scope"] = "isolated_proof_library"

    // Record: a synthetic two-source capture on the real recording writer.
    let capture = try TimelineRuntimeProof.capture(root: library)
    let session = capture.sessionId
    _ = try capture.preparation.declareSession(
      sessionId: session,
      declaration: NativeSessionDeclaration(participants: [participant], topic: topic))

    // Real screen content belongs only to the separate explicit live mode.
    // Synthetic qualification omits this optional lane and cannot qualify it.
    let permission = contextInput == .liveIfAuthorized ? ScreenCapturePermission.current() : nil
    if let permission {
      report["screen_recording_permission"] = permission == .granted ? "granted" : "not_granted"
    }
    if let permission, permission == .granted {
      let displays = ContextTopology.current()
      guard let main = displays.first(where: \.isMain) ?? displays.first else {
        throw ProofError.step("topology")
      }
      let image = try await ScreenContextFrameSource().captureFrame(.display(main.id, region: nil))
      _ = try ContextReducer.fingerprint(image)
      report["context_frame_pixels"] = image.width * image.height
      report["context_frame_text_blocks"] = try ContextReducer.recognize(image).count
      let names = ContextTopology.uniqueNames(displays)
      let detail = try capture.preparation.contextAction(
        sessionId: session,
        action: .authorize(
          request: NativeContextScopeRequest(
            mode: .watchDisplay,
            targets: [
              NativeContextTarget(
                kind: .display, platformId: String(main.id), name: names[main.id] ?? main.name,
                application: nil, description: ContextTopology.describe(main, in: displays))
            ],
            bounds: nil, topology: ContextTopology.native(displays),
            exclusions: ContextScopeModel.exclusions(for: .watchDisplay), permission: permission,
            retention: .noPixels)))
      guard let scope = detail.scopes.last else { throw ProofError.step("context scope") }
      let host = mach_absolute_time()
      let decision = try capture.preparation.proposeContextEvent(
        sessionId: session,
        proposal: NativeContextProposal(
          scopeId: scope.scopeId, epoch: scope.epoch, reason: .fixedScopeChange,
          startHostTime: host, endHostTime: host,
          observedAtMs: Int64(Date().timeIntervalSince1970 * 1_000),
          source: NativeContextSource(platformId: String(main.id), name: main.name, application: nil),
          bounds: nil, reducerRevision: ContextReducer.revision,
          visionRevision: ContextReducer.visionRevision, languages: ContextReducer.languages,
          blocks: [NativeContextTextBlock(text: contextText, x: 0.1, y: 0.1, width: 0.4, height: 0.05)]))
      guard case .accepted = decision else { throw ProofError.step("context event") }
      report["context_events_accepted"] = 1
      report["screen_capture_performed"] = true
    }

    let verified = try TimelineRuntimeProof.verify(root: library, sessionId: session)
    report["recovered_segments"] = verified["segments"]
    report["rendered_frames"] = verified["rendered_frames"]
    let mix = try ValidatedMixdownBuilder.buildIfNeeded(
      preparation: capture.preparation, sessionId: session, storagePath: library.path)
    report["validated_mix_bytes"] = mix.byteLength

    // Copy a supplied model only into this proof's isolated library, then
    // transcribe the spoken import. No download or ordinary-library install.
    let imported = try capture.preparation.importRecoverableCaf(title: title, sourcePath: speechPath)
    let spoken = imported.sessionId
    report["speech_input_sha256"] = imported.digestSha256
    report["original_speech_untouched"] = imported.originalUntouched
    let speech = SpeechTranscriptionModel(managedRoot: library)
    await speech.refreshAndWait()
    guard speech.catalogWarning == nil, let model = speech.models.first,
      await speech.install(model, from: URL(fileURLWithPath: modelPath))
    else { throw ProofError.step("model install") }
    guard await speech.transcribe(sessionId: spoken) else { throw ProofError.step("transcribe") }

    let trash = root.appendingPathComponent("Trash", isDirectory: true)
    try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
    let review = TranscriptLibraryModel(
      library: try NativeTranscriptLibrary.open(managedRoot: library.path),
      moveToTrash: { url in
        let destination = trash.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: destination)
        return destination
      },
      timeline: { [preparation = capture.preparation] id in
        try preparation.playbackTimeline(sessionId: id)
      })
    await review.load(sessionId: spoken)
    guard review.availability == .final, let first = review.segments.first else {
      throw ProofError.step("final transcript")
    }
    report["transcript_segments"] = review.segments.count
    let verbatim = exports.appendingPathComponent("verbatim.txt")
    guard await review.export(format: .plainText, to: verbatim) else {
      throw ProofError.step("verbatim export")
    }
    guard
      try String(contentsOf: verbatim, encoding: .utf8)
      .localizedCaseInsensitiveContains("recording safe")
    else { throw ProofError.step("speech known answer") }
    report["speech_known_answer"] = true
    guard await review.assignSpeaker(sessionId: spoken, segment: first, assignment: .new(label: participant))
    else { throw ProofError.step("speaker") }
    guard await review.correct(first, text: correction) else { throw ProofError.step("correction") }
    let reopened = TranscriptLibraryModel(managedRoot: library)
    await reopened.load(sessionId: spoken)
    await reopened.search(correction)
    guard let row = reopened.segments.first, row.speakerLabel == participant, row.namedSpeakerId != nil,
      row.corrected, row.verbatimText == first.verbatimText, row.effectiveText == correction,
      let hit = reopened.searchResults.first, hit.sessionId == spoken, hit.revisionId == first.revisionId,
      hit.sequence == first.sequence, hit.trackId == first.trackId, hit.startNanoseconds == first.startNanoseconds,
      let saved = try capture.preparation.runtimeLibrarySnapshot().savedSessions.first(where: { $0.sessionId == spoken })
    else { throw ProofError.step("reopen") }
    report["review_reopened"] = true
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    guard await reopened.copyConversation(RuntimeSessionPresentation(native: saved), to: board) != nil,
      let text = board.string(forType: .string), text.contains(participant), text.contains(correction)
    else { throw ProofError.step("copy") }
    report["corrected_copy"] = true
    report["correction_search_hits"] = reopened.searchResults.count
    guard
      await reopened.export(
        format: .transcriptJson, to: exports.appendingPathComponent("transcript.json"))
    else { throw ProofError.step("transcript export") }

    await review.load(sessionId: session)
    guard
      await review.export(.sessionManifest, to: exports.appendingPathComponent("manifest.json")),
      await review.export(.mixWAV, to: exports.appendingPathComponent("mix.wav"))
    else { throw ProofError.step("conversation export") }
    let package = exports.appendingPathComponent("Conversation.openscribe")
    guard await review.export(.portablePackage, to: package) else {
      throw ProofError.step("package export")
    }
    report["package_files"] = try verifyPortablePackage(packagePath: package.path).files
    // Open the package as another Mac would: a second library, verified first.
    let otherRoot = root.appendingPathComponent("OtherMac", isDirectory: true)
    let opened = try NativeTranscriptLibrary.open(managedRoot: otherRoot.path)
      .importPortablePackage(packagePath: package.path)
    report["restored_package_media_files"] = Int(opened.mediaFiles)
    report["restored_timeline_segments"] = try NativeRecordingPreparation.open(
      managedRoot: otherRoot.path
    ).playbackTimeline(sessionId: opened.sessionId).count
    report["saved_context_events"] = review.contextEvents.count
    report["declared_participants"] = review.contextDetail?.declaration.participants.count ?? 0

    await review.requestDeletion(sessionId: spoken)
    guard review.pendingDeletion != nil, await review.confirmDeletion() else {
      throw ProofError.step("deletion")
    }
    report["deleted_sessions"] = 1
    withExtendedLifetime(capture) {}
    return report
  }
}
#endif
