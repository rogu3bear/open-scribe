import AVFoundation
import Foundation

/// A bounded decoder for the first audio track in a sound or movie file.
private final class Decoder {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private var pending = [Float]()
    private var cursor = 0

    let channels: Int

    init(_ url: URL, inspectStereo: Bool = false) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw Problem("This file has no readable audio track.")
        }
        if inspectStereo, let format = try await track.load(.formatDescriptions).first,
           format.audioStreamBasicDescription?.mChannelsPerFrame == 2 {
            channels = 2
        } else {
            channels = 1
        }
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw Problem("This recording cannot be decoded.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Problem("Could not open the audio.") }
    }

    func read(_ count: Int) throws -> [Float] {
        var result = [Float]()
        while result.count < count {
            if cursor == pending.count {
                guard let sample = output.copyNextSampleBuffer() else {
                    guard reader.status == .completed else { throw reader.error ?? Problem("Audio decoding stopped.") }
                    break
                }
                guard let data = sample.dataBuffer else { throw Problem("Missing audio samples.") }
                let size = CMBlockBufferGetDataLength(data)
                guard size > 0 && size % 4 == 0 else { throw Problem("Unexpected sample size.") }
                pending = Array(repeating: 0, count: size / 4)
                let status = pending.withUnsafeMutableBytes {
                    CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
                }
                guard status == noErr else { throw Problem("Could not read audio.") }
                cursor = 0
            }
            let n = min(count - result.count, pending.count - cursor)
            result.append(contentsOf: pending[cursor..<(cursor + n)])
            cursor += n
        }
        return result
    }
}

struct SourceMap: Sendable {
    // One vote per 50 ms. Ignore quiet background and overlapping sound.
    var votes = [Int8]()
    var peaks = [Float]()

    // Some word time ranges include the silence before the word. Look for
    // a quarter second of quiet followed by a clear onset in that range.
    func wordOnset(start: Double, end: Double) -> Double {
        guard end - start >= 0.5, !peaks.isEmpty else { return start }
        let first = max(0, Int(ceil(start * 20)))
        let limit = min(peaks.count, Int(end * 20))
        guard first < limit else { return start }
        var quiet = 0
        for i in first..<limit {
            if peaks[i] < 0.005 {
                quiet += 1
            } else if quiet >= 5 {
                return Double(i) / 20
            } else {
                quiet = 0
                if i - first >= 4 { break }
            }
        }
        return start
    }

    mutating func finishStereoImport() {
        // A stereo soundtrack is not necessarily two isolated speakers.
        // Require repeated, sustained activity on both sides.
        for side: Int8 in [-1, 1] {
            var run = 0, active = 0
            for vote in votes {
                run = vote == side ? run + 1 : 0
                if run >= 4 { active += 1 }
            }
            if active < 20 { votes.removeAll(); return }
        }
    }

    // Speech timestamps can precede a very short reply. Look just past
    // its end only for attribution, never to move a word boundary.
    func replySource(start from: Double, end to: Double) -> Int {
        guard to > from, to - from < 1, !votes.isEmpty else { return 0 }
        let start = max(0, Int(from * 20))
        let end = min(votes.count, Int(ceil((to + 0.4) * 20)))
        guard start < end else { return 0 }
        let active = votes[start..<end].filter { $0 != 0 }
        guard active.count >= 3, let first = active.first,
              active.allSatisfy({ $0 == first }) else { return 0 }
        return Int(first)
    }

    func dominant(start from: Double, end to: Double) -> Int {
        guard !votes.isEmpty, to > from else { return 0 }
        let start = max(0, Int(from * 20))
        let end = min(votes.count, Int(ceil(to * 20)))
        guard end > start else { return 0 }
        var left = 0, right = 0
        for vote in votes[start..<end] {
            if vote > 0 { left += 1 }
            if vote < 0 { right += 1 }
        }
        // A short word may be timed just before the sound. Bridge silence
        // only if both sides agree and neither contains a contrary vote.
        if left + right == 0, to - from < 1.5 {
            let before = votes[max(0, start - 12)..<start].filter { $0 != 0 }
            let after = votes[end..<min(votes.count, end + 12)].filter { $0 != 0 }
            if before.count >= 3, after.count >= 3, let side = before.first,
               before.allSatisfy({ $0 == side }), after.allSatisfy({ $0 == side }) { return Int(side) }
        }
        // Word times can include a leading pause. Count only decisive frames,
        // and avoid switching on a click or a single loud frame.
        let lead = max(left, right)
        guard lead >= 3, min(left, right) == 0 || lead * 2 > end - start else { return 0 }
        return left > right ? 1 : -1
    }
}

enum Audio {
    static func power(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        return sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
    }

    static func gains(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>, automatic: Bool)
        -> (mic: Float, mac: Float, vote: Int8) {
        let x = power(a), y = power(b)
        // Require a 12 dB lead for attribution. Duck only a much quieter
        // background track. Never discard a quiet solo source or equal speech.
        let vote: Int8 = max(x,y) < 0.005 ? 0 : x > 4*y ? 1 : y > 4*x ? -1 : 0
        guard automatic else { return (1, 1, vote) }
        return (y > max(0.003, 8*x) ? 0.1 : 1, x > max(0.003, 8*y) ? 0.1 : 1, vote)
    }

    static let rate = 16_000.0
    static func prepare(_ meeting: Meeting, library: Library) async throws -> Meeting {
        try await render(meeting, library: library).0
    }

    static func render(_ meeting: Meeting, library: Library) async throws -> (Meeting, SourceMap) {
        var map = SourceMap()
        let fm = FileManager.default
        let source = library.file(meeting, meeting.source)
        let macURL = library.file(meeting, "mac.caf")
        let hasMac = fm.fileExists(atPath: macURL.path)
        let primary = try await Decoder(source, inspectStereo: !hasMac && meeting.source.hasPrefix("original."))
        var mac: Decoder?
        if hasMac {
            mac = try await Decoder(macURL)
        }
        let temp = library.file(meeting, "render-\(UUID().uuidString).caf")
        defer { try? fm.removeItem(at: temp) }
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        var file: AVAudioFile? = try AVAudioFile(forWriting: temp, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
        var total = 0
        var peaks = [Float]()
        while true {
            try Task.checkCancellation()
            let raw = try autoreleasepool { try primary.read(16_000 * primary.channels) }
            let a, b: [Float]
            if primary.channels == 2 {
                guard raw.count.isMultiple(of: 2) else { throw Problem("Incomplete stereo frame.") }
                a = stride(from: 0, to: raw.count, by: 2).map { raw[$0] }
                b = stride(from: 1, to: raw.count, by: 2).map { raw[$0] }
            } else {
                a = raw
                b = try autoreleasepool { try mac?.read(16_000) ?? [] }
            }
            let length = max(a.count, b.count)
            if length == 0 { break }
            buffer.frameLength = AVAudioFrameCount(length)
            let out = buffer.floatChannelData![0]
            for start in stride(from: 0, to: length, by: 800) {
                let end = min(start + 800, length)
                let gains = gains(a[min(start,a.count)..<min(end,a.count)],
                                  b[min(start,b.count)..<min(end,b.count)], automatic: meeting.automaticMix == true)
                if mac != nil || primary.channels == 2 { map.votes.append(gains.vote) }
                var peak: Float = 0
                for i in start..<end {
                    let x = (i < a.count ? a[i] * gains.mic : 0) + (i < b.count ? b[i] * gains.mac : 0)
                    out[i] = x.isFinite ? min(1, max(-1, x / Float(primary.channels))) : 0
                    peak = max(peak, abs(out[i]))
                }
                peaks.append(peak)
            }
            try file?.write(from: buffer)
            total += length
        }
        file = nil
        map.peaks = peaks
        if primary.channels == 2 { map.finishStereoImport() }
        guard total > 0 else { throw Problem("No recorded audio was found.") }
        let target = library.file(meeting, "playback.caf")
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: temp)
        } else {
            try fm.moveItem(at: temp, to: target)
        }
        var prepared = meeting
        prepared.duration = Double(total) / rate
        let step = max(1, (peaks.count + 799) / 800)
        prepared.levels = stride(from: 0, to: peaks.count, by: step).map {
            peaks[$0..<min(peaks.count, $0 + step)].max() ?? 0
        }
        return (prepared, map)
    }
}
