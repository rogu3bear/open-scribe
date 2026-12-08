@preconcurrency import AVFoundation
import Foundation

/// Serializes already-scoped browser PCM with Stop so a late packet cannot
/// reach a sealed file. The existing writer also supplies the live captions.
final class MeetTabCaptureAdapter: SystemAudioCapturing, @unchecked Sendable {
  private weak var connection: MeetTabConnection?
  private let writer: ManagedSegmentWriting
  private let core: CaptureSourceCore
  private let lock = NSLock()
  private let format: AVAudioFormat
  private var firstSample: SystemAudioFirstSampleHandler?
  private var anchor: UInt64?
  private var opened: UInt64 = 0
  private var frames: UInt64 = 0
  private var stopped = false
  var liveAudio: LiveAudioListenerSlot { core.liveAudio }

  init(writer: ManagedSegmentWriting, connection: MeetTabConnection) {
    self.writer = writer
    self.connection = connection
    core = CaptureSourceCore(writer: writer)
    // Application-audio evidence has the channel layout assigned by Rust.
    // Place the mono downlink in each authorized channel at unity gain.
    format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
      channels: AVAudioChannelCount(writer.authorization.channels), interleaved: false)!
  }

  func start(onFirstSample: @escaping SystemAudioFirstSampleHandler,
    onFailure: @escaping SystemAudioFailureHandler) async throws {
    try lock.withLock {
      guard firstSample == nil, !stopped else { throw SystemAudioCaptureAdapterError.alreadyStarted }
      firstSample = onFirstSample
      opened = mach_absolute_time()
    }
    guard connection?.attach(self) == true else { throw SystemAudioCaptureAdapterError.streamStopped }
  }

  func write(_ data: Data) throws {
    let receipt = try lock.withLock { () -> (SystemAudioFirstSampleHandler, NativeFirstSampleReceipt)? in
      guard !stopped, let firstSample, data.count == 4_800 else {
        throw SystemAudioCaptureAdapterError.invalidSampleBuffer
      }
      let count = AVAudioFrameCount(data.count / 2)
      guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
        let channels = buffer.int16ChannelData else { throw SystemAudioCaptureAdapterError.invalidSampleBuffer }
      buffer.frameLength = count
      for index in 0..<Int(format.channelCount) {
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: channels[index], count: data.count))
      }
      // Anchor the first block to local monotonic time. Subsequent packets
      // follow their sample count, independently of IPC scheduling jitter.
      let now = mach_absolute_time()
      let duration = AVAudioTime.hostTime(forSeconds: Double(count) / format.sampleRate)
      let start = anchor ?? max(opened, now - min(now, duration))
      anchor = start
      let host = start + AVAudioTime.hostTime(forSeconds: Double(frames) / format.sampleRate)
      let lag = host > now ? host - now : now - host
      guard AVAudioTime.seconds(forHostTime: lag) < 2 else {
        throw SystemAudioCaptureAdapterError.streamStopped
      }
      let result = try core.write(buffer, hostTime: host)
      // Chrome releases its credit when this method returns. Keep each
      // acknowledged browser packet durable, including the tail of a segment.
      try writer.synchronizePendingAudio()
      frames += UInt64(count)
      return result.firstSample.map { (firstSample, $0) }
    }
    if let (callback, evidence) = receipt { callback(evidence) }
  }

  func stop() async throws -> UInt64? {
    lock.withLock {
      stopped = true
      firstSample = nil
      return core.lastWrittenHostTime
    }
  }
}
