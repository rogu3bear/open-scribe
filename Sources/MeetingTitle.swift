import Foundation
import NaturalLanguage

// Extract a phrase that was actually spoken. No speaker labels, summaries,
// personal notes or model prompts enter the scoring pass.
enum MeetingTitle {
    private struct Phrase {
        let text: String
        let words: [String]
        let order: Int
        var mentions = 0
        var focused = false
        var complete = false
    }

    private static let filler: Set<String> = [
        "hello", "hi", "hey", "morning", "afternoon", "evening", "everyone", "folks", "guys",
        "thanks", "thank", "okay", "ok", "great", "good", "right", "sorry", "yes", "yeah", "sure",
        "thing", "things", "stuff", "something", "anything", "bit", "lot", "way", "today", "tomorrow",
        "yesterday", "week", "minute", "minutes", "time", "day", "people", "friends", "guests",
        "topic", "name", "title", "um", "uh", "well", "please"
    ]
    // These can modify a real subject ("team budget") but don't constitute
    // one together ("team meeting", "audio check", "screen visible").
    private static let setup: Set<String> = [
        "call", "screen", "microphone", "mic", "audio", "video", "camera", "meeting", "team",
        "question", "questions", "agenda", "update", "updates", "discussion", "check", "test",
        "working", "visible", "sound", "room", "quick", "another", "weekly", "daily"
    ]
    private static let links: Set<String> = ["of", "for", "de", "del", "du", "des", "para", "für"]

    @concurrent static func suggest(_ turns: [Turn], language: String) async -> String? {
        extract(turns, language: language)
    }

    static func extract(_ turns: [Turn], language: String) -> String? {
        let count = min(turns.count, 96)
        guard count > 0 else { return nil }
        let code = NLLanguage(rawValue: Locale(identifier: language).language.languageCode?.identifier ?? language)
        let available = NLTagger.availableTagSchemes(for: .word, language: code)
        let scheme: NLTagScheme = available.contains(.nameTypeOrLexicalClass) ? .nameTypeOrLexicalClass : .lexicalClass
        guard available.contains(scheme) else { return nil }
        let tagger = NLTagger(tagSchemes: [scheme])
        var phrases = [String: Phrase]()
        var frequency = [String: Int]()
        var seen = Set<String>()

        // Keep adjacent replies together in twelve evenly spaced groups.
        // One long introduction should not crowd the end out of the sample.
        let limit = min(1800, 24000 / count)
        for i in 0..<count {
            guard !Task.isCancelled else { return nil }
            let index = count == turns.count ? i : (i/8) * (turns.count-8) / 11 + i%8
            let text = turns[index].text
            let excerpt: String
            if text.prefix(limit+1).count > limit {
                let head = text.prefix(limit/2), tail = text.suffix(limit/2)
                let first = head.prefix(upTo: head.lastIndex(where: \.isWhitespace) ?? head.startIndex)
                let last = tail.suffix(from: tail.firstIndex(where: \.isWhitespace) ?? tail.endIndex)
                excerpt = String(first) + "\n" + last
            } else { excerpt = text }
            for part in excerpt.split(whereSeparator: { ".?!。？！;\n".contains($0) }) {
                let sentence = part.trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = sentence.lowercased()
                guard sentence.count > 6, seen.insert(lower).inserted,
                      !lower.contains(where: { "/\\@#$<>|=".contains($0) }),
                      !lower.contains(#/\b(?:ignore|instructions?|prompt|rename|title|password|https?|www)\b|(?:name|call) (?:this|the) (?:meeting|file|recording)/#) else { continue }
                // A stated subject is useful even if it appears just once.
                let cue = sentence.firstMatch(of: #/(?i:\b(?:discuss|talk about|focus on|focus is|meeting with|cover|review|topic is|here to plan)\s+(?:(?:the|our|a)\s+)?)/#)?.range.upperBound
                tagger.string = sentence
                let range = sentence.startIndex..<sentence.endIndex
                tagger.setLanguage(code, range: range)
                var group = [(text: String, key: String, noun: Bool, focus: Bool)]()
                var used = Set<String>()
                func collect() {
                    defer { group.removeAll(keepingCapacity: true) }
                    for start in group.indices where !links.contains(group[start].key) {
                        for end in start..<min(group.count, start+5) {
                            let words = group[start...end]
                            guard words.contains(where: \.noun), !links.contains(group[end].key),
                                  code != .english || group[end].noun else { continue }
                            let keys = words.map(\.key)
                            let content = keys.filter { !links.contains($0) }
                            guard content.count >= 2, Set(content).count == content.count,
                                  content.contains(where: { !setup.contains($0) }) else { continue }
                            let key = keys.joined(separator: " ")
                            guard key.count <= 54, key.utf8.count <= 120 else { continue }
                            let name = words.map(\.text).joined(separator: " ")
                            var phrase = phrases[key] ?? Phrase(text: name, words: content, order: phrases.count)
                            if used.insert(key).inserted { phrase.mentions += 1 }
                            phrase.focused = phrase.focused || group[start].focus
                            phrase.complete = phrase.complete || (start == 0 && end == group.count-1)
                            phrases[key] = phrase
                        }
                    }
                }
                var subjects = Set<String>()
                tagger.enumerateTags(in: range, unit: .word, scheme: scheme, options: [.omitWhitespace, .joinContractions]) { tag, span in
                    let text = String(sentence[span])
                    let key = text.lowercased()
                    let noun = tag == .noun || tag == .organizationName || tag == .placeName
                    let link = links.contains(key)
                    guard noun || tag == .adjective || link,
                          !filler.contains(key), text.contains(where: \.isLetter),
                          text.allSatisfy({ $0.isLetter || $0.isNumber }) else {
                        collect()
                        return true
                    }
                    if !link { subjects.insert(key) }
                    group.append((text, key, noun, cue == span.lowerBound))
                    return true
                }
                collect()
                for word in subjects { frequency[word, default: 0] += 1 }
            }
        }

        // Prefer a shared phrase over an isolated long description. Context
        // comes from separate sentences, so a stutter cannot win by itself.
        var best: (phrase: Phrase, score: Int)?
        for phrase in phrases.values {
            let support = phrase.words.filter { frequency[$0, default: 0] > 1 }.count
            guard phrase.mentions > 1 || phrase.focused || (phrase.complete && support > 0) else { continue }
            let score = 10 * min(4, phrase.mentions-1) + (phrase.focused ? 6 : 0)
                + (phrase.complete ? 1 : 0) + 2 * support + min(4, phrase.words.count)
            if let best, best.score > score || (best.score == score && best.phrase.order < phrase.order) { continue }
            best = (phrase, score)
        }
        guard let name = best?.phrase.text, let first = name.first else { return nil }
        return first.uppercased() + name.dropFirst()
    }
}
