import AppKit
import Darwin
import Foundation

@main
enum MeetNativeRelay {
  @MainActor static func main() async {
    signal(SIGPIPE, SIG_IGN)
    do {
      try RelayAuthorization.requireChrome(arguments: CommandLine.arguments)
      let relayDirectory = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
      _ = try RelayEndpoint.privateDirectory(relayDirectory)
      let configuration = try JSONDecoder().decode(
        RelayConfiguration.self,
        from: try RelayEndpoint.privateFile(relayDirectory.appendingPathComponent("configuration.json")))
      try configuration.validate()
      let descriptor = try await connect(configuration)
      defer { close(descriptor) }
      try RelayAuthorization.requireApp(peer: descriptor, configuration: configuration)
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          while try RelayFraming.forward(from: descriptor, to: STDOUT_FILENO) {}
          exit(0)
        } catch {
          fail(error)
        }
      }
      while try RelayFraming.forward(from: STDIN_FILENO, to: descriptor) {}
    } catch {
      fail(error)
    }
  }

  @MainActor private static func connect(_ configuration: RelayConfiguration) async throws -> Int32 {
    let directory = configuration.meetDirectory
    if let descriptor = try RelayEndpoint.connect(directory: directory) { return descriptor }
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: configuration.appBundleID)
    let matches: (NSRunningApplication) -> Bool = {
      $0.bundleURL?.resolvingSymlinksInPath().path == configuration.appPath
    }
    guard running.allSatisfy(matches) else { throw RelayError.launch }
    if running.isEmpty {
      let options = NSWorkspace.OpenConfiguration()
      options.activates = false
      options.arguments = ["--open-scribe-meet-launch"]
      if Bundle(url: configuration.bundle)?.object(forInfoDictionaryKey: "OpenScribeDebugStorageRouting")
        as? String == "YES"
      {
        options.arguments += ["--open-scribe-meet-managed-root", configuration.libraryRoot]
      }
      let application = try await NSWorkspace.shared.openApplication(at: configuration.bundle, configuration: options)
      guard matches(application) else { throw RelayError.launch }
    }
    DistributedNotificationCenter.default().postNotificationName(
      Notification.Name("app.open-scribe.meet.wake"), object: nil, userInfo: nil, deliverImmediately: true)
    for _ in 0..<50 {
      try await Task.sleep(for: .milliseconds(100))
      if let descriptor = try RelayEndpoint.connect(directory: directory) { return descriptor }
    }
    throw RelayError.launch
  }

  private static func fail(_ error: Error) -> Never {
    let safe = (error as? RelayError) ?? .configuration
    let message = "Open Scribe Meet relay: \(safe)\n"
    try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
    exit(1)
  }
}
