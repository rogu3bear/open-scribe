import AVFoundation
import ScreenCaptureKit
import CoreAudio

// Separate originals, one serial queue and one host clock for both sources.
final class Track: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue: DispatchQueue
    let url: URL
    let mac: Bool
    let mixer: LiveMixer
    private var start: Double?
    private var writer: AVAudioFile?
    private var failed = false
    private(set) var receivedAudio = false
    private var frames: Int64 = 0
    private var lastBuffer = 0.0
    private var lastSignal = 0.0
    private var level: Float = 0
    let report: @Sendable (String) -> Void

    init(folder: URL, mac: Bool, queue: DispatchQueue, mixer: LiveMixer, report: @escaping @Sendable (String) -> Void) {
        self.url = folder.appending(path: mac ? "mac.caf" : "microphone.caf")
        self.mac = mac
        self.queue = queue
        self.mixer = mixer
        self.report = report
    }

    func begin(_ time: Double) {
        start = time
        lastBuffer = time
    }

    func end() -> Bool {
        start = nil
        writer?.close()
        writer = nil
        return frames > 0
    }

    var running: Bool { !failed && Self.now - lastBuffer < 3 }
    var power: Float { !failed && Self.now - lastSignal < 0.65 ? level : 0 }
    static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [self] in if start != nil { fail() } }
    }

    private func fail() {
        guard !failed else { return }
        failed = true
        if mac { report("Mac audio stopped. The microphone is still being recorded.") }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        write(sampleBuffer)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { write(sample) }
    }

    func write(_ sample: CMSampleBuffer) {
        guard let start, !failed, sample.isValid, sample.numSamples > 0 else { return }
        do {
            guard let description = sample.formatDescription,
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
                  let format = AVAudioFormat(streamDescription: asbd), format.sampleRate == 48000,
                  format.channelCount == 1 || (mac && format.channelCount == 2) else { fail(); return }
            let delta = (sample.presentationTimeStamp.seconds - start) * format.sampleRate - Double(frames)
            guard delta.isFinite, abs(delta) < 30 * format.sampleRate else { fail(); return }
            // Clip the pre-roll and duplicated samples. Keep real gaps on the
            // host clock without chasing sub-millisecond device jitter.
            let correction = frames == 0 || abs(delta) >= 48 ? Int(delta.rounded()) : 0
            let skip = max(0, -correction)
            let length = sample.numSamples - skip
            guard length > 0 else { return }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length))
            else { fail(); return }
            buffer.frameLength = buffer.frameCapacity
            let result = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: Int32(skip),
                frameCount: Int32(length), into: buffer.mutableAudioBufferList)
            guard result == noErr, let channels = buffer.floatChannelData else { fail(); return }
            if writer == nil {
                var settings = format.settings
                settings[AVLinearPCMIsNonInterleaved] = false
                writer = try AVAudioFile(forWriting: url, settings: settings,
                                         commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            }
            guard let writer, writer.processingFormat == format else { fail(); return }
            if correction > 0 {
                guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(correction))
                else { fail(); return }
                silence.frameLength = silence.frameCapacity
                for item in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
                    if let data = item.mData { memset(data, 0, Int(item.mDataByteSize)) }
                }
                try writer.write(from: silence)
                frames += Int64(silence.frameLength)
            }
            try writer.write(from: buffer)
            let count = Int(format.channelCount)
            func channel(_ index: Int) -> [Float] {
                if format.isInterleaved && count > 1 {
                    return (0..<length).map { channels[0][$0 * count + index] }
                }
                return Array(UnsafeBufferPointer(start: channels[index], count: length))
            }
            let left = channel(0)
            let right = count == 2 ? channel(1) : left
            lastBuffer = Self.now
            let rms = max(Audio.power(left[...]), Audio.power(right[...]))
            if rms > 0.000001 { receivedAudio = true }
            if rms > 0.001 {
                lastSignal = lastBuffer
                level = sqrt(rms)
            }
            mixer.add(left, at: Int(frames), mac: mac, right: right)
            frames += Int64(buffer.frameLength)
        } catch { fail() }
    }
}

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

// Session configuration, blocking start and stop are serialized by Capture.
private final class Microphone: @unchecked Sendable {
    private let session = AVCaptureSession()

    @concurrent func start(_ sink: Track, input route: Microphones.Input) async throws {
        guard let device = AVCaptureDevice(uniqueID: route.id), device.isConnected, !device.isSuspended else {
            throw Problem("The selected microphone disconnected. Check the input and try again.")
        }
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
        ]
        output.setSampleBufferDelegate(sink, queue: sink.queue)
        guard session.canAddInput(input) else { throw Problem("Cannot use the selected microphone.") }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw Problem("Cannot capture microphone audio.") }
        session.addOutput(output)
        session.startRunning()
        guard session.isRunning else { throw Problem("The microphone did not start. Check the input device.") }
    }

    @concurrent func stop() async { session.stopRunning() }
}

@MainActor final class Capture {
    private let queue = DispatchQueue(label: "app.openscribe.audio")
    private let microphone = Microphone()
    private let mixer = LiveMixer()
    private var stream: SCStream?
    private var mic: Track?
    private var track: Track?
    private var started = 0.0
    private var captions: Task<Void, Never>?
    var isRecording: Bool { queue.sync { mic?.running == true } }
    var status: (mic: Float, mac: Float, ready: Bool) {
        queue.sync { (mic?.power ?? 0, track?.power ?? 0, mic?.receivedAudio == true) }
    }
    var duration: Double { Track.now - started }

    func start(in folder: URL, source: AudioSource, input: Microphones.Input, language: String,
               caption: @escaping @Sendable (String) -> Void,
               warning: @escaping @Sendable (String) -> Void) async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw Problem("Allow microphone access in System Settings → Privacy & Security, then try again.")
        }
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
                let sink = Track(folder: folder, mac: true, queue: queue, mixer: mixer, report: warning)
                let capture = SCStream(filter: filter, configuration: configuration, delegate: sink)
                try capture.addStreamOutput(sink, type: .audio, sampleHandlerQueue: queue)
                try await capture.startCapture()
                stream = capture
                track = sink
            } catch {
                if source == .both {
                    throw Problem("Mac audio could not start. Check Screen & System Audio Recording access or choose Microphone only. \(error.localizedDescription)")
                }
                warning("Recording microphone only. Check Screen & System Audio Recording access for Mac audio.")
            }
        }
        let sink = Track(folder: folder, mac: false, queue: queue, mixer: mixer, report: warning)
        mic = sink
        try await microphone.start(sink, input: input)
        started = Track.now
        queue.sync {
            mixer.begin(automatic: source == .automatic)
            sink.begin(started)
            track?.begin(started)
        }
        captions = Task { [blocks = mixer.blocks.stream] in
            do {
                try await LiveSpeech.listen(blocks, language: language, update: caption)
            } catch {
                if !Task.isCancelled { caption("Recording continues. " + error.localizedDescription) }
            }
        }
    }

    func stop() async -> (mic: Bool, mac: Bool) {
        let saved = queue.sync {
            let savedMic = mic?.end() ?? false
            let savedMac = track?.end() ?? false
            mixer.finish()
            return (savedMic, savedMac)
        }
        captions?.cancel()
        await microphone.stop()
        if let stream { try? await stream.stopCapture() }
        stream = nil
        track = nil
        mic = nil
        return saved
    }
}
