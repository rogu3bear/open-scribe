import AVFoundation
import Accelerate

// Compare the same 50 ms of sound at both mics. Amplitude is only an
// activity threshold. Clipping, broadband noise, periodicity and leakage
// from the Mac determine whether an alternative sounds clearer.
private struct SpeechQuality {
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
        var reduced = [Float](repeating: 0, count: clean.count / 6)
        let kernel = [Float](repeating: 1.0 / 6, count: 6)
        vDSP_desamp(clean, 6, kernel, &reduced, vDSP_Length(reduced.count), 6)
        band = vDSP.add(-vDSP.mean(reduced), reduced)
        // Periodic energy in the voice pitch range, normalized independently
        // of volume. Don't promote a silent, echo-only or unvoiced candidate.
        voiced = Self.correlation(Array(band.prefix(280)), Array(band.dropFirst(20)))
        score = 0.5 * voiced - min(1, 1.6 * max(0, noise - 0.035)) - min(1, 12 * clipped) - 0.9 * echo
    }

    var speech: Bool { power > 0.0015 && voiced > 0.38 && echo < 0.86 }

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
        var matchedAt = -1000
        var clear = [(index: Int, samples: [Float])]()
        init(_ feed: MicrophoneFeed, now: Double) { self.feed = feed; last = now }
    }

    let output: Track
    private let clock: @Sendable () -> Double
    private(set) var selected: String
    private var start: Double?
    private var lanes = [String: Lane]()
    private var pending = [Int: Window]()
    private var closedThrough = -1
    private var holdThrough = -1
    private var muted = Set<String>()
    private var digitalSilence = false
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

    func attach(_ id: String) -> MicrophoneFeed {
        let feed = MicrophoneFeed(queue: output.queue) { [weak self] sender, sample in
            self?.receive(sample, from: sender, id: id)
        }
        lanes[id] = Lane(feed, now: clock())
        return feed
    }

    func detach(_ id: String) {
        lanes[id] = nil
        // Already accepted samples predate removal. Keep them until drain,
        // including a partial final window if Stop follows the disconnect.
    }

    func stalled(_ id: String, at now: Double) -> Bool {
        guard let lane = lanes[id] else { return true }
        return now - lane.last >= 3
    }

    func update(_ state: Set<String>, connected: Set<String>) {
        self.connected = connected
        if state != muted {
            muted = state
            for lane in lanes.values { lane.matches = 0; lane.wins = 0; lane.clear.removeAll() }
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
            var wave = pending[index]?.lanes[id] ?? Wave()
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
        var fill: Wave?
        if let original {
            lastPrimary = index
            digitalSilence = vDSP.maximumMagnitude(original.samples) < 1e-7
            for lane in lanes.values { lane.clear.removeAll() }
        }
        if !isMuted && !digitalSilence {
            for (id, lane) in lanes where id != selected {
                guard let other = quality[id] else { lane.wins = 0; continue }
                if index - lane.matchedAt > 60 { lane.matches = 0; lane.wins = 0 }
                if let active = quality[selected] {
                    guard other.matches(active) else {
                        lane.wins = max(0, lane.wins-1)
                        if other.speech && active.speech { lane.matches = max(0, lane.matches-2) }
                        continue
                    }
                    lane.matches = min(16, lane.matches+1)
                    lane.matchedAt = index
                    lane.wins = other.score > active.score + 0.18 ? lane.wins+1 : max(0, lane.wins-2)
                    guard lane.wins >= 12, index > holdThrough else { continue }
                } else {
                    let trusted = lane.matches >= 6 && index - lane.matchedAt <= 60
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
            if let evidence = lanes[best.id]?.clear, evidence.last?.index == index, original == nil {
                // Release just the confirmed run of consecutive clean speech.
                // Never overwrite a committed frame or replay the current one.
                for block in evidence.dropLast() where block.index > lastPrimary {
                    let frame = block.index * Self.size
                    if frame >= output.frames {
                        output.writeMono(block.samples, at: frame)
                        tail = block.samples.last
                    }
                }
            }
            selected = best.id
            holdThrough = index + 40
            lastPrimary = index
            for lane in lanes.values { lane.wins = 0; lane.matches = 0; lane.clear.removeAll() }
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
        output.writeMono(data, at: frame)
    }
}

// Device lifetimes are owned by the recording. Each input has its own
// serialized driver, so a slow open/stop cannot stall the working device.
@MainActor final class AutomaticInputs {
    private final class Device {
        let input: Microphones.Input
        let driver: any MicrophoneSource
        var task: Task<Void, Never>?
        var retryAfter = 0.0
        init(_ input: Microphones.Input, _ driver: any MicrophoneSource) {
            self.input = input
            self.driver = driver
        }
    }

    private let inventory: () -> [Microphones.Input]
    private let make: (Microphones.Input) -> any MicrophoneSource
    private let mute: (Microphones.Input) -> Bool
    private var devices = [String: Device]()
    private var available = [Microphones.Input]()
    private var refreshAfter = 0.0
    private var stopped = false
    private var shutdown = [Task<Void, Never>]()
    private var router: InputRouter?
    private(set) var current: Microphones.Input?
    private(set) var muted = false
    var busy: Bool { devices.values.contains { $0.task != nil } }

    init(inventory: @escaping () -> [Microphones.Input] = { Microphones.current().eligible },
         mute: @escaping (Microphones.Input) -> Bool = { $0.muted },
         make: @escaping (Microphones.Input) -> any MicrophoneSource = { _ in Microphone() }) {
        self.inventory = inventory
        self.mute = mute
        self.make = make
    }

    func open(_ preferred: Microphones.Input, output: Track, mac: Track?,
              clock: @escaping @Sendable () -> Double) async throws {
        let router = InputRouter(output: output, selected: preferred.id, clock: clock)
        self.router = router
        available = inventory().filter(\.local)
        let choices = available.filter { $0.id == preferred.id } + available.filter { $0.id != preferred.id }
        for input in choices {
            try Task.checkCancellation()
            let device = Device(input, make(input))
            let feed = output.queue.sync { router.attach(input.id) }
            do {
                try await device.driver.start(feed, input: input)
                try Task.checkCancellation()
                devices[input.id] = device
                current = input
                muted = mute(input)
                output.queue.sync {
                    mac?.comparison = router
                    router.update(muted ? [input.id] : [], connected: Set(available.map(\.id)))
                }
                return
            } catch {
                output.queue.sync { router.detach(input.id) }
                await device.driver.stop()
                if mute(input) { break }
            }
        }
        // With a working Mac source, keep the requested session and retry
        // the initial route rather than losing the other side of the call.
        if let mac, preferred.local {
            current = preferred
            muted = mute(preferred)
            output.queue.sync {
                mac.comparison = router
                router.update(muted ? [preferred.id] : [], connected: Set(available.map(\.id)))
            }
            return
        }
        throw Problem("No local microphone could start. Check the input or choose a microphone.")
    }

    func begin(_ time: Double) {
        guard let router, let current else { return }
        router.output.queue.sync { router.begin(time, selected: current.id) }
    }

    func poll(at now: Double) {
        guard !stopped, let router else { return }
        if now >= refreshAfter {
            available = inventory().filter(\.local)
            refreshAfter = now + 1
        }
        let queue = router.output.queue
        var mutedIDs = Set(available.filter(mute).map(\.id))
        if let current, muted, !available.contains(where: { $0.id == current.id }) { mutedIDs.insert(current.id) }
        let selected = queue.sync {
            router.update(mutedIDs, connected: Set(available.map(\.id)))
            router.drain(at: now)
            return router.selected
        }
        if let next = devices[selected]?.input { current = next }
        muted = mutedIDs.contains(selected)
        let permitted = available.filter { $0.id == selected || (!muted && !mutedIDs.contains($0.id)) }
        for (id, device) in devices where !permitted.contains(device.input) {
            guard device.task == nil else { continue }
            queue.sync { router.detach(id) }
            device.task = Task {
                await device.driver.stop()
                devices[id] = nil
            }
        }
        for input in permitted {
            let id = input.id
            if devices[id] == nil { devices[id] = Device(input, make(input)) }
            guard let device = devices[id], device.input == input, device.task == nil,
                  now >= device.retryAfter, queue.sync(execute: { router.stalled(id, at: now) }) else { continue }
            device.retryAfter = now + 3
            device.task = Task {
                defer { device.task = nil }
                guard !Task.isCancelled, let feed = queue.sync(execute: {
                    router.stalled(id, at: now) ? router.attach(id) : nil
                }) else { return }
                await device.driver.stop()
                guard !Task.isCancelled else { return }
                do {
                    try await device.driver.start(feed, input: input)
                } catch {
                    queue.sync { router.detach(id) }
                    await device.driver.stop()
                }
            }
        }
    }

    func finish() {
        guard !stopped else { return }
        stopped = true
        for device in devices.values {
            let pending = device.task
            pending?.cancel()
            // A slow spare must never delay releasing the working microphone.
            shutdown.append(Task {
                await pending?.value
                await device.driver.stop()
            })
        }
        if let router { router.output.queue.sync { router.finish() } }
    }

    func stop() async {
        finish()
        for task in shutdown { await task.value }
        shutdown.removeAll()
        devices.removeAll()
        router = nil
    }
}
