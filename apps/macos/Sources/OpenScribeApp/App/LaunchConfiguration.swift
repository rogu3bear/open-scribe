import CryptoKit
import Darwin
import Foundation

/// The only storage/preferences routing decision, made before any native handle.
/// Proof flags translate here; malformed proof intent never becomes a normal launch.
struct LaunchConfiguration {
  enum Mode: Equatable { case normal, scenes, testHost, synthetic, live, operatorSession }
  enum InjectedCase: String {
    case storageWarning = "storage-warning"
    case storageCritical = "storage-critical"
    case storageExhaustion = "storage-exhaustion"
    case microphoneLoss = "microphone-loss"
    case systemLoss = "system-loss"
    case applicationLoss = "application-loss"
    case selectedAppExit = "selected-app-exit"
    case sleepWake = "sleep-wake"
    case livePauseResume = "live-pause-resume"
    case pauseResume = "pause-resume"
    case killPreparation = "kill-preparation"
    case killRecording = "kill-recording"
    case killStop = "kill-stop"
    case killSeal = "kill-seal"
    case killProcessing = "kill-processing"

    /// The recording boundary where a forced-termination case stops the app.
    var killBoundary: RecordingBoundary? {
      switch self {
      case .killPreparation: .preparation
      case .killRecording: .recording
      case .killStop: .stop
      case .killSeal: .seal
      case .killProcessing: .processing
      default: nil
      }
    }
  }
  enum Action: Equatable {
    case none
    case injected(InjectedCase)
    case injectedRecovery, liveRecovery
    case syntheticCapture, syntheticRecovery, microphone, forcedCapture, forcedRecovery
    case localOnly
    case drift(UInt64)
  }
  /// A root flag's action; injected and drift actions take a second flag.
  private enum RootAction {
    case ready(Action)
    case injected
    case drift
  }
  enum Rejection: Error {
    case malformed, conflict, missingRoot, unsafeRoot, releaseProof, preferencesNotIsolated
  }

  let mode: Mode
  let action: Action
  let libraryRoot: URL
  let proofRoot: URL?
  let mediaRoot: URL?
  let preferences: UserDefaults
  var suspendsAutomation: Bool { mode != .normal }
  var interactiveRecording: Bool { mode == .normal || mode == .operatorSession }
  /// Debug proof, scene and hosted-test launches neither save nor restore
  /// window state. Release builds keep AppKit's restoration.
  var restoresState: Bool { mode == .normal || !Self.developmentBuild }

  /// The production library, `~/Library/Application Support/Open Scribe`.
  /// Proof roots are validated against it; nothing else computes it.
  static let libraryDirectoryName = "Open Scribe"
  static let developmentLibraryDirectoryName = "Open Scribe Development"
  static let installedBundlePath = "/Applications/Open Scribe.app"
  /// The longest `--m1-drift-run-seconds` a drift run accepts.
  static let maximumDriftSeconds: UInt64 = 3 * 60 * 60
  static var productionRoot: URL? {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
      .appendingPathComponent(libraryDirectoryName, isDirectory: true)
  }

  static func resolve(
    arguments: [String], environment: [String: String], normalRoot: URL,
    permitsProofs: Bool = developmentBuild,
    verificationBuild: Bool = Bundle.main.bundleIdentifier?.hasSuffix(".verification") == true,
    bundleURL: URL = Bundle.main.bundleURL
  ) throws -> LaunchConfiguration {
    let rootFlags: [String: (Mode, RootAction)] = [
      "--m1-operator-root": (.operatorSession, .ready(.none)),
      "--m1-injected-proof-root": (.synthetic, .injected),
      "--m1-injected-recovery-root": (.synthetic, .ready(.injectedRecovery)),
      "--foundation-live-recovery-root": (.live, .ready(.liveRecovery)),
      "--foundation-synthetic-capture-root": (.synthetic, .ready(.syntheticCapture)),
      "--foundation-synthetic-recovery-root": (.synthetic, .ready(.syntheticRecovery)),
      "--m1-live-microphone-proof-root": (.live, .ready(.microphone)),
      "--m1-forced-termination-capture-root": (.live, .ready(.forcedCapture)),
      "--m1-forced-termination-recovery-root": (.live, .ready(.forcedRecovery)),
      "--local-only-proof-root": (.live, .ready(.localOnly)),
      "--local-only-synthetic-proof-root": (.synthetic, .ready(.localOnly)),
      "--m1-drift-run-root": (.live, .drift),
    ]
    let valueFlags = Set(rootFlags.keys).union([
      "--verification-root", "--verification-preferences", "--m1-proof-media-root",
      "--m1-injected-case", "--m1-drift-run-seconds", "--open-scribe-meet-managed-root",
    ])
    var values: [String: String] = [:]
    var scenes = false
    var meetLaunch = false
    var testHost =
      environment["XCTestConfigurationFilePath"] != nil
      || environment["XCTestBundlePath"] != nil
      || environment["OPEN_SCRIBE_TEST_HOST"] == "1"
    var index = 1
    while index < arguments.count {
      let flag = arguments[index]
      if valueFlags.contains(flag) {
        guard values[flag] == nil, index + 1 < arguments.count,
          !arguments[index + 1].hasPrefix("--"), !arguments[index + 1].isEmpty
        else { throw Rejection.malformed }
        values[flag] = arguments[index + 1]
        index += 2
      } else {
        if flag == "--m0-proof-settings" {
          guard !scenes else { throw Rejection.conflict }
          scenes = true
        } else if flag == "--open-scribe-test-host" {
          testHost = true
        } else if flag == "--open-scribe-meet-launch" {
          guard !meetLaunch else { throw Rejection.conflict }
          meetLaunch = true
        } else if flag.hasPrefix("--m0-proof") || flag.hasPrefix("--m1-")
          || flag.hasPrefix("--foundation-")
          || flag.hasPrefix("--verification-") || flag.hasPrefix("--local-only-")
        {
          throw Rejection.malformed
        }
        index += 1
      }
    }
    let selected = rootFlags.keys.filter { values[$0] != nil }
    guard selected.count + (scenes ? 1 : 0) + (testHost ? 1 : 0) <= 1 else {
      throw Rejection.conflict
    }
    let hasProofEnvironment =
      environment["OPEN_SCRIBE_PROOF_ROOT"] != nil
      || environment["OPEN_SCRIBE_PROOF_PREFERENCES"] != nil
    let relayRoot = values.removeValue(forKey: "--open-scribe-meet-managed-root")
    guard relayRoot == nil || meetLaunch else { throw Rejection.conflict }
    if selected.isEmpty && !scenes && !testHost {
      guard values.isEmpty, !hasProofEnvironment, !verificationBuild else {
        throw Rejection.conflict
      }
      let library = permitsProofs
        && bundleURL.standardizedFileURL.resolvingSymlinksInPath().path != installedBundlePath
        ? try developmentRoot(beside: normalRoot) : normalRoot
      // The relay may assert its configured root, but cannot choose where
      // this app opens storage. Compare the canonical paths byte for byte.
      if let relayRoot, relayRoot != library.standardizedFileURL.resolvingSymlinksInPath().path {
        throw Rejection.unsafeRoot
      }
      return LaunchConfiguration(
        mode: .normal, action: .none, libraryRoot: library, proofRoot: nil,
        mediaRoot: nil, preferences: .standard)
    }
    guard !meetLaunch else { throw Rejection.conflict }
    guard permitsProofs else { throw Rejection.releaseProof }
    guard verificationBuild else { throw Rejection.preferencesNotIsolated }
    var mode: Mode = scenes ? .scenes : .testHost
    var rootAction: RootAction = .ready(.none)
    var suppliedRoot = values["--verification-root"] ?? environment["OPEN_SCRIBE_PROOF_ROOT"]
    if let flag = selected.first, let choice = rootFlags[flag] {
      guard suppliedRoot == nil else { throw Rejection.conflict }
      suppliedRoot = values[flag]
      (mode, rootAction) = choice
    }
    guard let suppliedRoot else { throw Rejection.missingRoot }
    if let fromEnvironment = environment["OPEN_SCRIBE_PROOF_ROOT"],
      fromEnvironment != suppliedRoot
    {
      throw Rejection.conflict
    }
    let root = try validatedRoot(suppliedRoot, excluding: normalRoot)
    var mediaRoot: URL?
    if let value = values["--m1-proof-media-root"] {
      switch rootAction {
      case .injected, .ready(.injectedRecovery): break
      default: throw Rejection.conflict
      }
      mediaRoot = try validatedRoot(value, excluding: normalRoot)
    }
    if case .injected = rootAction {} else if values["--m1-injected-case"] != nil {
      throw Rejection.conflict
    }
    if case .drift = rootAction {} else if values["--m1-drift-run-seconds"] != nil {
      throw Rejection.conflict
    }
    let action: Action
    switch rootAction {
    case .ready(let ready):
      action = ready
    case .injected:
      guard let text = values["--m1-injected-case"], let scenario = InjectedCase(rawValue: text)
      else { throw Rejection.malformed }
      action = .injected(scenario)
    case .drift:
      guard let text = values["--m1-drift-run-seconds"], let seconds = UInt64(text),
        (1...maximumDriftSeconds).contains(seconds)
      else { throw Rejection.malformed }
      action = .drift(seconds)
    }
    return try make(mode, action, root, mediaRoot, values, environment, normalRoot)
  }

  /// An uninstalled Debug app never follows a link into the installed library.
  /// Inspect existing storage without creating it; the instance lock owns creation.
  private static func developmentRoot(beside normalRoot: URL) throws -> URL {
    let parent = normalRoot.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
    let root = parent.appendingPathComponent(developmentLibraryDirectoryName, isDirectory: true)
    let production = normalRoot.standardizedFileURL.resolvingSymlinksInPath().path
    guard root.path != production, !root.path.hasPrefix(production + "/"),
      !production.hasPrefix(root.path + "/")
    else { throw Rejection.unsafeRoot }
    try validateDevelopmentItem(root, type: S_IFDIR)
    for name in ["Sessions", "Models", "meet"] {
      try validateDevelopmentItem(root.appendingPathComponent(name), type: S_IFDIR)
    }
    for name in ["Library.sqlite3", "Library.sqlite3-wal", "Library.sqlite3-shm", "Library.sqlite3-journal"] {
      try validateDevelopmentItem(root.appendingPathComponent(name), type: S_IFREG)
    }
    return root
  }

  private static func validateDevelopmentItem(_ url: URL, type: mode_t) throws {
    var item = stat()
    if lstat(url.path, &item) != 0 {
      guard errno == ENOENT else { throw Rejection.unsafeRoot }
      return
    }
    guard item.st_mode & S_IFMT == type, item.st_uid == getuid(),
      type != S_IFREG || item.st_nlink == 1
    else { throw Rejection.unsafeRoot }
  }

  private static func make(
    _ mode: Mode, _ action: Action, _ root: URL, _ media: URL?,
    _ values: [String: String], _ environment: [String: String], _ normalRoot: URL
  ) throws -> LaunchConfiguration {
    let library =
      (action == .localOnly
        || {
          if case .drift = action { return true }
          return false
        }())
      ? root.appendingPathComponent("Library", isDirectory: true) : (media ?? root)
    if FileManager.default.fileExists(atPath: library.path) {
      _ = try validatedRoot(library.path, excluding: normalRoot)
    } else if library.resolvingSymlinksInPath().path != library.path {
      throw Rejection.unsafeRoot
    }
    if let argument = values["--verification-preferences"],
      let variable = environment["OPEN_SCRIBE_PROOF_PREFERENCES"], argument != variable
    {
      throw Rejection.conflict
    }
    let token = SHA256.hash(data: Data(root.path.utf8)).lowercaseHex
    let suite =
      values["--verification-preferences"]
      ?? environment["OPEN_SCRIBE_PROOF_PREFERENCES"] ?? "OpenScribe.Proof.\(token)"
    guard suite.hasPrefix("OpenScribe.Proof."), suite.count <= 160,
      suite.unicodeScalars.allSatisfy({
        CharacterSet.alphanumerics.contains($0) || ".-_".unicodeScalars.contains($0)
      }),
      let preferences = UserDefaults(suiteName: suite)
    else { throw Rejection.malformed }
    return LaunchConfiguration(
      mode: mode, action: action, libraryRoot: library, proofRoot: root,
      mediaRoot: media, preferences: preferences)
  }

  /// Metadata reads only. No directory, database, model, or preference is opened
  /// until every mode and root has passed this validation.
  private static func validatedRoot(_ path: String, excluding normalRoot: URL) throws -> URL {
    guard path.hasPrefix("/"), path == path.trimmingCharacters(in: .whitespacesAndNewlines),
      !path.split(separator: "/").contains(".."), !path.contains("\0")
    else { throw Rejection.unsafeRoot }
    let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    let real = root.resolvingSymlinksInPath()
    let production = normalRoot.standardizedFileURL.resolvingSymlinksInPath().path
    let development = normalRoot.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
      .appendingPathComponent(developmentLibraryDirectoryName).path
    guard root.path == real.path, root.path != production,
      !root.path.hasPrefix(production + "/"), !production.hasPrefix(root.path + "/"),
      root.path != development, !root.path.hasPrefix(development + "/"),
      !development.hasPrefix(root.path + "/"),
      root.path != "/", root.path != NSHomeDirectory(),
      !root.path.contains("/Library/Application Support/\(libraryDirectoryName)/")
        && !root.path.hasSuffix("/Library/Application Support/\(libraryDirectoryName)"),
      !root.path.contains("/Library/Application Support/\(developmentLibraryDirectoryName)/")
        && !root.path.hasSuffix("/Library/Application Support/\(developmentLibraryDirectoryName)")
    else { throw Rejection.unsafeRoot }
    let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
    guard attributes[.type] as? FileAttributeType == .typeDirectory,
      (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
    else { throw Rejection.unsafeRoot }
    return root
  }

  static var developmentBuild: Bool {
    #if DEBUG
      true
    #else
      false
    #endif
  }
}
