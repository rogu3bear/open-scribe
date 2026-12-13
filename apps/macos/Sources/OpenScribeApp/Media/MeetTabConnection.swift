import Darwin
import Foundation

/// One Chrome port, one explicit Start, and one native recording. The reader
/// writes and acknowledges one bounded block at a time off the main thread.
final class MeetTabConnection: @unchecked Sendable {
  enum Event: Sendable { case start, stop, lost }
  private struct Input: Decodable {
    let type: String
    var sequence: Int?
    var pcm: Data?
    var reason: String?
    var sent, acked, peak, gapMs: UInt64?
  }
  let id = UUID()
  private let fd: Int32
  private let lock = NSLock()
  private let output = DispatchQueue(label: "app.open-scribe.meet.replies")
  private var ended = false
  private var claimed = false
  private var adapter: MeetTabCaptureAdapter?
  private var expected = 0
  private var longestWriteMs: UInt64 = 0
  private var receivedStart = false
  private var streaming = false

  init(fd: Int32) {
    self.fd = fd
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
    var sendTimeout = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
    setReadTimeout(60)
  }

  deinit { Darwin.close(fd) }
  var acceptsStart: Bool { lock.withLock { !ended } }

  func claimStart() -> Bool {
    lock.withLock {
      guard !ended, !claimed, receivedStart else { return false }
      claimed = true
      return true
    }
  }

  func attach(_ capture: MeetTabCaptureAdapter) -> Bool {
    lock.withLock {
      guard claimed, !ended, adapter == nil else { return false }
      adapter = capture
      return true
    }
  }

  func ready() {
    guard lock.withLock({
      guard !ended, adapter != nil else { return false }
      streaming = true
      return true
    }) else { return }
    setReadTimeout(12)
    reply("ready")
  }

  func listen(_ handle: @escaping @Sendable (Event) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async { [self] in
      do {
        while true {
          let bytes = try readExactly(4)
          let size = bytes.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
          guard size > 0, size <= 16_384 else { throw Failure(.invalidFrame) }
          let message = try JSONDecoder().decode(Input.self, from: readExactly(Int(size)))
          switch message.type {
          case "start":
            let first = lock.withLock {
              guard !receivedStart, !ended else { return false }
              receivedStart = true
              return true
            }
            guard first else { throw Failure(.invalidFrame) }
            handle(.start)
          case "audio":
            guard let source = lock.withLock({ streaming && !ended ? adapter : nil }),
              message.sequence == expected, let data = message.pcm else { throw Failure(.invalidFrame) }
            let start = DispatchTime.now().uptimeNanoseconds
            do {
              defer {
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                longestWriteMs = max(longestWriteMs, elapsed / 1_000_000)
              }
              try source.write(data)
            } catch SystemAudioCaptureAdapterError.streamStopped {
              throw Failure(.clockDrift)
            } catch {
              throw Failure(.writeFailure)
            }
            reply("ack", sequence: expected)
            expected += 1
          case "stop", "interrupted":
            guard lock.withLock({ receivedStart }) else { throw Failure(.invalidFrame) }
            invalidate()
            let end = Self.browserEnd(type: message.type, reason: message.reason)
            report(end, browser: message)
            handle(message.type == "stop" ? .stop : .lost)
            return
          default: throw Failure(.invalidFrame)
          }
        }
      } catch {
        invalidate()
        report((error as? Failure)?.reason ?? .invalidFrame)
        handle(.lost)
      }
    }
  }

  // The extension's optional diagnostics never decide whether recording stops.
  static func browserEnd(type: String, reason: String?) -> MeetEndReason {
    if type == "stop" { return .user }
    guard let reason, let code = MeetEndReason(rawValue: reason) else { return .interrupted }
    switch code {
    case .overrun, .document, .muted, .navigation, .closed, .packet, .reply, .connection,
      .audioTimeout, .ackTimeout: return code
    default: return .interrupted
    }
  }

  private func report(_ reason: MeetEndReason, browser: Input? = nil) {
    var detail = "meet_end=\(reason.rawValue) sequence=\(expected) write_ms=\(longestWriteMs)"
    if let browser, let sent = browser.sent, let acked = browser.acked,
      let peak = browser.peak, let gap = browser.gapMs {
      detail += " sent=\(sent) acked=\(acked) peak=\(peak) ack_gap_ms=\(gap)"
    }
    AppTelemetry.captureProof(stage: .meetTerminal, detail: detail)
  }

  private struct Failure: Error {
    let reason: MeetEndReason
    init(_ reason: MeetEndReason) { self.reason = reason }
  }

  private func readExactly(_ count: Int) throws -> Data {
    var data = Data(count: count)
    try data.withUnsafeMutableBytes { buffer in
      var offset = 0
      while offset < count {
        let n = Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), count - offset)
        if n < 0, errno == EINTR { continue }
        if n == 0 { throw Failure(.socketEOF) }
        if n < 0 { throw Failure(errno == EAGAIN ? .socketTimeout : .socketRead) }
        offset += n
      }
    }
    return data
  }

  private func setReadTimeout(_ seconds: Int) {
    var timeout = timeval(tv_sec: seconds, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
  }

  private func invalidate() {
    lock.withLock { ended = true; adapter = nil }
  }

  func reply(_ type: String, message: String? = nil, sequence: Int? = nil, closing: Bool = false) {
    if closing { invalidate() }
    output.async { [self] in
      var fields: [String: Any] = ["type": type]
      if let message { fields["message"] = message }
      if let sequence { fields["sequence"] = sequence }
      guard let data = try? JSONSerialization.data(withJSONObject: fields) else { return }
      var length = UInt32(data.count).littleEndian
      var frame = withUnsafeBytes(of: &length) { Data($0) }
      frame.append(data)
      let success = frame.withUnsafeBytes { buffer in
        var offset = 0
        while offset < buffer.count {
          let n = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
          if n < 0, errno == EINTR { continue }
          guard n > 0 else { return false }
          offset += n
        }
        return true
      }
      if closing || !success { shutdown(fd, SHUT_RDWR) }
    }
  }
}
