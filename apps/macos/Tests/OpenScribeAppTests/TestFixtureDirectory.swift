import Foundation

/// Xcode controls the host's system temp directory. The contributor runner
/// supplies a separate private directory for disposable libraries and media.
var testFixtureDirectory: URL {
  if let path = ProcessInfo.processInfo.environment["OPEN_SCRIBE_FIXTURE_DIRECTORY"] {
    return URL(fileURLWithPath: path, isDirectory: true)
  }
  return FileManager.default.temporaryDirectory
}
