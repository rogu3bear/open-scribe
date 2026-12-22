import AVFoundation
import Foundation

/// A bounded decoder for the first audio track in a sound or movie file.
protocol AudioReading {
    var channels: Int { get }
    var duration: Double? { get }
    func read(_ count: Int) throws -> [Float]
}

private final class Decoder: AudioReading {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private var pending = [Float]()
    private var cursor = 0

    let channels: Int
    let duration: Double?

    init(_ url: URL, inspectStereo: Bool = false, rate: Int = 16_000) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw Problem("This file has no readable audio track.")
        }
        // Some containers report no length. Progress then has no total.
        let length = try? await track.load(.timeRange).duration.seconds
        duration = length.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if inspectStereo, let format = try await track.load(.formatDescriptions).first,
           format.audioStreamBasicDescription?.mChannelsPerFrame == 2 {
            channels = 2
        } else {
            channels = 1
        }
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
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

    // Only derived files are published. A playback upgrade never touches
    // the speech file, saved turns, names, personal notes or originals.
    static func render(_ meeting: Meeting, library: Library, listeningOnly: Bool = false, progress: Report = { _, _ in }) async throws -> (Meeting, SourceMap) {
        let source = library.file(meeting, meeting.source)
        let macURL = library.file(meeting, "mac.caf")
        let macOnly = meeting.source == "mac.caf"
        let recorded = meeting.source == "microphone.caf" || macOnly
        let hasMac = recorded && library.hasMacTrack(meeting)
        var primary, mac: (any AudioReading)?
        if meeting.recovered == true {
            if !macOnly { primary = try RecoveredAudio(source, mac: false) }
            if hasMac { mac = try RecoveredAudio(macURL, mac: true) }
        } else {
            if !macOnly { primary = try await Decoder(source, inspectStereo: !recorded, rate: recorded ? 48_000 : 16_000) }
            if hasMac { mac = try await Decoder(macURL, inspectStereo: true, rate: 48_000) }
        }
        let primaryChannels = primary?.channels ?? 1
        let speech = try listeningOnly ? nil : DerivedAudio(library.file(meeting, "playback.caf"), rate: 16_000, channels: 1)
        let listening = try listeningOnly && library.needsListeningMix(meeting)
            ? DerivedAudio(library.listeningMix(meeting), rate: 48_000, channels: hasMac ? 2 : 1) : nil
        var mixer = MeetingMix(automatic: meeting.automaticMix == true)
        var map = SourceMap()
        var duration = 0
        var total = primary?.duration
        if let mac { total = primary == nil ? mac.duration : total.flatMap { a in mac.duration.map { max(a, $0) } } }
        var blocks = 0
        while true {
            try Task.checkCancellation()
            if blocks.isMultiple(of: 600) { // Every 30 seconds of audio.
                let read = Double(duration) / 48_000
                progress("Reading audio · " + clockText(read) + (total.map { " of " + clockText($0.rounded()) } ?? ""),
                         total.map { read / $0 })
            }
            blocks += 1
            let frames = recorded ? MeetingMix.frames : 800
            let raw = try autoreleasepool { try primary?.read(frames * primaryChannels) ?? [] }
            let mono: [Float]
            if recorded {
                let other = try autoreleasepool { try mac?.read(frames * (mac?.channels ?? 1)) ?? [] }
                let (left, right) = try split(other, channels: mac?.channels ?? 1)
                let n = max(raw.count, left.count)
                if n == 0 { break }
                func padded(_ input: [Float]) -> [Float] {
                    input.count == n ? input : input + [Float](repeating: 0, count: n - input.count)
                }
                let output = mixer.process(mic: padded(raw), left: padded(left), right: padded(right))
                try listening?.write(output.left, output.right)
                mono = output.speech
                if hasMac { map.votes.append(output.vote) }
                duration += n
            } else {
                if raw.isEmpty { break }
                if primaryChannels == 2 {
                    let (left, right) = try split(raw, channels: 2)
                    map.votes.append(MeetingMix.vote(power(left[...]), power(right[...])))
                    mono = zip(left, right).map { ($0 + $1) * 0.5 }
                } else {
                    mono = raw
                }
                duration += mono.count * 3
            }
            try speech?.write(mono)
            map.peaks.append(mono.reduce(Float.zero) { max($0, abs($1)) })
        }
        guard duration > 0 else { throw Problem("No recorded audio was found.") }
        try Task.checkCancellation()
        if primaryChannels == 2 { map.finishStereoImport() }
        try listening?.publish()
        try speech?.publish()
        var prepared = meeting
        prepared.duration = Double(duration) / 48_000
        let step = max(1, (map.peaks.count + 799) / 800)
        prepared.levels = stride(from: 0, to: map.peaks.count, by: step).map {
            map.peaks[$0..<min(map.peaks.count, $0 + step)].max() ?? 0
        }
        return (prepared, map)
    }

    private static func split(_ samples: [Float], channels: Int) throws -> ([Float],[Float]) {
        guard channels == 2 else { return (samples, samples) }
        guard samples.count.isMultiple(of: 2) else { throw Problem("Incomplete stereo frame.") }
        let indices = stride(from: 0, to: samples.count, by: 2)
        return (indices.map { samples[$0] }, indices.map { samples[$0+1] })
    }
}

private final class DerivedAudio {
    let destination, temp: URL
    private let buffer: AVAudioPCMBuffer
    private var file: AVAudioFile?

    init(_ destination: URL, rate: Double, channels: AVAudioChannelCount) throws {
        self.destination = destination
        temp = destination.deletingLastPathComponent().appending(path: "render-\(UUID().uuidString).caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
        buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(MeetingMix.frames))!
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        if rate == 48_000 {
            settings[AVLinearPCMBitDepthKey] = 16
            settings[AVLinearPCMIsFloatKey] = false
        }
        file = try AVAudioFile(forWriting: temp, settings: settings)
    }

    deinit { try? FileManager.default.removeItem(at: temp) }

    func write(_ first: [Float], _ second: [Float]? = nil) throws {
        buffer.frameLength = AVAudioFrameCount(first.count)
        let channels = buffer.floatChannelData!
        first.withUnsafeBufferPointer { channels[0].update(from: $0.baseAddress!, count: $0.count) }
        if let second, buffer.format.channelCount == 2 {
            second.withUnsafeBufferPointer { channels[1].update(from: $0.baseAddress!, count: $0.count) }
        }
        try file?.write(from: buffer)
    }

    func publish() throws {
        file?.close()
        file = nil
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            guard try destination.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw Problem("The playback destination is unavailable.")
            }
            _ = try fm.replaceItemAt(destination, withItemAt: temp)
        } else {
            try fm.moveItem(at: temp, to: destination)
        }
    }
}
