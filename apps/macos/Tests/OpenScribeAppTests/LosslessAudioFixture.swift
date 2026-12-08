import AVFoundation
import XCTest

/// Writes a 48 kHz, 16-bit Apple Lossless file and closes it before the test imports it.
func writeLosslessAudio(
  to url: URL, frames: AVAudioFrameCount, channels: Int,
  sample: (_ channel: Int, _ frame: Int) -> Float
) throws {
  let file = try AVAudioFile(
    forWriting: url,
    settings: [
      AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: 48_000.0,
      AVNumberOfChannelsKey: channels, AVEncoderBitDepthHintKey: 16,
    ])
  let buffer = try XCTUnwrap(
    AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
  buffer.frameLength = frames
  let samples = try XCTUnwrap(buffer.floatChannelData)
  for channel in 0..<channels {
    for frame in 0..<Int(frames) { samples[channel][frame] = sample(channel, frame) }
  }
  try file.write(from: buffer)
}

/// The second half sounds different, so a playback assertion can detect a seek.
func writeTwoHalvesAudio(
  to url: URL, frames: AVAudioFrameCount = 48_000, channels: Int = 1
) throws {
  try writeLosslessAudio(to: url, frames: frames, channels: channels) { _, frame in
    frame < Int(frames) / 2 ? 0.25 : -0.5
  }
}
