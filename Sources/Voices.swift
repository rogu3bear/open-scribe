import AVFoundation
import CoreML

struct Phrase: Sendable {
    var start: Double
    var end: Double
    var text: String

    func shouldSplit(before next: Double, through finish: Double, switched: Bool) -> Bool {
        // Keep a continuous sentence together within the model's ten-second window.
        let pause = next - end
        let duration = finish - start
        return switched || pause > 0.48 || duration > 9 ||
            (duration > 4.5 && (pause > 0.18 || text.last.map { ".!?。！？".contains($0) } == true))
    }
}

/// Use a fresh set of voice centroids per meeting. No voiceprints are persisted.
final class Voices {
    let fbank: MLModel
    let encoder: MLModel
    let weights: MLMultiArray

    init(models: URL) throws {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        fbank = try MLModel(contentsOf: models.appending(path: "FBank.mlmodelc"), configuration: config)
        encoder = try MLModel(contentsOf: models.appending(path: "Embedding.mlmodelc"), configuration: config)
        weights = try MLMultiArray(shape: [1, 589], dataType: .float32)
        weights.dataPointer.assumingMemoryBound(to: Float.self).initialize(repeating: 1, count: weights.count)
    }

    func embedding(_ phrase: Phrase, file: AVAudioFile) throws -> [Float] {
        let input = try MLMultiArray(shape: [1,1,160000], dataType: .float32)
        let rate = file.processingFormat.sampleRate
        file.framePosition = max(0, Int64(phrase.start * rate))
        let n = min(160000, Int((phrase.end - phrase.start) * rate))
        guard n > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(n))
        else { throw Problem("Invalid speech interval.") }
        try file.read(into: buffer)
        let length = Int(buffer.frameLength)
        guard length > 0, let samples = buffer.floatChannelData?[0] else {
            throw Problem("Could not match speech to the recording.")
        }
        // The feature extractor centers over all ten seconds. Repeat only
        // this speaker's phrase so silence padding cannot bias that mean.
        let destination = input.dataPointer.assumingMemoryBound(to: Float.self)
        for i in stride(from: 0, to: input.count, by: length) {
            destination.advanced(by: i).update(from: samples, count: min(length, input.count - i))
        }
        let features = try fbank.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": input]))
        guard let bank = features.featureValue(for: "fbank_features")?.multiArrayValue else {
            throw Problem("Speaker features are unavailable.")
        }
        let contiguous = try MLMultiArray(shape: bank.shape, dataType: .float32)
        bank.transfer(to: contiguous)
        let prediction = try encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: ["fbank_features": contiguous, "weights": weights]))
        guard let vector = prediction.featureValue(for: "embedding")?.multiArrayValue else {
            throw Problem("Speaker comparison is unavailable.")
        }
        var featuresVector = Self.unit((0..<vector.count).map { vector[$0].floatValue })
        let pitch = Self.fundamental(samples, length)
        if let pitch {
            for center in stride(from: 65.0, through: 350.0, by: 10.0) {
                let distance = log(center / pitch) / 0.15
                featuresVector.append(Float(0.43 * exp(-0.5 * distance * distance)))
            }
        } else {
            featuresVector += [Float](repeating: 0, count: 29)
        }
        return Self.unit(featuresVector)
    }

    // Short utterances can have near-identical embeddings. Add a broad pitch
    // profile from periodic frames, ignoring noise and unvoiced consonants.
    private static func fundamental(_ pcm: UnsafePointer<Float>, _ n: Int) -> Double? {
        var pitches = [Double]()
        for base in stride(from: 0, to: n - 800, by: 640) {
            var scores = [Float](repeating: 0, count: 124)
            for lag in 22...123 {
                var cross: Float = 0, power: Float = 0
                for j in 0..<260 {
                    let x = pcm[base + j * 2], y = pcm[base + (j + lag) * 2]
                    cross += x * y
                    power += x*x + y*y
                }
                if power > 0.015 { scores[lag] = 2 * cross / power }
            }
            let threshold = max(0.56, (scores.max() ?? 0) * 0.90)
            if let lag = (23...122).first(where: { scores[$0] >= threshold && scores[$0] >= scores[$0-1] && scores[$0] >= scores[$0+1] }) {
                pitches.append(8000 / Double(lag))
            }
        }
        return pitches.count >= 3 ? pitches.sorted()[pitches.count / 2] : nil
    }

    static func unit(_ vector: [Float]) -> [Float] {
        let norm = sqrt(vector.reduce(Float.zero) { $0 + $1 * $1 })
        return vector.map { norm > 0 ? $0 / norm : 0 }
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        zip(a,b).reduce(0) { $0 + $1.0 * $1.1 }
    }

    static func cluster(_ vectors: [[Float]], count: Int, durations: [Double]) -> [Int] {
        guard let first = vectors.first else { return [] }
        // Short acknowledgements are unreliable seeds. Match them after
        // learning centroids from longer passages when those are available.
        let strong = vectors.indices.filter { durations[$0] >= 1.0 }
        let seeds = count == 0 && strong.count >= 2 ? strong : Array(vectors.indices)
        let anchor = seeds.max { durations[$0] < durations[$1] }!
        var centers = [vectors[anchor]]
        var nearest = Array(repeating: Float(-1), count: vectors.count)
        while centers.count < min(count == 0 ? 8 : count, vectors.count) {
            for i in vectors.indices { nearest[i] = max(nearest[i], cosine(vectors[i], centers.last!)) }
            guard let far = seeds.min(by: { nearest[$0] < nearest[$1] }),
                  nearest[far] < (count == 0 ? 0.74 : 0.99999) else { break }
            centers.append(vectors[far])
        }
        var assignment = [Int](repeating: -1, count: vectors.count)
        for _ in 0..<15 {
            var sums = Array(repeating: [Float](repeating: 0, count: first.count), count: centers.count)
            var changed = false
            for i in vectors.indices {
                let scores = centers.map { cosine(vectors[i], $0) }
                let id = scores.indices.max(by: { scores[$0] < scores[$1] })!
                if assignment[i] != id { changed = true }
                assignment[i] = id
                let weight = Float(min(1, max(0.15, durations[i] / 1.5)))
                for j in first.indices { sums[id][j] += weight * vectors[i][j] }
            }
            if !changed { break }
            centers = sums.map(unit)
        }
        var order = [Int:Int]()
        return assignment.map { id in
            if order[id] == nil { order[id] = order.count }
            return order[id]!
        }
    }

    func label(_ phrases: [Phrase], audio: URL, count: Int, sources: SourceMap = SourceMap(), progress: @Sendable (String) -> Void) throws -> [Turn] {
        let file = try AVAudioFile(forReading: audio)
        var embeddings = [[Float]]()
        for (i, phrase) in phrases.enumerated() {
            try Task.checkCancellation()
            progress("Comparing voices · \(i + 1) of \(phrases.count)")
            var vector = try autoreleasepool { try embedding(phrase, file: file) }
            // Opposite tracks are evidence of different people. Unknown or
            // overlapping passages still match by voice, including on imports.
            if !sources.votes.isEmpty {
                vector.append(0.58 * Float(sources.dominant(start: phrase.start, end: phrase.end)))
                vector = Self.unit(vector)
            }
            embeddings.append(vector)
        }
        let labels = Self.cluster(embeddings, count: count, durations: phrases.map { $0.end - $0.start })
        var turns = [Turn]()
        for (part, label) in zip(phrases, labels) {
            if let last = turns.last, last.voice == label, part.start - last.end < 1.6,
               part.end - last.start <= 14 {
                turns[turns.count - 1].text += " " + part.text
                turns[turns.count - 1].end = part.end
            } else {
                turns.append(Turn(start: part.start, end: part.end, voice: label, text: part.text))
            }
        }
        return turns
    }
}
