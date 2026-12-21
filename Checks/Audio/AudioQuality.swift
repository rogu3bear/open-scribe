import AVFoundation
import AppKit
import CoreAudio

// Synthetic tracks only. Check the listening file the player actually opens.
@main struct AudioQuality {
    static let rate = 48000

    static func tone(_ hz: Double, _ frame: Int) -> Float {
        Float(sin(2 * .pi * hz * Double(frame) / Double(rate)))
    }

    static func track(_ url: URL, _ channels: [[Float]]) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate),
                                   channels: AVAudioChannelCount(channels.count))!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(channels[0].count))!
        buffer.frameLength = buffer.frameCapacity
        for (i, data) in channels.enumerated() {
            data.withUnsafeBufferPointer { buffer.floatChannelData![i].update(from: $0.baseAddress!, count: $0.count) }
        }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let output = try AVAudioFile(forWriting: url, settings: settings)
        try output.write(from: buffer)
        output.close()
    }

    static func amplitude(_ samples: [Float], _ sampleRate: Int, _ hz: Double, _ start: Double, _ end: Double) -> Double {
        let span = Int(start * Double(sampleRate))..<Int(end * Double(sampleRate))
        var x = 0.0, y = 0.0
        for i in span {
            let angle = 2 * Double.pi * hz * Double(i) / Double(sampleRate)
            x += Double(samples[i]) * cos(angle)
            y += Double(samples[i]) * sin(angle)
        }
        return 2 * hypot(x,y) / Double(span.count)
    }

    @MainActor static func main() async {
        NSApplication.shared.setActivationPolicy(.prohibited)
        do {
            if CommandLine.arguments.last == "--abrupt-writer" {
                try await Interrupted.writer(URL(filePath: CommandLine.arguments[1]))
            } else {
                try await check()
            }
        }
        catch { print("FAIL", error.localizedDescription); exit(1) }
    }

    @MainActor static func check() async throws {
        let library = Library(root: URL(filePath: CommandLine.arguments[1]))
        try roomNoise()
        try fanLevels()
        try routes(library)
        let meeting = Meeting(title: "Synthetic", source: "microphone.caf", language: "en-US", automaticMix: true)
        try library.save(meeting)
        var mic = [Float](), left = [Float](), right = [Float]()
        for i in 0..<(rate * 5) {
            let local = tone(400, i), remote = tone(1000, i)
            var a: Float = 0, b: Float = 0, c: Float = 0
            switch i / rate {
            case 0: a = 0.018 * local
            case 1: a = 0.012 * local; b = 0.22 * remote; c = b
            case 2:
                a = 0.025 * local
                b = (0.17 + 0.046 * tone(2, i)) * remote; c = b
            case 3: a = 0.85 * local; b = 0.85 * remote; c = b
            default: b = 0.25 * tone(11000, i); c = 0.2 * tone(9000, i)
            }
            mic.append(a); left.append(b); right.append(c)
        }
        let micURL = library.file(meeting, meeting.source)
        let macURL = library.file(meeting, "mac.caf")
        try track(micURL, [mic])
        try track(macURL, [left,right])
        let original = try [micURL,macURL].map { try Data(contentsOf: $0) }
        let (ready, map) = try await Audio.render(meeting, library: library)
        guard !library.hasListeningMix(ready) else { throw Problem("Speech job produced a listening file.") }
        _ = try await Audio.render(ready, library: library, listeningOnly: true)
        let url = library.audio(ready)
        let reader = try AVAudioFile(forReading: url)
        let player = try AVAudioPlayer(contentsOf: url)
        let n = Int(reader.processingFormat.sampleRate)
        let count = Int(reader.processingFormat.channelCount)
        let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: AVAudioFrameCount(reader.length))!
        try reader.read(into: buffer)
        let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        let other = Array(UnsafeBufferPointer(start: buffer.floatChannelData![count-1], count: Int(buffer.frameLength)))
        let rightTreble = amplitude(other, n, 9000, 4.3, 4.9)
        let quiet = amplitude(samples, n, 400, 0.5, 0.9)
        let simultaneous = amplitude(samples, n, 400, 1.3, 1.9)
        let sweep = (0..<18).map { i in
            amplitude(samples, n, 400, 2 + Double(i)/20, 2 + Double(i+1)/20)
        }
        let jump = zip(sweep, sweep.dropFirst()).map { abs(20 * log10(max(1e-7, $0)/max(1e-7, $1))) }.max()!
        let peak = samples.map(abs).max()!
        let treble = amplitude(samples, n, 11000, 4.3, 4.9)
        print("Playback Hz", n, "channels", count, "11kHz", treble, "quiet", quiet,
              "overlap", simultaneous, "largest gain step dB", jump, "peak", peak)
        guard n == rate, count == 2, treble > 0.2, rightTreble > 0.16, quiet > 0.03, simultaneous > 0.01,
              jump < 2, peak <= 0.97, abs(player.duration - 5) < 0.001,
              abs(ready.duration - 5) < 0.001, map.votes.count == 100,
              try [micURL,macURL].map({ try Data(contentsOf: $0) }) == original else {
            throw Problem("Listening fidelity, source balance, timing or original changed.")
        }
        try await checkStreams(library, ready, mic, left, right)
        try doubleTalk()
        try await checkLegacy(library, ready)
        try timing(library.root)
        try await fallback(library)
        try await RecoveryCheck.run(library.root)
        try await RoutingCheck.run(library.root)
        try await Interrupted.run(library.root)
        try await TimelineCheck.run(library.root)
        print("AUDIO QUALITY PASSED")
    }

    static func samples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.processingFormat.channelCount == 1, file.processingFormat.sampleRate == 16000 else {
            throw Problem("Unexpected analysis format.")
        }
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)!
        var data = [Float]()
        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard buffer.frameLength > 0 else { throw Problem("Short speech file.") }
            data += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        }
        return data
    }

    static func checkStreams(_ library: Library, _ m: Meeting, _ mic: [Float], _ l: [Float], _ r: [Float]) async throws {
        let live = LiveMixer()
        let feed = Task { [stream = live.blocks.stream] () -> [Float] in
            var data = [Float]()
            for await block in stream { data += block.samples }
            return data
        }
        for i in stride(from: 0, to: mic.count, by: 1200) {
            let range = i..<(i+1200)
            live.add(Array(mic[range]), at: i, mac: false)
            live.add(Array(l[range]), at: i, mac: true, right: Array(r[range]))
        }
        live.finish()
        let preview = await feed.value
        let saved = try samples(library.speech(m))
        let error = zip(saved, preview).map { abs($0-$1) }.max()!
        let alias = amplitude(saved, 16000, 5000, 4.3, 4.9)
        print("Live vs saved", preview.count, saved.count, "max difference", error, "alias", alias)
        guard preview.count == saved.count, error < 0.0001, alias < 0.001 else {
            throw Problem("Preview diverged from saved speech input.")
        }

        // A delayed, attenuated copy should disappear, but a subsequent
        // unrelated microphone tone must remain audible.
        var state: UInt32 = 19
        let random = (0..<(rate * 2)).map { _ -> Float in
            state = 1664525 &* state &+ 1013904223
            return (Float(state) / Float(UInt32.max) - 0.5) * 0.36
        }
        var mix = MeetingMix(automatic: true)
        var manual = MeetingMix(automatic: false)
        var residual = [Float](), unprocessed = [Float](), reply = [Float]()
        for i in stride(from: 0, to: random.count, by: MeetingMix.frames) {
            let range = i..<(i+MeetingMix.frames)
            let ref = Array(random[range])
            let local = range.map { j -> Float in
                if j >= rate { return 0.012 * tone(520, j) }
                return j < 3744 ? 0 : random[j-3744] * 0.35
            }
            let result = mix.process(mic: local, left: ref, right: ref)
            let raw = manual.process(mic: local, left: ref, right: ref)
            if i >= rate { reply += zip(result.left,ref).map(-) }
            else if i >= rate / 3 {
                residual += zip(result.left,ref).map(-)
                unprocessed += zip(raw.left,ref).map(-)
            }
        }
        let db = 20 * log10(Audio.power(residual[...]) / Audio.power(unprocessed[...]))
        print("Delayed leak reduction dB", -db, "independent reply RMS", Audio.power(reply[...]))
        guard db < -15, Audio.power(reply[...]) > 0.008 else { throw Problem("Echo or double-talk regression.") }
    }

    // Compare the same delayed loudspeaker leak with and without a soft
    // interjection. A gain gate on the whole microphone loses this difference.
    static func doubleTalk() throws {
        var seed: UInt32 = 19
        let reference = (0..<rate).map { _ -> Float in
            seed = 1664525 &* seed &+ 1013904223
            return (Float(seed) / Float(UInt32.max) - 0.5) * 0.36
        }
        var valid = true
        for lag in [3744, 3745] {
            var baseline = MeetingMix(automatic: true), reply = MeetingMix(automatic: true)
            var delta = [Float](), echo = [Float]()
            for i in stride(from: 0, to: rate, by: MeetingMix.frames) {
                let span = i..<(i+MeetingMix.frames)
                let remote = Array(reference[span])
                let leak = span.map { $0 >= lag ? 0.35 * reference[$0-lag] : 0 }
                let input = span.enumerated().map { k, j -> Float in
                    guard (16800..<26400).contains(j) else { return leak[k] }
                    let amp: Float = (19200..<24000).contains(j) ? 0.008 : 0.004
                    return leak[k] + amp * tone(520, j)
                }
                let a = baseline.process(mic: leak, left: remote, right: remote)
                let b = reply.process(mic: input, left: remote, right: remote)
                delta += zip(b.left, a.left).map(-)
                if i >= 14400 { echo += zip(a.left,remote).map(-) }
            }
            let first = amplitude(delta, rate, 520, 0.35, 0.4)
            let middle = amplitude(delta, rate, 520, 0.4, 0.5)
            let last = amplitude(delta, rate, 520, 0.5, 0.55)
            let leak = Audio.power(echo[...])
            print("Simultaneous reply, lag", lag, "first", first, "middle", middle, "last", last, "leak RMS", leak)
            if first < 0.0036 || middle < 0.010 || last < 0.004 || leak > 0.005 { valid = false }
        }
        var room = MeetingMix(automatic: true)
        let low = (0..<2400).map { 0.0007 * tone(410, $0) }
        let silent = [Float](repeating: 0, count: low.count)
        for _ in 0..<20 {
            let floor = room.process(mic: low, left: silent, right: silent)
            if Audio.power(floor.left[...]) > 0.00055 { valid = false }
        }
        guard valid else { throw Problem("Quiet interjection, room tone or delayed echo regression.") }
    }

    @MainActor static func checkLegacy(_ library: Library, _ m: Meeting) async throws {
        var old = m
        old.turns = [Turn(start: 0, end: 1, voice: 0, text: "Corrected", original: "Prior")]
        old.names = [0: "Morgan"]
        old.personalNotes = "Keep"
        try library.save(old)
        let legacy = library.file(old, "listening-v1.caf")
        try FileManager.default.moveItem(at: library.listeningMix(old), to: legacy)
        var manual = old
        manual.automaticMix = false
        guard library.needsListeningMix(old), library.audio(old) == legacy,
              !library.needsListeningMix(manual), library.audio(manual) == legacy else {
            throw Problem("Only automatic microphone playback should upgrade.")
        }
        let previous = library.file(old, "listening-v2.caf")
        try FileManager.default.copyItem(at: legacy, to: previous)
        guard library.needsListeningMix(old), library.audio(old) == previous,
              library.audio(manual) == legacy else { throw Problem("Build 9 playback did not upgrade safely.") }
        let files = [library.file(old,"meeting.json"), library.speech(old), library.file(old,old.source),
                     library.file(old,"mac.caf"), legacy, previous]
        let before = try files.map { try Data(contentsOf: $0) }
        let studio = Studio(library: library, models: library.root)
        studio.seek(2.4)
        while studio.busy { try await Task.sleep(for: .milliseconds(25)) }
        guard studio.issue == nil, abs(studio.playhead - 2.4) < 0.01,
              library.audio(old) == library.listeningMix(old),
              try files.map({ try Data(contentsOf: $0) }) == before else { throw Problem("Unsafe playback upgrade.") }
        studio.stopPlayback()
        try FileManager.default.removeItem(at: library.listeningMix(old))
        try FileManager.default.createDirectory(at: library.listeningMix(old), withIntermediateDirectories: false)
        _ = try await Audio.render(old, library: library)
        studio.seek(0.6)
        while studio.busy { try await Task.sleep(for: .milliseconds(25)) }
        let names = try FileManager.default.contentsOfDirectory(atPath: library.folder(old).path)
        guard !names.contains(where: { $0.hasPrefix("render-") }), studio.issue != nil,
              abs(studio.playhead - 0.6) < 0.01, library.audio(old) == previous,
              try files.map({ try Data(contentsOf: $0) }) == before else { throw Problem("Cache failure lost playback.") }
        try FileManager.default.removeItem(at: previous)
        guard library.audio(old) == legacy else { throw Problem("Lost legacy listening copy.") }
        try FileManager.default.removeItem(at: legacy)
        guard library.audio(old) == library.speech(old) else { throw Problem("Lost speech fallback.") }
        print("CACHE FAILURE PASSED · previous mix, speech and seek available, no partial renders")
        print("LEGACY SEEK PASSED · source, speech and meeting bytes preserved")
    }

    private static func roomTone(seconds: Int) -> [Float] {
        var seed: UInt32 = 37
        var fan: Float = 0
        return (0..<rate*seconds).map { i -> Float in
            seed = 1664525 &* seed &+ 1013904223
            fan = fan * 0.94 + 0.002 * (Float(seed) / Float(UInt32.max) - 0.5)
            return fan + 0.004 * tone(120, i)
        }
    }

    // Exercise the complete mix, including the gain applied after cleanup.
    private static func fanLevels() throws {
        let n = MeetingMix.frames
        let silent = [Float](repeating: 0, count: n)
        let fan = roomTone(seconds: 3)
        let level = Audio.power(fan[...])
        var passed = true
        for fixed in [true, false] {
            for target: Float in [0.004, 0.0069, 0.0071, 0.008, 0.014] {
                var mix = MeetingMix(automatic: true)
                var dry = [Float](), heard = [Float]()
                for start in stride(from: 0, to: fan.count, by: n) {
                    let block = fan[start..<start+n]
                    let scale = target / (fixed ? Audio.power(block) : level)
                    let input = start == 30*n ? silent : block.map { $0 * scale }
                    dry += input
                    heard += mix.process(mic: input, left: silent, right: silent).left
                }
                func gain(_ range: Range<Int>) -> Float {
                    20 * log10(Audio.power(heard[range]) / Audio.power(dry[range]))
                }
                let opening = gain(0..<9*n), after = gain(31*n..<40*n), steady = gain(40*n..<60*n)
                print("Fan RMS", target, "fixed", fixed, "dB opening", opening, "after gap", after, "steady", steady)
                if !(opening <= 0.1 && after < -6 && steady < -9 && heard[30*n..<31*n].allSatisfy({ $0 == 0 })) {
                    passed = false
                }
            }
        }
        guard passed else { throw Problem("Automatic gain amplified fan noise or lost the profile after silence.") }

        // A quiet sustained vowel-like signal is stable too. Check the filter
        // directly so speech gain cannot hide suppression of the harmonics.
        let harmonics = (0..<n).map { i -> Float in
            0.005 * tone(180, i) + 0.002 * tone(540, i) + 0.0015 * tone(1440, i)
        }
        var room = RoomNoise()
        for _ in 0..<40 {
            let response = room.reduce(harmonics)
            guard Audio.power(response[...]) > 0.9 * Audio.power(harmonics[...]) else {
                throw Problem("Sustained harmonics were learned as fan noise.")
            }
        }
    }

    // Steady fan noise, a soft response, then the same room. Keep the
    // response audible even though it is close to the background level.
    static func roomNoise() throws {
        var automatic = MeetingMix(automatic: true), manual = MeetingMix(automatic: false)
        let fan = roomTone(seconds: 4)
        var original = [Float](), cleaned = [Float]()
        let silent = [Float](repeating: 0, count: MeetingMix.frames)
        for start in stride(from: 0, to: rate * 4, by: MeetingMix.frames) {
            let input = (start..<start+MeetingMix.frames).map { i -> Float in
                let voice: Float = (2*rate..<3*rate).contains(i) ? 0.006 * tone(760, i) : 0
                return fan[i] + voice
            }
            original += input
            cleaned += automatic.process(mic: input, left: silent, right: silent).left
            guard manual.process(mic: input, left: silent, right: silent).left == input else {
                throw Problem("Manual mix changed.")
            }
        }
        let pause = rate..<2*rate
        let reduction = 20 * log10(Audio.power(original[pause]) / Audio.power(cleaned[pause]))
        let reply = amplitude(cleaned, rate, 760, 2.05, 2.95)
        let hum = amplitude(cleaned, rate, 120, 2.05, 2.95)
        print("Room attenuation dB", reduction, "quiet reply", reply, "simultaneous hum", hum)
        guard reduction > 9, reply > 0.006, hum < 0.003,
              Audio.power(cleaned[(7*rate/2)...]) < 0.0013 else {
            throw Problem("Room tone was boosted or the quiet reply was lost.")
        }

        // A conversation can begin immediately with very soft speech.
        // Measure the filter before automatic leveling can mask a loss.
        let bytes = try Data(contentsOf: URL(filePath: "near.pcm"))
        let voice = bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let scale = 0.002 / Audio.power(voice[...])
        let soft = voice.map { $0 * scale }
        var room = RoomNoise(), out = [Float]()
        for i in stride(from: 0, to: soft.count, by: MeetingMix.frames) {
            out += room.reduce(Array(soft[i..<min(soft.count, i+MeetingMix.frames)]))
        }
        let error = zip(out, soft).map(-)
        let loss = 20 * log10(Audio.power(out[...]) / Audio.power(soft[...]))
        print("Quiet opening speech dB change", loss, "error RMS", Audio.power(error[...]))
        guard out.count == soft.count, abs(loss) < 2, Audio.power(error[...]) < 0.00085 else {
            throw Problem("Quiet speech was mistaken for the room.")
        }
    }

    @MainActor static func routes(_ library: Library) throws {
        let headset = Microphones.Input(id: "a", name: "Wireless", transport: kAudioDeviceTransportTypeBluetooth)
        let lowEnergy = Microphones.Input(id: "ble", name: "LE", transport: kAudioDeviceTransportTypeBluetoothLE)
        let internalMic = Microphones.Input(id: "b", name: "Internal", transport: kAudioDeviceTransportTypeBuiltIn)
        let external = Microphones.Input(id: "c", name: "External", transport: kAudioDeviceTransportTypeUSB)
        let first = Microphones(system: headset, builtIn: internalMic)
        let second = Microphones(system: external, builtIn: internalMic)
        let studio = Studio(library: library)
        studio.microphones = first
        guard studio.input == headset, first.eligible == [headset, internalMic],
              second.eligible == [external, internalMic],
              Microphones(system: headset, builtIn: nil).eligible == [headset],
              Microphones(system: lowEnergy, builtIn: nil, attached: [headset, lowEnergy]).eligible == [lowEnergy],
              Microphones(system: nil, builtIn: internalMic, attached: [headset]).eligible == [internalMic],
              Microphones(system: nil, builtIn: nil).eligible.isEmpty else {
            throw Problem("Incorrect microphone selection.")
        }
        studio.pinnedInput = internalMic
        guard studio.input == internalMic, !studio.compareInputs else { throw Problem("Ignored pin.") }
        for t in [kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeVirtual,
                  kAudioDeviceTransportTypeUnknown, kAudioDeviceTransportTypeAirPlay,
                  kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless] {
            let unsafe = Microphones.Input(id: "u", name: "Misc", transport: t)
            guard Microphones(system: unsafe, builtIn: internalMic, attached: [unsafe]).eligible == [internalMic] else {
                throw Problem("Unsafe automatic route.")
            }
        }
        let actual = Microphones.current()
        print("ROUTING PASSED · Bluetooth default:", actual.system?.bluetooth == true,
              "available built-in:", actual.builtIn != nil, "automatic uses Bluetooth:",
              actual.eligible.first?.bluetooth == true)
    }

    static func fallback(_ library: Library) async throws {
        // A stopped mic can leave a usable Mac track. A denied Mac source
        // should still allow the mic to be heard in the saved recording.
        for source in ["mac.caf", "microphone.caf"] {
            let m = Meeting(title: "One source", source: source, language: "en-US", automaticMix: true)
            try library.save(m)
            let data = (0..<rate).map { 0.01 * tone(420, $0) }
            let original = library.file(m,source)
            try track(original, source == "mac.caf" ? [data,data] : [data])
            let before = try Data(contentsOf: original)
            let (ready, _) = try await Audio.render(m, library: library)
            if library.needsListeningMix(ready) {
                _ = try await Audio.render(ready, library: library, listeningOnly: true)
            }
            let player = try AVAudioPlayer(contentsOf: library.audio(ready))
            guard try library.load().meetings.contains(where: { $0.id == m.id }),
                  abs(player.duration - 1) < 0.01, try Data(contentsOf: original) == before,
                  try samples(library.speech(m)).count == 16000 else { throw Problem("Missing one-source recovery.") }
        }
        print("FALLBACK PASSED · microphone and Mac audio independently playable")
    }

    static func timing(_ folder: URL) throws {
        let q = DispatchQueue(label: "synthetic.timeline")
        let track = Track(folder: folder, mac: false, queue: q, mixer: LiveMixer(), clock: { 1.4 })
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: true)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        pcm.frameLength = 4800
        for i in 0..<4800 { pcm.floatChannelData![0][i] = 0.25 }
        track.begin(1)
        guard !track.receivedAudio else { throw Problem("Microphone reported ready before audio arrived.") }
        for position in [-480, 5040, 5040, 9840, 2000000] {
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000),
                presentationTimeStamp: CMTime(value: 48000 + Int64(position), timescale: 48000), decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: true,
                makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
                sampleCount: 4800, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr,
                let sample, CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil,
                    blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList) == noErr
            else { throw Problem("Capture fixture failed.") }
            track.write(sample)
        }
        guard track.receivedAudio && track.end() else { throw Problem("No frames persisted.") }
        let file = try AVAudioFile(forReading: track.url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        let data = buffer.floatChannelData![0]
        print("Timeline", file.length, "frames, expected 14640")
        guard file.length == 14640, data[0] == 0.25, data[4320] == 0, data[5039] == 0, data[5040] == 0.25
        else { throw Problem("Startup, gap or duplicate shifted the clock.") }
    }
}
