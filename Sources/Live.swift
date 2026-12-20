import AVFoundation
import Speech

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

final class LiveMixer {
    let blocks = AsyncStream.makeStream(of: [Float].self, bufferingPolicy: .bufferingNewest(50))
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
            blocks.continuation.yield(mixed.speech)
        }
        last = index
    }

    func finish() {
        flush(through: pending.keys.max() ?? last)
        blocks.continuation.finish()
    }
}

enum LiveSpeech {
    static func listen(_ blocks: AsyncStream<[Float]>, language: String,
                       update: @escaping @Sendable (String) -> Void) async throws {
        let module = try await Intelligence.transcriber(language, live: true)
        guard await module.availableCompatibleAudioFormats.contains(where: {
            $0.sampleRate == 16000 && $0.channelCount == 1 && $0.commonFormat == .pcmFormatInt16
        }) else { throw Problem("Live transcription is unavailable for this language.") }
        let analyzer = SpeechAnalyzer(modules: [module])
        do {
            async let feed: Void = send(blocks, to: analyzer)
            var committed = ""
            for try await result in module.results {
                try Task.checkCancellation()
                let words = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                let preview = String((committed + " " + words).suffix(500))
                if result.isFinal { committed = preview }
                update(preview.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            try await feed
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    private static func send(_ blocks: AsyncStream<[Float]>, to analyzer: SpeechAnalyzer) async throws {
        do {
            let end = try await analyzer.analyzeSequence(blocks.map { samples in
                let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
                buffer.frameLength = buffer.frameCapacity
                for (i, value) in samples.enumerated() {
                    buffer.int16ChannelData![0][i] = Int16(min(1, max(-1, value)) * 32767)
                }
                return AnalyzerInput(buffer: buffer)
            })
            if let end, !Task.isCancelled {
                try await analyzer.finalizeAndFinish(through: end)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
}
