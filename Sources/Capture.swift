import AVFoundation
import ScreenCaptureKit
import CoreAudio

// Choose a device only for this session. Never change the system input or output.
struct Microphones: Equatable, Sendable {
    struct Input: Equatable, Sendable {
        let id, name: String
        let transport: UInt32
        var bluetooth: Bool {
            transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        }
    }
    let system: Input?
    let builtIn: Input?

    func selected(useSystem: Bool) -> Input? {
        if !useSystem, system?.bluetooth == true, let builtIn { return builtIn }
        return system ?? builtIn
    }

    static func current() -> Microphones {
        func input(_ device: AVCaptureDevice) -> Input? {
            guard device.isConnected, !device.isSuspended else { return nil }
            return Input(id: device.uniqueID, name: device.localizedName, transport: UInt32(bitPattern: device.transportType))
        }
        let system = AVCaptureDevice.default(for: .audio).flatMap(input)
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
        let builtIn = devices.devices.compactMap(input).first { $0.transport == kAudioDeviceTransportTypeBuiltIn }
        return Microphones(system: system, builtIn: builtIn)
    }
}

protocol MicrophoneSource: Sendable {
    func start(_ feed: MicrophoneFeed, input: Microphones.Input) async throws
    func stop() async
}

// Serialize blocking AVFoundation calls away from the UI and the file writers.
// A reopened session gets a new delegate but writes to the original Track.
private actor Microphone: MicrophoneSource {
    private var session: AVCaptureSession?
    private var delegate: MicrophoneFeed?

    func start(_ feed: MicrophoneFeed, input route: Microphones.Input) throws {
        try Task.checkCancellation()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let device = AVCaptureDevice(uniqueID: route.id), device.isConnected, !device.isSuspended else {
            throw Problem("The selected microphone is unavailable. Check the input and microphone access.")
        }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
        ]
        output.setSampleBufferDelegate(feed, queue: feed.queue)
        guard session.canAddInput(input) else { throw Problem("Cannot use the selected microphone.") }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw Problem("Cannot capture microphone audio.") }
        session.addOutput(output)
        try Task.checkCancellation()
        delegate = feed
        self.session = session
        session.startRunning()
        guard session.isRunning, !Task.isCancelled else {
            stop()
            throw Problem("The microphone did not start. Check the input device.")
        }
    }

    func stop() {
        session?.stopRunning()
        session = nil
        delegate = nil
    }
}

struct RecordingStatus: Equatable {
    var mic: InputState = .waiting
    var mac: InputState = .off
    var power: Float = 0
    var shouldStop = false
    var noAudio: Bool { mic.lost && mac.lost }

    func micLabel(_ input: String) -> String {
        switch mic {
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

    func apply(to meeting: inout Meeting) {
        meeting.duration = duration
        if !mic && mac { meeting.source = "mac.caf" }
        meeting.hasMacAudio = mac
        meeting.gaps = gaps.isEmpty ? nil : gaps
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

    init(microphone: any MicrophoneSource = Microphone(), clock: @escaping @Sendable () -> Double = { Track.now }) {
        self.microphone = microphone
        self.clock = clock
    }

    func makeMacTrack(in folder: URL) -> Track {
        Track(folder: folder, mac: true, queue: queue, mixer: mixer, clock: clock)
    }

    func start(in folder: URL, source: AudioSource, input: Microphones.Input, language: String,
               caption: @escaping @Sendable (String) -> Void) async throws {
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
                try await LiveSpeech.listen(blocks, language: language, update: caption)
            } catch {
                if !Task.isCancelled { caption("Recording continues. " + error.localizedDescription) }
            }
        }
    }

    func begin(in folder: URL, source: AudioSource, input: Microphones.Input, mac: Track?) async throws {
        let sink = Track(folder: folder, mac: false, queue: queue, mixer: mixer, clock: clock)
        mic = sink
        track = mac
        self.input = input
        requestedMac = source != .microphone
        try await microphone.start(queue.sync { sink.newFeed() }, input: input)
        started = clock()
        queue.sync {
            mixer.begin(automatic: source == .automatic)
            sink.begin(started)
            mac?.begin(started)
        }
    }

    func poll() -> RecordingStatus {
        guard result == nil, let mic, let input else { return RecordingStatus(shouldStop: true) }
        let now = clock()
        let status = queue.sync {
            let local = mic.state(at: now)
            let remote = track?.state(at: now) ?? (requestedMac ? .unavailable : .off)
            let last = max(mic.lastBuffer, track?.lastBuffer ?? started)
            // Keep the meeting open while either source is writing. Give a
            // disconnected mic a bounded chance to return even on its own.
            let stop = local.lost && remote.lost && (local == .storage || now - last >= 15)
            return RecordingStatus(mic: local, mac: remote, power: max(mic.power, track?.power ?? 0), shouldStop: stop)
        }
        if !status.shouldStop, status.mic == .missing, retry == nil, now >= nextAttempt {
            retry = Task {
                defer {
                    nextAttempt = clock() + 3
                    retry = nil
                }
                guard !Task.isCancelled, let feed = queue.sync(execute: {
                    mic.state(at: clock()) == .missing ? mic.newFeed() : nil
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

    // Revoke delegates synchronously when Stop/Quit is pressed. A blocking
    // device start may finish later. Drain it before allowing another meeting.
    func finish() -> RecordingResult {
        if let result { return result }
        retry?.cancel()
        captions?.cancel()
        let saved = queue.sync {
            let local = mic?.end() ?? false
            let remote = track?.end() ?? false
            mixer.finish()
            let gaps = (mic?.gaps ?? []) + (track?.gaps ?? [])
            return RecordingResult(duration: max(mic?.duration ?? 0, track?.duration ?? 0),
                mic: local, mac: remote, micSignal: mic?.receivedAudio == true, requestedMac: requestedMac,
                gaps: gaps.sorted { $0.start < $1.start })
        }
        result = saved
        return saved
    }

    func stop() async {
        _ = finish()
        await retry?.value
        await microphone.stop()
        if let stream { try? await stream.stopCapture() }
        stream = nil
        track = nil
        mic = nil
    }
}
