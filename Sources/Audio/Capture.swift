import AVFoundation
import ScreenCaptureKit

struct RecordingStatus: Equatable {
    var mic: InputState = .waiting
    var mac: InputState = .off
    var device: String?
    var muted = false
    var power: Float = 0
    var shouldStop = false
    var noAudio: Bool { mic.lost && mac.lost }

    func micLabel(_ name: String) -> String {
        let input = device ?? name
        if muted { return input + " muted" }
        return switch mic {
        case .missing: "Reconnecting to " + input + "…"
        case .storage: "Cannot save microphone audio"
        case .recovered: input + " reconnected"
        case .active: input + " active"
        case .quiet: input + " ready"
        default: "Waiting for " + input + "…"
        }
    }

    var macLabel: String {
        switch mac {
        case .off: ""
        case .unavailable: "Mac audio unavailable. Check Screen & System Audio Recording access."
        case .missing: "Mac audio interrupted"
        case .storage: "Cannot save Mac audio"
        case .recovered: "Mac audio resumed"
        case .active: "Mac audio active"
        default: "Mac audio quiet"
        }
    }
}

struct RecordingResult {
    var duration = 0.0
    var mic = false
    var mac = false
    var micSignal = false
    var requestedMac = false
    var gaps = [AudioGap]()
    var report: MicrophoneReport?

    func apply(to meeting: inout Meeting) {
        meeting.duration = duration
        if !mic && mac { meeting.source = "mac.caf" }
        meeting.hasMacAudio = mac
        meeting.gaps = gaps.isEmpty ? nil : gaps
        meeting.microphoneReport = report
        var warnings = [String]()
        if !micSignal && !gaps.contains(where: { !$0.mac }) {
            warnings.append("No signal reached the microphone. Check the input and mute setting.")
        }
        if requestedMac && !mac && !gaps.contains(where: { $0.mac }) {
            warnings.append("Mac audio was unavailable.")
        }
        if gaps.count <= 2 {
            warnings.append(contentsOf: gaps.map(\.description))
        } else {
            warnings.append("\(gaps.count) audio interruptions.")
            if let failure = gaps.first(where: \.storage) { warnings.append(failure.description) }
        }
        meeting.warning = warnings.joined(separator: " ")
    }
}

@MainActor final class Capture {
    private let queue = DispatchQueue(label: "app.openscribe.audio")
    private let automatic: AutomaticInputs?
    private let microphone: any MicrophoneSource
    private let clock: @Sendable () -> Double
    private let mixer = LiveMixer()
    private var stream: SCStream?
    private var mic: Track?
    private var track: Track?
    private var input: Microphones.Input?
    private var requestedMac = false
    private var started = 0.0
    private var captions: Task<Void, Never>?
    private(set) var retry: Task<Void, Never>?
    private var nextAttempt = 0.0
    private var result: RecordingResult?
    var duration: Double { clock() - started }

    init(microphone: any MicrophoneSource = Microphone(), automatic: AutomaticInputs? = nil,
         clock: @escaping @Sendable () -> Double = { Track.now }) {
        self.automatic = automatic
        self.microphone = microphone
        self.clock = clock
    }

    func makeMacTrack(in folder: URL) -> Track {
        Track(folder: folder, mac: true, queue: queue, mixer: mixer, clock: clock)
    }

    func start(in folder: URL, source: AudioSource, input: Microphones.Input, language: String, models: URL,
               caption: @escaping @Sendable (LiveTranscript) -> Void) async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw Problem("Allow microphone access in System Settings → Privacy & Security, then try again.")
        }
        var mac: Track?
        if source != .microphone {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard let display = content.displays.first else { throw Problem("No display available.") }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let configuration = SCStreamConfiguration()
                configuration.width = 2
                configuration.height = 2
                configuration.minimumFrameInterval = CMTime(seconds: 1, preferredTimescale: 600)
                configuration.capturesAudio = true
                configuration.excludesCurrentProcessAudio = true
                configuration.sampleRate = 48000
                configuration.channelCount = 2
                let sink = makeMacTrack(in: folder)
                let capture = SCStream(filter: filter, configuration: configuration, delegate: sink)
                try capture.addStreamOutput(sink, type: .audio, sampleHandlerQueue: queue)
                try await capture.startCapture()
                stream = capture
                mac = sink
            } catch {
                if source == .both {
                    throw Problem("Mac audio could not start. Check Screen & System Audio Recording access or choose Microphone only. \(error.localizedDescription)")
                }
            }
        }
        try await begin(in: folder, source: source, input: input, mac: mac)
        captions = Task { [blocks = mixer.blocks.stream] in
            do {
                try await LiveSpeech.listen(blocks, language: language, models: models, update: caption)
            } catch {
                if !Task.isCancelled { caption(LiveTranscript(issue: "Recording continues. " + error.localizedDescription)) }
            }
        }
    }

    func begin(in folder: URL, source: AudioSource, input: Microphones.Input, mac: Track?) async throws {
        let sink = Track(folder: folder, mac: false, queue: queue, mixer: mixer, clock: clock)
        mic = sink
        track = mac
        self.input = input
        requestedMac = source != .microphone
        if let automatic {
            try await automatic.open(input, output: sink, mac: mac, clock: clock)
        } else {
            try await microphone.start(queue.sync { sink.newFeed(input) }, input: input)
        }
        started = clock()
        automatic?.begin(started)
        queue.sync {
            mixer.begin(automatic: source == .automatic, comparing: automatic != nil)
            sink.begin(started)
            mac?.begin(started)
        }
    }

    func poll() -> RecordingStatus {
        guard result == nil, let mic, let input else { return RecordingStatus(shouldStop: true) }
        let now = clock()
        automatic?.poll(at: now)
        var status = queue.sync {
            let local = mic.state(at: now)
            let remote = track?.state(at: now) ?? (requestedMac ? .unavailable : .off)
            let last = max(mic.lastBuffer, track?.lastBuffer ?? started)
            // Keep the meeting open while either source is writing. Give a
            // disconnected mic a bounded chance to return even on its own.
            let stop = local.lost && remote.lost && (local == .storage || now - last >= 15)
            return RecordingStatus(mic: local, mac: remote, power: max(mic.power, track?.power ?? 0), shouldStop: stop)
        }
        if let automatic {
            status.device = automatic.current?.name
            status.muted = automatic.muted
            if status.mic == .storage { automatic.finish() }
            return status
        }
        if !status.shouldStop, status.mic == .missing, retry == nil, now >= nextAttempt {
            retry = Task {
                defer {
                    nextAttempt = clock() + 3
                    retry = nil
                }
                guard !Task.isCancelled, let feed = queue.sync(execute: {
                    mic.state(at: clock()) == .missing ? mic.newFeed(input) : nil
                }) else { return }
                await microphone.stop()
                guard !Task.isCancelled else { return }
                // Starting a session does not establish recovery. Only a new
                // buffer committed by this delegate clears the interruption.
                try? await microphone.start(feed, input: input)
            }
        }
        return status
    }

    func progress(_ initial: RecordingProgress) -> RecordingProgress {
        queue.sync {
            var progress = initial
            progress.microphoneFrames = mic?.frames ?? 0
            progress.macFrames = track?.frames ?? 0
            let gaps = (mic?.gaps.suffix(32) ?? []) + (track?.gaps.suffix(32) ?? [])
            progress.meeting.gaps = gaps.isEmpty ? nil : gaps.sorted { $0.start < $1.start }
            return progress
        }
    }

    // Revoke delegates synchronously when Stop/Quit is pressed. A blocking
    // device start may finish later. Drain it before allowing another meeting.
    func finish() -> RecordingResult {
        if let result { return result }
        let stopFrame = Int64((duration * 48000).rounded())
        retry?.cancel()
        captions?.cancel()
        automatic?.finish()
        let saved = queue.sync {
            let local = mic?.end() ?? false
            let remote = track?.end() ?? false
            mixer.finish()
            let gaps = (mic?.gaps ?? []) + (track?.gaps ?? [])
            var report = mic?.report
            // A confirmed mic outage can outlast *both* files. Count the
            // uncovered tail once without adding silence to either original.
            let terminal = mic?.gaps.last.map { $0.end == nil } == true
            let end = max(track?.frames ?? 0, terminal ? stopFrame : 0)
            let tail = end - (mic?.frames ?? 0)
            if tail > 0 && (terminal || tail >= 12000) { report?.missingFrames += Int(tail) }
            return RecordingResult(duration: max(mic?.duration ?? 0, track?.duration ?? 0),
                mic: local, mac: remote, micSignal: mic?.receivedAudio == true, requestedMac: requestedMac,
                gaps: gaps.sorted { $0.start < $1.start }, report: report)
        }
        result = saved
        return saved
    }

    func stop() async {
        _ = finish()
        await retry?.value
        if let stream { try? await stream.stopCapture() }
        if let automatic { await automatic.stop() } else { await microphone.stop() }
        stream = nil
        track = nil
        mic = nil
    }
}
