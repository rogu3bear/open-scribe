@preconcurrency import AVFoundation
import Foundation
import os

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
/// successful media write. It never waits on the ring lock, never touches the
/// media writer, and allocates at most one bounded copy per call. When the ring
/// is full it evicts the oldest chunks and counts their frames as dropped; a
/// chunk refused because a consumer held the lock is counted the same way.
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
  /// Frames refused because a consumer held `lock` at offer time. The producer
  /// records the refusal here instead of waiting; the only other holder is the
  /// constant-time fold under `lock`, which never waits either, so a refused
  /// chunk is visible in `droppedFrameCount` without a later offer.
  private let deferredDrops = OSAllocatedUnfairLock<UInt64>(initialState: 0)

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

  /// Disabling discards pending chunks without counting them as dropped. The
  /// dropped count is cumulative for the ring's life: it survives the ring
  /// being switched off and on again.
  func setEnabled(_ newValue: Bool) {
    lock.withLock {
      foldDeferredDropsLocked()
      enabled = newValue
      if !newValue { clearLocked() }
    }
  }

  /// Total frames evicted or refused since the ring was created, including
  /// refusals the producer could only note while a consumer held the lock.
  var droppedFrameCount: UInt64 {
    lock.withLock {
      foldDeferredDropsLocked()
      return droppedFrames
    }
  }

  var pendingFrameCount: UInt64 { lock.withLock { pendingFrames } }

  /// Test support: runs `body` while holding the ring lock, exactly as a
  /// consumer read does, so a concurrent `offer` is refused rather than waited
  /// for. `body` must not touch the ring.
  func holdingLock<T>(_ body: () throws -> T) rethrows -> T {
    try lock.withLock(body)
  }

  /// Producer entry point. Call only after the media writer accepted `buffer`.
  func offer(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) {
    let frames = UInt64(buffer.frameLength)
    guard frames > 0 else { return }
    guard lock.try() else {
      deferredDrops.withLock { $0 &+= frames }
      return
    }
    defer { lock.unlock() }
    foldDeferredDropsLocked()
    guard enabled else { return }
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
      foldDeferredDropsLocked()
      var chunks: [LiveAudioTapChunk] = []
      chunks.reserveCapacity(count)
      for index in 0..<count {
        if let chunk = slots[(head + index) % capacityChunks] { chunks.append(chunk) }
      }
      clearLocked()
      return chunks
    }
  }

  /// Moves refused frames into the dropped count. A refusal while the ring was
  /// off would have copied nothing, so it is forgotten rather than counted. If
  /// the producer is mid-refusal the fold is skipped, never waited for; the
  /// frames stay deferred for the next fold.
  private func foldDeferredDropsLocked() {
    let refused = deferredDrops.withLockIfAvailable { state -> UInt64 in
      let refused = state
      state = 0
      return refused
    }
    guard let refused, enabled else { return }
    droppedFrames &+= refused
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
