import AVFoundation

enum AudioSource: String, CaseIterable {
    case automatic = "Automatic (mic + Mac)"
    case microphone = "Microphone only"
    case both = "Microphone + Mac audio"
}

// Both capture callbacks supply 48 kHz samples on the same host timeline.
// Delay preview briefly to absorb jitter. A slow recognizer may drop
// preview blocks, but never blocks either file writer.
private struct LiveBlock {
    static let size = MeetingMix.frames
    var mic = [Float](repeating: 0, count: size)
    var left = [Float](repeating: 0, count: size)
    var right = [Float](repeating: 0, count: size)
}

struct LiveAudio: Sendable {
    let samples: [Float]
    let vote: Int8
    let index: Int
}

final class LiveMixer {
    let blocks = AsyncStream.makeStream(of: LiveAudio.self, bufferingPolicy: .bufferingNewest(50))
    private var pending = [Int: LiveBlock]()
    private var last = -1
    private var mix = MeetingMix(automatic: true)

    private var delay = 3
    // The router may still supply up to five earlier speech blocks during
    // a confirmed outage. Only hold preview while that decision is pending.
    var awaitingMicrophone: Int?
    func begin(automatic: Bool, comparing: Bool = false) {
        mix = MeetingMix(automatic: automatic)
        delay = comparing ? 7 : 3
    }

    // Called only on the shared capture queue. Allow extra time for input comparison.
    func add(_ samples: [Float], at offset: Int, mac: Bool, right: [Float]? = nil) {
        var i = 0
        while i < samples.count {
            let index = (offset + i) / LiveBlock.size
            let start = (offset + i) % LiveBlock.size
            let n = min(samples.count - i, LiveBlock.size - start)
            if index > last {
                if mac {
                    pending[index, default: LiveBlock()].left[start..<start+n] = samples[i..<i+n]
                    pending[index, default: LiveBlock()].right[start..<start+n] = (right ?? samples)[i..<i+n]
                } else {
                    pending[index, default: LiveBlock()].mic[start..<start+n] = samples[i..<i+n]
                }
                let through = max(index - delay - 6, min(index - delay, (awaitingMicrophone ?? index) - 1))
                if through > last { flush(through: through) }
            }
            i += n
        }
    }

    private func flush(through index: Int) {
        for key in pending.keys.sorted() where key <= index {
            guard let block = pending.removeValue(forKey: key) else { continue }
            let mixed = mix.process(mic: block.mic, left: block.left, right: block.right)
            blocks.continuation.yield(LiveAudio(samples: mixed.speech, vote: mixed.vote, index: key))
        }
        last = index
    }

    func finish() {
        flush(through: pending.keys.max() ?? last)
        blocks.continuation.finish()
    }
}
