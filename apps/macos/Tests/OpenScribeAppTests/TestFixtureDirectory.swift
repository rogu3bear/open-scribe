import CryptoKit
import Darwin
import Foundation
import XCTest

@testable import OpenScribeApp

/// Xcode controls the host's system temp directory. The contributor runner
/// supplies a separate private directory for disposable libraries and media.
var testFixtureDirectory: URL {
  if let path = ProcessInfo.processInfo.environment["OPEN_SCRIBE_FIXTURE_DIRECTORY"] {
    return URL(fileURLWithPath: path, isDirectory: true)
  }
  return FileManager.default.temporaryDirectory
}

/// Workflow tests can start with a separately verified installed model. The
/// installer and the tests for queued speech waking on install still stage
/// the chosen file through the normal application entry point.
@MainActor
enum InstalledSpeechFixture {
  private struct Seed {
    let digest: String
    let version: String
    let file: URL
  }

  private static var seed: Seed?

  static func remember(_ model: NativeSpeechModel, in root: URL) throws {
    guard seed == nil, ProcessInfo.processInfo.environment["OPEN_SCRIBE_FIXTURE_DIRECTORY"] != nil
    else { return }
    let directory = root.appendingPathComponent("Models").appendingPathComponent(model.modelId)
    let versions = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    let version = try XCTUnwrap(versions.first { version in
      FileManager.default.fileExists(atPath: version.appendingPathComponent(model.fileName).path)
    })
    let cached = testFixtureDirectory.appendingPathComponent("verified-model-\(UUID().uuidString)")
    if try clone(version.appendingPathComponent(model.fileName), to: cached) {
      seed = Seed(digest: model.sha256, version: version.lastPathComponent, file: cached)
    }
  }

  static func prepare(
    _ model: NativeSpeechModel, in root: URL, speech: SpeechTranscriptionModel, source: URL
  ) async throws -> Bool {
    if let seed, seed.digest == model.sha256 {
      let bytes = try Data(contentsOf: source, options: .alwaysMapped)
      guard UInt64(bytes.count) == model.byteLength,
        SHA256.hash(data: bytes).lowercaseHex == model.sha256
      else { return false }
      let directory = root.appendingPathComponent("Models").appendingPathComponent(model.modelId)
        .appendingPathComponent(seed.version)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      if try clone(seed.file, to: directory.appendingPathComponent(model.fileName)) {
        await speech.refreshAndWait()
        guard speech.installedModel?.modelId == model.modelId else { return false }
        print("XCTEST_VERIFIED_MODEL_CLONE model=\(model.modelId) bytes=\(model.byteLength)")
        return true
      }
    }
    let installed = await speech.install(model, from: source)
    if installed { try remember(model, in: root) }
    return installed
  }

  private static func clone(_ source: URL, to destination: URL) throws -> Bool {
    if clonefile(source.path, destination.path, 0) == 0 { return true }
    let error = errno
    if error == ENOTSUP || error == EXDEV { return false }
    throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
  }
}
