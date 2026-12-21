import AVFoundation
import ScreenCaptureKit

enum InputState {
    case off, unavailable, waiting, quiet, active, missing, recovered, storage

    var lost: Bool { self == .missing || self == .storage || self == .unavailable || self == .off }
}

// One file writer per source, one serial queue and one host clock for the meeting.
// Only the microphone delegate changes when a device is reopened.
final class Track: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue: DispatchQueue
    let url: URL
    let mac: Bool
    let mixer: LiveMixer
    private let clock: @Sendable () -> Double
    private var start: Double?
    private var writer: AVAudioFile?
    private var meter = MicrophoneMeter()
    var report: MicrophoneReport { meter.report }
    private(set) var receivedAudio = false
    private(set) var frames: Int64 = 0
    private(set) var lastBuffer = 0.0
    private(set) var gaps = [AudioGap]()
    private var missing = false
    private var storageFailure = false
    private var recoveredAt = -Double.infinity
    private var lastSignal = -Double.infinity
    private var level: Float = 0
    private weak var currentFeed: MicrophoneFeed?
    weak var comparison: InputRouter?

    init(folder: URL, mac: Bool, queue: DispatchQueue, mixer: LiveMixer,
         clock: @escaping @Sendable () -> Double = { Track.now }) {
        self.url = folder.appending(path: mac ? "mac.caf" : "microphone.caf")
        self.mac = mac
        self.queue = queue
        self.mixer = mixer
        self.clock = clock
    }

    func newFeed(_ input: Microphones.Input) -> MicrophoneFeed {
        let feed = MicrophoneFeed(queue: queue, bluetooth: input.bluetooth) { [weak self] sender, sample in
            self?.write(sample, from: sender)
        }
        currentFeed = feed
        return feed
    }

    func begin(_ time: Double) {
        start = time
        lastBuffer = time
    }

    func end() -> Bool {
        if start != nil {
            _ = state(at: clock())
            if missing || storageFailure {
                gaps.append(AudioGap(mac: mac, start: duration, end: nil, storage: storageFailure))
            }
        }
        currentFeed = nil
        start = nil
        writer?.close()
        writer = nil
        return frames > 0
    }

    var duration: Double { Double(frames) / 48000 }
    var power: Float { !missing && !storageFailure && clock() - lastSignal < 0.65 ? level : 0 }
    static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    func state(at time: Double) -> InputState {
        if storageFailure { return .storage }
        if time - lastBuffer >= 3 { missing = true }
        if missing { return .missing }
        if time - recoveredAt < 5 { return .recovered }
        if !mac && !receivedAudio { return .waiting }
        return power > 0 ? .active : .quiet
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [self] in missing = true }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { write(sample) }
    }

    func write(_ sample: CMSampleBuffer, from feed: MicrophoneFeed? = nil) {
        guard let start, !storageFailure, sample.isValid, sample.numSamples > 0,
              feed == nil || currentFeed === feed,
              let description = sample.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: asbd), format.sampleRate == 48000,
              format.channelCount == 1 || (mac && format.channelCount == 2) else { return }
        let stamp = sample.presentationTimeStamp.seconds
        let now = clock()
        // Reject impossible timestamps, not legitimate long outages. Keep the
        // host timeline, trim pre-roll/duplicates and ignore sub-ms jitter.
        guard stamp.isFinite, stamp <= now + 1, stamp >= start - 30 else { return }
        let delta = (stamp - start) * format.sampleRate - Double(frames)
        let correction = frames == 0 || abs(delta) >= 48 ? Int(delta.rounded()) : 0
        let skip = max(0, -correction)
        let length = sample.numSamples - skip
        guard length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)) else { return }
        buffer.frameLength = buffer.frameCapacity
        let result = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: Int32(skip),
            frameCount: Int32(length), into: buffer.mutableAudioBufferList)
        guard result == noErr, let channels = buffer.floatChannelData else { return }
        persist(buffer, channels: channels, correction: correction, now: now,
                bluetoothFrames: feed?.bluetooth == true ? length : 0)
    }

    // Automatic input comparison emits one mono stream, never one file per device.
    func confirmChange() { meter.report.verified += 1 }

    func writeMono(_ data: [Float], at frame: Int, covered: Int = 0, missing: Int = 0,
                   switched: Bool = false, reverted: Bool = false, bluetoothFrames: Int = 0) {
        guard start != nil, !storageFailure, frame >= frames, !data.isEmpty,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count)),
              let channels = buffer.floatChannelData else { return }
        buffer.frameLength = buffer.frameCapacity
        data.withUnsafeBufferPointer { channels[0].update(from: $0.baseAddress!, count: $0.count) }
        persist(buffer, channels: channels, correction: frame - Int(frames), now: clock(), bluetoothFrames: bluetoothFrames)
        if frames == frame + data.count {
            meter.report.coveredFrames += covered
            meter.report.missingFrames += missing
            if switched { meter.report.switches += 1 }
            if reverted { meter.report.reversals += 1 }
        }
    }

    private func persist(_ buffer: AVAudioPCMBuffer, channels: UnsafePointer<UnsafeMutablePointer<Float>>,
                         correction: Int, now: Double, bluetoothFrames: Int) {
        let format = buffer.format
        let length = Int(buffer.frameLength)
        do {
            if writer == nil {
                var settings = format.settings
                settings[AVLinearPCMIsNonInterleaved] = false
                writer = try AVAudioFile(forWriting: url, settings: settings,
                                         commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            }
            guard let writer, writer.processingFormat == format else { return }
            if correction > 0 { try pad(correction, writer: writer) }
            try writer.write(from: buffer)
        } catch {
            storageFailure = true
            return
        }
        if missing || correction >= 3 * 48000 || (!mac && frames > 0 && correction >= 12000) {
            if correction > 0 {
                gaps.append(AudioGap(mac: mac, start: duration, end: duration + Double(correction)/48000, storage: false))
            }
            missing = false
            recoveredAt = now
        }
        frames += Int64(max(0, correction))
        let count = Int(format.channelCount)
        func channel(_ index: Int) -> [Float] {
            if format.isInterleaved && count > 1 {
                return (0..<length).map { channels[0][$0 * count + index] }
            }
            return Array(UnsafeBufferPointer(start: channels[index], count: length))
        }
        let left = channel(0)
        let right = count == 2 ? channel(1) : left
        if !mac {
            meter.add(left, gap: max(0, correction))
            meter.report.bluetoothFrames = (meter.report.bluetoothFrames ?? 0) + bluetoothFrames
        }
        lastBuffer = now
        let rms = max(Audio.power(left[...]), Audio.power(right[...]))
        if rms > 0.000001 { receivedAudio = true }
        if rms > 0.001 {
            lastSignal = lastBuffer
            level = sqrt(rms)
        }
        if mac { comparison?.reference(left, right, at: Int(frames)) }
        mixer.add(left, at: Int(frames), mac: mac, right: right)
        frames += Int64(buffer.frameLength)
    }

    private func pad(_ count: Int, writer: AVAudioFile) throws {
        guard let silence = AVAudioPCMBuffer(pcmFormat: writer.processingFormat,
                                              frameCapacity: AVAudioFrameCount(min(count, 48000))) else {
            throw Problem("Cannot allocate gap audio.")
        }
        silence.frameLength = silence.frameCapacity
        for item in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
            if let data = item.mData { memset(data, 0, Int(item.mDataByteSize)) }
        }
        var remaining = count
        while remaining > 0 {
            silence.frameLength = AVAudioFrameCount(min(remaining, Int(silence.frameCapacity)))
            try writer.write(from: silence)
            remaining -= Int(silence.frameLength)
        }
    }
}
