@preconcurrency import AVFoundation
import Darwin
import Foundation

enum ManagedCAFWriterError: Error, Equatable {
  case unsupportedAuthorization
  case pathAlreadyExists
  case bufferAllocationFailed
  case mediaAttributesUnavailable
  case conversionFailed
  case alreadySealed
  case storagePressure
}

private final class SingleBufferConverterInput: @unchecked Sendable {
  private let buffer: AVAudioPCMBuffer
  private var supplied = false

  init(buffer: AVAudioPCMBuffer) {
    self.buffer = buffer
  }

  func next(_ inputStatus: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
    guard !supplied else {
      inputStatus.pointee = .noDataNow
      return nil
    }
    supplied = true
    inputStatus.pointee = .haveData
    return buffer
  }
}

/// Swift-owned source-media writer. Audio buffers stay on the dedicated Swift
/// writer queue and never cross UniFFI; Rust receives only coarse durable
/// boundary receipts.
protocol CapturedAudioWriting: AnyObject, Sendable {
  func synchronizePendingAudio() throws
  func writeCapturedBuffer(_ input: AVAudioPCMBuffer) throws -> AVAudioFrameCount
  func writeCapturedBuffer(_ input: AVAudioPCMBuffer, hostTime: UInt64) throws -> AVAudioFrameCount
  func firstSampleReceipt(hostTime: UInt64, frameCount: UInt64) throws
    -> NativeFirstSampleReceipt
}

extension CapturedAudioWriting {
  func writeCapturedBuffer(_ input: AVAudioPCMBuffer, hostTime: UInt64) throws -> AVAudioFrameCount {
    try writeCapturedBuffer(input)
  }
}

final class ManagedCAFWriter: CapturedAudioWriting, @unchecked Sendable {
  let authorization: NativeMediaOpenAuthorization

  private var file: AVAudioFile?
  private let fileURL: URL
  private var converters: [String: AVAudioConverter] = [:]
  private var finalSampleCount: UInt64 = 0
  private(set) var synchronizedFrameCount: UInt64 = 0
  private var sealedFinalSampleHostTime: UInt64?
  private var sealedReceipt: NativeSealSegmentReceipt?

  init(authorization: NativeMediaOpenAuthorization) throws {
    guard authorization.writerGeneration > 0,
      authorization.channels == 1 || authorization.channels == 2,
      authorization.sampleRateHz == NativeCapturePolicy.current.sampleRateHz
    else {
      throw ManagedCAFWriterError.unsupportedAuthorization
    }

    self.authorization = authorization
    fileURL = URL(fileURLWithPath: authorization.absolutePath, isDirectory: false)
    let descriptor = Darwin.open(
      fileURL.path,
      O_WRONLY | O_CREAT | O_EXCL,
      S_IRUSR | S_IWUSR
    )
    guard descriptor >= 0 else {
      if errno == EEXIST {
        throw ManagedCAFWriterError.pathAlreadyExists
      }
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    Darwin.close(descriptor)

    let settings: [String: Any] = [
      AVFormatIDKey: kAudioFormatLinearPCM,
      AVSampleRateKey: Double(authorization.sampleRateHz),
      AVNumberOfChannelsKey: Int(authorization.channels),
      AVLinearPCMBitDepthKey: 16,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsBigEndianKey: false,
      AVLinearPCMIsNonInterleaved: true,
    ]
    file = try AVAudioFile(
      forWriting: fileURL,
      settings: settings,
      commonFormat: .pcmFormatInt16,
      interleaved: false
    )
  }

  func writeDeterministicFrames(_ frameCount: AVAudioFrameCount) throws {
    guard let file else { throw ManagedCAFWriterError.alreadySealed }
    guard frameCount > 0,
      let buffer = AVAudioPCMBuffer(
        pcmFormat: file.processingFormat,
        frameCapacity: frameCount
      ),
      let samples = buffer.int16ChannelData
    else {
      throw ManagedCAFWriterError.bufferAllocationFailed
    }

    buffer.frameLength = frameCount
    for index in 0..<Int(frameCount) {
      let phase = Int16(index % 256)
      for channel in 0..<Int(authorization.channels) {
        samples[channel][index] = (phase - 128) * 128
      }
    }
    try append(buffer, to: file)
  }

  @discardableResult
  func writeCapturedBuffer(_ input: AVAudioPCMBuffer) throws -> AVAudioFrameCount {
    guard let file else { throw ManagedCAFWriterError.alreadySealed }
    guard input.frameLength > 0 else { return 0 }
    let output: AVAudioPCMBuffer
    if input.format == file.processingFormat {
      output = input
    } else {
      let key = "\(input.format)-to-\(file.processingFormat)"
      let converter: AVAudioConverter
      if let existing = converters[key] {
        converter = existing
      } else if let created = AVAudioConverter(from: input.format, to: file.processingFormat) {
        converters[key] = created
        converter = created
      } else {
        throw ManagedCAFWriterError.conversionFailed
      }
      let ratio = file.processingFormat.sampleRate / input.format.sampleRate
      let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 1
      guard
        let converted = AVAudioPCMBuffer(
          pcmFormat: file.processingFormat,
          frameCapacity: capacity
        )
      else {
        throw ManagedCAFWriterError.bufferAllocationFailed
      }
      let provider = SingleBufferConverterInput(buffer: input)
      var conversionError: NSError?
      let status = converter.convert(to: converted, error: &conversionError) { _, inputStatus in
        provider.next(inputStatus)
      }
      guard status == .haveData || status == .inputRanDry, conversionError == nil else {
        throw conversionError ?? ManagedCAFWriterError.conversionFailed
      }
      output = converted
    }
    guard output.frameLength > 0 else {
      throw ManagedCAFWriterError.conversionFailed
    }
    try append(output, to: file)
    return output.frameLength
  }

  private func append(_ buffer: AVAudioPCMBuffer, to file: AVAudioFile) throws {
    try file.write(from: buffer)
    finalSampleCount += UInt64(buffer.frameLength)
    // Small capture callbacks often share a filesystem page. Flush the first
    // buffer immediately, then at least once per quarter second of audio.
    // Receipt and seal boundaries also flush any trailing frames.
    let checkpointFrames = UInt64(authorization.sampleRateHz) / 4
    if synchronizedFrameCount == 0 || finalSampleCount - synchronizedFrameCount >= checkpointFrames {
      try synchronize()
    }
  }

  func receipt() throws -> NativeMediaOpenReceipt {
    guard file != nil else { throw ManagedCAFWriterError.alreadySealed }
    return NativeMediaOpenReceipt(
      sessionId: authorization.sessionId,
      trackId: authorization.trackId,
      segmentId: authorization.segmentId,
      openToken: authorization.openToken,
      writerGeneration: authorization.writerGeneration,
      relativePath: authorization.relativePath,
      channels: authorization.channels,
      initialByteLength: try currentByteLength()
    )
  }

  func synchronizePendingAudio() throws {
    if synchronizedFrameCount < finalSampleCount { try synchronize() }
  }

  func firstSampleReceipt(hostTime: UInt64, frameCount: UInt64) throws
    -> NativeFirstSampleReceipt
  {
    guard file != nil else { throw ManagedCAFWriterError.alreadySealed }
    try synchronizePendingAudio()
    return NativeFirstSampleReceipt(
      sessionId: authorization.sessionId,
      trackId: authorization.trackId,
      segmentId: authorization.segmentId,
      openToken: authorization.openToken,
      writerGeneration: authorization.writerGeneration,
      relativePath: authorization.relativePath,
      firstSampleHostTime: hostTime,
      firstSampleFrameCount: frameCount,
      observedByteLength: try currentByteLength()
    )
  }

  /// Closes the AVAudioFile before returning one coarse, immutable boundary
  /// receipt. Rust independently reopens and digests the managed file.
  func sealSegmentReceipt(finalSampleHostTime: UInt64) throws -> NativeSealSegmentReceipt {
    if let sealedFinalSampleHostTime {
      guard sealedFinalSampleHostTime == finalSampleHostTime else {
        throw ManagedCAFWriterError.alreadySealed
      }
      if let sealedReceipt { return sealedReceipt }
    } else {
      guard file != nil else { throw ManagedCAFWriterError.alreadySealed }
      sealedFinalSampleHostTime = finalSampleHostTime
      file = nil
    }
    try synchronize()
    let receipt = NativeSealSegmentReceipt(
      sessionId: authorization.sessionId,
      trackId: authorization.trackId,
      segmentId: authorization.segmentId,
      openToken: authorization.openToken,
      writerGeneration: authorization.writerGeneration,
      relativePath: authorization.relativePath,
      finalSampleHostTime: finalSampleHostTime,
      finalSampleCount: finalSampleCount,
      finalByteLength: try currentByteLength()
    )
    sealedReceipt = receipt
    return receipt
  }

  private func currentByteLength() throws -> UInt64 {
    let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
    guard let byteLength = attributes[.size] as? NSNumber else {
      throw ManagedCAFWriterError.mediaAttributesUnavailable
    }
    return byteLength.uint64Value
  }

  private func synchronize() throws {
    let handle = try FileHandle(forUpdating: fileURL)
    try handle.synchronize()
    try handle.close()
    synchronizedFrameCount = finalSampleCount
  }
}
