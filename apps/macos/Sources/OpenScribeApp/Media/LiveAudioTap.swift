@preconcurrency import AVFoundation
import Foundation

/// Which capture source produced a tapped buffer.
enum LiveAudioTapSource: String, Equatable, Hashable, Sendable, CaseIterable {
  case microphone
  case systemAudio = "system_audio"
}

/// One copied chunk of audio the media writer has already written durably.
/// The consumer owns `buffer`; nothing else references it.
struct LiveAudioTapChunk: @unchecked Sendable {
  let source: LiveAudioTapSource
  /// Host time of the chunk's first frame, exactly as the media writer saw it.
  let hostTime: UInt64
  /// Private copy in the source's input format (not the CAF format).
  let buffer: AVAudioPCMBuffer

  var frameCount: AVAudioFrameCount { buffer.frameLength }
}

/// Fixed-capacity ring of copied, already-written audio for one capture source.
///
/// Producer side: `offer` runs on that source's serial writer queue after each
/// successful media write. It never waits on the lock, never touches the media
/// writer, and allocates at most one bounded copy per call. When the ring is
/// full it evicts the oldest chunks and counts their frames as dropped.
/// Consumer side: `readPending`, `droppedFrameCount`, and `pendingFrameCount`
/// may run on any thread. A consumer that never reads only costs the ring its
/// bounded capacity; media writing is unaffected.
///
/// Frame counts are in the source's input frames (its own sample rate), so the
/// default capacity is about ten seconds at 48 kHz.
final class LiveAudioTapRing: @unchecked Sendable {
  static let defaultCapacityFrames: UInt64 = 10 * 48_000
  static let defaultCapacityChunks = 256

  let source: LiveAudioTapSource
  let capacityFrames: UInt64
  let capacityChunks: Int

  private let lock = NSLock()
  private var slots: [LiveAudioTapChunk?]
  private var head = 0
  private var count = 0
  private var pendingFrames: UInt64 = 0
  private var droppedFrames: UInt64 = 0
  private var enabled: Bool
  /// Frames refused while the consumer held the lock. Touched only on the
  /// producer's serial queue and folded into `droppedFrames` at the next
  /// successful acquisition, so the producer never waits to count a drop.
  private var deferredDrops: UInt64 = 0

  init(
    source: LiveAudioTapSource,
    capacityFrames: UInt64 = LiveAudioTapRing.defaultCapacityFrames,
    capacityChunks: Int = LiveAudioTapRing.defaultCapacityChunks,
    enabled: Bool = false
  ) {
    precondition(capacityFrames > 0 && capacityChunks > 0)
    self.source = source
    self.capacityFrames = capacityFrames
    self.capacityChunks = capacityChunks
    self.enabled = enabled
    slots = Array(repeating: nil, count: capacityChunks)
  }

  /// Off by default: a ring nobody subscribed to copies nothing.
  var isEnabled: Bool { lock.withLock { enabled } }

  /// Disabling discards pending chunks without counting them as dropped.
  func setEnabled(_ newValue: Bool) {
    lock.withLock {
      enabled = newValue
      if !newValue { clearLocked() }
    }
  }

  /// Total frames evicted or refused since the ring was created.
  var droppedFrameCount: UInt64 { lock.withLock { droppedFrames } }

  var pendingFrameCount: UInt64 { lock.withLock { pendingFrames } }

  /// Producer entry point. Call only after the media writer accepted `buffer`.
  func offer(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) {
    let frames = UInt64(buffer.frameLength)
    guard frames > 0 else { return }
    guard lock.try() else {
      deferredDrops &+= frames
      return
    }
    defer { lock.unlock() }
    guard enabled else {
      deferredDrops = 0
      return
    }
    droppedFrames &+= deferredDrops
    deferredDrops = 0
    guard frames <= capacityFrames, let copy = Self.copy(buffer) else {
      droppedFrames &+= frames
      return
    }
    while count > 0 && (count == capacityChunks || pendingFrames + frames > capacityFrames) {
      evictOldestLocked()
    }
    slots[(head + count) % capacityChunks] = LiveAudioTapChunk(
      source: source, hostTime: hostTime, buffer: copy)
    count += 1
    pendingFrames += frames
  }

  /// Returns every pending chunk, oldest first, and empties the ring.
  func readPending() -> [LiveAudioTapChunk] {
    lock.withLock {
      var chunks: [LiveAudioTapChunk] = []
      chunks.reserveCapacity(count)
      for index in 0..<count {
        if let chunk = slots[(head + index) % capacityChunks] { chunks.append(chunk) }
      }
      clearLocked()
      return chunks
    }
  }

  private func evictOldestLocked() {
    if let oldest = slots[head] {
      pendingFrames -= UInt64(oldest.frameCount)
      droppedFrames &+= UInt64(oldest.frameCount)
    }
    slots[head] = nil
    head = (head + 1) % capacityChunks
    count -= 1
  }

  private func clearLocked() {
    for index in 0..<count { slots[(head + index) % capacityChunks] = nil }
    head = 0
    count = 0
    pendingFrames = 0
  }

  private static func copy(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
    guard let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: source.frameLength)
    else { return nil }
    copy.frameLength = source.frameLength
    let sourceList = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
    let copyList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
    guard sourceList.count == copyList.count else { return nil }
    for index in 0..<sourceList.count {
      let from = sourceList[index]
      var into = copyList[index]
      guard let fromData = from.mData, let intoData = into.mData,
        from.mDataByteSize <= into.mDataByteSize
      else { return nil }
      memcpy(intoData, fromData, Int(from.mDataByteSize))
      into.mDataByteSize = from.mDataByteSize
      copyList[index] = into
    }
    return copy
  }
}

/// The live-STT tap for one recording controller: one bounded ring per capture
/// source. Default off; a consumer enables it and polls each ring. Nothing here
/// crosses UniFFI or alters the media writers.
final class LiveAudioTap: Sendable {
  let microphone: LiveAudioTapRing
  let systemAudio: LiveAudioTapRing

  init(
    capacityFrames: UInt64 = LiveAudioTapRing.defaultCapacityFrames,
    capacityChunks: Int = LiveAudioTapRing.defaultCapacityChunks
  ) {
    microphone = LiveAudioTapRing(
      source: .microphone, capacityFrames: capacityFrames, capacityChunks: capacityChunks)
    systemAudio = LiveAudioTapRing(
      source: .systemAudio, capacityFrames: capacityFrames, capacityChunks: capacityChunks)
  }

  func ring(for source: LiveAudioTapSource) -> LiveAudioTapRing {
    switch source {
    case .microphone: return microphone
    case .systemAudio: return systemAudio
    }
  }

  func setEnabled(_ enabled: Bool) {
    microphone.setEnabled(enabled)
    systemAudio.setEnabled(enabled)
  }

  func readPending(from source: LiveAudioTapSource) -> [LiveAudioTapChunk] {
    ring(for: source).readPending()
  }

  func droppedFrameCount(for source: LiveAudioTapSource) -> UInt64 {
    ring(for: source).droppedFrameCount
  }
}
