import AVFoundation
import Speech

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
