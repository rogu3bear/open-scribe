import AVFoundation
import Speech
import Synchronization

enum LiveSpeech {
    static func listen(_ blocks: AsyncStream<LiveAudio>, language: String, models: URL,
                       update: @escaping @Sendable (LiveTranscript) -> Void) async throws {
        let module = try await Intelligence.transcriber(language, live: true)
        guard await module.availableCompatibleAudioFormats.contains(where: {
            $0.sampleRate == 16000 && $0.channelCount == 1 && $0.commonFormat == .pcmFormatInt16
        }) else { throw Problem("Live transcription is unavailable for this language.") }
        let analyzer = SpeechAnalyzer(modules: [module])
        do {
            let audio = AudioBuffer()
            async let feed: Void = send(blocks, to: analyzer, audio: audio)
            let voices = try? Voices(models: models)
            var committed = LiveSpeakers()
            var cache = [Int: (end: Double, vector: [Float])]()
            for try await result in module.results {
                try Task.checkCancellation()
                let history = audio.history.withLock { $0 }
                let phrases = Intelligence.split(result, duration: history.duration, sources: history.sources)
                var draft = committed
                for phrase in phrases where phrase.end > phrase.start && phrase.start >= 0 {
                    let key = Int(phrase.start * 20)
                    var vector: [Float]?
                    if let saved = cache[key], !result.isFinal, abs(phrase.end - saved.end) < 0.65 {
                        vector = saved.vector
                    } else if let voices, phrase.end - phrase.start >= 0.5 {
                        let samples = history.samples(phrase)
                        if samples.count >= 8000, Audio.power(samples[...]) > 0.0005 {
                            vector = try? samples.withUnsafeBufferPointer {
                                try voices.embedding($0.baseAddress!, length: $0.count)
                            }
                            if let vector { cache[key] = (phrase.end, vector) }
                        }
                    }
                    let side = history.sources.dominant(start: phrase.start, end: phrase.end)
                    var timed = phrase
                    timed.start = history.clock(phrase.start)
                    timed.end = timed.start + phrase.end - phrase.start
                    draft.add(timed, side: side, vector: vector, english: language.hasPrefix("en"),
                              provisional: !result.isFinal)
                }
                if result.isFinal {
                    committed = draft
                    cache.removeAll()
                }
                var view = draft.snapshot
                if voices == nil { view.issue = "Voice matching unavailable. Using audio sources." }
                update(view)
            }
            try await feed
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    // Keep one minute of mixed speech for late results. Analyzer time
    // counts only delivered blocks. The displayed clock follows capture.
    private final class AudioBuffer: Sendable { let history = Mutex(History()) }

    private struct History: Sendable {
        var blocks = [LiveAudio]()
        var offset = 0
        var sources = SourceMap()
        var duration: Double { Double(sources.votes.count) / 20 }

        mutating func append(_ block: LiveAudio) {
            blocks.append(block)
            sources.votes.append(block.vote)
            sources.peaks.append(block.samples.reduce(0) { max($0, abs($1)) })
            if blocks.count > 1220 {
                blocks.removeFirst(20)
                offset += 20
            }
        }

        func clock(_ time: Double) -> Double {
            let index = Int(time * 20) - offset
            guard blocks.indices.contains(index) else { return time }
            return time + Double(blocks[index].index - index - offset) / 20
        }

        func samples(_ phrase: Phrase) -> [Float] {
            let first = Int(phrase.start * 20) - offset
            let end = min(blocks.count, Int(ceil(phrase.end * 20)) - offset)
            guard first >= 0, first < end else { return [] }
            return blocks[first..<end].flatMap(\.samples)
        }
    }

    private static func send(_ blocks: AsyncStream<LiveAudio>, to analyzer: SpeechAnalyzer, audio: AudioBuffer) async throws {
        do {
            let end = try await analyzer.analyzeSequence(blocks.map { block in
                audio.history.withLock { $0.append(block) }
                let samples = block.samples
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
