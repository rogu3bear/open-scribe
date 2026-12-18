import AVFoundation
import Speech

enum AudioSource: String, CaseIterable {
    case automatic = "Automatic (mic + Mac)"
    case microphone = "Microphone only"
    case both = "Microphone + Mac audio"
}

// Both capture callbacks supply 48 kHz mono samples on the same host timeline.
// Delay preview by two blocks to absorb jitter. A slow recognizer may drop
// preview blocks, but never blocks either file writer.
struct LiveBlock: Sendable {
    static let size = 4800
    var mic = [Float](repeating: 0, count: size)
    var mac = [Float](repeating: 0, count: size)

    func input(automatic: Bool) -> AnalyzerInput {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
        buffer.frameLength = buffer.frameCapacity
        let output = buffer.int16ChannelData![0]
        let gains = Audio.gains(mic[...], mac[...], automatic: automatic)
        for i in 0..<1600 {
            var sum: Float = 0
            for j in (3*i)..<(3*i+3) { sum += mic[j] * gains.mic + mac[j] * gains.mac }
            output[i] = Int16(min(1, max(-1, sum / 3)) * 32767)
        }
        return AnalyzerInput(buffer: buffer)
    }
}

final class LiveMixer {
    let blocks = AsyncStream.makeStream(of: LiveBlock.self, bufferingPolicy: .bufferingNewest(25))
    private var pending = [Int: LiveBlock]()
    private var last = -1

    // Called only on the shared capture queue.
    func add(_ samples: [Float], at offset: Int, mac: Bool) {
        var i = 0
        while i < samples.count {
            let index = (offset + i) / LiveBlock.size
            let start = (offset + i) % LiveBlock.size
            let n = min(samples.count - i, LiveBlock.size - start)
            if index > last {
                if mac {
                    pending[index, default: LiveBlock()].mac[start..<start+n] = samples[i..<i+n]
                } else {
                    pending[index, default: LiveBlock()].mic[start..<start+n] = samples[i..<i+n]
                }
                if index > last + 2 {
                    for key in pending.keys.sorted() where key <= index - 2 {
                        if let block = pending.removeValue(forKey: key) { blocks.continuation.yield(block) }
                    }
                    last = index - 2
                }
            }
            i += n
        }
    }
}

enum LiveSpeech {
    static func listen(_ blocks: AsyncStream<LiveBlock>, language: String, automatic: Bool,
                       update: @escaping @Sendable (String) -> Void) async throws {
        let module = try await Intelligence.transcriber(language, live: true)
        guard await module.availableCompatibleAudioFormats.contains(where: {
            $0.sampleRate == 16000 && $0.channelCount == 1 && $0.commonFormat == .pcmFormatInt16
        }) else { throw Problem("Live transcription is unavailable for this language.") }
        let analyzer = SpeechAnalyzer(modules: [module])
        do {
            async let feed: Void = send(blocks, to: analyzer, automatic: automatic)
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

    private static func send(_ blocks: AsyncStream<LiveBlock>, to analyzer: SpeechAnalyzer, automatic: Bool) async throws {
        do {
            let end = try await analyzer.analyzeSequence(blocks.map { $0.input(automatic: automatic) })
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
