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

    // Page older turns in memory so a draft update only copies a small
    // tail. Build the full text lazily when the user asks to copy it.
    private(set) var pages = [[Turn]]()

    mutating func append(_ turn: Turn) {
        turns.append(turn)
        if turns.count > 100 {
            if (pages.last?.count ?? 100) >= 100 { pages.append([]) }
            pages[pages.count - 1].append(turns.removeFirst())
        }
    }

    var transcript: String {
        (pages + [turns]).joined().map { turn in
            let person = people[turn.voice]
            let label = person.name.map { "\($0)?" } ?? person.label
            return "[\(clockText(turn.start))] \(label): \(turn.text)"
        }.joined(separator: "\n\n")
    }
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

    mutating func add(_ phrase: Phrase, side: Int, vector: [Float]?, english: Bool, provisional: Bool = false) {
        let text = phrase.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = phrase.end - phrase.start
        guard !text.isEmpty, duration > 0, duration.isFinite else { return }
        let eligible = profiles.indices.filter { side == 0 || profiles[$0].side != -side }
        func score(_ index: Int) -> Float {
            guard let vector, let center = profiles[index].center else { return -1 }
            return Voices.cosine(vector, center)
        }
        let previous = snapshot.turns.last
        let continuing = previous.map { (0...0.8).contains(phrase.start - $0.end) } ?? false
        // A sentence boundary or a change of pitch can weaken a match.
        // Use continuity only for the previous voice, and source evidence
        // only when a single profile owns that input in a two-source call.
        func supported(_ index: Int) -> Bool {
            let similarity = score(index)
            if similarity >= 0.74 { return true }
            if continuing, previous?.voice == index, similarity >= (duration < 2 ? 0.4 : 0.52) { return true }
            guard side != 0, profiles.count > 1, eligible.count == 1,
                  profiles[index].side == side else { return false }
            return similarity >= (duration < 2 ? 0.4 : 0.62)
        }
        let id: Int
        // With no decisive source, a brief continuation can resemble
        // another input. Require a clear advantage to cross that boundary.
        if let best = eligible.filter(supported).max(by: { score($0) < score($1) }) {
            if side == 0, continuing, duration < 2, let prior = previous?.voice,
               profiles[prior].side * profiles[best].side == -1, supported(prior),
               score(best) - score(prior) < 0.18 {
                id = prior
            } else {
                id = best
            }
        } else if let prior = eligible.last, vector == nil || duration < 0.85 || provisional {
            // Partial words can change on every update. Wait for final
            // speech before opening another card on an occupied input.
            id = previous.map { eligible.contains($0.voice) ? $0.voice : prior } ?? prior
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
                if (similarity >= 0.74 && duration >= 0.85) || (similarity >= 0.6 && duration >= 2) {
                    profile.center = Voices.unit(zip(center, vector).map { 3 * $0 + $1 })
                }
            } else {
                profile.center = vector
            }
        }
        if english && !provisional && profile.names.count < 2 {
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
        snapshot.append(Turn(start: phrase.start, end: phrase.end, voice: id, text: text))
    }
}
