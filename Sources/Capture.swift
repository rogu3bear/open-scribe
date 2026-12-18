import AVFoundation
import ScreenCaptureKit

// Separate originals, one serial queue and one host clock for both sources.
final class Track: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue: DispatchQueue
    let url: URL
    let mac: Bool
    let mixer: LiveMixer
    private var start: Double?
    private var writer: AVAudioFile?
    private var failed = false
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
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples))
            else { fail(); return }
            buffer.frameLength = buffer.frameCapacity
            let result = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0,
                frameCount: Int32(sample.numSamples), into: buffer.mutableAudioBufferList)
            guard result == noErr, let channels = buffer.floatChannelData else { fail(); return }
            let position = sample.presentationTimeStamp.seconds - start
            guard position.isFinite, position >= 0 else { return }
            if writer == nil {
                var settings = format.settings
                settings[AVLinearPCMIsNonInterleaved] = false
                writer = try AVAudioFile(forWriting: url, settings: settings,
                                         commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            }
            guard let writer, writer.processingFormat == format else { fail(); return }
            let gap = position - Double(frames) / format.sampleRate
            guard gap < 30 else { fail(); return }
            if gap > 0.04, let silence = AVAudioPCMBuffer(pcmFormat: format,
                frameCapacity: AVAudioFrameCount(gap * format.sampleRate)) {
                silence.frameLength = silence.frameCapacity
                for item in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
                    if let data = item.mData { memset(data, 0, Int(item.mDataByteSize)) }
                }
                try writer.write(from: silence)
                frames += Int64(silence.frameLength)
            }
            try writer.write(from: buffer)
            let count = Int(format.channelCount)
            var mono = [Float](repeating: 0, count: sample.numSamples)
            for c in 0..<count {
                for i in mono.indices {
                    let value = format.isInterleaved ? channels[0][i * count + c] : channels[c][i]
                    mono[i] += value / Float(count)
                }
            }
            lastBuffer = Self.now
            let rms = Audio.power(mono[...])
            if rms > 0.001 {
                lastSignal = lastBuffer
                level = sqrt(rms)
            }
            mixer.add(mono, at: Int(frames), mac: mac)
            frames += Int64(buffer.frameLength)
        } catch { fail() }
    }
}

// Session configuration, blocking start and stop are serialized by Capture.
private final class Microphone: @unchecked Sendable {
    private let session = AVCaptureSession()

    @concurrent func start(_ sink: Track) async throws {
        guard let device = AVCaptureDevice.default(for: .audio) else { throw Problem("No microphone connected.") }
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
        ]
        output.setSampleBufferDelegate(sink, queue: sink.queue)
        guard session.canAddInput(input) else { throw Problem("Cannot use the default microphone.") }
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
    var status: (mic: Float, mac: Float) { queue.sync { (mic?.power ?? 0, track?.power ?? 0) } }
    var duration: Double { Track.now - started }

    func start(in folder: URL, source: AudioSource, language: String,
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
                warning("Mac audio unavailable. Recording microphone only.")
            }
        }
        let sink = Track(folder: folder, mac: false, queue: queue, mixer: mixer, report: warning)
        mic = sink
        try await microphone.start(sink)
        started = Track.now
        queue.sync {
            sink.begin(started)
            track?.begin(started)
        }
        captions = Task { [blocks = mixer.blocks.stream] in
            do {
                try await LiveSpeech.listen(blocks, language: language, automatic: source == .automatic, update: caption)
            } catch {
                if !Task.isCancelled { caption("Recording continues. " + error.localizedDescription) }
            }
        }
    }

    func stop() async -> Bool {
        let saved = queue.sync {
            _ = mic?.end()
            mixer.blocks.continuation.finish()
            return track?.end() ?? false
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
