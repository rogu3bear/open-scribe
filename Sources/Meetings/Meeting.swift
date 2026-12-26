import Foundation

struct Problem: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func clockText(_ time: Double) -> String {
    let s = max(0, Int(time.isFinite ? time : 0))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                     : String(format: "%02d:%02d", s / 60, s % 60)
}

/// A stage's label and its finished share, or nil when the total is unknown.
typealias Report = @Sendable (String, Double?) -> Void

struct Turn: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var start: Double
    var end: Double
    var voice: Int
    var text: String
    var original: String?
}

// Times use the same host timeline as the original tracks. A nil end means
// no samples returned before Stop. Older recordings have no gap metadata.
struct AudioGap: Codable, Equatable, Sendable {
    var mac: Bool
    var start: Double
    var end: Double?
    var storage: Bool

    var description: String {
        let source = mac ? "Mac audio" : "Microphone"
        if storage { return "Could not write \(mac ? "Mac audio" : "microphone audio") from \(clockText(start)). Check available storage." }
        if let end { return "\(source) missing from \(clockText(start)) to \(clockText(end))." }
        return "\(source) unavailable from \(clockText(start)) until stop."
    }
}

struct Meeting: Codable, Identifiable, Sendable {
    var id = UUID()
    // Missing in older documents. Assigning a title, even the same string
    // in the rename sheet, always consumes the original opt-in.
    var title: String { didSet { pendingTitle = nil } }
    var pendingTitle: Bool?
    var date = Date()
    var source: String
    var language: String
    var automaticMix: Bool?
    var duration = 0.0
    var levels: [Float] = []
    var turns: [Turn] = []
    var names: [Int: String] = [:]
    var notes = ""
    var personalNotes: String?
    var warning = ""
    var gaps: [AudioGap]?
    var microphoneReport: MicrophoneReport?
    var recovered: Bool?
    var hasMacAudio: Bool?

    static func recording(title: String, language: String, automaticMix: Bool) -> Meeting {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date()
        let fallback = "Meeting · " + now.formatted(date: .abbreviated, time: .shortened)
        return Meeting(title: name.isEmpty ? fallback : name, pendingTitle: name.isEmpty ? true : nil,
                       date: now, source: "microphone.caf", language: language, automaticMix: automaticMix)
    }

    static func importing(_ url: URL, language: String) -> Meeting {
        let name = url.deletingPathExtension().lastPathComponent
        let generic = name.wholeMatch(of: #/(?i:New Recording|Untitled Recording)(?: [0-9]+)?/#) != nil
        return Meeting(title: name, pendingTitle: generic ? true : nil,
                       source: "original." + url.pathExtension.lowercased(), language: language)
    }

    func exportName(_ format: String) -> String {
        title.replacingOccurrences(of: "/", with: "-") + "." + format
    }

    var voices: [Int] { Set(turns.map(\.voice)).sorted() }
    func name(_ id: Int) -> String { names[id] ?? "Speaker \(id + 1)" }
    // Only direct English introductions. Suggestions are derived, never saved
    // or exported until a person confirms the spelling and attribution.
    var suggestedNames: [Int: String] {
        guard language.hasPrefix("en"), names.count < voices.count else { return [:] }
        // Compile once per transcript. Swift Regex cannot be shared across tasks.
        let intro = Self.introductionPattern
        var found = [Int: Set<String>]()
        for turn in turns where names[turn.voice] == nil {
            for value in Self.introductions(turn.text, matching: intro) {
                found[turn.voice, default: []].insert(value)
            }
        }
        let unique = found.compactMapValues { $0.count == 1 ? $0.first : nil }
        return unique.filter { id, value in
            !names.values.contains(value) && !unique.contains { $0.key != id && $0.value == value }
        }
    }

    private static var introductionPattern: Regex<(Substring, Substring)> {
        #/(?:^|[.!?]\s+)(?i:(?:(?:hi|hello|hey)(?: everyone| there)?[,!.]?\s+)?(?:my name(?: is|['’]s)|i['’]m|i am|this is|you can call me))\s+(\p{Lu}[\p{L}’'-]+(?:\s+\p{Lu}[\p{L}’'-]+){0,2})(?=$|[,.!?]|\s+(?i:from|with|and|here|speaking|on)\b)/#
    }

    static func introductions(_ text: String, matching intro: Regex<(Substring, Substring)> = introductionPattern) -> [String] {
        return text.matches(of: intro).map { String($0.1) }.filter {
            !["I", "OK", "Here", "Ready", "Sorry", "Good", "Fine", "Great", "Back", "Going", "Not", "The"].contains($0)
        }
    }

    var transcript: String {
        turns.map { "[\(clockText($0.start))] \(name($0.voice)): \($0.text)" }.joined(separator: "\n\n")
    }
    var markdown: String {
        "# \(title)\n\n\(date.formatted())\n\n" +
        (personalNotes.map { "## My notes\n\n" + $0 + "\n\n" } ?? "") +
        (notes.isEmpty ? "" : "## Generated notes · Review before sharing\n\n\(notes)\n\n") +
        "## Transcript\n\n" + transcript
    }
    var subtitles: String {
        func stamp(_ t: Double) -> String {
            let ms = Int((max(t, 0) * 1000).rounded())
            return String(format: "%02d:%02d:%02d,%03d", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
        }
        return turns.enumerated().map { i, t in
            "\(i + 1)\n\(stamp(t.start)) --> \(stamp(t.end))\n\(name(t.voice)): \(t.text.replacingOccurrences(of: "\n", with: " "))\n"
        }.joined(separator: "\n")
    }
    mutating func correct(_ id: UUID, text: String, voice: Int) {
        guard let index = turns.firstIndex(where: { $0.id == id }) else { return }
        if text != turns[index].text && turns[index].original == nil {
            turns[index].original = turns[index].text
        }
        turns[index].voice = voice
        turns[index].text = text
        notes = ""
    }
}
