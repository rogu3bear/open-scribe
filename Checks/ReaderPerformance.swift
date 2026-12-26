import SwiftUI
import AppKit

@main struct ReaderPerformance {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        guard NSApp.activationPolicy() == .prohibited else {
            print("Offscreen check requires a prohibited activation policy")
            exit(1)
        }
        let library = Library(root: URL(fileURLWithPath: CommandLine.arguments[1]))
        precondition(!FileManager.default.fileExists(atPath: library.root.path))
        var meeting = Meeting(title: "Long fixture", source: "microphone.caf", language: "en-US")
        meeting.turns = (0..<10_000).map { i in
            Turn(start: Double(i), end: Double(i+1), voice: i % 8,
                 text: i.isMultiple(of: 5) ? "Check the agenda" : "Review the budget")
        }
        for i in 0..<100 {
            var other = Meeting(title: "Fixture \(i)", source: "microphone.caf", language: "en-US")
            other.date = meeting.date.addingTimeInterval(-Double(i+1)*3600)
            other.turns = Array(meeting.turns.prefix(200))
            try library.save(other)
        }
        try library.save(meeting)
        let start = ContinuousClock.now
        let studio = Studio(library: library)
        print("Loaded", studio.meetings.count, "meetings / 30,000 turns:", start.duration(to: .now))
        precondition(studio.speakerIDs == Array(0..<8) && studio.visibleTurns.count == 10_000)
        studio.search = "xylophone"
        let searchStart = ContinuousClock.now
        precondition(studio.searchResults.isEmpty)
        print("Absent library search / 30,000 turns:", searchStart.duration(to: .now))
        studio.search = ""
        precondition(studio.suggestions.isEmpty)
        var introductions = meeting
        introductions.turns[0].text = "Welcome! My name is Élodie."
        introductions.turns[9_999].text = "I’m Ana."
        let suggestionStart = ContinuousClock.now
        precondition(introductions.suggestedNames == [0: "Élodie", 7: "Ana"])
        print("Speaker suggestions / 10,000 turns:", suggestionStart.duration(to: .now))
        introductions.turns[8].text = "This is Sam."
        precondition(introductions.suggestedNames == [7: "Ana"])
        for scheme in [ColorScheme.light, .dark] {
            try scrollCheck(studio, scheme: scheme)
        }
        studio.speakerFilter = 2
        studio.find = "AGENDA"
        let reference = meeting.turns.filter { $0.voice == 2 && $0.text.localizedCaseInsensitiveContains("AGENDA") }
        precondition(studio.visibleTurns == reference && reference.count == 250)

        // Compare the old derivation and the new reads, excluding rendering and audio.
        for cached in [false, true] {
            var checksum = 0
            let elapsed = ContinuousClock().measure {
                for tick in 0..<100 {
                    studio.playhead = Double(tick) / 10
                    let active = studio.selected!
                    let speaker = studio.speakerFilter
                    let query = studio.find
                    let ids = cached ? studio.speakerIDs : active.voices
                    let rows = cached ? studio.visibleTurns : active.turns.filter {
                        (speaker == nil || $0.voice == speaker) &&
                        (query.isEmpty || $0.text.localizedCaseInsensitiveContains(query))
                    }
                    checksum += ids.count + rows.count
                }
            }
            precondition(checksum == 25_800)
            print(cached ? "Reused" : "Recomputed", "100 playback updates / 10,000 turns:", elapsed)
        }

        var changed = meeting
        changed.correct(reference[0].id, text: "Moved", voice: 8)
        try studio.save(changed)
        precondition(studio.visibleTurns.count == 249 && studio.speakerIDs.last == 8)
        studio.find = ""
        studio.speakerFilter = 8
        precondition(studio.visibleTurns.map(\.text) == ["Moved"])
        studio.select(nil)
        precondition(studio.speakerIDs.isEmpty && studio.visibleTurns.isEmpty)
        studio.select(meeting.id)
        precondition(studio.visibleTurns.count == 10_000)
        changed.turns = []
        try studio.save(changed)
        precondition(studio.speakerIDs.isEmpty && studio.visibleTurns.isEmpty)
        print("Passed initial load, filtering, correction, selection and replacement checks.")
        searchCheck(studio)
    }

    // Compare ordered sidebar results with the original per-field search.
    @MainActor static func searchCheck(_ studio: Studio) {
        studio.select(nil)
        func check(_ query: String) {
            studio.search = query
            let term = query.trimmingCharacters(in: .whitespaces)
            let expected = studio.meetings.filter { m in
                term.isEmpty || m.title.localizedCaseInsensitiveContains(term) ||
                m.turns.contains {
                    $0.text.localizedCaseInsensitiveContains(term) ||
                    m.name($0.voice).localizedCaseInsensitiveContains(term)
                }
            }
            precondition(studio.searchResults.map(\.id) == expected.map(\.id), "Search mismatch for \(query.debugDescription)")
        }

        var item = Meeting(title: "Planning", source: "microphone.caf", language: "en-US")
        item.names = [0: "Élodie", 7: "Unused"]
        item.notes = "Private"
        item.turns = ["See the budget", "next week", "İstanbul Straße Café", "I’m Ana."].enumerated().map { i, text in
            Turn(start: Double(i), end: Double(i+1), voice: i % 2, text: text)
        }
        var empty = Meeting(title: "Budget", source: "microphone.caf", language: "fr")
        empty.names = [0: "Unused"]
        studio.meetings = [item, empty]
        for query in ["", "  ", "  BUDGET\t", "budget\n", "budget next", "éLODIE", "Speaker 2",
                      "Unused", "Private", "Ana", "istanbul", "STRASSE", "Cafe\u{301}"] {
            check(query)
        }
        studio.search = "Élodie"
        studio.meetings[0].names[0] = "Jordan"
        precondition(studio.searchResults.isEmpty)
        studio.meetings[0].turns[1].text = "Call Élodie"
        precondition(studio.searchResults.map(\.id) == [item.id])
        studio.meetings[0].turns[1].voice = 7
        check("Unused")
        check("Speaker 2")

        // Punctuation, repeated letters, field boundaries and Unicode fallbacks.
        let samples = (32...126).map { "ab\(UnicodeScalar($0)!)cd" } +
            ["", "abc", "aABcD", "ABCDEF", "00123", "ab\u{ad}cd", "ab\0cd", "ab😀cd", "ab[cd", "abKcd"]
        studio.meetings = samples.map { text in
            var m = Meeting(title: "", source: "microphone.caf", language: "en-US")
            m.names[0] = "Z"
            m.turns = [Turn(start: 0, end: 1, voice: 0, text: text)]
            return m
        }
        for query in ["a", "ab", "abc", "abcd", "aabcd", "abcdef", "0123", "😀", "AB CD", "ab{cd", "abkcd"] {
            check(query)
        }

        // Compare each kind of field against Foundation in the current locale.
        // The meeting language must not determine the search locale.
        let samplesByField = ["Straße", "İstanbul", "東京", "oﬃce", "Cafe\u{301}", "👩🏾‍💻",
                              "Σίσυφος", "naïve", "Zoë", "נועם", "ＡＢＣＤ", "ab\u{200D}cd",
                              "각", "x\0end", "🇨🇦", "a\u{301}b", "Ångström", "résumé", "ab[cd"]
        studio.meetings = samplesByField.enumerated().map { i, text in
            var m = Meeting(title: text, source: "microphone.caf", language: "tr-TR")
            m.names[0] = samplesByField[(i + 1) % samplesByField.count]
            let line = samplesByField[(i + 2) % samplesByField.count]
            m.turns = [Turn(start: 0, end: 1, voice: 0, text: line)]
            return m
        }
        for query in ["STRASSE", "istanbul", "東京", "office", "Café", "cafe", "👩🏾‍💻", "👩",
                      "σίσυφος", "NAÏVE", "ZOË", "נועם", "abcd", "각", "end", "🇨🇦",
                      "áb", "A\u{30A}NGSTRÖM", "resume", "re\u{301}sume\u{301}", "\u{301}",
                      "🇨", "x\0e", "ab{cd", "AB[CD"] {
            check(query)
        }
    }

    @MainActor static func scrollCheck(_ studio: Studio, scheme: ColorScheme) throws {
        let view = Workspace(studio: studio).environment(\.colorScheme, scheme)
        let host = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: host)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.setContentSize(NSSize(width: 1160, height: 760))
        defer { window.contentView = nil }
        host.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        func transcript(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.documentView?.bounds.height ?? 0 > 100_000 {
                return scroll
            }
            for child in view.subviews {
                if let scroll = transcript(child) { return scroll }
            }
            return nil
        }
        guard let scroll = transcript(host.view), let document = scroll.documentView else {
            throw Problem("Transcript scroll view unavailable")
        }
        var times = [Double]()
        for i in 1...60 {
            let start = CACurrentMediaTime()
            document.scroll(NSPoint(x: 0, y: CGFloat(i*120)))
            host.view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
            host.view.layoutSubtreeIfNeeded()
            times.append((CACurrentMediaTime() - start)*1000)
        }
        guard !window.isVisible, scroll.contentView.bounds.minY > 6000 else {
            print("Unexpected scroll position:", scroll.contentView.bounds.minY)
            exit(1)
        }
        times.sort()
        print(scheme, "60 offscreen scroll/layout steps (ms) median", times[30], "p95", times[56], "max", times[59])
    }
}
