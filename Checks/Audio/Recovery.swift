import AVFoundation
import AppKit
import Synchronization

// Only the device and host clock are synthetic. Use the actual delegates,
// watchdog, file writers, Stop/Quit path, meeting store and playback renderer.
actor TestMicrophone: MicrophoneSource {
    private(set) var attempts = [Microphones.Input]()
    private(set) var feed: MicrophoneFeed?
    private var unavailable = false
    private var pause = false
    private var suspended: CheckedContinuation<Void, Never>?
    private(set) var active = false
    func unplug() { unavailable = true }
    func reconnect() { unavailable = false }
    func delayNextStart() { pause = true }
    var waiting: Bool { suspended != nil }
    func resume() { suspended?.resume(); suspended = nil }
    func start(_ next: MicrophoneFeed, input: Microphones.Input) async throws {
        precondition(!active)
        attempts.append(input)
        if unavailable { throw Problem("Disconnected") }
        feed = next
        if pause {
            pause = false
            await withCheckedContinuation { suspended = $0 }
        }
        active = true
    }
    func stop() { active = false }
}

final class TestClock: Sendable {
    let time = Mutex(100.0)
}

@MainActor final class Session {
    let device = TestMicrophone()
    let route = Microphones.Input(id: "pinned", name: "Selected mic", transport: 0)
    let studio: Studio
    let capture: Capture
    let mac: Track?
    let first: MicrophoneFeed
    let meeting = Meeting(title: "Synthetic", source: "microphone.caf", language: "en-US", automaticMix: true)
    private let clock = TestClock()

    init(_ folder: URL, paired: Bool = true, blockedFile: String? = nil) async throws {
        let library = Library(root: folder.appending(path: meeting.id.uuidString))
        studio = Studio(library: library)
        try studio.prepareRecording(meeting, requestedMac: paired)
        studio.select(meeting.id)
        let capture = Capture(microphone: device, clock: { [clock] in clock.time.withLock { $0 } })
        self.capture = capture
        let root = library.folder(meeting)
        if let blockedFile {
            try FileManager.default.createDirectory(at: root.appending(path: blockedFile), withIntermediateDirectories: false)
        }
        mac = paired ? capture.makeMacTrack(in: root) : nil
        try await capture.begin(in: root, source: paired ? .automatic : .microphone, input: route, mac: mac)
        first = await device.feed!
        studio.didStart(capture)
    }

    func advance(_ tick: Int) { clock.time.withLock { $0 = 100 + Double(tick) / 10 } }

    func send(_ tick: Int, mic: MicrophoneFeed?, remote: Bool = true, silent: Bool = false) {
        advance(tick)
        if let mic { mic.queue.sync { mic.write(Self.buffer(tick, mic: true, silent: silent)) } }
        if remote, let mac { mac.queue.sync { mac.write(Self.buffer(tick, mic: false, silent: silent)) } }
        advance(tick + 1)
        studio.tick()
    }

    nonisolated static func buffer(_ tick: Int, mic: Bool, silent: Bool) -> CMSampleBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: mic ? 1 : 2,
                                   interleaved: mic)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        pcm.frameLength = 4800
        for c in 0..<Int(format.channelCount) {
            for i in 0..<4800 {
                let hz = mic ? 400 : 1000 + 100 * c
                pcm.floatChannelData![c][i] = silent ? 0 : 0.1 * AudioQuality.tone(Double(hz), i)
            }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000),
            presentationTimeStamp: CMTime(value: Int64(1000 + tick) * 4800, timescale: 48000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        precondition(CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: true, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: format.formatDescription, sampleCount: 4800, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr)
        precondition(CMSampleBufferSetDataBufferFromAudioBufferList(sample!, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList) == noErr)
        return sample!
    }

    func wait(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw Problem("Timed out waiting for recovery or teardown.") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func quit(late: MicrophoneFeed? = nil) async throws -> Meeting {
        var replied = false
        precondition(studio.requestQuit { replied = true } == .terminateLater)
        if let late {
            send(42, mic: late, remote: false)
            await device.resume()
        }
        try await wait { replied }
        let saved = try studio.library.load().meetings
        guard saved.count == 1, saved.first?.id == meeting.id, !studio.recording, !studio.savingAudio,
              !(await device.active) else { throw Problem("Quit did not finalize one session.") }
        return saved[0]
    }
}

@MainActor enum RecoveryCheck {
    static func run(_ root: URL) async throws {
        try await recover(root, ticks: 100)
        try await recover(root, ticks: 360)
        try await interruptions(root)
        try await shutdown(root)
    }

    static func read(_ url: URL, channel: Int = 0) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)!
        guard file.processingFormat.sampleRate == 48000, file.processingFormat.channelCount > channel,
              file.processingFormat.commonFormat == .pcmFormatFloat32, !file.processingFormat.isInterleaved else {
            throw Problem("Recovery changed the playback format.")
        }
        var samples = [Float]()
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(4096, file.length - file.framePosition)))
            if buffer.frameLength == 0 { break }
            samples.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![channel], count: Int(buffer.frameLength)))
        }
        guard samples.count == file.length else { throw Problem("Short read of recovery track.") }
        return samples
    }

    private static func recover(_ root: URL, ticks: Int) async throws {
        let s = try await Session(root)
        for t in 0..<10 { s.send(t, mic: s.first) }
        await s.device.unplug()
        let resume = 10 + ticks
        for t in 10..<resume {
            if t == resume - 35 { await s.device.reconnect() }
            s.send(t, mic: nil)
            try await s.wait { s.capture.retry == nil }
            guard s.studio.recording else { throw Problem("Healthy Mac recording stopped at tick \(t).") }
        }
        let attempts = await s.device.attempts
        guard s.studio.signal.mic == .missing, s.studio.signal.mac == .active,
              attempts.count >= 3, attempts.count <= ticks / 25 + 1, attempts.allSatisfy({ $0 == s.route }),
              let fresh = await s.device.feed, fresh !== s.first else { throw Problem("Retry cadence, status or route.") }
        // A stale callback from the retired session cannot close the gap.
        let late = resume - 1
        s.first.queue.sync { s.first.write(Session.buffer(late, mic: true, silent: false)) }
        for t in resume..<(resume + 10) { s.send(t, mic: fresh) }
        guard s.studio.signal.mic == .recovered else { throw Problem("Missing recovery notice.") }
        let m = try await s.quit()
        let library = s.studio.library
        let end = Double(resume) / 10
        let count = (resume + 10) * 4800
        let mic = try read(library.file(m, m.source))
        let mac = try read(library.file(m, "mac.caf"), channel: 1)
        guard mic.count == count, mac.count == count, mic[48000..<(resume*4800)].allSatisfy({ $0 == 0 }),
              mic[1] > 0, mic[resume*4800+1] > 0,
              m.gaps == [AudioGap(mac: false, start: 1, end: end, storage: false)],
              m.duration == end + 1, m.warning.contains(clockText(end)) else { throw Problem("Saved gap or mic frames.") }
        for t in 0..<(resume + 10) {
            let start = Double(t) / 10
            guard AudioQuality.amplitude(mac, 48000, 1100, start, start + 0.1) > 0.099 else {
                throw Problem("Mac audio interrupted at tick \(t).")
            }
        }
        let (ready, map) = try await Audio.render(m, library: library)
        _ = try await Audio.render(m, library: library, listeningOnly: true)
        let listening = try read(library.audio(ready))
        let speech = try AudioQuality.samples(library.speech(ready))
        // With no live recognizer the bounded stream retains the last 50
        // blocks, spanning the transition from Mac-only to both inputs.
        var preview = [Float]()
        for await block in s.mac!.mixer.blocks.stream { preview += block.samples }
        guard preview.count == 40000, speech.count == count / 3,
              zip(preview, speech.suffix(preview.count)).allSatisfy({ abs($0 - $1) < 0.0001 }),
              listening.count == count, ready.duration == m.duration,
              map.votes.count == count / 2400, map.votes[50] == -1, ready.gaps == m.gaps,
              AudioQuality.amplitude(listening, 48000, 400, end-0.5, end) < 0.001,
              AudioQuality.amplitude(listening, 48000, 400, end+0.1, end+0.9) > 0.03,
              AudioQuality.amplitude(speech, 16000, 400, end+0.1, end+0.9) > 0.03 else {
            throw Problem("Listening, recognition or speaker timeline shifted.")
        }
        s.studio.seek(m.gaps![0].start)
        guard abs(s.studio.playhead - 1) < 0.001 else { throw Problem("Cannot seek to the gap.") }
        s.studio.stopPlayback()
        print("RECOVERY PASSED", ticks / 10, "s missing · one meeting · Mac frames", mac.count,
              "· mic resumes at", resume*4800, "· pinned attempts", attempts.count, "·", m.warning)
    }

    private static func interruptions(_ root: URL) async throws {
        let quiet = try await Session(root)
        for t in 0..<60 { quiet.send(t, mic: quiet.first, silent: true) }
        guard quiet.studio.recording, quiet.studio.signal.mic == .waiting, quiet.studio.signal.mac == .quiet,
              await quiet.device.attempts.count == 1 else { throw Problem("Normal silence triggered recovery.") }
        for t in 60..<105 { quiet.send(t, mic: quiet.first, remote: false) }
        guard quiet.studio.signal.mac == .missing, quiet.studio.signal.mic == .active,
              quiet.studio.recording else { throw Problem("Losing Mac audio stopped microphone.") }
        for t in 105..<115 { quiet.send(t, mic: quiet.first) }
        guard quiet.studio.signal.mac == .recovered, try await quiet.quit().gaps ==
                [AudioGap(mac: true, start: 6, end: 10.5, storage: false)] else { throw Problem("Mac recovery marker.") }

        let failed = try await Session(root, blockedFile: "microphone.caf")
        for t in 0..<40 { failed.send(t, mic: failed.first) }
        let before = await failed.device.attempts.count
        guard failed.studio.signal.mic == .storage, failed.studio.recording, before == 1 else {
            throw Problem("Permanent storage failure caused a device retry.")
        }
        let saved = try await failed.quit()
        guard saved.source == "mac.caf", saved.gaps?.first?.storage == true,
              saved.warning.contains("write") else { throw Problem("Lost storage error or Mac fallback.") }
        let remoteFailure = try await Session(root, blockedFile: "mac.caf")
        for t in 0..<10 { remoteFailure.send(t, mic: remoteFailure.first) }
        let localOnly = try await remoteFailure.quit()
        let (audio, _) = try await Audio.render(localOnly, library: remoteFailure.studio.library)
        guard localOnly.hasMacAudio == false, localOnly.gaps?.first?.mac == true, audio.duration == 1 else {
            throw Problem("Broken Mac file blocked processing of surviving microphone.")
        }

        let unavailable = try await Session(root)
        await unavailable.device.unplug()
        for t in 0..<170 {
            unavailable.send(t, mic: t == 0 ? unavailable.first : nil)
            try await unavailable.wait { unavailable.capture.retry == nil }
        }
        guard unavailable.studio.recording, unavailable.studio.signal.mic == .missing,
              unavailable.studio.signal.mac == .active, await unavailable.device.attempts.count > 3 else {
            throw Problem("Repeated failure stopped a healthy source.")
        }
        let partial = try await unavailable.quit()
        guard partial.duration == 17, partial.microphoneReport?.missingFrames == 169 * 4800,
              partial.gaps == [AudioGap(mac: false, start: 0.1, end: nil, storage: false)] else {
            throw Problem("Unrecovered microphone gap not saved.")
        }
        let both = try await Session(root)
        both.send(0, mic: both.first)
        await both.device.unplug()
        both.advance(42)
        both.studio.tick()
        guard both.studio.recording, both.studio.signal.noAudio else { throw Problem("Both unavailable status.") }
        both.advance(166)
        both.studio.tick()
        guard !both.studio.recording, both.studio.savingAudio else { throw Problem("Unbounded empty recording.") }
        let stopped = try await both.quit()
        guard stopped.gaps?.count == 2, stopped.duration == 0.1,
              stopped.microphoneReport?.missingFrames == 165 * 4800 else {
            throw Problem("Stopped after losing both inputs without reporting the missing tail.")
        }
        print("INTERRUPTIONS PASSED · silent buffers · Mac loss and return · storage error · both unavailable")
    }

    private static func shutdown(_ root: URL) async throws {
        for explicitStop in [true,false] {
            let s = try await Session(root, paired: false)
            s.send(0, mic: s.first)
            await s.device.delayNextStart()
            s.advance(42)
            s.studio.tick()
            try await s.wait { await s.device.waiting }
            guard await s.device.waiting, let late = await s.device.feed else { throw Problem("Retry never started.") }
            for _ in 0..<10 { s.studio.tick() }
            if explicitStop { s.studio.stop() }
            let saved = try await s.quit(late: late)
            s.send(43, mic: late, remote: false)
            guard await s.device.attempts.count == 2, !(await s.device.active),
                  saved.microphoneReport?.missingFrames == 41 * 4800,
                  try read(s.studio.library.file(saved, saved.source)).count == 4800,
                  saved.gaps == [AudioGap(mac: false, start: 0.1, end: nil, storage: false)] else {
                throw Problem("Late capture or repeated retry after Stop/Quit.")
            }
        }
        print("STOP AND QUIT PASSED · suspended retry drained · no late writes or duplicate capture")
    }
}
