import Accelerate
import Foundation

// Learn the steady part of quiet microphone audio in frequency bands.
// One profile per mix. Loud speech cannot raise the estimated noise floor.
struct RoomNoise {
    private static let size = 4096
    private static let padding = (size - MeetingMix.frames) / 2
    private static let taper: [Float] = (0..<padding).map {
        let x = Float($0) * .pi / Float(padding)
        return 0.5 - 0.5 * cos(x)
    }
    // About 94 Hz per band at low frequencies. Group more bins higher up
    // so random peaks in hiss don't emerge as individual musical tones.
    private static let bands: [Range<Int>] = {
        var bands = [Range<Int>]()
        var start = 0
        while start < size {
            let end = min(size, start + max(16, start / 6))
            bands.append(start..<end)
            start = end
        }
        return bands
    }()
    private let forward = vDSP.DCT(count: size, transformType: .II)!
    private let inverse = vDSP.DCT(count: size, transformType: .III)!
    private var floor = [Float](repeating: 0, count: bands.count)
    private var gains = [Float](repeating: 1, count: bands.count)
    private var lowest: Float = 0
    private var highest: Float = 0
    private var observations = 0
    private var silentBlocks = 0
    private var history = [Float]()
    private var last: Float = 0
    private(set) var voiced = false

    // Require a run of similar levels before learning a profile. A quiet
    // opening sentence or gaps between syllables aren't room tone.
    private static let warmup = 10

    mutating func reduce(_ mic: [Float]) -> [Float] {
        let rms = Audio.power(mic[...])
        // A missing or muted block carries no information about the room.
        // Keep a settled profile across brief holes, but never carry samples
        // or the crossfade endpoint through silence.
        if rms < 1e-7 {
            silentBlocks += 1
            if observations < Self.warmup || silentBlocks >= Self.warmup { observations = 0 }
            history.removeAll(keepingCapacity: true)
            last = 0
            voiced = false
            return mic
        }
        silentBlocks = 0
        voiced = SpeechQuality.hasVoicedDetail(mic)
        // Ease out above 0.02 RMS. Crossing the upper limit should already
        // sound cleanly bypassed, even for a louder, fluctuating room.
        let strength = min(1, max(0, (0.04 - rms) / 0.02))
        let learn = !voiced && strength > 0 && mic.count == MeetingMix.frames
        if observations == 0 && !learn { return mic }
        if observations < Self.warmup || (learn && rms < lowest * 0.3) {
            if observations == 0 || !learn || rms > 1.65 * lowest || rms * 1.65 < highest {
                observations = 0
                lowest = rms
                highest = rms
                history.removeAll(keepingCapacity: true)
                gains = [Float](repeating: 1, count: gains.count)
            }
            guard learn else { return mic }
            lowest = min(lowest, rms)
            highest = max(highest, rms)
        }

        // Taper the preceding audio and mirror the far edge. No lookahead
        // or added delay, even on the last partial block.
        let offset = Self.padding
        var frame = [Float](repeating: 0, count: Self.size)
        frame[offset..<offset+mic.count] = mic[...]
        for i in history.indices { frame[i] = history[i] * Self.taper[i] }
        for i in 0..<min(offset, mic.count) {
            frame[offset+mic.count+i] = mic[mic.count-1-i] * Self.taper[offset-1-i]
        }
        let spectrum = forward.transform(frame)
        history = Array(mic.suffix(offset))
        if learn { observations += 1 }
        var filtered = spectrum
        var prior = spectrum
        for (i, band) in Self.bands.enumerated() {
            let energy = vDSP.sumOfSquares(spectrum[band])
            if learn {
                // Start with a short average, then follow a quieter room
                // quickly and a louder one slowly. Ignore brief rises.
                let warming = observations <= Self.warmup
                let rate: Float = warming ? 1 / Float(observations) : energy < floor[i] ? 0.12 : 0.025
                let observed = warming ? energy : min(energy, 3 * floor[i])
                floor[i] += rate * (observed - floor[i])
            }
            guard observations >= Self.warmup else { continue }
            let target = 1 - strength * min(0.9, 1.55 * floor[i] / max(1e-12, energy))
            let old = gains[i]
            gains[i] = max(target, old * 0.25)
            for bin in band {
                prior[bin] *= old
                filtered[bin] *= gains[i]
            }
        }
        guard observations >= Self.warmup else { last = mic.last!; return mic }
        let previous = inverse.transform(prior)
        let current = inverse.transform(filtered)
        let scale = 2 / Float(Self.size)
        let correction = last - previous[offset-1] * scale
        // Crossfade the two frequency responses over the first 5 ms, using
        // the same input samples so a gain change never replays an onset.
        let output = mic.indices.map { i in
            let j = offset + i
            let blend = min(1, Float(i) / 240)
            return (previous[j] + blend * (current[j] - previous[j])) * scale + correction * (1 - blend)
        }
        last = output.last!
        return output
    }
}
