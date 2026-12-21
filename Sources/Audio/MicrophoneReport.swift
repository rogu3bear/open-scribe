import Foundation

// Only aggregate counts travel with the meeting. No per-device history,
// identifiers, speech features or evaluation audio leave the capture queue.
struct MicrophoneReport: Codable, Equatable, Sendable {
    var voiceWindows = 0
    var clearWindows = 0
    var quietWindows = 0
    var clippedFrames = 0
    var missingFrames = 0
    var coveredFrames = 0
    var switches = 0
    var verified = 0
    var reversals = 0
    // Older meetings have no information about the input transport.
    var bluetoothFrames: Int?
}

// Measure the mono track actually written, including manual input and fades.
// At most one 50 ms window is needed across arbitrarily sized callbacks.
struct MicrophoneMeter {
    var report = MicrophoneReport()
    private var window = [Float]()

    mutating func add(_ samples: [Float], gap: Int) {
        if gap > 0 {
            report.missingFrames += gap
            window.removeAll(keepingCapacity: true)
        }
        report.clippedFrames += samples.count { abs($0) >= 0.999 }
        var offset = 0
        while offset < samples.count {
            let end = min(offset + MeetingMix.frames - window.count, samples.count)
            window.append(contentsOf: samples[offset..<end])
            offset = end
            guard window.count == MeetingMix.frames else { continue }
            let quality = SpeechQuality(window, clean: window)
            window.removeAll(keepingCapacity: true)
            guard quality.power > 0.0003, quality.voiced > 0.38 else { continue }
            report.voiceWindows += 1
            if quality.power < 0.004 { report.quietWindows += 1 }
            else if quality.score > 0.12 { report.clearWindows += 1 }
        }
    }
}
