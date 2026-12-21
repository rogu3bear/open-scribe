import Accelerate
import Foundation

// Both capture paths consume one 50 ms window at a time, on the 48 kHz clock.
// The listening mix keeps both Mac channels. Only the analyzer needs 16 kHz mono.
struct MeetingMix {
    static let frames = 2400
    private var microphone: Float = 1
    private var computer: Float = 1
    private var headroom: Float = 1
    private var hold = 0
    private var echo = EchoReference()
    private var room = RoomNoise()
    private var filter = SpeechFilter()
    let automatic: Bool

    struct Output {
        let left, right, speech: [Float]
        let vote: Int8
    }

    static func vote(_ mic: Float, _ mac: Float) -> Int8 {
        max(mic, mac) < 0.005 ? 0 : mic > 4*mac ? 1 : mac > 4*mic ? -1 : 0
    }

    // Lift quiet speech by at most 12 dB. Leave a quiet room alone.
    private static func lift(_ power: Float) -> Float {
        let activity = min(1, max(0, (power - 0.0015) / 0.003))
        return 1 + activity * min(3, max(0, 0.055 / max(0.001, power) - 1))
    }

    mutating func process(mic: [Float], left: [Float], right: [Float]) -> Output {
        let count = mic.count
        precondition(count > 0 && count <= Self.frames && left.count == count && right.count == count)
        let mac = zip(left, right).map { ($0 + $1) * 0.5 }
        let clean = automatic ? room.reduce(echo.subtract(mic: mic, mac: mac)) : mic
        let x = Audio.power(clean[...]), y = Audio.power(mac[...])
        var micTarget: Float = 1, macTarget: Float = 1
        if automatic {
            micTarget = Self.lift(x)
            macTarget = Self.lift(y)
            // Hold speech gain through short gaps and word endings. Don't
            // boost steady room tone, or duck a reply because the Mac is loud.
            if x >= 0.003 {
                hold = 4
            } else if hold > 0 {
                hold -= 1
                micTarget = max(micTarget, microphone)
            }
        }
        let dm = (micTarget - microphone) * (micTarget < microphone ? 0.65 : 0.55) / Float(count)
        let dc = (macTarget - computer) * (macTarget < computer ? 1 : 0.38) / Float(count)
        var l = left, r = right
        for i in 0..<count {
            microphone += dm
            computer += dc
            let voice = clean[i] * microphone
            l[i] = voice + left[i] * computer
            r[i] = voice + right[i] * computer
        }
        // Link the channels. Anticipate peaks, then release over roughly
        // 200 ms. A soft knee covers a transient at the very start of a block.
        let peak = max(vDSP.maximumMagnitude(l), vDSP.maximumMagnitude(r))
        let limit = min(1, 0.88 / max(0.001, peak))
        let target = min(limit, headroom + 0.22 * (1 - headroom))
        let ramp = max(1, target < headroom ? min(240, count) : count)
        let step = (target - headroom) / Float(ramp)
        var mono = mac
        for i in 0..<count {
            if i < ramp { headroom += step }
            l[i] = Self.ceiling(l[i] * headroom)
            r[i] = Self.ceiling(r[i] * headroom)
            mono[i] = (l[i] + r[i]) * 0.5
        }
        headroom = target
        return Output(left: l, right: r, speech: filter.decimate(mono), vote: Self.vote(x,y))
    }

    private static func ceiling(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        let amount = abs(value)
        guard amount > 0.88 else { return value }
        return copysign(0.88 + 0.08 * tanh((amount - 0.88) / 0.08), value)
    }
}

// Search the last 200 ms of speaker output for a matching microphone
// waveform. Correlation is normalized at each lag, independent of gain.
struct EchoReference {
    private var history = [Float](repeating: 0, count: 9600)

    private func reduce(_ samples: [Float]) -> [Float] {
        var result = [Float](repeating: 0, count: samples.count / 6)
        let average = [Float](repeating: 1.0 / 6, count: 6)
        vDSP_desamp(samples, 6, average, &result, vDSP_Length(result.count), 6)
        return result
    }

    mutating func subtract(mic: [Float], mac: [Float], comparing: Bool = false) -> [Float] {
        let raw = history + mac
        defer { history = Array(raw.suffix(history.count)) }
        guard mic.count >= 960, vDSP.maximumMagnitude(mic) > 0.001,
              vDSP.maximumMagnitude(raw) > 0.002 else { return mic }
        let input = reduce(mic)
        let reference = reduce(raw)
        let energy = vDSP.sumOfSquares(input)
        guard energy > 0.00001 else { return mic }
        var dots = [Float](repeating: 0, count: history.count / 6 + 1)
        vDSP_conv(reference, 1, input, 1, &dots, 1, vDSP_Length(dots.count), vDSP_Length(input.count))
        var sum = vDSP.sumOfSquares(reference.prefix(input.count))
        var best: Float = 0
        var start = 0
        for i in dots.indices {
            if i > 0 {
                let old = reference[i-1], new = reference[i+input.count-1]
                sum += new * new - old * old
            }
            guard sum > (comparing ? 0.00001 : max(energy * 0.4, 0.0005)) else { continue }
            let confidence = abs(dots[i]) / sqrt(sum * energy)
            if confidence > best { best = confidence; start = i * 6 }
        }
        guard best > 0.42 else { return mic }

        // Refine to a single 48 kHz sample. Subtract only the component
        // projected onto the reference, leaving unrelated speech in place.
        let micEnergy = vDSP.sumOfSquares(mic)
        var gain: Float = 0
        var position = 0
        best = 0
        for i in max(0,start-5)...min(history.count,start+5) {
            let chunk = raw[i..<(i + mic.count)]
            let power = vDSP.sumOfSquares(chunk)
            guard power > 0.001, comparing || power >= 0.5 * micEnergy else { continue }
            let dot = vDSP.dot(mic, chunk)
            let score = abs(dot) / sqrt(power * micEnergy)
            if score > best {
                best = score
                position = i
                gain = comparing ? dot / power : min(1, max(-1, dot / power))
            }
        }
        guard best > 0.60 else { return mic }
        let amount = gain * min(1, (best - 0.60) / 0.25)
        return mic.indices.map { mic[$0] - raw[position + $0] * amount }
    }
}

private struct SpeechFilter {
    // Windowed sinc, 7 kHz cutoff. Retain history across boundaries so
    // treble does not fold back into the recognizer's speech band.
    private static let coefficients: [Float] = {
        let values = (-48...48).map { index -> Double in
            let x = Double(index) * .pi
            let sinc = index == 0 ? 7.0/24 : sin(x * 7/24) / x
            return sinc * (0.5 + 0.5 * cos(x/48))
        }
        let total = values.reduce(0,+)
        return values.map { Float($0 / total) }
    }()
    private var previous = [Float](repeating: 0, count: coefficients.count - 1)

    mutating func decimate(_ samples: [Float]) -> [Float] {
        let data = previous + samples
        var result = [Float](repeating: 0, count: (samples.count + 2) / 3)
        vDSP_desamp(data, 3, Self.coefficients, &result, vDSP_Length(result.count), vDSP_Length(Self.coefficients.count))
        previous = Array(data.suffix(previous.count))
        return result
    }
}
