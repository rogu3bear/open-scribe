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
        // A short pause or completed question is a candidate boundary.
        // Adjacent phrases with the same voice reunite in label().
        let terminal = text.last.map { ".!?。！？…—".contains($0) } == true
        return switched || pause > 0.48 || duration > 9 ||
            (end - start >= 0.35 && (terminal || pause >= 0.24)) ||
            (duration > 4.5 && pause > 0.18)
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

    private static let pitchBins = Array(stride(from: 65.0, through: 350.0, by: 10.0))

    func embedding(_ phrase: Phrase, file: AVAudioFile) throws -> [Float] {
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
        return try embedding(samples, length: length)
    }

    func embedding(_ samples: UnsafePointer<Float>, length: Int) throws -> [Float] {
        precondition(length > 0)
        let input = try MLMultiArray(shape: [1,1,160000], dataType: .float32)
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
            for center in Self.pitchBins {
                let distance = log(center / pitch) / 0.15
                featuresVector.append(Float(0.43 * exp(-0.5 * distance * distance)))
            }
        } else {
            featuresVector += [Float](repeating: 0, count: Self.pitchBins.count)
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
        return inSpeakingOrder(assignment)
    }

    private static func inSpeakingOrder(_ assignment: [Int]) -> [Int] {
        var order = [Int:Int]()
        return assignment.map { id in
            if order[id] == nil { order[id] = order.count }
            return order[id]!
        }
    }

    // Pitch helps seed a short conversation but can split one recurring
    // voice by intonation. Validate provisional groups against timbre alone.
    static func consolidate(_ initial: [Int], timbre: [[Float]], sources: [Int], durations: [Double], gaps: [Double] = []) -> [Int] {
        let reliable = initial.indices.filter { durations[$0] >= 1.5 }
        // Leave short meetings alone until there is enough speech to check
        // even eight groups against three independent samples apiece.
        guard reliable.count >= 24 else { return initial }
        let minimum = min(6, max(3, Int(ceil(Double(reliable.count) / 100))))
        // When most speech is isolated, train on clear passages only.
        // An interruption with two active voices must not become a third speaker.
        let isolated = reliable.filter { sources[$0] != 0 }
        let separated = isolated.count * 4 >= reliable.count * 3 &&
            isolated.contains { sources[$0] == 1 } && isolated.contains { sources[$0] == -1 }
        let groups = Dictionary(grouping: separated ? isolated : reliable) { initial[$0] }

        func profile(_ members: [Int]) -> [Float]? {
            guard members.count >= minimum else { return nil }
            var sum = [Float](repeating: 0, count: timbre[0].count)
            var source: Float = 0
            for i in members {
                source += Float(sources[i])
                for j in sum.indices { sum[j] += timbre[i][j] }
            }
            // For unit vectors, subtract self-matches from the squared sum
            // to get mean pair similarity without a quadratic comparison.
            let n = Float(members.count)
            guard (cosine(sum, sum) - n) / (n * (n - 1)) >= 0.30 else { return nil }
            return unit(unit(sum) + [0.45 * source / n])
        }

        var members = [[Int]]()
        var centers = [[Float]]()
        for group in groups.sorted(by: { $0.key < $1.key }) {
            if let center = profile(group.value) {
                members.append(group.value)
                centers.append(center)
            }
        }
        guard !centers.isEmpty else { return initial }
        while centers.count > 1 {
            var best: Float = 0.78
            var pair: (Int, Int)?
            for i in centers.indices {
                for j in 0..<i {
                    let score = cosine(centers[i], centers[j])
                    if score > best { best = score; pair = (j, i) }
                }
            }
            guard let (i, j) = pair else { break }
            let combined = members[i] + members[j]
            guard let merged = profile(combined) else { break }
            members[i] = combined
            centers[i] = merged
            members.remove(at: j)
            centers.remove(at: j)
        }
        // Assign every passage, including short replies, to a supported voice.
        let samples = initial.indices.map { unit(timbre[$0] + [0.45 * Float(sources[$0])]) }
        let scores = samples.map { sample in centers.map { cosine(sample, $0) } }
        return inSpeakingOrder(assign(scores, samples: samples, sources: sources, durations: durations, gaps: gaps))
    }

    static func assign(_ scores: [[Float]], samples: [[Float]], sources: [Int], durations: [Double], gaps: [Double]) -> [Int] {
        let best = scores.map { row in row.indices.max { row[$0] < row[$1] }! }
        guard gaps.count == scores.count, best.count >= 3 else { return best }
        // Break close ties only with agreement on both sides. Read the
        // original winners so one correction cannot propagate to the next.
        var result = best
        for i in 1..<(best.count - 1) where durations[i] < 1 {
            let neighbor = best[i - 1]
            guard neighbor == best[i + 1], neighbor != best[i],
                  (0...0.24).contains(gaps[i]), (0...0.24).contains(gaps[i + 1]),
                  sources[i - 1] == sources[i], sources[i] == sources[i + 1],
                  scores[i][best[i]] - scores[i][neighbor] < 0.10 else { continue }
            let local = max(cosine(samples[i], samples[i - 1]), cosine(samples[i], samples[i + 1]))
            if local > scores[i][best[i]] { result[i] = neighbor }
        }
        return result
    }

    func identify(_ phrases: [Phrase], audio: URL, count: Int, sources: SourceMap = SourceMap(), progress: @Sendable (String) -> Void) throws -> [Int] {
        let file = try AVAudioFile(forReading: audio)
        var embeddings = [[Float]]()
        var timbre = [[Float]]()
        var origins = [Int]()
        for (i, phrase) in phrases.enumerated() {
            try Task.checkCancellation()
            progress("Comparing voices · \(i + 1) of \(phrases.count)")
            var vector = try autoreleasepool { try embedding(phrase, file: file) }
            let origin = sources.dominant(start: phrase.start, end: phrase.end)
            if count == 0 {
                timbre.append(Self.unit(Array(vector.dropLast(Self.pitchBins.count))))
                origins.append(origin)
            }
            if !sources.votes.isEmpty {
                vector.append(0.58 * Float(origin))
                vector = Self.unit(vector)
            }
            embeddings.append(vector)
        }
        let durations = phrases.map { $0.end - $0.start }
        let labels = Self.cluster(embeddings, count: count, durations: durations)
        guard count == 0 else { return labels }
        let gaps = phrases.indices.map { $0 == 0 ? 0 : phrases[$0].start - phrases[$0 - 1].end }
        let supported = Self.consolidate(labels, timbre: timbre, sources: origins, durations: durations, gaps: gaps)
        for i in phrases.indices where origins[i] == 0 {
            origins[i] = sources.replySource(start: phrases[i].start, end: phrases[i].end)
        }
        return Self.resolveReplies(supported, sources: origins, durations: durations)
    }

    // Short replies carry too little voice information on their own.
    // Trust a channel only when longer passages consistently identify its speaker.
    static func resolveReplies(_ labels: [Int], sources: [Int], durations: [Double]) -> [Int] {
        var resolved = labels
        for side in [-1, 1] {
            let evidence = labels.indices.filter { sources[$0] == side && durations[$0] >= 1.5 }
            guard evidence.count >= 3 else { continue }
            let counts = Dictionary(grouping: evidence) { labels[$0] }
            guard let best = counts.max(by: { $0.value.count < $1.value.count }),
                  best.value.count * 10 >= evidence.count * 9 else { continue }
            for i in labels.indices where sources[i] == side && durations[i] < 1.5 {
                resolved[i] = best.key
            }
        }
        return inSpeakingOrder(resolved)
    }

    func label(_ phrases: [Phrase], audio: URL, count: Int, sources: SourceMap = SourceMap(), progress: @Sendable (String) -> Void) throws -> [Turn] {
        let labels = try identify(phrases, audio: audio, count: count, sources: sources, progress: progress)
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
