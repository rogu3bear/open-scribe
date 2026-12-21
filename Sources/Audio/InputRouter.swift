import AVFoundation
import Accelerate

// Compare the same 50 ms at both mics. Amplitude protects audibility but
// does not increase a microphone's quality score.
struct SpeechQuality {
    let band: [Float]
    let score, voiced, power, echo: Float

    init(_ raw: [Float], clean: [Float]) {
        let energy = vDSP.sumOfSquares(clean)
        power = sqrt(energy / Float(clean.count))
        echo = max(0, 1 - energy / max(1e-10, vDSP.sumOfSquares(raw)))
        let clipped = Float(raw.count { abs($0) >= 0.985 }) / Float(raw.count)
        let differences = vDSP.subtract(clean.dropFirst(), clean.dropLast())
        // The second difference emphasizes persistent hiss even in strong
        // voiced syllables, without rewarding a higher input level.
        let curvature = vDSP.subtract(differences.dropFirst(), differences.dropLast())
        let noise = sqrt(vDSP.sumOfSquares(curvature) / max(1e-10, energy))
        band = Self.speechBand(clean)
        // Periodic energy in the voice pitch range, normalized independently
        // of volume. Don't promote a silent, echo-only or unvoiced candidate.
        voiced = Self.correlation(Array(band.prefix(280)), Array(band.dropFirst(20)))
        score = 0.5 * voiced - min(1, 1.6 * max(0, noise - 0.035)) - min(1, 12 * clipped) - 0.9 * echo
    }

    var speech: Bool { power > 0.0015 && voiced > 0.38 && echo < 0.86 }

    private static func speechBand(_ samples: [Float]) -> [Float] {
        var reduced = [Float](repeating: 0, count: samples.count / 6)
        let kernel = [Float](repeating: 1.0 / 6, count: 6)
        vDSP_desamp(samples, 6, kernel, &reduced, vDSP_Length(reduced.count), 6)
        return vDSP.add(-vDSP.mean(reduced), reduced)
    }

    // A fan can have a strong low fundamental. Look for periodic detail
    // above that hum before learning room tone or applying speech gain.
    static func hasVoicedDetail(_ samples: [Float]) -> Bool {
        guard samples.count == MeetingMix.frames else { return false }
        let band = speechBand(samples)
        let detail = vDSP.subtract(band.dropFirst(), band.dropLast())
        guard vDSP.sumOfSquares(detail) > 0.025 * vDSP.sumOfSquares(band) else { return false }
        return correlation(Array(detail.prefix(280)), Array(detail.dropFirst(20))) > 0.4
    }

    // A large relative loss matters only below the useful range of the
    // mixer's limited speech lift. Require a real, matching voice on both.
    func faded(comparedTo other: SpeechQuality) -> Bool {
        power < 0.004 && other.power > max(0.012, 8 * power)
    }

    func restores(_ faint: SpeechQuality) -> Bool {
        guard faint.faded(comparedTo: self), faint.power > 0.0001, faint.voiced > 0.5,
              faint.echo < 0.25, speech, echo < 0.25, score > -0.15 else { return false }
        return Self.correlation(Array(band[80..<320]), faint.band) > 0.82
    }

    func matches(_ other: SpeechQuality) -> Bool {
        guard speech, other.power > 0.001, other.echo < 0.95 else { return false }
        // Allow up to 10 ms acoustic/USB latency in either direction. Use
        // correlation only for evidence, never to move the recording clock.
        return Self.correlation(Array(band[80..<320]), other.band) > 0.68
    }

    private static func correlation(_ target: [Float], _ search: [Float]) -> Float {
        let energy = vDSP.sumOfSquares(target)
        guard energy > 1e-8 else { return 0 }
        var dots = [Float](repeating: 0, count: search.count - target.count + 1)
        vDSP_conv(search, 1, target, 1, &dots, 1, vDSP_Length(dots.count), vDSP_Length(target.count))
        var sum = vDSP.sumOfSquares(search.prefix(target.count))
        var best: Float = 0
        for i in dots.indices {
            if i > 0 {
                let old = search[i-1], new = search[i+target.count-1]
                sum += new * new - old * old
            }
            if sum > 1e-8 { best = max(best, abs(dots[i]) / sqrt(energy * sum)) }
        }
        return best
    }
}

// Confined to the same queue as both writers. Keep only an alignment window
// and a short Mac reference. No device-specific monitor files or voiceprints.
final class InputRouter: @unchecked Sendable {
    private static let size = MeetingMix.frames
    private struct Wave {
        let bluetooth: Bool
        var samples = [Float](repeating: 0, count: size)
        var first = size
        var end = 0
        var count = 0
        var present = [Bool](repeating: false, count: size)
    }
    private struct Window {
        var lanes = [String: Wave]()
        var mac: [Float]?
    }
    private final class Lane {
        let feed: MicrophoneFeed
        var last: Double
        var next: Int?
        var reference = EchoReference()
        var matches = 0
        var wins = 0
        var restores = 0
        var restoredAt = -1
        var avoidThrough = -1
        var matchedAt = -1000
        var clear = [(index: Int, samples: [Float])]()
        init(_ feed: MicrophoneFeed, now: Double) { self.feed = feed; last = now }
    }

    // Only fresh, simultaneous voice can confirm a quality handoff or
    // override the normal dwell time. A loss of buffers is handled separately.
    private struct Handoff {
        let previous: String
        let expires: Int
        var better = 0
        var worse = 0
        var checkedAt = -1
    }
    private var handoff: Handoff?

    let output: Track
    private let clock: @Sendable () -> Double
    private(set) var selected: String
    private var start: Double?
    private var lanes = [String: Lane]()
    private var pending = [Int: Window]()
    private var closedThrough = -1
    private var holdThrough = -1
    private var muted = Set<String>()
    private enum Silence { case none, headsetTail, protected }
    private var silence = Silence.none
    private var lastPrimary = -1
    private var connected = Set<String>()
    private var tail: Float?
    private var transitionGain: Float = 1
    var isMuted: Bool { muted.contains(selected) }

    init(output: Track, selected: String, clock: @escaping @Sendable () -> Double) {
        self.output = output
        self.selected = selected
        self.clock = clock
    }

    func begin(_ time: Double, selected: String) {
        self.selected = selected
        start = time
    }

    func attach(_ input: Microphones.Input) -> MicrophoneFeed {
        let id = input.id
        let feed = MicrophoneFeed(queue: output.queue, bluetooth: input.bluetooth) { [weak self] sender, sample in
            self?.receive(sample, from: sender, id: id)
        }
        lanes[id] = Lane(feed, now: clock())
        return feed
    }

    func detach(_ id: String) {
        lanes[id] = nil
        if id == selected || id == handoff?.previous { handoff = nil }
        // Already accepted samples predate removal. Keep them until drain,
        // including a partial final window if Stop follows the disconnect.
    }

    func stalled(_ id: String, at now: Double) -> Bool {
        guard let lane = lanes[id] else { return true }
        return now - lane.last >= 3
    }

    // Check the inventory once at the start of a headset stall, while the
    // first missing block is still in the 150 ms reorder window.
    func checkHeadset(at now: Double, since refresh: Double) -> Bool {
        guard let lane = lanes[selected], lane.feed.bluetooth else { return false }
        return refresh - lane.last < 0.075 && now - lane.last >= 0.075
    }

    func update(_ state: Set<String>, connected: Set<String>) {
        self.connected = connected
        if state != muted {
            muted = state
            handoff = nil
            for lane in lanes.values { lane.matches = 0; lane.wins = 0; lane.restores = 0; lane.clear.removeAll() }
        }
    }

    private func receive(_ sample: CMSampleBuffer, from sender: MicrophoneFeed, id: String) {
        guard let start, let lane = lanes[id], lane.feed === sender,
              sample.isValid, sample.numSamples > 0, sample.numSamples <= 48000,
              let description = sample.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: asbd),
              format.sampleRate == 48000, format.channelCount == 1, format.commonFormat == .pcmFormatFloat32
        else { return }
        let stamp = sample.presentationTimeStamp.seconds
        let now = clock()
        guard stamp.isFinite, stamp <= now + 0.5, stamp >= now - 2 else { return }
        let offset = Int(((stamp - start) * 48000).rounded())
        let position = lane.next.flatMap { abs(offset - $0) < 48 ? $0 : nil } ?? offset
        let end = position + sample.numSamples
        let first = max(0, position, lane.next ?? 0, (closedThrough + 1) * Self.size)
        guard end > first, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(end-first)) else { return }
        buffer.frameLength = buffer.frameCapacity
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: Int32(first-position),
                frameCount: Int32(end-first), into: buffer.mutableAudioBufferList) == noErr,
              let input = buffer.floatChannelData?[0] else { return }
        lane.last = now
        lane.next = end
        var cursor = first
        while cursor < end {
            let index = cursor / Self.size, begin = cursor % Self.size
            let n = min(end - cursor, Self.size - begin)
            var wave = pending[index]?.lanes[id] ?? Wave(bluetooth: sender.bluetooth)
            if !muted.contains(id) && !isMuted {
                let source = UnsafeBufferPointer(start: input.advanced(by: cursor - first), count: n)
                wave.samples[begin..<begin+n] = ArraySlice(source)
            }
            wave.first = min(wave.first, begin)
            wave.end = begin + n
            wave.count += n
            for j in begin..<begin+n { wave.present[j] = true }
            pending[index, default: Window()].lanes[id] = wave
            cursor += n
        }
        drain(at: now)
    }

    func reference(_ left: [Float], _ right: [Float], at position: Int) {
        guard start != nil else { return }
        var i = 0
        while i < left.count {
            let index = (position+i) / Self.size, offset = (position+i) % Self.size
            let count = min(left.count-i, Self.size-offset)
            if index > closedThrough {
                var mac = pending[index]?.mac ?? [Float](repeating: 0, count: Self.size)
                for j in 0..<count { mac[offset+j] = (left[i+j] + right[i+j]) * 0.5 }
                pending[index, default: Window()].mac = mac
            }
            i += count
        }
        drain(at: clock())
    }

    func drain(at now: Double, final: Bool = false) {
        guard let start else { return }
        // Wait 150 ms for out-of-order and differently sized callback batches.
        let limit = final ? (pending.keys.max() ?? closedThrough) : Int(((now-start-0.15)*20).rounded(.down)) - 1
        guard limit > closedThrough else { return }
        for index in pending.keys.sorted() where index <= limit {
            if let window = pending.removeValue(forKey: index) { choose(window, index: index) }
        }
        closedThrough = limit
    }

    func finish() {
        drain(at: clock(), final: true)
        start = nil
        output.mixer.awaitingMicrophone = nil
        lanes.removeAll()
        pending.removeAll()
    }

    private func review(_ quality: [String: SpeechQuality], at index: Int) -> String? {
        guard var check = handoff, index <= check.expires else { handoff = nil; return nil }
        guard let active = quality[selected], let old = quality[check.previous] else { return nil }
        if index != check.checkedAt + 1 {
            check.worse = 0
            if check.better < 8 { check.better = 0 }
        }
        check.checkedAt = index
        if check.better < 8, !active.faded(comparedTo: old),
           active.score > old.score + 0.12, active.matches(old) {
            check.better += 1
            if check.better == 8 { output.confirmChange() }
        } else if check.better < 8 {
            check.better = 0
        }
        if old.score > -0.15, !old.faded(comparedTo: active),
           old.score > active.score + 0.18, old.matches(active) {
            check.worse += 1
        } else {
            check.worse = 0
        }
        handoff = check
        return check.worse >= 4 ? check.previous : nil
    }

    // Reuse the existing reorder buffer when the new mic fades. A complete
    // run of matching voice can save the first faint syllable. Evaluate with
    // copies of the echo histories so future windows are still processed once.
    private func continuesFade(_ id: String, after index: Int) -> Bool {
        guard var first = lanes[selected]?.reference, var second = lanes[id]?.reference else { return false }
        for offset in 1...2 {
            guard let window = pending[index+offset], let a = window.lanes[selected], let b = window.lanes[id],
                  a.count == Self.size, b.count == Self.size else { return false }
            let mac = window.mac ?? [Float](repeating: 0, count: Self.size)
            let active = SpeechQuality(a.samples, clean: first.subtract(mic: a.samples, mac: mac, comparing: true))
            let other = SpeechQuality(b.samples, clean: second.subtract(mic: b.samples, mac: mac, comparing: true))
            if !other.restores(active) { return false }
        }
        return true
    }

    private func choose(_ window: Window, index: Int) {
        defer {
            output.mixer.awaitingMicrophone = lanes.values.compactMap { $0.clear.first?.index }.min()
        }
        let original = window.lanes[selected]
        let mac = window.mac ?? [Float](repeating: 0, count: Self.size)
        var quality = [String: SpeechQuality]()
        for (id, lane) in lanes where !muted.contains(id) {
            let wave = window.lanes[id]
            let raw = wave?.samples ?? [Float](repeating: 0, count: Self.size)
            let clean = lane.reference.subtract(mic: raw, mac: mac, comparing: true)
            if wave?.count == Self.size { quality[id] = SpeechQuality(raw, clean: clean) }
            if lane.clear.last?.index != index - 1 || quality[id]?.speech != true {
                lane.clear.removeAll()
            }
        }

        var best: (id: String, score: Float)?
        var reverting = false
        var fill: Wave?
        if let original {
            lastPrimary = index
            if vDSP.maximumMagnitude(original.samples) < 1e-7 {
                silence = silence == .none && original.bluetooth && original.count == Self.size
                    ? .headsetTail : .protected
            } else {
                silence = .none
            }
            for lane in lanes.values { lane.clear.removeAll() }
        }
        // One last zero buffer can precede a Bluetooth disconnect. Keep that
        // buffer silent. Only a mic matching the voice immediately beforehand
        // may cover subsequent loss, never a connected or muted headset.
        let lostHeadset = silence == .headsetTail && original == nil && !connected.contains(selected)
            && !pending.values.contains { $0.lanes[selected] != nil }
        if !isMuted && (silence == .none || lostHeadset) {
            if let rollback = review(quality, at: index) {
                best = (rollback, .infinity)
                reverting = true
            }
            for (id, lane) in lanes where id != selected && !reverting {
                guard let other = quality[id] else { lane.wins = 0; lane.restores = 0; continue }
                if index - lane.matchedAt > 60 { lane.matches = 0; lane.wins = 0 }
                if let active = quality[selected] {
                    guard !other.faded(comparedTo: active) else {
                        lane.wins = 0; lane.restores = 0
                        continue
                    }
                    if index > lane.avoidThrough, other.restores(active) {
                        lane.restores = index == lane.restoredAt + 1 ? lane.restores + 1 : 1
                        lane.restoredAt = index
                        let previous = handoff?.previous == id
                        if (previous && continuesFade(id, after: index)) ||
                            (lane.restores >= 4 && (previous || index > holdThrough)) {
                            best = (id, .infinity)
                            reverting = true
                            break
                        }
                    }
                    guard other.matches(active) else {
                        lane.wins = max(0, lane.wins-1)
                        if other.speech && active.speech { lane.matches = max(0, lane.matches-2) }
                        continue
                    }
                    lane.matches = min(16, lane.matches+1)
                    lane.matchedAt = index
                    guard index > lane.avoidThrough else { lane.wins = 0; continue }
                    lane.wins = other.score > active.score + 0.18 ? lane.wins+1 : max(0, lane.wins-2)
                    guard lane.wins >= 12, index > holdThrough else { continue }
                } else {
                    let trusted = lane.matches >= 6 && index - lane.matchedAt <= 60
                    if lostHeadset {
                        // Removal may detach the comparison lane with three
                        // final windows still waiting to drain.
                        guard trusted, lastPrimary - lane.matchedAt <= 4, connected.contains(id),
                              other.speech, other.score > 0, other.echo < 0.25 else { continue }
                    }
                    if let original {
                        // Preserve a good partial block. A late packet is not
                        // a reason to change the device for subsequent words.
                        if trusted, original.count < Self.size, other.score > -0.15,
                           other.echo < 0.55, other.power > 0.00001 {
                            fill = window.lanes[id]
                        }
                        continue
                    }
                    guard other.echo < 0.55, other.power > 0.00001 else { continue }
                    if pending[index+1]?.lanes[selected]?.count == Self.size {
                        // A single dropped callback with the original device
                        // already back in the lookahead needs no lasting switch.
                        if trusted { fill = window.lanes[id] }
                        continue
                    }
                    if !trusted {
                        // A driver may open but never send a packet. With no
                        // reference to compare against, only fail over after
                        // confirmed loss and several clear speech windows.
                        guard other.speech, other.score > 0, other.echo < 0.25,
                              let clear = window.lanes[id] else { lane.clear.removeAll(); continue }
                        lane.clear.append((index, clear.samples))
                        if lane.clear.count > 6 { lane.clear.removeFirst() }
                        guard lane.clear.count == 6,
                              index - lastPrimary > 60 || !connected.contains(selected) else { continue }
                    }
                }
                if other.score > (best?.score ?? -.infinity) { best = (id, other.score) }
            }
        }
        if let best {
            let old = selected
            handoff = nil
            if reverting {
                // A suspect input remains available for a hard loss. Do not
                // immediately promote it again on another burst of speech.
                lanes[old]?.avoidThrough = index + 160
            } else if original != nil {
                handoff = Handoff(previous: old, expires: index + 80)
            }
            if let evidence = lanes[best.id]?.clear, evidence.last?.index == index, original == nil {
                // Release just the confirmed run of consecutive clean speech.
                // Never overwrite a committed frame or replay the current one.
                for block in evidence.dropLast() where block.index > lastPrimary {
                    let frame = block.index * Self.size
                    if frame >= output.frames {
                        output.writeMono(block.samples, at: frame, covered: Self.size,
                                         bluetoothFrames: lanes[best.id]?.feed.bluetooth == true ? Self.size : 0)
                        tail = block.samples.last
                    }
                }
            }
            selected = best.id
            silence = .none
            holdThrough = index + 40
            lastPrimary = index
            for lane in lanes.values { lane.wins = 0; lane.restores = 0; lane.matches = 0; lane.clear.removeAll() }
            if original != nil {
                lanes[old]?.matches = 6
                lanes[old]?.matchedAt = index
            }
        }
        guard var chosen = window.lanes[selected] ?? fill else { return }
        if let fill, best == nil {
            for j in 0..<Self.size where !chosen.present[j] { chosen.samples[j] = fill.samples[j] }
            chosen.first = 0
            chosen.end = Self.size
        }
        let frame = index * Self.size + chosen.first
        var data = Array(chosen.samples[chosen.first..<chosen.end])
        if isMuted { data = [Float](repeating: 0, count: data.count) }
        if best != nil, let current = quality[selected], let original {
            let safe = 0.98 / max(0.001, vDSP.maximumMagnitude(data))
            transitionGain = min(safe, 2, max(0.5, Audio.power(original.samples[...]) / max(0.001, current.power)))
        }
        if best != nil || transitionGain != 1 {
            // Blend only simultaneous samples. A short ramp from the previous
            // endpoint covers a vanished device without replaying its speech.
            let contiguous = original == nil && abs((tail ?? 0)-data[0]) < 0.02
            let fade = best == nil || contiguous ? 0 : min(original == nil ? 96 : 480, data.count)
            let step = (1 - transitionGain) / 12_000
            for i in data.indices {
                let fresh = min(1, max(-1, data[i] * transitionGain))
                if i < fade {
                    let previous = original?.samples[i] ?? (frame == output.frames ? tail ?? 0 : 0)
                    let weight = Float(i+1) / Float(fade)
                    data[i] = previous + weight * (fresh-previous)
                } else { data[i] = fresh }
                transitionGain += step
            }
            if abs(transitionGain - 1) < 0.005 { transitionGain = 1 }
        }
        tail = data.last
        let covered = fill != nil && best == nil ? Self.size - (original?.count ?? 0)
            : best != nil && original == nil ? chosen.count : 0
        let holes = fill == nil ? data.count - chosen.count : 0
        // Credit the selected source for the fade, and the spare only for
        // the holes it supplied. Merely opening a headset earns no frames.
        var bluetooth = chosen.bluetooth ? chosen.count : 0
        if best == nil, original != nil, fill?.bluetooth == true { bluetooth += covered }
        output.writeMono(data, at: frame, covered: covered, missing: holes, switched: best != nil,
                         reverted: reverting, bluetoothFrames: bluetooth)
    }
}
