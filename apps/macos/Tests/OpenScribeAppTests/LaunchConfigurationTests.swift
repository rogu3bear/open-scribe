@preconcurrency import AVFoundation
import CryptoKit
import Darwin
import Foundation
import XCTest

@testable import OpenScribeApp

final class LaunchConfigurationTests: XCTestCase {
  func testInteractiveDebugRoutesAwayFromInstalledAndReleaseLibraries() throws {
    let root = try developmentFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let normal = root.appendingPathComponent("Open Scribe")
    let development = root.appendingPathComponent("Open Scribe Development")
    let debugBundle = root.appendingPathComponent("Debug.app")
    let installed = URL(fileURLWithPath: "/Applications/Open Scribe.app")

    for (bundle, debug, expected) in [
      (debugBundle, true, development), (installed, true, normal), (debugBundle, false, normal),
    ] {
      let configuration = try LaunchConfiguration.resolve(
        arguments: ["app"], environment: [:], normalRoot: normal, permitsProofs: debug,
        verificationBuild: false, bundleURL: bundle)
      XCTAssertEqual(configuration.mode, .normal)
      XCTAssertEqual(configuration.libraryRoot.path, expected.path)
      XCTAssertFalse(configuration.suspendsAutomation)
    }
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  func testMeetRelayCanAssertDevelopmentRootButCannotSelectAnotherLibrary() throws {
    let root = try developmentFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let normal = root.appendingPathComponent("Open Scribe")
    let development = root.appendingPathComponent("Open Scribe Development")
    let debugBundle = root.appendingPathComponent("Debug.app")
    let launch = "--open-scribe-meet-launch"
    let assertion = "--open-scribe-meet-managed-root"
    func configuration(_ flags: [String], verification: Bool = false) throws -> LaunchConfiguration {
      try LaunchConfiguration.resolve(
        arguments: ["app"] + flags, environment: [:], normalRoot: normal, permitsProofs: true,
        verificationBuild: verification, bundleURL: debugBundle)
    }

    XCTAssertEqual(
      try configuration([launch, assertion, development.path]).libraryRoot.path, development.path)
    XCTAssertThrowsError(try configuration([launch, assertion, normal.path]))
    XCTAssertThrowsError(try configuration([assertion, development.path]))
    XCTAssertThrowsError(try configuration([launch, assertion, development.path], verification: true))
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  func testInteractiveDebugRefusesLinkedLibraryAndDatabase() throws {
    let root = try developmentFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let files = FileManager.default
    let normal = root.appendingPathComponent("Open Scribe")
    try files.createDirectory(at: normal, withIntermediateDirectories: false)
    let installedDatabase = normal.appendingPathComponent("Library.sqlite3")
    let bytes = Data("installed storage must remain untouched".utf8)
    try bytes.write(to: installedDatabase)
    let development = root.appendingPathComponent("Open Scribe Development")
    let debugBundle = root.appendingPathComponent("Debug.app")
    func resolve() throws -> LaunchConfiguration {
      try LaunchConfiguration.resolve(
        arguments: ["app"], environment: [:], normalRoot: normal, permitsProofs: true,
        verificationBuild: false, bundleURL: debugBundle)
    }

    try files.createSymbolicLink(at: development, withDestinationURL: normal)
    XCTAssertThrowsError(try resolve())
    try files.removeItem(at: development)
    try files.createDirectory(at: development, withIntermediateDirectories: false)
    XCTAssertThrowsError(
      try LaunchConfiguration.resolve(
        arguments: ["app", "--m0-proof-settings", "--verification-root", development.path],
        environment: [:], normalRoot: normal, permitsProofs: true, verificationBuild: true,
        bundleURL: debugBundle))
    let debugDatabase = development.appendingPathComponent("Library.sqlite3")
    try files.createSymbolicLink(at: debugDatabase, withDestinationURL: installedDatabase)
    XCTAssertThrowsError(try resolve())
    try files.removeItem(at: debugDatabase)
    try files.linkItem(at: installedDatabase, to: debugDatabase)
    XCTAssertThrowsError(try resolve())
    XCTAssertEqual(try Data(contentsOf: installedDatabase), bytes)
    XCTAssertEqual(try files.contentsOfDirectory(atPath: normal.path), ["Library.sqlite3"])
  }

  private func developmentFixture() throws -> URL {
    let root = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-development-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }

  func testVerificationBundleCannotFallBackAndOrdinaryBundleCannotRunProofs() throws {
    let root = testFixtureDirectory.resolvingSymlinksInPath()
    let normal = root.appendingPathComponent("unused-production")
    XCTAssertThrowsError(
      try LaunchConfiguration.resolve(
        arguments: ["app"], environment: [:], normalRoot: normal, verificationBuild: true))
    XCTAssertThrowsError(
      try LaunchConfiguration.resolve(
        arguments: ["app", "--m0-proof-settings", "--verification-root", root.path],
        environment: [:], normalRoot: normal, verificationBuild: false))
    XCTAssertEqual(Bundle.main.bundleIdentifier, "app.open-scribe.dev.verification")
  }

  func testSDKStandardPreferencesUseTheVerificationDomain() throws {
    guard Bundle.main.bundleIdentifier == "app.open-scribe.dev.verification" else {
      XCTFail("Refusing any preference write outside the isolated verification bundle")
      return
    }
    let token = UUID().uuidString
    UserDefaults.standard.set(token, forKey: "OpenScribeVerificationPreferenceProbe")
    XCTAssertEqual(
      UserDefaults.standard.persistentDomain(forName: "app.open-scribe.dev.verification")?[
        "OpenScribeVerificationPreferenceProbe"] as? String, token)
    UserDefaults.standard.removeObject(forKey: "OpenScribeVerificationPreferenceProbe")
  }
  func testUnknownInjectedCaseIsRejectedBeforeAnyHandleCanOpen() throws {
    let root = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-injected-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let proof = root.appendingPathComponent("Proof")
    try FileManager.default.createDirectory(at: proof, withIntermediateDirectories: false)
    XCTAssertThrowsError(
      try LaunchConfiguration.resolve(
        arguments: [
          "app", "--m1-injected-proof-root", proof.path,
          "--m1-injected-case", "unknown-transition",
        ],
        environment: [:], normalRoot: root.appendingPathComponent("unused-production")))
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: proof.path).isEmpty)
  }
  func testEveryProofModeRefusesMissingMalformedProductionAndConflictingRoots() throws {
    let directory = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-launch-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let normal = directory.appendingPathComponent("Production")
    try FileManager.default.createDirectory(at: normal, withIntermediateDirectories: false)
    let sentinel = normal.appendingPathComponent("Library.sqlite3")
    let bytes = Data("production sentinel; no schema migration".utf8)
    try bytes.write(to: sentinel)
    let flags = [
      "--m1-injected-proof-root", "--m1-injected-recovery-root", "--foundation-live-recovery-root",
      "--foundation-synthetic-capture-root",
      "--foundation-synthetic-recovery-root", "--m1-live-microphone-proof-root",
      "--m1-forced-termination-capture-root", "--m1-forced-termination-recovery-root",
      "--local-only-proof-root", "--local-only-synthetic-proof-root", "--m1-drift-run-root",
    ]
    for flag in flags {
      for badRoot in [normal.path, "relative", "", normal.appendingPathComponent("child").path] {
        XCTAssertThrowsError(
          try LaunchConfiguration.resolve(
            arguments: ["app", flag, badRoot], environment: [:], normalRoot: normal))
      }
      XCTAssertThrowsError(
        try LaunchConfiguration.resolve(
          arguments: ["app", flag], environment: [:], normalRoot: normal))
      XCTAssertThrowsError(
        try LaunchConfiguration.resolve(
          arguments: ["app", flag, directory.path, "--m0-proof-settings"],
          environment: [:], normalRoot: normal))
    }
    XCTAssertThrowsError(
      try LaunchConfiguration.resolve(
        arguments: ["app", "--m0-proof-settings"], environment: [:], normalRoot: normal))
    XCTAssertThrowsError(
      try LaunchConfiguration.resolve(
        arguments: ["app", "--open-scribe-test-host"], environment: [:], normalRoot: normal))
    XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: normal.path), ["Library.sqlite3"])
  }

  func testOperatorSessionRequiresAnIsolatedVerificationLaunchWithoutCaptureAction() throws {
    let root = testFixtureDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let normal = root.deletingLastPathComponent().appendingPathComponent("unused-production")
    let args = ["app", "--m1-operator-root", root.path]
    let config = try LaunchConfiguration.resolve(arguments: args, environment: [:], normalRoot: normal)
    XCTAssertEqual(config.mode, .operatorSession)
    XCTAssertTrue(config.suspendsAutomation && config.interactiveRecording)
    XCTAssertEqual(config.action, .none)
    XCTAssertEqual(config.libraryRoot.path, root.path)
    XCTAssertFalse(config.preferences === UserDefaults.standard)
    XCTAssertThrowsError(try LaunchConfiguration.resolve(arguments: args, environment: [:], normalRoot: root))
    XCTAssertThrowsError(try LaunchConfiguration.resolve(arguments: args, environment: [:], normalRoot: normal,
      verificationBuild: false))
    XCTAssertThrowsError(try LaunchConfiguration.resolve(arguments: args + ["--local-only-proof-root", root.path],
      environment: [:], normalRoot: normal))
  }

  func testLocalOnlyProofKeepsSyntheticAndExplicitLiveModesDistinct() throws {
    let directory = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-local-proof-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let root = directory.appendingPathComponent("Proof")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let normal = directory.appendingPathComponent("unused-production")
    let suite = "OpenScribe.Proof.\(UUID().uuidString)"
    for (flag, expected) in [
      ("--local-only-synthetic-proof-root", LaunchConfiguration.Mode.synthetic),
      ("--local-only-proof-root", .live),
    ] {
      let configuration = try LaunchConfiguration.resolve(
        arguments: ["app", flag, root.path, "--verification-preferences", suite],
        environment: [:], normalRoot: normal)
      XCTAssertEqual(configuration.mode, expected)
      XCTAssertEqual(configuration.action, .localOnly)
      XCTAssertEqual(configuration.libraryRoot.path, root.appendingPathComponent("Library").path)
      XCTAssertTrue(configuration.suspendsAutomation)
      XCTAssertFalse(configuration.preferences === UserDefaults.standard)
      configuration.preferences.removePersistentDomain(forName: suite)
    }
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: normal.path))
  }

  func testSceneAndTestHostUseExplicitRootAndIsolatedPreferencesWithoutRecoveryFallback() throws {
    let root = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-proof-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let normal = root.appendingPathComponent("unused-production")
    let library = root.appendingPathComponent("Proof")
    try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
    for mode in ["--m0-proof-settings", "--open-scribe-test-host"] {
      let suite = "OpenScribe.Proof.\(UUID().uuidString)"
      let config = try LaunchConfiguration.resolve(
        arguments: [
          "app", mode, "--verification-root", library.path,
          "--verification-preferences", suite,
        ], environment: [:], normalRoot: normal)
      XCTAssertEqual(config.libraryRoot.path, library.path)
      XCTAssertTrue(config.suspendsAutomation)
      XCTAssertFalse(config.preferences === UserDefaults.standard)
      config.preferences.removePersistentDomain(forName: suite)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: normal.path))
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: library.path).isEmpty)
  }

  func testProofFlagsAreRejectedInReleaseAndRedirectedRootsAreRefused() throws {
    let root = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-launch-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let link = root.appendingPathComponent("redirected")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
    for (path, permitted) in [(root.path, false), (link.path, true)] {
      XCTAssertThrowsError(
        try LaunchConfiguration.resolve(
          arguments: ["app", "--m0-proof-settings", "--verification-root", path],
          environment: [:], normalRoot: root.appendingPathComponent("production"),
          permitsProofs: permitted))
    }
    let proof = root.appendingPathComponent("Proof")
    try FileManager.default.createDirectory(at: proof, withIntermediateDirectories: false)
    let nested = proof.appendingPathComponent("Library")
    let production = root.appendingPathComponent("production")
    try FileManager.default.createDirectory(at: production, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: nested, withDestinationURL: production)
    for flag in ["--local-only-proof-root", "--local-only-synthetic-proof-root"] {
      XCTAssertThrowsError(
        try LaunchConfiguration.resolve(
          arguments: ["app", flag, root.path], environment: [:], normalRoot: production,
          permitsProofs: false))
      XCTAssertThrowsError(
        try LaunchConfiguration.resolve(
          arguments: ["app", flag, proof.path], environment: [:], normalRoot: production))
    }
    XCTAssertThrowsError(
      try LaunchConfiguration.resolve(
        arguments: [
          "app", "--open-scribe-test-host", "--verification-root", proof.path,
          "--verification-preferences", "OpenScribe.Proof.one",
        ],
        environment: ["OPEN_SCRIBE_PROOF_PREFERENCES": "OpenScribe.Proof.two"],
        normalRoot: production))
  }

  func testCancellationAfterDurableMutationReturnsItsCommittedResult() async throws {
    final class Checkpoint: @unchecked Sendable {
      let entered = DispatchSemaphore(value: 0)
      let release = DispatchSemaphore(value: 0)
      func awaitEntered() { entered.wait() }
    }
    let checkpoint = Checkpoint()
    let task = Task {
      try await StructuredNativeIO.mutation {
        checkpoint.entered.signal()
        checkpoint.release.wait()
        return "committed"
      }
    }
    await Task.detached { checkpoint.awaitEntered() }.value
    task.cancel()
    checkpoint.release.signal()
    let result = try await task.value
    XCTAssertEqual(result, "committed", "cancellation must reconcile an already committed mutation")
  }

  /// The shipped verification app reaches the preparation checkpoint, stops, and
  /// is killed by this test. Relaunch recovers an interrupted session and does
  /// not invent audio or a second journal.
  func testKillPreparationStopsBeforeMediaAndRecoversInterrupted() async throws {
    let base = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-kill-preparation-\(UUID().uuidString)", isDirectory: true)
    let proof = base.appendingPathComponent("proof", isDirectory: true)
    let media = proof.appendingPathComponent("media", isDirectory: true)
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    var child: Process?
    defer {
      if let child, child.isRunning {
        kill(pid_t(child.processIdentifier), SIGKILL)
        Self.reap(child)
      }
    }

    let capture = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "kill-preparation",
      ],
      standardOutput: proof.appendingPathComponent("app-out.log"),
      standardError: proof.appendingPathComponent("app-err.log"))
    child = capture
    let checkpointURL = proof.appendingPathComponent("checkpoint.json")
    let reached = await Self.waitForFile(checkpointURL, seconds: 45, process: capture)
    guard reached else {
      XCTFail(Self.launchFailure("preparation checkpoint was not reached", proof: proof, process: capture))
      return
    }
    let stopped = await Self.waitUntil(seconds: 5) { Self.processIsStopped(capture) }
    XCTAssertTrue(stopped, Self.launchFailure("process did not stop at the checkpoint", proof: proof, process: capture))
    let checkpoint = try JSONSerialization.jsonObject(with: Data(contentsOf: checkpointURL)) as? [String: Any]
    let sessionId = try XCTUnwrap(checkpoint?["session_id"] as? String)
    XCTAssertEqual(checkpoint?["phase"] as? String, "preparation")
    XCTAssertEqual((checkpoint?["pid"] as? NSNumber)?.int32Value, capture.processIdentifier)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
    XCTAssertEqual(try Self.cafPaths(under: media), [])
    let journal = media.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let journalBeforeKill = try Data(contentsOf: journal)
    XCTAssertFalse(String(decoding: journalBeforeKill, as: UTF8.self).contains("recording_started"))

    kill(pid_t(capture.processIdentifier), SIGKILL)
    guard await Self.waitForExit(capture, seconds: 10) else {
      XCTFail(Self.launchFailure("process did not exit after SIGKILL", proof: proof, process: capture))
      return
    }
    child = nil
    XCTAssertEqual(capture.terminationReason, .uncaughtSignal)
    XCTAssertEqual(capture.terminationStatus, SIGKILL)

    let firstRecovery = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-recovery-root", proof.path,
        "--m1-proof-media-root", media.path,
      ],
      standardOutput: proof.appendingPathComponent("recovery-out.log"),
      standardError: proof.appendingPathComponent("recovery-err.log"))
    child = firstRecovery
    let recoveryURL = proof.appendingPathComponent("recovery.json")
    let recovered = await Self.waitForFile(recoveryURL, seconds: 45, process: firstRecovery)
    guard recovered else {
      XCTFail(Self.launchFailure("recovery did not report", proof: proof, process: firstRecovery))
      return
    }
    guard await Self.waitForExit(firstRecovery, seconds: 20) else {
      XCTFail(Self.launchFailure("recovery did not exit after reporting", proof: proof, process: firstRecovery))
      return
    }
    child = nil
    XCTAssertEqual(firstRecovery.terminationStatus, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
    let firstReport = try Data(contentsOf: recoveryURL)
    let report = try JSONSerialization.jsonObject(with: firstReport) as? [String: Any]
    XCTAssertEqual(report?["result"] as? String, "INJECTED_RECOVERY_GREEN")
    XCTAssertEqual(report?["session_id"] as? String, sessionId)
    XCTAssertEqual(report?["lifecycle"] as? String, "interrupted")
    XCTAssertEqual(report?["visible_lifecycle"] as? String, "interrupted")
    XCTAssertEqual((report?["rendered_frames"] as? NSNumber)?.intValue, 0)
    let preparation = try NativeRecordingPreparation.open(managedRoot: media.path)
    let detail = try preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .interrupted)
    let kinds = try Self.journalKinds(journal)
    XCTAssertFalse(kinds.contains("recording_started"))
    XCTAssertTrue(kinds.contains("session_interrupted"), kinds.joined(separator: ","))
    XCTAssertEqual(try Self.cafPaths(under: media), [])
    let journalAfterRecovery = SHA256.hash(data: try Data(contentsOf: journal))

    let secondRecovery = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-recovery-root", proof.path,
        "--m1-proof-media-root", media.path,
      ],
      standardOutput: proof.appendingPathComponent("recovery-second-out.log"),
      standardError: proof.appendingPathComponent("recovery-second-err.log"))
    child = secondRecovery
    let sawSecond = await Self.waitUntil(seconds: 45) { secondRecovery.isRunning == false }
    guard sawSecond else {
      XCTFail(Self.launchFailure("second recovery did not exit", proof: proof, process: secondRecovery))
      return
    }
    child = nil
    XCTAssertEqual(secondRecovery.terminationStatus, 0)
    XCTAssertEqual(try Data(contentsOf: recoveryURL), firstReport)
    XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: journal)), journalAfterRecovery)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
  }

  /// The shipped verification app reaches Recording, with a durable sample on
  /// each source, and suspends at that checkpoint. This test kills that process.
  /// Recovery keeps both source files and makes the session reviewable. A second
  /// launch does not append the journal.
  func testKillRecordingKeepsBothSourcesAfterForcedTermination() async throws {
    let base = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-kill-recording-\(UUID().uuidString)", isDirectory: true)
    let proof = base.appendingPathComponent("proof", isDirectory: true)
    let media = proof.appendingPathComponent("media", isDirectory: true)
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    var child: Process?
    defer {
      if let child, child.isRunning {
        kill(pid_t(child.processIdentifier), SIGKILL)
        Self.reap(child)
      }
    }

    let capture = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "kill-recording",
      ],
      standardOutput: proof.appendingPathComponent("app-out.log"),
      standardError: proof.appendingPathComponent("app-err.log"))
    child = capture
    let checkpointURL = proof.appendingPathComponent("checkpoint.json")
    let reached = await Self.waitForFile(checkpointURL, seconds: 45, process: capture)
    guard reached else {
      XCTFail(Self.launchFailure("recording checkpoint was not reached", proof: proof, process: capture))
      return
    }
    let stopped = await Self.waitUntil(seconds: 5) { Self.processIsStopped(capture) }
    XCTAssertTrue(stopped, Self.launchFailure("process did not stop at the recording checkpoint", proof: proof, process: capture))
    let checkpoint = try JSONSerialization.jsonObject(with: Data(contentsOf: checkpointURL)) as? [String: Any]
    let sessionId = try XCTUnwrap(checkpoint?["session_id"] as? String)
    XCTAssertEqual(checkpoint?["phase"] as? String, "recording")
    XCTAssertEqual((checkpoint?["pid"] as? NSNumber)?.int32Value, capture.processIdentifier)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
    let capturedAudio = try Self.cafPaths(under: media)
    XCTAssertEqual(capturedAudio.count, 2)
    let audioBeforeKill = try Dictionary(uniqueKeysWithValues: capturedAudio.map { path in
      (path, try Self.fileDigest(path))
    })
    let journal = media.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let kindsBeforeKill = try Self.journalKinds(journal)
    XCTAssertTrue(kindsBeforeKill.contains("recording_started"), kindsBeforeKill.joined(separator: ","))
    XCTAssertFalse(kindsBeforeKill.contains("marker_added"))

    kill(pid_t(capture.processIdentifier), SIGKILL)
    guard await Self.waitForExit(capture, seconds: 10) else {
      XCTFail(Self.launchFailure("process did not exit after SIGKILL", proof: proof, process: capture))
      return
    }
    child = nil
    XCTAssertEqual(capture.terminationReason, .uncaughtSignal)
    XCTAssertEqual(capture.terminationStatus, SIGKILL)

    let firstRecovery = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-recovery-root", proof.path,
        "--m1-proof-media-root", media.path,
      ],
      standardOutput: proof.appendingPathComponent("recovery-out.log"),
      standardError: proof.appendingPathComponent("recovery-err.log"))
    child = firstRecovery
    let recoveryURL = proof.appendingPathComponent("recovery.json")
    let recovered = await Self.waitForFile(recoveryURL, seconds: 45, process: firstRecovery)
    guard recovered else {
      XCTFail(Self.launchFailure("recording recovery did not report", proof: proof, process: firstRecovery))
      return
    }
    guard await Self.waitForExit(firstRecovery, seconds: 20) else {
      XCTFail(Self.launchFailure("recovery did not exit after reporting", proof: proof, process: firstRecovery))
      return
    }
    child = nil
    XCTAssertEqual(firstRecovery.terminationStatus, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
    let firstReport = try Data(contentsOf: recoveryURL)
    let report = try JSONSerialization.jsonObject(with: firstReport) as? [String: Any]
    XCTAssertEqual(report?["result"] as? String, "INJECTED_RECOVERY_GREEN")
    XCTAssertEqual(report?["session_id"] as? String, sessionId)
    XCTAssertEqual(report?["lifecycle"] as? String, "ready_for_review")
    XCTAssertEqual(report?["visible_lifecycle"] as? String, "ready_for_review")
    XCTAssertGreaterThan((report?["rendered_frames"] as? NSNumber)?.intValue ?? 0, 0)
    for (path, digest) in audioBeforeKill {
      XCTAssertEqual(try Self.fileDigest(path), digest)
    }
    let preparation = try NativeRecordingPreparation.open(managedRoot: media.path)
    let plan = try preparation.playbackTimeline(sessionId: sessionId)
    let tracks = Set(plan.map(\.trackId))
    XCTAssertEqual(tracks.count, 2)
    for track in tracks {
      let frames = plan.filter { $0.trackId == track }.reduce(UInt64(0)) { $0 + $1.sampleCount }
      XCTAssertGreaterThanOrEqual(frames, 48_000)
    }
    XCTAssertTrue(try Self.journalKinds(journal).contains("recording_started"))
    let journalAfterRecovery = SHA256.hash(data: try Data(contentsOf: journal))

    let secondRecovery = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-recovery-root", proof.path,
        "--m1-proof-media-root", media.path,
      ],
      standardOutput: proof.appendingPathComponent("recovery-second-out.log"),
      standardError: proof.appendingPathComponent("recovery-second-err.log"))
    child = secondRecovery
    let sawSecond = await Self.waitUntil(seconds: 45) { secondRecovery.isRunning == false }
    guard sawSecond else {
      XCTFail(Self.launchFailure("second recording recovery did not exit", proof: proof, process: secondRecovery))
      return
    }
    child = nil
    XCTAssertEqual(secondRecovery.terminationStatus, 0)
    XCTAssertEqual(try Data(contentsOf: recoveryURL), firstReport)
    XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: journal)), journalAfterRecovery)
    for (path, digest) in audioBeforeKill {
      XCTAssertEqual(try Self.fileDigest(path), digest)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
  }

  /// The shipped verification app reaches Stop after a durable sample on each
  /// source and one marker, then suspends at that checkpoint. This test kills
  /// that process. Recovery keeps both source files and the marker and makes
  /// the session reviewable. A second launch does not append the journal.
  func testKillStopKeepsTheMarkerAndBothSourcesAfterForcedTermination() async throws {
    let base = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-kill-stop-\(UUID().uuidString)", isDirectory: true)
    let proof = base.appendingPathComponent("proof", isDirectory: true)
    let media = proof.appendingPathComponent("media", isDirectory: true)
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    var child: Process?
    defer {
      if let child, child.isRunning {
        kill(pid_t(child.processIdentifier), SIGKILL)
        Self.reap(child)
      }
    }

    let capture = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "kill-stop",
      ],
      standardOutput: proof.appendingPathComponent("app-out.log"),
      standardError: proof.appendingPathComponent("app-err.log"))
    child = capture
    let checkpointURL = proof.appendingPathComponent("checkpoint.json")
    let reached = await Self.waitForFile(checkpointURL, seconds: 45, process: capture)
    guard reached else {
      XCTFail(Self.launchFailure("stop checkpoint was not reached", proof: proof, process: capture))
      return
    }
    let stopped = await Self.waitUntil(seconds: 5) { Self.processIsStopped(capture) }
    XCTAssertTrue(stopped, Self.launchFailure("process did not stop at the stop checkpoint", proof: proof, process: capture))
    let checkpoint = try JSONSerialization.jsonObject(with: Data(contentsOf: checkpointURL)) as? [String: Any]
    let sessionId = try XCTUnwrap(checkpoint?["session_id"] as? String)
    XCTAssertEqual(checkpoint?["phase"] as? String, "stop")
    XCTAssertEqual((checkpoint?["pid"] as? NSNumber)?.int32Value, capture.processIdentifier)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
    let capturedAudio = try Self.cafPaths(under: media)
    XCTAssertEqual(capturedAudio.count, 2)
    let audioBeforeKill = try Dictionary(uniqueKeysWithValues: capturedAudio.map { path in
      (path, try Self.fileDigest(path))
    })
    let journal = media.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let kindsBeforeKill = try Self.journalKinds(journal)
    XCTAssertTrue(kindsBeforeKill.contains("recording_started"), kindsBeforeKill.joined(separator: ","))
    XCTAssertTrue(kindsBeforeKill.contains("marker_added"), kindsBeforeKill.joined(separator: ","))

    kill(pid_t(capture.processIdentifier), SIGKILL)
    guard await Self.waitForExit(capture, seconds: 10) else {
      XCTFail(Self.launchFailure("process did not exit after SIGKILL", proof: proof, process: capture))
      return
    }
    child = nil
    XCTAssertEqual(capture.terminationReason, .uncaughtSignal)
    XCTAssertEqual(capture.terminationStatus, SIGKILL)

    let firstRecovery = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-recovery-root", proof.path,
        "--m1-proof-media-root", media.path,
      ],
      standardOutput: proof.appendingPathComponent("recovery-out.log"),
      standardError: proof.appendingPathComponent("recovery-err.log"))
    child = firstRecovery
    let recoveryURL = proof.appendingPathComponent("recovery.json")
    let recovered = await Self.waitForFile(recoveryURL, seconds: 45, process: firstRecovery)
    guard recovered else {
      XCTFail(Self.launchFailure("stop recovery did not report", proof: proof, process: firstRecovery))
      return
    }
    guard await Self.waitForExit(firstRecovery, seconds: 20) else {
      XCTFail(Self.launchFailure("recovery did not exit after reporting", proof: proof, process: firstRecovery))
      return
    }
    child = nil
    XCTAssertEqual(firstRecovery.terminationStatus, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
    let firstReport = try Data(contentsOf: recoveryURL)
    let report = try JSONSerialization.jsonObject(with: firstReport) as? [String: Any]
    XCTAssertEqual(report?["result"] as? String, "INJECTED_RECOVERY_GREEN")
    XCTAssertEqual(report?["session_id"] as? String, sessionId)
    XCTAssertEqual(report?["lifecycle"] as? String, "ready_for_review")
    XCTAssertEqual(report?["visible_lifecycle"] as? String, "ready_for_review")
    XCTAssertGreaterThan((report?["rendered_frames"] as? NSNumber)?.intValue ?? 0, 0)
    for (path, digest) in audioBeforeKill {
      XCTAssertEqual(try Self.fileDigest(path), digest)
    }
    let preparation = try NativeRecordingPreparation.open(managedRoot: media.path)
    let plan = try preparation.playbackTimeline(sessionId: sessionId)
    let tracks = Set(plan.map(\.trackId))
    XCTAssertEqual(tracks.count, 2)
    for track in tracks {
      let frames = plan.filter { $0.trackId == track }.reduce(UInt64(0)) { $0 + $1.sampleCount }
      XCTAssertGreaterThanOrEqual(frames, 48_000)
    }
    let kindsAfterRecovery = try Self.journalKinds(journal)
    XCTAssertTrue(kindsAfterRecovery.contains("recording_started"))
    XCTAssertTrue(kindsAfterRecovery.contains("marker_added"))
    let journalAfterRecovery = SHA256.hash(data: try Data(contentsOf: journal))

    let secondRecovery = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-recovery-root", proof.path,
        "--m1-proof-media-root", media.path,
      ],
      standardOutput: proof.appendingPathComponent("recovery-second-out.log"),
      standardError: proof.appendingPathComponent("recovery-second-err.log"))
    child = secondRecovery
    let sawSecond = await Self.waitUntil(seconds: 45) { secondRecovery.isRunning == false }
    guard sawSecond else {
      XCTFail(Self.launchFailure("second stop recovery did not exit", proof: proof, process: secondRecovery))
      return
    }
    child = nil
    XCTAssertEqual(secondRecovery.terminationStatus, 0)
    XCTAssertEqual(try Data(contentsOf: recoveryURL), firstReport)
    XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: journal)), journalAfterRecovery)
    for (path, digest) in audioBeforeKill {
      XCTAssertEqual(try Self.fileDigest(path), digest)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
  }

  /// The shipped verification app reaches the seal boundary after a durable
  /// sample on each source and one marker, then suspends before either segment
  /// is journaled as sealed. This test kills that process. Recovery keeps both
  /// source files and the marker, records each source as playable media, and
  /// makes the session reviewable. A second launch does not append the journal.
  func testKillSealRecoversReviewableMediaAfterForcedTermination() async throws {
    let base = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-kill-seal-\(UUID().uuidString)", isDirectory: true)
    let proof = base.appendingPathComponent("proof", isDirectory: true)
    let media = proof.appendingPathComponent("media", isDirectory: true)
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    var child: Process?
    defer {
      if let child, child.isRunning {
        kill(pid_t(child.processIdentifier), SIGKILL)
        Self.reap(child)
      }
    }

    let capture = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "kill-seal",
      ],
      standardOutput: proof.appendingPathComponent("app-out.log"),
      standardError: proof.appendingPathComponent("app-err.log"))
    child = capture
    let checkpointURL = proof.appendingPathComponent("checkpoint.json")
    let reached = await Self.waitForFile(checkpointURL, seconds: 45, process: capture)
    guard reached else {
      XCTFail(Self.launchFailure("seal checkpoint was not reached", proof: proof, process: capture))
      return
    }
    let stopped = await Self.waitUntil(seconds: 5) { Self.processIsStopped(capture) }
    XCTAssertTrue(stopped, Self.launchFailure("process did not stop at the seal checkpoint", proof: proof, process: capture))
    let checkpoint = try JSONSerialization.jsonObject(with: Data(contentsOf: checkpointURL)) as? [String: Any]
    let sessionId = try XCTUnwrap(checkpoint?["session_id"] as? String)
    XCTAssertEqual(checkpoint?["phase"] as? String, "seal")
    XCTAssertEqual((checkpoint?["pid"] as? NSNumber)?.int32Value, capture.processIdentifier)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
    let capturedAudio = try Self.cafPaths(under: media)
    XCTAssertEqual(capturedAudio.count, 2)
    let audioBeforeKill = try Dictionary(uniqueKeysWithValues: capturedAudio.map { path in
      (path, try Self.fileDigest(path))
    })
    let journal = media.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let kindsBeforeKill = try Self.journalKinds(journal)
    XCTAssertTrue(kindsBeforeKill.contains("recording_started"), kindsBeforeKill.joined(separator: ","))
    XCTAssertTrue(kindsBeforeKill.contains("marker_added"), kindsBeforeKill.joined(separator: ","))
    XCTAssertFalse(kindsBeforeKill.contains("segment_sealed"), kindsBeforeKill.joined(separator: ","))
    XCTAssertFalse(kindsBeforeKill.contains("playable_media_recovered"), kindsBeforeKill.joined(separator: ","))

    kill(pid_t(capture.processIdentifier), SIGKILL)
    guard await Self.waitForExit(capture, seconds: 10) else {
      XCTFail(Self.launchFailure("process did not exit after SIGKILL", proof: proof, process: capture))
      return
    }
    child = nil
    XCTAssertEqual(capture.terminationReason, .uncaughtSignal)
    XCTAssertEqual(capture.terminationStatus, SIGKILL)

    let firstRecovery = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-recovery-root", proof.path,
        "--m1-proof-media-root", media.path,
      ],
      standardOutput: proof.appendingPathComponent("recovery-out.log"),
      standardError: proof.appendingPathComponent("recovery-err.log"))
    child = firstRecovery
    let recoveryURL = proof.appendingPathComponent("recovery.json")
    let recovered = await Self.waitForFile(recoveryURL, seconds: 45, process: firstRecovery)
    guard recovered else {
      XCTFail(Self.launchFailure("seal recovery did not report", proof: proof, process: firstRecovery))
      return
    }
    guard await Self.waitForExit(firstRecovery, seconds: 20) else {
      XCTFail(Self.launchFailure("recovery did not exit after reporting", proof: proof, process: firstRecovery))
      return
    }
    child = nil
    XCTAssertEqual(firstRecovery.terminationStatus, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
    let firstReport = try Data(contentsOf: recoveryURL)
    let report = try JSONSerialization.jsonObject(with: firstReport) as? [String: Any]
    XCTAssertEqual(report?["result"] as? String, "INJECTED_RECOVERY_GREEN")
    XCTAssertEqual(report?["session_id"] as? String, sessionId)
    XCTAssertEqual(report?["lifecycle"] as? String, "ready_for_review")
    XCTAssertEqual(report?["visible_lifecycle"] as? String, "ready_for_review")
    XCTAssertGreaterThan((report?["rendered_frames"] as? NSNumber)?.intValue ?? 0, 0)
    for (path, digest) in audioBeforeKill {
      XCTAssertEqual(try Self.fileDigest(path), digest)
    }
    let preparation = try NativeRecordingPreparation.open(managedRoot: media.path)
    let plan = try preparation.playbackTimeline(sessionId: sessionId)
    let tracks = Set(plan.map(\.trackId))
    XCTAssertEqual(tracks.count, 2)
    for track in tracks {
      let frames = plan.filter { $0.trackId == track }.reduce(UInt64(0)) { $0 + $1.sampleCount }
      XCTAssertGreaterThanOrEqual(frames, 48_000)
    }
    let kindsAfterRecovery = try Self.journalKinds(journal)
    XCTAssertTrue(kindsAfterRecovery.contains("recording_started"))
    XCTAssertTrue(kindsAfterRecovery.contains("marker_added"))
    XCTAssertFalse(kindsAfterRecovery.contains("segment_sealed"), kindsAfterRecovery.joined(separator: ","))
    XCTAssertEqual(kindsAfterRecovery.filter { $0 == "playable_media_recovered" }.count, 2)
    let journalAfterRecovery = SHA256.hash(data: try Data(contentsOf: journal))

    let secondRecovery = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-recovery-root", proof.path,
        "--m1-proof-media-root", media.path,
      ],
      standardOutput: proof.appendingPathComponent("recovery-second-out.log"),
      standardError: proof.appendingPathComponent("recovery-second-err.log"))
    child = secondRecovery
    let sawSecond = await Self.waitUntil(seconds: 45) { secondRecovery.isRunning == false }
    guard sawSecond else {
      XCTFail(Self.launchFailure("second seal recovery did not exit", proof: proof, process: secondRecovery))
      return
    }
    child = nil
    XCTAssertEqual(secondRecovery.terminationStatus, 0)
    XCTAssertEqual(try Data(contentsOf: recoveryURL), firstReport)
    XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: journal)), journalAfterRecovery)
    for (path, digest) in audioBeforeKill {
      XCTAssertEqual(try Self.fileDigest(path), digest)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
  }

  /// The shipped verification app seals both sources, opens the derived mix,
  /// and suspends before that mix is validated. This test kills that process.
  /// Recovery keeps both source files, the marker, and the sealed segments, and
  /// the session stays reviewable. A second launch does not append the journal.
  func testKillProcessingKeepsSealedSourcesAfterForcedTermination() async throws {
    let base = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-kill-processing-\(UUID().uuidString)", isDirectory: true)
    let proof = base.appendingPathComponent("proof", isDirectory: true)
    let media = proof.appendingPathComponent("media", isDirectory: true)
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    var child: Process?
    defer {
      if let child, child.isRunning {
        kill(pid_t(child.processIdentifier), SIGKILL)
        Self.reap(child)
      }
    }

    let capture = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "kill-processing",
      ],
      standardOutput: proof.appendingPathComponent("app-out.log"),
      standardError: proof.appendingPathComponent("app-err.log"))
    child = capture
    let checkpointURL = proof.appendingPathComponent("checkpoint.json")
    let reached = await Self.waitForFile(checkpointURL, seconds: 45, process: capture)
    guard reached else {
      XCTFail(Self.launchFailure("processing checkpoint was not reached", proof: proof, process: capture))
      return
    }
    let stopped = await Self.waitUntil(seconds: 5) { Self.processIsStopped(capture) }
    XCTAssertTrue(stopped, Self.launchFailure("process did not stop at the processing checkpoint", proof: proof, process: capture))
    let checkpoint = try JSONSerialization.jsonObject(with: Data(contentsOf: checkpointURL)) as? [String: Any]
    let sessionId = try XCTUnwrap(checkpoint?["session_id"] as? String)
    XCTAssertEqual(checkpoint?["phase"] as? String, "processing")
    XCTAssertEqual((checkpoint?["pid"] as? NSNumber)?.int32Value, capture.processIdentifier)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
    let capturedAudio = try Self.cafPaths(under: media)
    XCTAssertEqual(capturedAudio.count, 2)
    XCTAssertEqual(try Self.mediaPaths(under: media, suffix: ".m4a").count, 1)
    let audioBeforeKill = try Dictionary(uniqueKeysWithValues: capturedAudio.map { path in
      (path, try Self.fileDigest(path))
    })
    let journal = media.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let kindsBeforeKill = try Self.journalKinds(journal)
    XCTAssertTrue(kindsBeforeKill.contains("recording_started"), kindsBeforeKill.joined(separator: ","))
    XCTAssertTrue(kindsBeforeKill.contains("marker_added"), kindsBeforeKill.joined(separator: ","))
    XCTAssertEqual(kindsBeforeKill.filter { $0 == "segment_sealed" }.count, 2)
    XCTAssertEqual(kindsBeforeKill.filter { $0 == "mixdown_intent" }.count, 1)
    XCTAssertFalse(kindsBeforeKill.contains("mixdown_validated"), kindsBeforeKill.joined(separator: ","))
    XCTAssertFalse(kindsBeforeKill.contains("playable_media_recovered"), kindsBeforeKill.joined(separator: ","))

    kill(pid_t(capture.processIdentifier), SIGKILL)
    guard await Self.waitForExit(capture, seconds: 10) else {
      XCTFail(Self.launchFailure("process did not exit after SIGKILL", proof: proof, process: capture))
      return
    }
    child = nil
    XCTAssertEqual(capture.terminationReason, .uncaughtSignal)
    XCTAssertEqual(capture.terminationStatus, SIGKILL)

    let firstRecovery = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-recovery-root", proof.path,
        "--m1-proof-media-root", media.path,
      ],
      standardOutput: proof.appendingPathComponent("recovery-out.log"),
      standardError: proof.appendingPathComponent("recovery-err.log"))
    child = firstRecovery
    let recoveryURL = proof.appendingPathComponent("recovery.json")
    let recovered = await Self.waitForFile(recoveryURL, seconds: 45, process: firstRecovery)
    guard recovered else {
      XCTFail(Self.launchFailure("processing recovery did not report", proof: proof, process: firstRecovery))
      return
    }
    guard await Self.waitForExit(firstRecovery, seconds: 20) else {
      XCTFail(Self.launchFailure("recovery did not exit after reporting", proof: proof, process: firstRecovery))
      return
    }
    child = nil
    XCTAssertEqual(firstRecovery.terminationStatus, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
    let firstReport = try Data(contentsOf: recoveryURL)
    let report = try JSONSerialization.jsonObject(with: firstReport) as? [String: Any]
    XCTAssertEqual(report?["result"] as? String, "INJECTED_RECOVERY_GREEN")
    XCTAssertEqual(report?["session_id"] as? String, sessionId)
    XCTAssertEqual(report?["lifecycle"] as? String, "ready_for_review")
    XCTAssertEqual(report?["visible_lifecycle"] as? String, "ready_for_review")
    XCTAssertGreaterThan((report?["rendered_frames"] as? NSNumber)?.intValue ?? 0, 0)
    for (path, digest) in audioBeforeKill {
      XCTAssertEqual(try Self.fileDigest(path), digest)
    }
    let preparation = try NativeRecordingPreparation.open(managedRoot: media.path)
    let plan = try preparation.playbackTimeline(sessionId: sessionId)
    let tracks = Set(plan.map(\.trackId))
    XCTAssertEqual(tracks.count, 2)
    for track in tracks {
      let frames = plan.filter { $0.trackId == track }.reduce(UInt64(0)) { $0 + $1.sampleCount }
      XCTAssertGreaterThanOrEqual(frames, 48_000)
    }
    let kindsAfterRecovery = try Self.journalKinds(journal)
    XCTAssertTrue(kindsAfterRecovery.contains("recording_started"))
    XCTAssertTrue(kindsAfterRecovery.contains("marker_added"))
    XCTAssertEqual(kindsAfterRecovery.filter { $0 == "segment_sealed" }.count, 2)
    XCTAssertEqual(kindsAfterRecovery.filter { $0 == "mixdown_intent" }.count, 1)
    XCTAssertFalse(kindsAfterRecovery.contains("mixdown_validated"), kindsAfterRecovery.joined(separator: ","))
    let journalAfterRecovery = SHA256.hash(data: try Data(contentsOf: journal))

    let secondRecovery = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-recovery-root", proof.path,
        "--m1-proof-media-root", media.path,
      ],
      standardOutput: proof.appendingPathComponent("recovery-second-out.log"),
      standardError: proof.appendingPathComponent("recovery-second-err.log"))
    child = secondRecovery
    let sawSecond = await Self.waitUntil(seconds: 45) { secondRecovery.isRunning == false }
    guard sawSecond else {
      XCTFail(Self.launchFailure("second processing recovery did not exit", proof: proof, process: secondRecovery))
      return
    }
    child = nil
    XCTAssertEqual(secondRecovery.terminationStatus, 0)
    XCTAssertEqual(try Data(contentsOf: recoveryURL), firstReport)
    XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: journal)), journalAfterRecovery)
    for (path, digest) in audioBeforeKill {
      XCTAssertEqual(try Self.fileDigest(path), digest)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
  }

  /// The shipped verification app pauses after a durable sample and marker,
  /// resumes on new synthetic sources, and saves more than one additional
  /// second from each source. This launch does not open platform capture
  /// devices. The real-device live-pause-resume case stays a live launch.
  func testSyntheticPauseResumeKeepsBothSourcesAcrossTheBoundary() async throws {
    let base = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-pause-resume-\(UUID().uuidString)", isDirectory: true)
    let proof = base.appendingPathComponent("proof", isDirectory: true)
    let media = proof.appendingPathComponent("media", isDirectory: true)
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    let normal = base.appendingPathComponent("unused-production")
    let suite = "OpenScribe.Proof.\(UUID().uuidString)"
    let synthetic = try LaunchConfiguration.resolve(
      arguments: [
        "app", "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "pause-resume",
        "--verification-preferences", suite,
      ],
      environment: [:], normalRoot: normal)
    XCTAssertEqual(synthetic.mode, .synthetic)
    XCTAssertEqual(synthetic.action, .injected(.pauseResume))
    synthetic.preferences.removePersistentDomain(forName: suite)
    let live = try LaunchConfiguration.resolve(
      arguments: [
        "app", "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "live-pause-resume",
        "--verification-preferences", suite,
      ],
      environment: [:], normalRoot: normal)
    XCTAssertEqual(live.mode, .synthetic)
    XCTAssertEqual(live.action, .injected(.livePauseResume))
    live.preferences.removePersistentDomain(forName: suite)

    var child: Process?
    defer {
      if let child, child.isRunning {
        kill(pid_t(child.processIdentifier), SIGKILL)
        Self.reap(child)
      }
    }
    let capture = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "pause-resume",
      ],
      standardOutput: proof.appendingPathComponent("app-out.log"),
      standardError: proof.appendingPathComponent("app-err.log"))
    child = capture
    let outcomeURL = proof.appendingPathComponent("outcome.json")
    let finished = await Self.waitForFile(outcomeURL, seconds: 45, process: capture)
    guard finished else {
      XCTFail(Self.launchFailure("pause-resume outcome was not written", proof: proof, process: capture))
      return
    }
    let exited = await Self.waitUntil(seconds: 20) { capture.isRunning == false }
    guard exited else {
      XCTFail(Self.launchFailure("pause-resume launch did not exit", proof: proof, process: capture))
      return
    }
    child = nil
    XCTAssertEqual(capture.terminationStatus, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
    let outcomeData = try Data(contentsOf: outcomeURL)
    let outcomeText = String(decoding: outcomeData, as: UTF8.self)
    XCTAssertFalse(outcomeText.contains("AVAudioEngine+ScreenCaptureKit"))
    XCTAssertFalse(outcomeText.contains("live-pause-resume"))
    let outcome = try JSONSerialization.jsonObject(with: outcomeData) as? [String: Any]
    XCTAssertEqual(outcome?["result"] as? String, "INJECTED_CASE_GREEN")
    XCTAssertEqual(outcome?["scenario"] as? String, "pause-resume")
    XCTAssertEqual(outcome?["capture_backend"] as? String, "synthetic")
    XCTAssertEqual(outcome?["lifecycle"] as? String, "ready_for_review")
    XCTAssertFalse((outcome?["paused_status"] as? String)?.isEmpty ?? true)
    XCTAssertFalse((outcome?["resumed_status"] as? String)?.isEmpty ?? true)
    XCTAssertGreaterThan((outcome?["rendered_frames"] as? NSNumber)?.intValue ?? 0, 0)
    let sessionId = try XCTUnwrap(outcome?["session_id"] as? String)
    let preparation = try NativeRecordingPreparation.open(managedRoot: media.path)
    let detail = try preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    for kind in ["capture_paused", "capture_resumed", "marker_added"] {
      XCTAssertTrue(detail.events.contains { $0.kind.description == kind }, kind)
    }
    let journal = media.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let kinds = try Self.journalKinds(journal)
    XCTAssertTrue(kinds.contains("recording_started"), kinds.joined(separator: ","))
    XCTAssertEqual(kinds.filter { $0 == "capture_paused" }.count, 1)
    XCTAssertEqual(kinds.filter { $0 == "capture_resumed" }.count, 1)
    XCTAssertEqual(kinds.filter { $0 == "marker_added" }.count, 1)
    XCTAssertEqual(kinds.filter { $0 == "segment_sealed" }.count, 4)
    XCTAssertFalse(kinds.contains("playable_media_recovered"), kinds.joined(separator: ","))
    let pausedAt = try XCTUnwrap(
      detail.events.last { $0.kind == .capturePaused }?.sessionNanoseconds)
    let plan = try preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(plan.count, 4)
    let tracks = Set(plan.map(\.trackId))
    XCTAssertEqual(tracks.count, 2)
    for track in tracks {
      let rows = plan.filter { $0.trackId == track }
      let prior = rows.filter { $0.nativeStartNanoseconds < pausedAt }
      let later = rows.filter { $0.nativeStartNanoseconds >= pausedAt }
      XCTAssertEqual(prior.map(\.sampleCount), [48_000])
      XCTAssertEqual(later.map(\.sampleCount), [96_000])
      let priorFrames = prior.reduce(UInt64(0)) { $0 + $1.sampleCount }
      let finalFrames = rows.reduce(UInt64(0)) { $0 + $1.sampleCount }
      XCTAssertGreaterThanOrEqual(priorFrames, 48_000)
      XCTAssertGreaterThan(finalFrames, priorFrames + 48_000)
    }
    XCTAssertEqual(try Self.cafPaths(under: media).count, 4)
  }

  /// The shipped verification app records both synthetic sources, observes a
  /// storage warning, and keeps capturing. Stop then validates the stereo mix.
  /// This launch does not open platform capture devices.
  func testStorageWarningLaunchContinuesCaptureThenValidatesTheStereoMix() async throws {
    let base = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-storage-warning-\(UUID().uuidString)", isDirectory: true)
    let proof = base.appendingPathComponent("proof", isDirectory: true)
    let media = proof.appendingPathComponent("media", isDirectory: true)
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    let normal = base.appendingPathComponent("unused-production")
    let suite = "OpenScribe.Proof.\(UUID().uuidString)"
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let resolved = try LaunchConfiguration.resolve(
      arguments: [
        "app", "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "storage-warning",
        "--verification-preferences", suite,
      ],
      environment: [:], normalRoot: normal)
    XCTAssertEqual(resolved.mode, .synthetic)
    XCTAssertEqual(resolved.action, .injected(.storageWarning))

    var child: Process?
    defer {
      if let child, child.isRunning {
        kill(pid_t(child.processIdentifier), SIGKILL)
        Self.reap(child)
      }
    }
    let capture = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "storage-warning",
        "--verification-preferences", suite,
      ],
      standardOutput: proof.appendingPathComponent("app-out.log"),
      standardError: proof.appendingPathComponent("app-err.log"))
    child = capture
    let outcomeURL = proof.appendingPathComponent("outcome.json")
    let finished = await Self.waitForFile(outcomeURL, seconds: 60, process: capture)
    guard finished else {
      XCTFail(Self.launchFailure("storage-warning outcome was not written", proof: proof, process: capture))
      return
    }
    let exited = await Self.waitUntil(seconds: 20) { capture.isRunning == false }
    guard exited else {
      XCTFail(Self.launchFailure("storage-warning launch did not exit", proof: proof, process: capture))
      return
    }
    child = nil
    XCTAssertEqual(capture.terminationStatus, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))

    let outcomeData = try Data(contentsOf: outcomeURL)
    let outcomeText = String(decoding: outcomeData, as: UTF8.self)
    XCTAssertFalse(outcomeText.contains("AVAudioEngine+ScreenCaptureKit"))
    XCTAssertFalse(outcomeText.contains("live-pause-resume"))
    let outcome = try JSONSerialization.jsonObject(with: outcomeData) as? [String: Any]
    XCTAssertEqual(outcome?["result"] as? String, "INJECTED_CASE_GREEN")
    XCTAssertEqual(outcome?["scenario"] as? String, "storage-warning")
    XCTAssertEqual(outcome?["phase_at_event"] as? String, "capturing")
    XCTAssertEqual(outcome?["fallback"] as? String, "recording-with-storage-warning")
    XCTAssertEqual(outcome?["lifecycle"] as? String, "ready_for_review")
    XCTAssertEqual((outcome?["tracks"] as? NSNumber)?.intValue, 2)
    XCTAssertGreaterThan((outcome?["rendered_frames"] as? NSNumber)?.intValue ?? 0, 0)
    let visibleEvents = try XCTUnwrap(outcome?["visible_events"] as? [String])
    XCTAssertTrue(visibleEvents.contains("storage_observed"))
    XCTAssertTrue(visibleEvents.contains("marker_added"))
    let sessionId = try XCTUnwrap(outcome?["session_id"] as? String)

    let probe = try JSONSerialization.jsonObject(
      with: Data(contentsOf: proof.appendingPathComponent("storage-probe.json"))) as? [String: Any]
    XCTAssertEqual((probe?["available_bytes"] as? NSNumber)?.uint64Value, 768 * 1024 * 1024)

    let preparation = try NativeRecordingPreparation.open(managedRoot: media.path)
    let detail = try preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    XCTAssertEqual(detail.storageLevel, .warning)
    XCTAssertEqual(
      detail.events.filter { $0.kind == .storageObserved }.map(\.label),
      ["normal", "warning"])
    XCTAssertEqual(
      detail.events.last { $0.kind == .markerAdded }?.label,
      "Injected failure boundary")
    let plan = try preparation.playbackTimeline(sessionId: sessionId)
    let tracks = Set(plan.map(\.trackId))
    XCTAssertEqual(tracks.count, 2)
    for track in tracks {
      XCTAssertEqual(plan.filter { $0.trackId == track }.map(\.sampleCount), [48_000])
    }
    let mix = try XCTUnwrap(try preparation.validatedMixdown(sessionId: sessionId))
    XCTAssertEqual(mix.sessionId, sessionId)
    XCTAssertEqual(mix.digestSha256.count, 64)
    XCTAssertTrue(mix.digestSha256.allSatisfy { $0.isHexDigit && !$0.isUppercase })
    XCTAssertFalse(mix.sourceDigestSha256.isEmpty)
    XCTAssertGreaterThan(mix.byteLength, 32)
    XCTAssertGreaterThan(mix.decodedFrameCount, 0)
    let frameDifference =
      mix.decodedFrameCount > mix.expectedFrameCount
      ? mix.decodedFrameCount - mix.expectedFrameCount
      : mix.expectedFrameCount - mix.decodedFrameCount
    XCTAssertLessThanOrEqual(frameDifference, 1_024)
    let sources = try Self.cafPaths(under: media)
    XCTAssertEqual(sources.count, 2)
    let mixURL =
      media
      .appendingPathComponent("Sessions", isDirectory: true)
      .appendingPathComponent(sessionId, isDirectory: true)
      .appendingPathComponent(mix.relativePath)
    XCTAssertFalse(sources.contains(mixURL.path))
    let attributes = try FileManager.default.attributesOfItem(atPath: mixURL.path)
    XCTAssertEqual((attributes[.size] as? NSNumber)?.uint64Value, mix.byteLength)
    let decoded = try AVAudioFile(forReading: mixURL)
    XCTAssertEqual(decoded.fileFormat.channelCount, 2)
    XCTAssertEqual(decoded.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
    XCTAssertGreaterThan(decoded.length, 0)
    let journal = media.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let kinds = try Self.journalKinds(journal)
    XCTAssertTrue(kinds.contains("recording_started"), kinds.joined(separator: ","))
    XCTAssertEqual(kinds.filter { $0 == "storage_observed" }.count, 2)
    XCTAssertEqual(kinds.filter { $0 == "marker_added" }.count, 1)
    XCTAssertEqual(kinds.filter { $0 == "segment_sealed" }.count, 2)
    XCTAssertEqual(kinds.filter { $0 == "mixdown_validated" }.count, 1)
    XCTAssertFalse(kinds.contains("playable_media_recovered"), kinds.joined(separator: ","))
  }

  /// The shipped verification app records both synthetic sources, then observes
  /// free space below the reserve. Capture stops, the reserve sentence is
  /// visible, and both source tracks remain reviewable. This launch does not
  /// open platform capture devices.
  func testStorageCriticalLaunchStopsAtTheReserveAndKeepsBothSources() async throws {
    let base = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-storage-critical-\(UUID().uuidString)", isDirectory: true)
    let proof = base.appendingPathComponent("proof", isDirectory: true)
    let media = proof.appendingPathComponent("media", isDirectory: true)
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    let normal = base.appendingPathComponent("unused-production")
    let suite = "OpenScribe.Proof.\(UUID().uuidString)"
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let resolved = try LaunchConfiguration.resolve(
      arguments: [
        "app", "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "storage-critical",
        "--verification-preferences", suite,
      ],
      environment: [:], normalRoot: normal)
    XCTAssertEqual(resolved.mode, .synthetic)
    XCTAssertEqual(resolved.action, .injected(.storageCritical))

    var child: Process?
    defer {
      if let child, child.isRunning {
        kill(pid_t(child.processIdentifier), SIGKILL)
        Self.reap(child)
      }
    }
    let capture = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "storage-critical",
        "--verification-preferences", suite,
      ],
      standardOutput: proof.appendingPathComponent("app-out.log"),
      standardError: proof.appendingPathComponent("app-err.log"))
    child = capture
    let outcomeURL = proof.appendingPathComponent("outcome.json")
    let finished = await Self.waitForFile(outcomeURL, seconds: 60, process: capture)
    guard finished else {
      XCTFail(Self.launchFailure("storage-critical outcome was not written", proof: proof, process: capture))
      return
    }
    let exited = await Self.waitUntil(seconds: 20) { capture.isRunning == false }
    guard exited else {
      XCTFail(Self.launchFailure("storage-critical launch did not exit", proof: proof, process: capture))
      return
    }
    child = nil
    XCTAssertEqual(capture.terminationStatus, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))

    let outcomeData = try Data(contentsOf: outcomeURL)
    let outcomeText = String(decoding: outcomeData, as: UTF8.self)
    XCTAssertFalse(outcomeText.contains("AVAudioEngine+ScreenCaptureKit"))
    XCTAssertFalse(outcomeText.contains("live-pause-resume"))
    let outcome = try JSONSerialization.jsonObject(with: outcomeData) as? [String: Any]
    XCTAssertEqual(outcome?["result"] as? String, "INJECTED_CASE_GREEN")
    XCTAssertEqual(outcome?["scenario"] as? String, "storage-critical")
    XCTAssertEqual(outcome?["phase_at_event"] as? String, "saved")
    XCTAssertEqual(outcome?["fallback"] as? String, "stopped-at-reserve")
    XCTAssertEqual(outcome?["lifecycle"] as? String, "ready_for_review")
    XCTAssertEqual(outcome?["visible_lifecycle"] as? String, "ready_for_review")
    XCTAssertEqual(
      outcome?["visible_message"] as? String,
      "Recording stopped at the storage reserve. Existing audio is preserved.")
    XCTAssertEqual((outcome?["tracks"] as? NSNumber)?.intValue, 2)
    XCTAssertGreaterThan((outcome?["rendered_frames"] as? NSNumber)?.intValue ?? 0, 0)
    let visibleEvents = try XCTUnwrap(outcome?["visible_events"] as? [String])
    XCTAssertTrue(visibleEvents.contains("storage_observed"))
    XCTAssertTrue(visibleEvents.contains("marker_added"))
    let sessionId = try XCTUnwrap(outcome?["session_id"] as? String)

    let probe = try JSONSerialization.jsonObject(
      with: Data(contentsOf: proof.appendingPathComponent("storage-probe.json"))) as? [String: Any]
    XCTAssertEqual((probe?["available_bytes"] as? NSNumber)?.uint64Value, 64 * 1024 * 1024)

    let preparation = try NativeRecordingPreparation.open(managedRoot: media.path)
    let detail = try preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    XCTAssertEqual(detail.storageLevel, .critical)
    XCTAssertEqual(
      detail.events.filter { $0.kind == .storageObserved }.map(\.label),
      ["normal", "critical"])
    XCTAssertEqual(
      detail.events.last { $0.kind == .markerAdded }?.label,
      "Injected failure boundary")
    let plan = try preparation.playbackTimeline(sessionId: sessionId)
    let tracks = Set(plan.map(\.trackId))
    XCTAssertEqual(tracks.count, 2)
    for track in tracks {
      XCTAssertEqual(plan.filter { $0.trackId == track }.map(\.sampleCount), [48_000])
    }
    XCTAssertEqual(try Self.cafPaths(under: media).count, 2)
    let journal = media.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let kinds = try Self.journalKinds(journal)
    XCTAssertTrue(kinds.contains("recording_started"), kinds.joined(separator: ","))
    XCTAssertEqual(kinds.filter { $0 == "storage_observed" }.count, 2)
    XCTAssertEqual(kinds.filter { $0 == "marker_added" }.count, 1)
    XCTAssertEqual(kinds.filter { $0 == "segment_sealed" }.count, 2)
    XCTAssertFalse(kinds.contains("playable_media_recovered"), kinds.joined(separator: ","))
  }

  /// The shipped verification app records both synthetic sources on a dedicated
  /// APFS image. This test fills only that image, then releases the app. The
  /// next CAF write fails, critical storage is journaled while the image is
  /// still full, and a later launch keeps both source tracks.
  func testStorageExhaustionLaunchJournalsTheFullVolumeAndRecoversBothSources() async throws {
    let volume = try APFSExhaustionFixture()
    defer { volume.close() }
    let proof = volume.proof
    let media = volume.mediaRoot
    let suite = "OpenScribe.Proof.\(UUID().uuidString)"
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let normal = volume.host.appendingPathComponent("unused-production")
    let resolved = try LaunchConfiguration.resolve(
      arguments: [
        "app", "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "storage-exhaustion",
        "--verification-preferences", suite,
      ],
      environment: [:], normalRoot: normal)
    XCTAssertEqual(resolved.mode, .synthetic)
    XCTAssertEqual(resolved.action, .injected(.storageExhaustion))

    var child: Process?
    defer {
      if let child, child.isRunning {
        kill(pid_t(child.processIdentifier), SIGKILL)
        Self.reap(child)
      }
    }
    let capture = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "storage-exhaustion",
        "--verification-preferences", suite,
      ],
      standardOutput: proof.appendingPathComponent("app-out.log"),
      standardError: proof.appendingPathComponent("app-err.log"))
    child = capture
    let readyURL = proof.appendingPathComponent("injection-ready.json")
    let ready = await Self.waitForFile(readyURL, seconds: 60, process: capture)
    guard ready else {
      XCTFail(Self.launchFailure("storage-exhaustion did not become ready to fill", proof: proof, process: capture))
      return
    }
    let fillLog = try volume.fillUntilNoSpaceRemains()
    try fillLog.write(
      to: proof.appendingPathComponent("volume-fill.log"), atomically: true, encoding: .utf8)
    let available = try RecorderStorage.availableBytes(at: media.path)
    XCTAssertLessThan(available, 512 * 1024 * 1024)
    FileManager.default.createFile(
      atPath: proof.appendingPathComponent("injection-go").path, contents: Data())

    let outcomeURL = proof.appendingPathComponent("outcome.json")
    let finished = await Self.waitForFile(outcomeURL, seconds: 60, process: capture)
    guard finished else {
      XCTFail(Self.launchFailure("storage-exhaustion outcome was not written", proof: proof, process: capture))
      return
    }
    let exited = await Self.waitUntil(seconds: 20) { capture.isRunning == false }
    guard exited else {
      XCTFail(Self.launchFailure("storage-exhaustion launch did not exit", proof: proof, process: capture))
      return
    }
    child = nil
    XCTAssertEqual(capture.terminationStatus, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))

    let outcomeData = try Data(contentsOf: outcomeURL)
    let outcomeText = String(decoding: outcomeData, as: UTF8.self)
    XCTAssertFalse(outcomeText.contains("AVAudioEngine+ScreenCaptureKit"))
    XCTAssertFalse(outcomeText.contains("live-pause-resume"))
    let outcome = try JSONSerialization.jsonObject(with: outcomeData) as? [String: Any]
    XCTAssertEqual(outcome?["result"] as? String, "EXHAUSTION_OBSERVED_REQUIRES_RECOVERY")
    XCTAssertEqual(outcome?["scenario"] as? String, "storage-exhaustion")
    XCTAssertEqual((outcome?["write_failed"] as? NSNumber)?.boolValue, true)
    XCTAssertEqual(outcome?["fallback"] as? String, "capture-stopped")
    XCTAssertLessThan((outcome?["available_bytes"] as? NSNumber)?.uint64Value ?? UInt64.max, 512 * 1024 * 1024)
    let phaseAtEvent = try XCTUnwrap(outcome?["phase_at_event"] as? String)
    XCTAssertTrue(phaseAtEvent == "saved" || phaseAtEvent == "failed", phaseAtEvent)
    let visibleMessage = try XCTUnwrap(outcome?["visible_message"] as? String)
    XCTAssertTrue(
      visibleMessage == "Recording stopped because storage reached its reserve. Existing audio was preserved."
        || visibleMessage == "Recording stopped at the storage reserve. Existing audio is preserved.",
      visibleMessage)
    let sessionId = try XCTUnwrap(outcome?["session_id"] as? String)

    let journalURL = media.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let journalWhileFull = try Data(contentsOf: journalURL)
    let fullRecords = try Self.journalRecords(journalWhileFull)
    XCTAssertTrue(fullRecords.contains { $0["event_kind"] as? String == "recording_started" })
    XCTAssertTrue(fullRecords.contains { $0["event_kind"] as? String == "marker_added" })
    XCTAssertTrue(
      fullRecords.contains {
        $0["event_kind"] as? String == "storage_observed" && Self.payloadLevel($0) == "critical"
      })
    XCTAssertFalse(fullRecords.contains { $0["event_kind"] as? String == "playable_media_recovered" })
    try FileManager.default.removeItem(at: volume.filler)
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: media.appendingPathComponent(".capture-journal-reserve-v1").path))

    let capturedAudio = try Self.cafPaths(under: media)
    XCTAssertEqual(capturedAudio.count, 2)
    let audioBeforeRecovery = try Dictionary(uniqueKeysWithValues: capturedAudio.map { path in
      (path, try Self.fileDigest(path))
    })
    let preparation = try NativeRecordingPreparation.open(managedRoot: media.path)
    let detail = try preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.storageLevel, .critical)
    XCTAssertEqual(
      detail.events.filter { $0.kind == .storageObserved }.map(\.label).last, "critical")
    XCTAssertEqual(
      detail.events.last { $0.kind == .markerAdded }?.label, "Injected failure boundary")
    let plan = try preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    XCTAssertTrue(plan.allSatisfy { $0.sampleCount >= 48_000 })

    let firstRecovery = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-recovery-root", proof.path,
        "--m1-proof-media-root", media.path,
      ],
      standardOutput: proof.appendingPathComponent("recovery-out.log"),
      standardError: proof.appendingPathComponent("recovery-err.log"))
    child = firstRecovery
    let recoveryURL = proof.appendingPathComponent("recovery.json")
    let recovered = await Self.waitForFile(recoveryURL, seconds: 60, process: firstRecovery)
    guard recovered else {
      XCTFail(Self.launchFailure("exhaustion recovery did not report", proof: proof, process: firstRecovery))
      return
    }
    guard await Self.waitForExit(firstRecovery, seconds: 20) else {
      XCTFail(Self.launchFailure("recovery did not exit after reporting", proof: proof, process: firstRecovery))
      return
    }
    child = nil
    XCTAssertEqual(firstRecovery.terminationStatus, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
    let firstReport = try Data(contentsOf: recoveryURL)
    let report = try JSONSerialization.jsonObject(with: firstReport) as? [String: Any]
    XCTAssertEqual(report?["result"] as? String, "INJECTED_RECOVERY_GREEN")
    XCTAssertEqual(report?["session_id"] as? String, sessionId)
    XCTAssertEqual(report?["lifecycle"] as? String, "ready_for_review")
    XCTAssertEqual(report?["visible_lifecycle"] as? String, "ready_for_review")
    XCTAssertGreaterThan((report?["rendered_frames"] as? NSNumber)?.intValue ?? 0, 0)
    for (path, digest) in audioBeforeRecovery {
      XCTAssertEqual(try Self.fileDigest(path), digest)
    }
    let journalAfterRecovery = SHA256.hash(data: try Data(contentsOf: journalURL))

    let secondRecovery = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-recovery-root", proof.path,
        "--m1-proof-media-root", media.path,
      ],
      standardOutput: proof.appendingPathComponent("recovery-second-out.log"),
      standardError: proof.appendingPathComponent("recovery-second-err.log"))
    child = secondRecovery
    let sawSecond = await Self.waitUntil(seconds: 60) { secondRecovery.isRunning == false }
    guard sawSecond else {
      XCTFail(Self.launchFailure("second exhaustion recovery did not exit", proof: proof, process: secondRecovery))
      return
    }
    child = nil
    XCTAssertEqual(secondRecovery.terminationStatus, 0)
    XCTAssertEqual(try Data(contentsOf: recoveryURL), firstReport)
    XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: journalURL)), journalAfterRecovery)
    for (path, digest) in audioBeforeRecovery {
      XCTAssertEqual(try Self.fileDigest(path), digest)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))
  }

  func testMicrophoneLossLaunchKeepsSystemAudioAndSealsTheMicrophone() async throws {
    try await checkSourceLossLaunch(
      "microphone-loss", expectedCase: .microphoneLoss,
      failedSource: "microphone", survivor: "system_audio", failedLabel: "Mac microphone",
      notice: "The microphone stopped. System audio is still recording.")
  }

  func testSystemLossLaunchKeepsTheMicrophoneAndSealsSystemAudio() async throws {
    try await checkSourceLossLaunch(
      "system-loss", expectedCase: .systemLoss,
      failedSource: "system_audio", survivor: "microphone", failedLabel: "Mac system audio",
      notice: "Mac system audio stopped. Remaining audio is still recording. streamStopped")
  }

  func testApplicationLossLaunchKeepsTheMicrophoneAndSealsTheApplication() async throws {
    try await checkSourceLossLaunch(
      "application-loss", expectedCase: .applicationLoss,
      failedSource: "application_audio", survivor: "microphone", failedLabel: "Injected application",
      notice: "Selected application audio stopped. Remaining audio is still recording. streamStopped")
  }

  func testSelectedAppExitLaunchKeepsTheMicrophoneAndSealsTheApplication() async throws {
    try await checkSourceLossLaunch(
      "selected-app-exit", expectedCase: .selectedAppExit,
      failedSource: "application_audio", survivor: "microphone", failedLabel: "Injected application",
      notice: "Selected application audio stopped. Remaining audio is still recording. The selected application exited.")
  }

  func testSleepWakeLaunchPausesAndWakeStaysPaused() async throws {
    let base = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-sleep-wake-\(UUID().uuidString)", isDirectory: true)
    let proof = base.appendingPathComponent("proof", isDirectory: true)
    let media = proof.appendingPathComponent("media", isDirectory: true)
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    let normal = base.appendingPathComponent("unused-production")
    let suite = "OpenScribe.Proof.\(UUID().uuidString)"
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let resolved = try LaunchConfiguration.resolve(
      arguments: [
        "app", "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "sleep-wake",
        "--verification-preferences", suite,
      ],
      environment: [:], normalRoot: normal)
    XCTAssertEqual(resolved.mode, .synthetic)
    XCTAssertEqual(resolved.action, .injected(.sleepWake))

    var child: Process?
    defer {
      if let child, child.isRunning {
        kill(pid_t(child.processIdentifier), SIGKILL)
        Self.reap(child)
      }
    }
    let capture = try Self.launchVerificationApp(
      arguments: [
        "--m1-injected-proof-root", proof.path,
        "--m1-proof-media-root", media.path,
        "--m1-injected-case", "sleep-wake",
        "--verification-preferences", suite,
      ],
      standardOutput: proof.appendingPathComponent("app-out.log"),
      standardError: proof.appendingPathComponent("app-err.log"))
    child = capture
    let outcomeURL = proof.appendingPathComponent("outcome.json")
    let finished = await Self.waitForFile(outcomeURL, seconds: 60, process: capture)
    guard finished else {
      XCTFail(Self.launchFailure("sleep-wake outcome was not written", proof: proof, process: capture))
      return
    }
    let exited = await Self.waitUntil(seconds: 20) { capture.isRunning == false }
    guard exited else {
      XCTFail(Self.launchFailure("sleep-wake launch did not exit", proof: proof, process: capture))
      return
    }
    child = nil
    XCTAssertEqual(capture.terminationStatus, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))

    let outcomeData = try Data(contentsOf: outcomeURL)
    let outcomeText = String(decoding: outcomeData, as: UTF8.self)
    XCTAssertFalse(outcomeText.contains("AVAudioEngine+ScreenCaptureKit"))
    XCTAssertFalse(outcomeText.contains("live-pause-resume"))
    let outcome = try JSONSerialization.jsonObject(with: outcomeData) as? [String: Any]
    XCTAssertEqual(outcome?["result"] as? String, "INJECTED_CASE_GREEN")
    XCTAssertEqual(outcome?["scenario"] as? String, "sleep-wake")
    XCTAssertEqual(outcome?["phase_at_event"] as? String, "paused")
    XCTAssertEqual(outcome?["fallback"] as? String, "paused-awaiting-explicit-resume")
    XCTAssertEqual(
      outcome?["visible_message"] as? String,
      "Recording paused because the Mac went to sleep. Audio recorded so far is saved; resume when ready.")
    XCTAssertEqual(outcome?["visible_lifecycle"] as? String, "paused")
    XCTAssertEqual(outcome?["lifecycle"] as? String, "ready_for_review")
    XCTAssertEqual((outcome?["tracks"] as? NSNumber)?.intValue, 2)
    XCTAssertGreaterThan((outcome?["rendered_frames"] as? NSNumber)?.intValue ?? 0, 0)
    let visibleEvents = try XCTUnwrap(outcome?["visible_events"] as? [String])
    XCTAssertTrue(visibleEvents.contains("system_sleep_observed"))
    XCTAssertTrue(visibleEvents.contains("capture_paused"))
    XCTAssertTrue(visibleEvents.contains("system_wake_observed"))
    XCTAssertTrue(visibleEvents.contains("marker_added"))
    XCTAssertFalse(visibleEvents.contains("source_failed"))
    let sessionId = try XCTUnwrap(outcome?["session_id"] as? String)

    let preparation = try NativeRecordingPreparation.open(managedRoot: media.path)
    let detail = try preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    let eventKinds = detail.events.map(\.kind.description)
    XCTAssertLessThan(
      try XCTUnwrap(eventKinds.firstIndex(of: "system_sleep_observed")),
      try XCTUnwrap(eventKinds.firstIndex(of: "capture_paused")))
    XCTAssertLessThan(
      try XCTUnwrap(eventKinds.firstIndex(of: "capture_paused")),
      try XCTUnwrap(eventKinds.firstIndex(of: "system_wake_observed")))
    XCTAssertEqual(
      detail.events.last { $0.kind == .markerAdded }?.label, "Injected failure boundary")
    XCTAssertFalse(eventKinds.contains("source_failed"))
    let plan = try preparation.playbackTimeline(sessionId: sessionId)
    var totals: [String: UInt64] = [:]
    for segment in plan {
      totals[segment.trackId, default: 0] += segment.sampleCount
    }
    XCTAssertEqual(Set(totals.values), [48_000])
    let journal = media.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let kinds = try Self.journalKinds(journal)
    XCTAssertTrue(kinds.contains("recording_started"), kinds.joined(separator: ","))
    XCTAssertTrue(kinds.contains("marker_added"), kinds.joined(separator: ","))
    XCTAssertTrue(kinds.contains("system_sleep_observed"), kinds.joined(separator: ","))
    XCTAssertTrue(kinds.contains("capture_paused"), kinds.joined(separator: ","))
    XCTAssertTrue(kinds.contains("system_wake_observed"), kinds.joined(separator: ","))
    XCTAssertFalse(kinds.contains("playable_media_recovered"), kinds.joined(separator: ","))
    XCTAssertFalse(kinds.contains("source_failed"), kinds.joined(separator: ","))
    XCTAssertEqual(try Self.cafPaths(under: media).count, 2)
  }

  private func checkSourceLossLaunch(
    _ scenario: String, expectedCase: LaunchConfiguration.InjectedCase,
    failedSource: String, survivor: String, failedLabel: String, notice: String
  ) async throws {
    let base = testFixtureDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("open-scribe-\(scenario)-\(UUID().uuidString)", isDirectory: true)
    let proof = base.appendingPathComponent("proof", isDirectory: true)
    let media = proof.appendingPathComponent("media", isDirectory: true)
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    let suite = "OpenScribe.Proof.\(UUID().uuidString)"
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let arguments = [
      "--m1-injected-proof-root", proof.path,
      "--m1-proof-media-root", media.path,
      "--m1-injected-case", scenario,
      "--verification-preferences", suite,
    ]
    let resolved = try LaunchConfiguration.resolve(
      arguments: ["app"] + arguments, environment: [:],
      normalRoot: base.appendingPathComponent("unused-production"))
    XCTAssertEqual(resolved.mode, .synthetic)
    XCTAssertEqual(resolved.action, .injected(expectedCase))

    let capture = try Self.launchVerificationApp(
      arguments: arguments,
      standardOutput: proof.appendingPathComponent("app-out.log"),
      standardError: proof.appendingPathComponent("app-err.log"))
    defer {
      if capture.isRunning {
        kill(pid_t(capture.processIdentifier), SIGKILL)
        Self.reap(capture)
      }
    }
    let outcomeURL = proof.appendingPathComponent("outcome.json")
    guard await Self.waitForFile(outcomeURL, seconds: 60, process: capture) else {
      XCTFail(Self.launchFailure("\(scenario) outcome was not written", proof: proof, process: capture))
      return
    }
    guard await Self.waitUntil(seconds: 20, { !capture.isRunning }) else {
      XCTFail(Self.launchFailure("\(scenario) launch did not exit", proof: proof, process: capture))
      return
    }
    XCTAssertEqual(capture.terminationStatus, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: proof.appendingPathComponent("proof-error").path))

    let outcomeData = try Data(contentsOf: outcomeURL)
    let outcomeText = String(decoding: outcomeData, as: UTF8.self)
    XCTAssertFalse(outcomeText.contains("AVAudioEngine+ScreenCaptureKit"))
    XCTAssertFalse(outcomeText.contains("live-pause-resume"))
    let outcome = try XCTUnwrap(JSONSerialization.jsonObject(with: outcomeData) as? [String: Any])
    XCTAssertEqual(outcome["result"] as? String, "INJECTED_CASE_GREEN")
    XCTAssertEqual(outcome["scenario"] as? String, scenario)
    XCTAssertEqual(outcome["phase_at_event"] as? String, "capturing")
    XCTAssertEqual(outcome["fallback"] as? String, "recording-remaining-source")
    XCTAssertEqual(outcome["visible_message"] as? String, notice)
    XCTAssertEqual(outcome["visible_lifecycle"] as? String, "recording")
    XCTAssertEqual(outcome["lifecycle"] as? String, "ready_for_review")
    XCTAssertEqual((outcome["tracks"] as? NSNumber)?.intValue, 2)
    XCTAssertGreaterThan((outcome["rendered_frames"] as? NSNumber)?.intValue ?? 0, 0)
    let visibleEvents = try XCTUnwrap(outcome["visible_events"] as? [String])
    XCTAssertTrue(visibleEvents.contains("source_failed"))
    XCTAssertTrue(visibleEvents.contains("marker_added"))

    let sessionId = try XCTUnwrap(outcome["session_id"] as? String)
    let preparation = try NativeRecordingPreparation.open(managedRoot: media.path)
    let detail = try preparation.recorderDetail(sessionId: sessionId)
    XCTAssertEqual(detail.lifecycle, .readyForReview)
    XCTAssertEqual(detail.events.last { $0.kind == .sourceFailed }?.label, failedLabel)
    XCTAssertEqual(detail.events.last { $0.kind == .markerAdded }?.label, "Injected failure boundary")
    let journal = media.appendingPathComponent("Sessions/\(sessionId)/recovery.jsonl")
    let records = try Self.journalRecords(Data(contentsOf: journal))
    let kinds = try records.map { try XCTUnwrap($0["event_kind"] as? String) }
    XCTAssertTrue(kinds.contains("recording_started"), kinds.joined(separator: ","))
    XCTAssertTrue(kinds.contains("marker_added"), kinds.joined(separator: ","))
    XCTAssertFalse(kinds.contains("playable_media_recovered"), kinds.joined(separator: ","))
    let failure = try XCTUnwrap(records.last { ($0["event_kind"] as? String) == "source_failed" })
    let failed = try XCTUnwrap(failure["payload"] as? [String: Any])
    XCTAssertEqual(failed["source_kind"] as? String, failedSource)

    var sourcesByTrack: [String: String] = [:]
    for record in records where (record["event_kind"] as? String) == "segment_open_intent" {
      let payload = try XCTUnwrap(record["payload"] as? [String: Any])
      let track = try XCTUnwrap(payload["track_id"] as? String)
      sourcesByTrack[track] = try XCTUnwrap(payload["source_kind"] as? String)
    }
    let plan = try preparation.playbackTimeline(sessionId: sessionId)
    XCTAssertEqual(Set(plan.map(\.trackId)).count, 2)
    var framesBySource: [String: UInt64] = [:]
    for segment in plan {
      let kind = try XCTUnwrap(sourcesByTrack[segment.trackId])
      framesBySource[kind, default: 0] += segment.sampleCount
    }
    XCTAssertEqual(framesBySource, [failedSource: 48_000, survivor: 96_000])
    XCTAssertEqual(try Self.cafPaths(under: media).count, 2)
  }

  private static func journalRecords(_ data: Data) throws -> [[String: Any]] {
    try String(decoding: data, as: UTF8.self).split(separator: "\n").map { line in
      try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }
  }

  private static func payloadLevel(_ record: [String: Any]) -> String? {
    if let payload = record["payload"] as? [String: Any] {
      return payload["level"] as? String
    }
    if let text = record["payload"] as? String,
      let payload = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    {
      return payload["level"] as? String
    }
    return nil
  }

  private static func launchVerificationApp(
    arguments: [String], standardOutput: URL, standardError: URL
  ) throws -> Process {
    FileManager.default.createFile(atPath: standardOutput.path, contents: nil)
    FileManager.default.createFile(atPath: standardError.path, contents: nil)
    let process = Process()
    process.executableURL = try XCTUnwrap(Bundle.main.executableURL)
    process.arguments = arguments
    var environment = ProcessInfo.processInfo.environment
    for key in [
      "XCTestConfigurationFilePath", "XCTestBundlePath", "OPEN_SCRIBE_TEST_HOST",
      "OPEN_SCRIBE_PROOF_ROOT", "OPEN_SCRIBE_PROOF_PREFERENCES",
    ] {
      environment.removeValue(forKey: key)
    }
    process.environment = environment
    process.standardOutput = try FileHandle(forWritingTo: standardOutput)
    process.standardError = try FileHandle(forWritingTo: standardError)
    try process.run()
    return process
  }

  private static func waitForFile(_ url: URL, seconds: Double, process: Process) async -> Bool {
    await waitUntil(seconds: seconds) {
      FileManager.default.fileExists(atPath: url.path) || process.isRunning == false
    } && FileManager.default.fileExists(atPath: url.path)
  }

  private static func waitUntil(seconds: Double, _ predicate: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
    while ContinuousClock.now < deadline {
      if predicate() { return true }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return predicate()
  }

  /// Polls the child's exit with a deadline. `waitUntilExit` runs the calling
  /// thread's run loop until a termination message arrives, and on a Swift
  /// concurrency thread that message can never come, so it blocks forever.
  private static func waitForExit(_ process: Process, seconds: Double) async -> Bool {
    await waitUntil(seconds: seconds) { process.isRunning == false }
  }

  /// Cleanup after SIGKILL, bounded for the same reason.
  private static func reap(_ process: Process) {
    let deadline = Date().addingTimeInterval(10)
    while process.isRunning, Date() < deadline { usleep(10_000) }
  }

  private static func processIsStopped(_ process: Process) -> Bool {
    processRunState(process) == Int32(SSTOP)
  }

  /// The child's kernel run state (`p_stat`, what `ps` prints as T for
  /// stopped), read in this process. `/bin/ps` is setuid, and a test host
  /// under a Seatbelt profile cannot execute it.
  private static func processRunState(_ process: Process) -> Int32? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, process.processIdentifier]
    guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0, size > 0 else {
      return nil
    }
    return Int32(info.kp_proc.p_stat)
  }

  /// `terminationStatus` raises while the task runs, so a running child is
  /// described by its kernel run state instead.
  private static func exitDescription(_ process: Process) -> String {
    guard !process.isRunning else {
      return "running p_stat=\(processRunState(process).map(String.init) ?? "unreadable")"
    }
    return "exited reason=\(process.terminationReason.rawValue) status=\(process.terminationStatus)"
  }

  private static func journalKinds(_ url: URL) throws -> [String] {
    try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { line in
      let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
      return try XCTUnwrap(record["event_kind"] as? String)
    }
  }

  private static func fileDigest(_ path: String) throws -> SHA256.Digest {
    SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: path)))
  }

  private static func mediaPaths(under root: URL, suffix: String) throws -> [String] {
    guard let enumerator = FileManager.default.enumerator(
      at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    else { return [] }
    return enumerator.compactMap { ($0 as? URL)?.path }.filter { $0.hasSuffix(suffix) }.sorted()
  }

  private static func cafPaths(under root: URL) throws -> [String] {
    guard let enumerator = FileManager.default.enumerator(
      at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    else { return [] }
    return enumerator.compactMap { ($0 as? URL)?.path }.filter { $0.hasSuffix(".caf") }.sorted()
  }

  private static func launchFailure(_ reason: String, proof: URL, process: Process) -> String {
    let errorURL = proof.appendingPathComponent("proof-error")
    let proofError = (try? String(contentsOf: errorURL, encoding: .utf8)) ?? "none"
    let appError = (try? String(contentsOf: proof.appendingPathComponent("app-err.log"), encoding: .utf8)) ?? ""
    let recoveryError = (try? String(contentsOf: proof.appendingPathComponent("recovery-err.log"), encoding: .utf8)) ?? ""
    return "\(reason) \(exitDescription(process)) proof_error=\(proofError) app_err=\(appError) recovery_err=\(recoveryError)"
  }
}
