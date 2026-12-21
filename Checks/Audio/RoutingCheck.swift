import AVFoundation
import CoreAudio

// Drive Capture and the real file writers with two synthetic hardware
// delegates. No capture APIs or device permissions are used by this fixture.
@MainActor private final class ArraySession {
    typealias Input = Microphones.Input
    static let primary = Input(id: "a", name: "Internal", transport: kAudioDeviceTransportTypeBuiltIn)
    static let second = Input(id: "b", name: "USB", transport: kAudioDeviceTransportTypeUSB)
    static let headset = Input(id: "h", name: "Headset", transport: kAudioDeviceTransportTypeBluetooth)
    static let loop = Input(id: "v", name: "Loopback", transport: kAudioDeviceTransportTypeUSB)
    let a = TestMicrophone(), b = TestMicrophone()
    let clock = TestClock()
    var inputs = [primary, second, headset, loop]
    var preferred = primary
    var inventory: Microphones {
        Microphones(system: inputs.contains(preferred) ? preferred : nil, builtIn: nil, attached: inputs)
    }
    var muted = Set<String>()
    let library: Library
    var meeting = Meeting(title: "Adaptive", source: "microphone.caf", language: "en-US", automaticMix: true)
    lazy var automatic = AutomaticInputs(inventory: { [unowned self] in inventory },
        mute: { [unowned self] in muted.contains($0.id) }, make: { [unowned self] input in
            precondition(input == preferred || input == Self.second)
            return input == preferred ? a : b
        })
    private(set) var capture: Capture!
    var mac: Track!
    var route = [String]()
    var switches = [Int]()
    var frame = 0
    var macSamples = [Float]()

    init(_ root: URL) {
        library = Library(root: root.appending(path: meeting.id.uuidString))
    }

    func start(pinned: Bool = false, hold: Bool = false) async throws {
        try library.save(meeting)
        let studio = Studio(library: library)
        studio.microphones = inventory
        if pinned { studio.pinnedInput = preferred }
        guard studio.compareInputs == !pinned else { throw Problem("Manual mic ignored.") }
        studio.source = .microphone
        guard !studio.compareInputs else { throw Problem("Mic only opened a comparison.") }
        studio.source = .automatic
        capture = Capture(microphone: a, automatic: studio.compareInputs ? automatic : nil,
                          clock: { [clock] in clock.time.withLock { $0 } })
        mac = capture.makeMacTrack(in: library.folder(meeting))
        guard await a.attempts.isEmpty, await b.attempts.isEmpty else { throw Problem("Opened before Start.") }
        guard let input = studio.input else { throw Problem("Missing starting mic.") }
        try await capture.begin(in: library.folder(meeting), source: .automatic, input: input, mac: mac)
        _ = capture.poll()
        if !hold { try await settled() }
    }

    func settled() async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while automatic.busy || capture.retry != nil {
            guard ContinuousClock.now < deadline else { throw Problem("Input setup stalled.") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    nonisolated static func sample(_ data: [Float], at position: Int, stereo: Bool = false) -> CMSampleBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                   channels: stereo ? 2 : 1, interleaved: !stereo)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count))!
        pcm.frameLength = pcm.frameCapacity
        data.withUnsafeBufferPointer { source in
            for c in 0..<Int(format.channelCount) {
                pcm.floatChannelData![c].update(from: source.baseAddress!, count: data.count)
            }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000),
            presentationTimeStamp: CMTime(value: Int64(4800000 + position), timescale: 48000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        precondition(CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: true, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: format.formatDescription, sampleCount: data.count, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr)
        precondition(CMSampleBufferSetDataBufferFromAudioBufferList(sample!, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList) == noErr)
        return sample!
    }

    func send(_ data: [Float]?, _ feed: MicrophoneFeed?, step: Int, position: Int) {
        guard let data, let feed else { return }
        for i in stride(from: 0, to: data.count, by: step) {
            let part = Array(data[i..<min(i+step, data.count)])
            feed.queue.sync { feed.write(Self.sample(part, at: position+i)) }
        }
    }

    func block(_ first: [Float]?, _ second: [Float]?, _ remote: [Float], offset: Int = 0,
               wait: Bool = true) async throws {
        let here = frame
        let last = frame + remote.count
        clock.time.withLock { $0 = 100 + Double(last) / 48000 }
        let aFeed = await a.feed
        let bFeed = await b.feed
        if (here / 2400).isMultiple(of: 2) { send(first, aFeed, step: 1024, position: here) }
        mac.queue.sync { mac.write(Self.sample(remote, at: here, stereo: true)) }
        send(second, bFeed, step: 421, position: here+offset)
        if !(here / 2400).isMultiple(of: 2) { send(first, aFeed, step: 1024, position: here) }
        frame = last
        macSamples += remote
        let state = capture.poll()
        guard !state.shouldStop else { throw Problem("Unexpected end during comparison.") }
        if wait { try await settled() }
        let label = state.device ?? preferred.name
        if route.last != label { route.append(label); switches.append(here / 2400) }
    }

    func finish(gaps: [AudioGap]? = nil) async throws -> [Float] {
        let result = capture.finish()
        result.apply(to: &meeting)
        try library.save(meeting)
        await capture.stop()
        guard !(await a.active), !(await b.active), meeting.gaps == gaps else { throw Problem("Leaked driver or unexpected gap.") }
        let folder = library.folder(meeting)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        guard Set(names) == ["meeting.json", "microphone.caf", "mac.caf"] else { throw Problem("Alternate samples persisted.") }
        let track = try AVAudioFile(forReading: library.file(meeting, "mac.caf"))
        let file = try AVAudioFile(forReading: library.file(meeting, "microphone.caf"))
        guard file.length == frame, track.length == frame, file.processingFormat.channelCount == 1,
              track.processingFormat.channelCount == 2 else { throw Problem("Input change shifted timeline.") }
        let stereo = AVAudioPCMBuffer(pcmFormat: track.processingFormat, frameCapacity: 4096)!
        while track.framePosition < track.length {
            let offset = Int(track.framePosition)
            try track.read(into: stereo, frameCount: AVAudioFrameCount(min(4096,track.length-track.framePosition)))
            let count = Int(stereo.frameLength)
            guard count > 0 else { throw Problem("Short Mac audio.") }
            for c in 0..<2 {
                let samples = UnsafeBufferPointer(start: stereo.floatChannelData![c], count: count)
                guard samples.elementsEqual(macSamples[offset..<offset+count]) else { throw Problem("Mac audio changed.") }
            }
        }
        var data = [Float]()
        let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)!
        while file.framePosition < file.length {
            try file.read(into: pcm, frameCount: AVAudioFrameCount(min(4096, file.length-file.framePosition)))
            guard pcm.frameLength > 0 else { throw Problem("Short automatic file.") }
            data += UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength))
        }
        return data
    }
}

@MainActor enum RoutingCheck {
    private typealias Rig = ArraySession
    private static let size = 2400
    private static let silent = [Float](repeating: 0, count: size)

    private static func voice(_ sample: Int) -> Float {
        let t = Double(sample) / 48000
        let phase = 2 * Double.pi * 184 * t + 9 * sin(2 * .pi * 2.3 * t)
        return Float(0.08 * sin(phase) + 0.037 * sin(phase*3) + 0.025 * sin(phase*8))
    }

    private static func remote(_ sample: Int) -> Float {
        let value = UInt32(truncatingIfNeeded: sample) &* 747796405 &+ 2891336453
        let mixed = ((value >> ((value >> 28) &+ 4)) ^ value) &* 277803737
        return (Float(mixed & 65535) / 32768 - 1) * 0.32
    }

    static func run(_ root: URL) async throws {
        try await bluetooth(root)
        try await silentDisconnect(root)
        try await report(root)
        try await quality(root)
        try await fade(root, at: 16)
        try await fade(root, at: 26)
        try await inconclusive(root)
        try await stability(root)
        try await dropout(root)
        try await partial(root)
        try await cold(root)
        try await lifecycle(root)
        try await speech(root)
        print("AUTOMATIC INPUT PASSED")
    }

    private static func bluetooth(_ root: URL) async throws {
        let near = (0..<size).map(voice)
        for pinned in [false, true] {
            let s = Rig(root)
            s.preferred = Rig.headset
            s.inputs = [Rig.second, Rig.headset, Rig.loop]
            try await s.start(pinned: pinned)
            for _ in 0..<24 { try await s.block(near, silent, silent) }
            let samples = try await s.finish()
            guard await s.a.attempts == [Rig.headset], s.route == ["Headset"],
                  samples.prefix(size).elementsEqual(near),
                  try s.library.load().meetings.first?.microphoneReport?.bluetoothFrames == samples.count else {
                throw Problem("The system headset was skipped or its recorded duration was wrong.")
            }
        }
        let lost = Rig(root)
        lost.preferred = Rig.headset
        lost.inputs = [Rig.headset, Rig.second]
        try await lost.start()
        for _ in 0..<40 { try await lost.block(near, near, silent) }
        lost.inputs = [Rig.second]
        for _ in 0..<30 { try await lost.block(nil, near, silent) }
        _ = try await lost.finish()
        guard lost.route == ["Headset", "USB"], lost.meeting.microphoneReport?.bluetoothFrames == 40 * size else {
            throw Problem("Headset disconnect interrupted recording or counted spare audio as Bluetooth.")
        }
        let failed = Rig(root)
        failed.preferred = Rig.headset
        failed.inputs = [Rig.headset, Rig.second]
        await failed.a.unplug()
        try await failed.start()
        for _ in 0..<10 { try await failed.block(nil, near, silent) }
        _ = try await failed.finish()
        guard failed.route == ["USB"], failed.meeting.microphoneReport?.bluetoothFrames == 0 else {
            throw Problem("Failed Bluetooth open was treated as recorded audio.")
        }
        print("BLUETOOTH PASSED · automatic, pinned, failed start, disconnect, counted only saved frames")
    }

    private static func silentDisconnect(_ root: URL) async throws {
        let near = (0..<size).map(voice)
        let mac = (0..<size).map(remote)
        enum End: CaseIterable { case dropout, muted, muteAtLoss, sustained, stalled, deselected, unmatched, pinned }
        for end in End.allCases {
            let s = Rig(root)
            s.preferred = Rig.headset
            s.inputs = [Rig.headset, Rig.second]
            try await s.start(pinned: end == .pinned)
            for i in 0..<40 {
                if i == 39 && end == .muted {
                    s.muted = [Rig.headset.id]
                    _ = s.capture.poll()
                    try await s.settled()
                }
                let quiet = i == 39 || (end == .sustained && i == 38)
                try await s.block(quiet ? silent : near, end == .unmatched ? silent : near, mac)
            }
            if end == .muteAtLoss { s.muted = [Rig.headset.id] }
            if end == .deselected { s.preferred = Rig.second }
            else if end != .stalled { s.inputs = [Rig.second] }
            for _ in 0..<100 { try await s.block(nil, near, mac) }
            if end == .dropout {
                guard s.route == ["Headset", "USB"] else {
                    throw Problem("No matched fallback after a trailing headset zero. Routes \(s.route)")
                }
                let samples = try await s.finish()
                guard s.meeting.microphoneReport?.missingFrames == 0,
                      s.meeting.microphoneReport?.bluetoothFrames == 40 * size,
                      samples[(39*size)..<(40*size)].elementsEqual(silent),
                      samples[(40*size)..<(41*size)].elementsEqual(near),
                      samples.suffix(size).elementsEqual(near) else {
                    throw Problem("A trailing silent headset buffer blocked the matched microphone.")
                }
            } else {
                let status = s.capture.poll()
                let result = s.capture.finish()
                await s.capture.stop()
                let local = try AVAudioFile(forReading: s.library.file(s.meeting, "microphone.caf"))
                let remote = try AVAudioFile(forReading: s.library.file(s.meeting, "mac.caf"))
                guard s.route == ["Headset"], local.length == 40 * size, remote.length == s.frame,
                      result.report?.missingFrames == 100 * size, status.muted == (end == .muted || end == .muteAtLoss) else {
                    throw Problem("Unexpected fallback after headset silence (\(end)).")
                }
            }
        }
        print("SILENT DISCONNECT PASSED · 240000 frames recovered · mute, sustained silence, stall, unmatched and pin protected")
    }

    private static func report(_ root: URL) async throws {
        let s = Rig(root)
        try await s.start()
        for i in 0..<40 {
            var input = (i*size..<(i+1)*size).map(voice)
            if i == 4 { input[0] = 1; input[1] = -1 }
            let absent = i == 15 || i == 26
            try await s.block(absent ? nil : input, i == 26 ? nil : input, silent)
        }
        _ = try await s.finish()
        let json = try Data(contentsOf: s.library.file(s.meeting, "meeting.json"))
        let object = try JSONSerialization.jsonObject(with: json) as? [String: Any]
        guard let counts = object?["microphoneReport"] as? [String: Int],
              try JSONEncoder().encode(counts).count < 512,
              let saved = try s.library.load().meetings.first?.microphoneReport,
              saved.clippedFrames == 2, saved.missingFrames == size, saved.coveredFrames == size,
              saved.switches == 0, saved.clearWindows >= 35 else {
            throw Problem("Expected two clipped samples, one covered block and one missing block in the saved meeting.")
        }
        let fixed = Rig(root)
        try await fixed.start(pinned: true)
        let soft = (0..<size).map { voice($0) * 0.03 }
        for i in 0..<30 { try await fixed.block(i < 20 ? silent : soft, nil, silent) }
        _ = try await fixed.finish()
        guard let report = fixed.meeting.microphoneReport, report.voiceWindows == 10,
              report.quietWindows == 10, report.clearWindows == 0,
              report.missingFrames == 0, report.switches == 0 else {
            throw Problem("Pinned quiet speech or intentional silence misclassified.")
        }
        print("MIC REPORT PASSED · 2 clipped samples · 2400 covered · 2400 missing · silence distinct from quiet speech")
    }

    private static func quality(_ root: URL) async throws {
        let s = Rig(root)
        try await s.start()
        for i in 0..<130 {
            let ix = (i*size)..<((i+1)*size)
            let near = ix.map(voice)
            let delayed = ix.map { voice($0-137+53) }
            let a = i < 58 ? ix.map { 2*voice($0) + ($0.isMultiple(of: 2) ? 0.08 : -0.08) } : near
            let b = delayed.map { i < 58 ? $0 * 0.8 : max(-1, min(1, $0 * 23)) }
            try await s.block(a, b, ix.map(remote), offset: 53)
        }
        let audio = try await s.finish()
        let expected = (96000..<120000).map { voice($0-137)*0.8 }
        let error = zip(expected,audio[96000..<120000]).map { abs($0-$1) }.max()!
        let high = zip(audio[96000..<119999],audio[96001..<120000]).map { ($0-$1)*($0-$1) }.reduce(0,+)
        print("QUALITY", s.route, s.switches, "matched delayed speech error", error, "first-difference RMS", sqrt(high/23999))
        guard s.route == ["Internal","USB","Internal"], error < 0.0001, sqrt(high/23999) < 0.025,
              abs(audio[280010] - voice(280010)) < 0.001 else { throw Problem("Cleaner mic or reversal missed.") }
        // Check that the initial handover is a ramp bounded by the two
        // simultaneous signals, with no inserted or repeated frames.
        func noisy(_ j: Int) -> Float { 2*voice(j) + (j.isMultiple(of: 2) ? 0.08 : -0.08) }
        guard let changed = (0..<96000).first(where: { abs(audio[$0]-noisy($0)) > 0.000001 }) else {
            throw Problem("No transition in microphone track.")
        }
        let begin = changed / size * size
        var interior = 0
        for j in begin..<begin+480 {
            let x = noisy(j), y = voice(j-137)*0.8
            let high = max(x, y, y*2), low = min(x, y, y*2)
            guard audio[j] >= low-0.0001, audio[j] <= high+0.0001 else { throw Problem("Spike at handover.") }
            if abs(audio[j]-x) > 0.001 && abs(audio[j]-y*2) > 0.01 { interior += 1 }
        }
        guard interior > 300, abs(audio[begin]-noisy(begin)) < 0.002 else { throw Problem("Abrupt microphone change.") }
        print("HANDOVER PASSED · bounded 480-frame blend, exact Mac samples on both channels")
        let (ready, _) = try await Audio.render(s.meeting, library: s.library)
        let speech = try AudioQuality.samples(s.library.speech(ready))
        var preview = [Float]()
        for await block in s.mac.mixer.blocks.stream { preview += block.samples }
        guard preview.count == 40000, speech.count == s.frame/3,
              zip(preview, speech.suffix(preview.count)).allSatisfy({ abs($0-$1) < 0.0001 }) else {
            throw Problem("Live routing differed from saved speech.")
        }
    }

    private static func fade(_ root: URL, at start: Int) async throws {
        let s = Rig(root)
        try await s.start()
        for i in 0..<148 {
            let ix = i*size..<(i+1)*size
            let a = ix.map { voice($0) + (i < start || i >= 60 ? ($0.isMultiple(of: 2) ? 0.04 : -0.04) : 0) }
            // The winning microphone still carries the same voice, but at
            // about -62 dBFS. Later it looks good again, then is the only mic.
            let b = ix.map { voice($0 - 93) * ((start..<60).contains(i) ? 0.012 : 1) }
            try await s.block(i < 120 ? a : nil, b, silent)
        }
        let audio = try await s.finish()
        let (ready, _) = try await Audio.render(s.meeting, library: s.library)
        _ = try await Audio.render(ready, library: s.library, listeningOnly: true)
        let speech = try AudioQuality.samples(s.library.speech(ready))
        let player = try RecoveryCheck.read(s.library.audio(ready))
        let saved = Audio.power(audio[start*size..<56*size])
        let mixed = Audio.power(player[start*size..<56*size])
        let preview = Audio.power(speech[start*800..<56*800])
        let first = Audio.power(speech[start*800..<(start+1)*800])
        print("FADE", start, s.route, s.switches, "raw RMS", saved, "playback", mixed, "speech", preview, "first", first)
        guard s.route == ["Internal","USB","Internal","USB"], s.switches[2] <= start+4, s.switches[3] >= 120,
              s.meeting.microphoneReport?.verified == (start == 16 ? 0 : 1),
              s.meeting.microphoneReport?.reversals == 1, first > 0.02,
              saved > 0.04, mixed > 0.04, preview > 0.04, player.count == audio.count,
              speech.count * 3 == audio.count, audio.suffix(size).contains(where: { abs($0) > 0.05 }) else {
            throw Problem("Near-inaudible speech after handoff or unsafe return after loss.")
        }
    }

    private static func inconclusive(_ root: URL) async throws {
        let s = Rig(root)
        try await s.start()
        for i in 0..<104 {
            let ix = i*size..<(i+1)*size
            let a = ix.map { voice($0) + (i < 14 ? ($0.isMultiple(of: 2) ? 0.04 : -0.04) : 0) }
            var b = ix.map(voice)
            if i >= 14 {
                if i > 65 { b = ix.map { 0.001 * AudioQuality.tone(335, $0) } }
                else { b = i.isMultiple(of: 2) ? silent : b.map { 0.012 * $0 } }
            }
            try await s.block(a, b, silent)
        }
        _ = try await s.finish()
        guard s.route == ["Internal","USB"], s.meeting.microphoneReport?.verified == 0,
              s.meeting.microphoneReport?.reversals == 0 else {
            throw Problem("Unrelated speech or isolated faint blocks across silence caused a decision.")
        }
        print("HANDOFF REVIEW PASSED · inconclusive speech, silence and unrelated input held steady")
    }

    private static func stability(_ root: URL) async throws {
        let s = Rig(root)
        try await s.start()
        for i in 0..<120 {
            let ix = (i*size)..<((i+1)*size)
            let near = ix.map(voice)
            var a = near
            var b = near.map { $0 * (i.isMultiple(of: 2) ? 2 : 0.5) }
            if (30..<55).contains(i) { b = ix.map { remote($0-3745)*0.8 } }
            if (55..<80).contains(i) {
                a = ix.map { voice($0) + ($0.isMultiple(of: 2) ? 0.04 : -0.04) }
                b = ix.map { 0.14 * AudioQuality.tone(335,$0) }
            }
            if i >= 80 { a = silent }
            try await s.block(a, b, ix.map(remote))
        }
        let audio = try await s.finish()
        guard s.route == ["Internal"], audio.suffix(40*size).allSatisfy({ $0 == 0 }) else {
            throw Problem("Switched on volume, unrelated speech, echo or silence.")
        }
        let echo = Rig(root)
        try await echo.start()
        for i in 0..<55 {
            let ix = (i*size)..<((i+1)*size)
            let a = ix.map { voice($0) + 0.6*remote($0-3745) }
            try await echo.block(a, ix.map(voice), ix.map(remote))
        }
        let cleaned = try await echo.finish()
        guard echo.route == ["Internal","USB"], abs(cleaned[120123]-voice(120123)) < 0.001 else {
            throw Problem("Mac leakage did not favor a cleaner mic.")
        }
        print("STABILITY PASSED · volume ties, unrelated voice, silence and delayed Mac echo")
    }

    private static func dropout(_ root: URL) async throws {
        let s = Rig(root)
        try await s.start()
        let retired = await s.a.feed
        for i in 0..<150 {
            if i == 40 { s.inputs = [Rig.second] }
            if i == 90 { s.inputs = [Rig.primary,Rig.second] }
            let ix = (i*size)..<((i+1)*size)
            let near = ix.map(voice)
            if i == 72 { s.send(silent, retired, step: 2400, position: i*size) }
            let a = i < 40 || i >= 92 ? near : nil
            let b = i < 103 ? near : ix.map { voice($0) + ($0.isMultiple(of: 2) ? 0.06 : -0.06) }
            try await s.block(a, b, ix.map(remote))
        }
        let audio = try await s.finish()
        let error = (38*size..<100*size).map { abs(audio[$0] - voice($0)) }.max()!
        print("DROPOUT", s.route, s.switches, "outage peak error", error)
        guard s.route == ["Internal","USB","Internal"], await s.a.attempts.count >= 2, error < 0.01 else {
            throw Problem("Warm failover, hot-plug or recovery failed.")
        }
    }

    private static func partial(_ root: URL) async throws {
        let tail = Rig(root)
        tail.inputs = [Rig.primary]
        try await tail.start()
        var expected = [Float]()
        for i in 0..<20 {
            let data = (i*size..<(i+1)*size).map(voice)
            expected += data
            if i == 19 { tail.inputs = [] }
            try await tail.block(data, nil, silent)
        }
        guard !(await tail.a.active), try await tail.finish() == expected else {
            throw Problem("Stop at removal dropped accepted final samples.")
        }
        let jitter = Rig(root)
        try await jitter.start()
        for i in 0..<70 {
            let ix = i*size..<(i+1)*size
            let x = ix.map(voice)
            let y = ix.map { voice($0) + ($0.isMultiple(of: 2) ? 0.04 : -0.04) }
            let primary = (i == 30 || i == 43) ? Array(x.dropLast(96)) : x
            try await jitter.block(i == 58 ? nil : primary, y, silent)
        }
        _ = try await jitter.finish()
        guard jitter.route == ["Internal"] else { throw Problem("A partial callback latched onto a worse spare.") }
        print("CONTINUITY PASSED · final 48,000 frames exact on disconnect + Stop, no switch for 2 ms jitter")
    }

    private static func cold(_ root: URL) async throws {
        let dead = Rig(root)
        try await dead.start()
        for i in 0..<100 {
            let ix = i*size..<(i+1)*size
            let b = i < 70 ? ix.map { remote($0-3745)*1.8 } : ix.map(voice)
            try await dead.block(nil, b, ix.map(remote))
            if i < 74 && dead.route.count > 1 { throw Problem("Promoted Mac playback or unproven speech.") }
        }
        let gap = AudioGap(mac: false, start: 0, end: 3.5, storage: false)
        let audio = try await dead.finish(gaps: [gap])
        guard dead.route == ["Internal","USB"], audio.prefix(168000).allSatisfy({ $0 == 0 }),
              (168000..<180000).allSatisfy({ audio[$0] == voice($0) }),
              audio.suffix(size).contains(where: { abs($0) > 0.01 }) else {
            throw Problem("No-callback startup failed to recover or mark actual gap.")
        }

        let unplug = Rig(root)
        try await unplug.start()
        for i in 0..<125 {
            let ix = i*size..<(i+1)*size
            let a: [Float]? = i >= 100 ? nil : i >= 20 ? ix.map { remote($0)*0.0002 } : ix.map(voice)
            if i == 99 { unplug.inputs = [Rig.second] }
            try await unplug.block(a, ix.map(voice), silent)
        }
        let recovered = try await unplug.finish()
        guard (240000..<252000).allSatisfy({ recovered[$0] == voice($0) }),
              unplug.route == ["Internal","USB"] else { throw Problem("Failed unplug after room silence.") }
        for rig in [dead, unplug] {
            let (m, _) = try await Audio.render(rig.meeting, library: rig.library)
            let speech = try AudioQuality.samples(rig.library.speech(m))
            var preview = [Float]()
            for await block in rig.mac.mixer.blocks.stream { preview += block.samples }
            guard preview.count == 40000,
                  zip(preview, speech.suffix(preview.count)).allSatisfy({ abs($0-$1) < 0.0001 }) else {
                throw Problem("Live speech missed confirmed lookback.")
            }
        }
        print("COLD FALLBACK PASSED · louder Mac leakage rejected, initial 12,000 speech frames exact, live and saved agree")
    }

    private static func lifecycle(_ root: URL) async throws {
        let near = (0..<size).map(voice)
        let pinned = Rig(root)
        try await pinned.start(pinned: true)
        for _ in 0..<25 { try await pinned.block(near, near, silent) }
        _ = try await pinned.finish()
        guard await pinned.b.attempts.isEmpty else { throw Problem("Pinned input opened another microphone.") }

        let failed = Rig(root)
        await failed.a.unplug()
        try await failed.start()
        for _ in 0..<10 { try await failed.block(nil, near, silent) }
        _ = try await failed.finish()
        guard failed.route == ["USB"] else { throw Problem("Failed primary did not fall back.") }

        let muted = Rig(root)
        try await muted.start()
        for _ in 0..<20 { try await muted.block(near, near, silent) }
        muted.muted = ["a"]
        _ = muted.capture.poll()
        try await muted.settled()
        for _ in 0..<35 { try await muted.block(near, near, silent) }
        let audio = try await muted.finish()
        guard muted.route == ["Internal"], audio.suffix(30*size).allSatisfy({ $0 == 0 }) else {
            throw Problem("Muted input bypassed.")
        }

        let macOnly = Rig(root)
        await macOnly.a.unplug()
        await macOnly.b.unplug()
        try await macOnly.start()
        for _ in 0..<72 { try await macOnly.block(nil, nil, near) }
        await macOnly.a.reconnect()
        for _ in 0..<75 { try await macOnly.block(near, nil, near) }
        let saved = macOnly.capture.finish()
        await macOnly.capture.stop()
        guard saved.mic, saved.mac, saved.gaps.count == 1, saved.gaps[0].start == 0, saved.gaps[0].end != nil,
              saved.duration == 7.35 else { throw Problem("Mac audio lost during initial device failures.") }

        let paused = Rig(root)
        await paused.b.delayNextStart()
        try await paused.start(hold: true)
        let deadline = ContinuousClock.now + .seconds(4)
        while !(await paused.b.waiting) {
            guard ContinuousClock.now < deadline else { throw Problem("Alternative start not suspended.") }
            try await Task.sleep(for: .milliseconds(1))
        }
        for _ in 0..<10 { try await paused.block(near, nil, silent, wait: false) }
        _ = paused.capture.finish()
        paused.send(near, await paused.b.feed, step: 1024, position: paused.frame)
        while await paused.a.active {
            guard ContinuousClock.now < deadline else { throw Problem("Spare stalled shutdown of the working mic.") }
            try await Task.sleep(for: .milliseconds(1))
        }
        await paused.b.resume()
        let recorded = try await paused.finish()
        guard recorded.count == 24000, await paused.b.attempts.count == 1 else { throw Problem("Late alternate wrote audio.") }
        print("ROUTE LIFECYCLE PASSED · manual, failed start, mute, disabled routes, delayed stop and no spare files")
    }

    private static func speech(_ root: URL) async throws {
        let bytes = try Data(contentsOf: URL(filePath: "near.pcm"))
        let voice = bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let s = Rig(root)
        try await s.start()
        for i in 0..<min(voice.count / size, 160) {
            let ix = (i*size)..<((i+1)*size)
            let noisy = ix.map { voice[$0] * 1.2 + 0.12 * remote($0+7421) }
            try await s.block(noisy, Array(voice[ix]), silent)
        }
        let samples = try await s.finish()
        let error = zip(samples.suffix(48000),voice.prefix(samples.count).suffix(48000)).map { abs($0-$1) }.max()!
        print("SYNTHESIZED SPEECH", s.route, s.switches, "final second max error", error)
        guard s.route == ["Internal","USB"], error < 0.001 else { throw Problem("Noisy input retained on spoken words.") }
    }
}
