import Darwin
import Foundation

enum RelayError: Error, CustomStringConvertible {
  case caller, configuration, socketPath, peer, launch, frame, io

  var description: String {
    switch self {
    case .caller: "Chrome native messaging caller was rejected"
    case .configuration: "Meet relay setup is missing or no longer matches the selected app"
    case .socketPath: "Meet socket path is unavailable"
    case .peer: "Meet socket belongs to an unexpected process"
    case .launch: "The selected Open Scribe build could not be opened"
    case .frame: "Invalid Meet relay frame"
    case .io: "Meet relay connection closed"
    }
  }
}

enum RelayFraming {
  static let maximumLength = 1_048_576

  /// Forward one bounded UTF-8 JSON object without changing its encoded bytes.
  static func forward(from input: Int32, to output: Int32) throws -> Bool {
    guard let header = try read(input, count: 4, permitsEOF: true) else { return false }
    let length = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
    guard (1...maximumLength).contains(length),
      let payload = try read(input, count: length, permitsEOF: false),
      String(data: payload, encoding: .utf8) != nil,
      (try? JSONSerialization.jsonObject(with: payload)) is [String: Any]
    else { throw RelayError.frame }
    try write(header, to: output)
    try write(payload, to: output)
    return true
  }

  private static func read(_ descriptor: Int32, count: Int, permitsEOF: Bool) throws -> Data? {
    var data = Data(count: count)
    let complete = try data.withUnsafeMutableBytes { bytes in
      guard let start = bytes.baseAddress else { throw RelayError.io }
      var offset = 0
      while offset < count {
        let received = Darwin.read(descriptor, start.advanced(by: offset), count - offset)
        if received < 0 && errno == EINTR { continue }
        if received == 0 && offset == 0 && permitsEOF { return false }
        guard received > 0 else { throw RelayError.io }
        offset += received
      }
      return true
    }
    return complete ? data : nil
  }

  private static func write(_ data: Data, to descriptor: Int32) throws {
    try data.withUnsafeBytes { bytes in
      guard let start = bytes.baseAddress else { throw RelayError.io }
      var offset = 0
      while offset < bytes.count {
        let sent = Darwin.write(descriptor, start.advanced(by: offset), bytes.count - offset)
        if sent < 0 && errno == EINTR { continue }
        guard sent > 0 else { throw RelayError.io }
        offset += sent
      }
    }
  }
}
