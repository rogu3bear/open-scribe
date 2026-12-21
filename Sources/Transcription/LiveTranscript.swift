import Foundation

struct LiveTranscript: Sendable {
    struct Person: Identifiable, Sendable {
        let id: Int
        var words = 0
        var seconds = 0.0
        var confidence: Int?
        var name: String?
        var label: String { name ?? "Speaker \(id + 1)" }
    }

    var people = [Person]()
    var turns = [Turn]()
    var issue: String?
}

// Only finalized results advance this state. Rebuild each volatile preview
// from a copy so corrections replace words, durations and tentative voices.
struct LiveSpeakers {
    private struct Profile {
        var center: [Float]?
        var side: Int
        var names = Set<String>()
        var matches = 0
        var similarity: Float = 0
    }

    private var profiles = [Profile]()
    private(set) var snapshot = LiveTranscript()

    mutating func add(_ phrase: Phrase, side: Int, vector: [Float]?, english: Bool) {
        let text = phrase.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = phrase.end - phrase.start
        guard !text.isEmpty, duration > 0, duration.isFinite else { return }
        let eligible = profiles.indices.filter { side == 0 || profiles[$0].side != -side }
        func score(_ index: Int) -> Float {
            guard let vector, let center = profiles[index].center else { return -1 }
            return Voices.cosine(vector, center)
        }
        let best = eligible.max { score($0) < score($1) }
        let id: Int
        if let best, score(best) >= 0.74 {
            id = best
        } else if let prior = eligible.last, vector == nil || duration < 0.85 {
            id = snapshot.turns.last.map { eligible.contains($0.voice) ? $0.voice : prior } ?? prior
        } else if let empty = eligible.first(where: { profiles[$0].center == nil }) {
            id = empty
        } else {
            id = profiles.count
            profiles.append(Profile(side: side))
            snapshot.people.append(.init(id: id))
        }
        var profile = profiles[id]
        var person = snapshot.people[id]
        if profile.side == 0 { profile.side = side }
        if let vector {
            if let center = profile.center {
                let similarity = max(0, min(1, Voices.cosine(center, vector)))
                profile.matches += 1
                profile.similarity += similarity
                person.confidence = Int((100 * profile.similarity / Float(profile.matches)).rounded())
                if similarity >= 0.74 && duration >= 0.85 {
                    profile.center = Voices.unit(zip(center, vector).map { 3 * $0 + $1 })
                }
            } else {
                profile.center = vector
            }
        }
        if english && profile.names.count < 2 {
            profile.names.formUnion(Meeting.introductions(text))
        }
        profiles[id] = profile
        person.seconds += duration
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { _, _, _, _ in
            person.words += 1
        }
        snapshot.people[id] = person
        for i in profiles.indices {
            let names = profiles[i].names
            let ambiguous = profiles.indices.contains { $0 != i && !profiles[$0].names.isDisjoint(with: names) }
            snapshot.people[i].name = names.count == 1 && !ambiguous ? names.first : nil
        }
        snapshot.turns.append(Turn(start: phrase.start, end: phrase.end, voice: id, text: text))
        if snapshot.turns.count > 100 { snapshot.turns.removeFirst() }
    }
}
