import Darwin
import Foundation

@main
enum RelayChecks {
  enum Failure: Error { case unexpected(String) }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure.unexpected(message) }
  }

  static func requireRejection(_ action: () throws -> Void) throws {
    do {
      try action()
    } catch is RelayError {
      return
    }
    throw Failure.unexpected("unexpected admission")
  }

  static func frame(_ json: String) -> Data {
    var length = UInt32(json.utf8.count).littleEndian
    return withUnsafeBytes(of: &length) { Data($0) } + Data(json.utf8)
  }

  static func testFrames() throws {
    let first = frame("{\"type\":\"sample\",\"name\":\"café\"}")
    let second = frame("{ \"type\": \"stop\" }")
    let input = Pipe()
    let output = Pipe()
    try input.fileHandleForWriting.write(contentsOf: first + second)
    try input.fileHandleForWriting.close()
    let from = input.fileHandleForReading.fileDescriptor
    let to = output.fileHandleForWriting.fileDescriptor
    try require(RelayFraming.forward(from: from, to: to), "first frame")
    try require(RelayFraming.forward(from: from, to: to), "second frame")
    try require(!RelayFraming.forward(from: from, to: to), "clean EOF")
    try output.fileHandleForWriting.close()
    try require(output.fileHandleForReading.readToEnd() == first + second, "exact byte forwarding")

    let rejected = [Data([1, 0, 16, 0]), Data([0, 0, 0, 0]), Data([3, 0]), Data([4, 0, 0, 0, 123]), frame("[]"), frame("{invalid}")]
    for bytes in rejected {
      let malformed = Pipe()
      let destination = Pipe()
      try malformed.fileHandleForWriting.write(contentsOf: bytes)
      try malformed.fileHandleForWriting.close()
      try requireRejection {
        _ = try RelayFraming.forward(
          from: malformed.fileHandleForReading.fileDescriptor, to: destination.fileHandleForWriting.fileDescriptor)
      }
      try destination.fileHandleForWriting.close()
      try require(destination.fileHandleForReading.readToEnd()?.isEmpty ?? true, "rejected frames must not reach the app")
    }
  }

  static func testEndpoint(root: URL) throws {
    let directory = root.appending(path: "meet", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let info = try RelayEndpoint.privateDirectory(directory)
    try require(info.st_uid == geteuid(), "endpoint owner")
    let address = try RelayEndpoint.socketAddress(directory: directory)
    try require(address.sun_len < 106, "short Darwin socket path")
    let privateFile = directory.appending(path: "configuration.json")
    try Data("{}".utf8).write(to: privateFile)
    chmod(privateFile.path, 0o600)
    try require(RelayEndpoint.privateFile(privateFile) == Data("{}".utf8), "private file")
    chmod(privateFile.path, 0o644)
    try requireRejection { _ = try RelayEndpoint.privateFile(privateFile) }
    let symlink = root.appending(path: "link")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: directory)
    try requireRejection { _ = try RelayEndpoint.privateDirectory(symlink) }
    print("MEET_RELAY_ENDPOINT_GREEN")
  }

  static func testAppPeer(root: URL) throws {
    let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
    let stamp = try RelayAuthorization.staticCDHash(at: bundle)
    let peer = RelayConfiguration(appPath: bundle.path, appBundleID: "app.open-scribe.dev", appCDHash: stamp, libraryRoot: root.path)
    var pair = [Int32](repeating: -1, count: 2)
    let result = socketpair(AF_UNIX, SOCK_STREAM, 0, &pair)
    try require(result == 0, "local socket pair")
    defer { for fd in pair { close(fd) } }
    try RelayAuthorization.requireApp(peer: pair[0], configuration: peer)
    let wrong = RelayConfiguration(appPath: bundle.path, appBundleID: "app.open-scribe.dev", appCDHash: String(repeating: "0", count: 40), libraryRoot: root.path)
    try requireRejection { try RelayAuthorization.requireApp(peer: pair[0], configuration: wrong) }
    print("MEET_RELAY_PEER_GREEN")
  }

  static func main() throws {
    if CommandLine.arguments[1] == "--hold" {
      _ = readLine()
      return
    }
    let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    try testFrames()
    print("MEET_RELAY_FRAMES_GREEN")
    try testEndpoint(root: root)
    try testAppPeer(root: root)
  }
}
