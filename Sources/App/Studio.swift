import AppKit
import AVFoundation
import Observation
import Speech
import UniformTypeIdentifiers

@MainActor @Observable final class Studio {
    let library: Library
    let models: URL
    var meetings = [Meeting]() {
        didSet { refreshTranscript() }
    }
    var selectedID: UUID? {
        didSet { if selectedID != oldValue { refreshTranscript() } }
    }
    var selected: Meeting? { meetings.first { $0.id == selectedID } }
    var search = ""
    var searchResults: [Meeting] {
        let term = search.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { return meetings }
        let matches = Self.searchMatcher(term)
        return meetings.filter { m in
            if matches(m.title) { return true }
            var checked = Set<Int>()
            for turn in m.turns {
                if matches(turn.text) { return true }
                if checked.insert(turn.voice).inserted, matches(m.name(turn.voice)) { return true }
            }
            return false
        }
    }

    // Reuse the locale and bridged query across fields in one sidebar search.
    // Keep variants and custom collations on the original Foundation path.
    private static func searchMatcher(_ term: String) -> (String) -> Bool {
        let locale: CFLocale?
        switch Locale.current.identifier {
        case "en_US", "en_GB", "en_CA", "en_AU", "en_NZ", "en_IN": locale = CFLocaleCopyCurrent()
        default: locale = nil
        }
        guard let locale else { return { $0.localizedCaseInsensitiveContains(term) } }
        let needle = term as CFString
        let suffix = searchSuffix(term)
        return { text in
            guard mayContain(text, suffix) else { return false }
            let field = text as CFString
            let range = CFRange(location: 0, length: CFStringGetLength(field))
            // Nonliteral comparison preserves canonically equivalent spellings.
            return CFStringFindWithOptionsAndLocale(field, needle, range,
                [.compareCaseInsensitive, .compareNonliteral], locale, nil)
        }
    }

    // A printable ASCII match must contain the last 1–4 query bytes ignoring case.
    private static func searchSuffix(_ term: String) -> (key: UInt32, mask: UInt32)? {
        guard term.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        let bytes = term.utf8.suffix(4)
        let key = bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1 | 0x20) }
        return (key, UInt32.max >> (8 * (4 - bytes.count)))
    }

    private static func mayContain(_ text: String, _ suffix: (key: UInt32, mask: UInt32)?) -> Bool {
        guard let suffix else { return true }
        var window: UInt32 = 0
        for byte in text.utf8 {
            guard (32...126).contains(byte) else { return true }
            // Setting the case bit may conflate punctuation, which only
            // triggers an extra localized comparison.
            window = (window << 8) | UInt32(byte | 0x20)
            if window & suffix.mask == suffix.key { return true }
        }
        return false
    }

    var find = "" {
        didSet { if find != oldValue { refreshMatches() } }
    }
    var notesPage = false
    var speakerFilter: Int? {
        didSet { if speakerFilter != oldValue { refreshMatches() } }
    }
    // Only the current meeting needs derived data. Playhead changes must not
    // rebuild the speaker set or re-run a text search.
    private(set) var suggestions: [Int: String] = [:]
    private(set) var speakerIDs: [Int] = []
    private(set) var visibleTurns: [Turn] = []

    private func refreshTranscript() {
        speakerIDs = selected?.voices ?? []
        suggestions = selected?.suggestedNames ?? [:]
        refreshMatches()
    }

    private func refreshMatches() {
        let turns = selected?.turns ?? []
        let speaker = speakerFilter
        let query = find
        guard speaker != nil || !query.isEmpty else {
            visibleTurns = turns
            return
        }
        visibleTurns = turns.filter {
            (speaker == nil || speaker == $0.voice) &&
            (query.isEmpty || $0.text.localizedCaseInsensitiveContains(query))
        }
    }
    var playhead = 0.0
    var playing = false
    var speed: Float = 1
    var issue: String?
    // A neutral outcome, such as a job the person stopped.
    var notice: String?
    var work = ""
    // Overall share of the current job. Nil means the total is unknown.
    var progress: Double?
    var busy: Bool { !work.isEmpty }
    var recording = false
    @ObservationIgnored private var quitReply: (() -> Void)?
    var savingAudio = false
    var starting = false
    var locked: Bool { busy || recording || starting }
    var meter = [Float](repeating: 0, count: 100)
    var elapsed = 0.0
    var signal = RecordingStatus()
    var micLabel: String { signal.micLabel(input?.name ?? "Microphone") }
    var language = UserDefaults.standard.string(forKey: "language") ?? "en-US" {
        didSet { UserDefaults.standard.set(language, forKey: "language") }
    }
    var languages = [String]()
    var installed = Set<String>()
    var people = 0
    var source: AudioSource = .automatic
    var microphones = Microphones(system: nil, builtIn: nil)
    var pinnedInput: Microphones.Input?
    var input: Microphones.Input? { pinnedInput ?? microphones.eligible.first }
    var compareInputs: Bool { source == .automatic && pinnedInput == nil }

    func refreshInputs() {
        guard !locked else { return }
        let available = Microphones.current()
        if available != microphones {
            microphones = available
            if let pinnedInput, let same = available.eligible
                .first(where: { $0.id == pinnedInput.id && $0.transport == pinnedInput.transport }) {
                self.pinnedInput = same
            }
        }
    }
    var live = LiveTranscript()
    var editing = false
    var title = ""
    var canCancel = false
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var session: Capture?
    @ObservationIgnored private var journal: RecordingJournal?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var jobID = UUID()

    init(library: Library = Library(), models: URL = Bundle.main.resourceURL!.appending(path: "Models")) {
        self.library = library
        self.models = models
        do {
            let snapshot = try library.load()
            meetings = snapshot.meetings
            selectedID = meetings.first?.id
            refreshTranscript()
            if snapshot.unreadable > 0 {
                issue = "\(snapshot.unreadable) meeting folders could not be read. Their files are still in the library."
            }
        } catch { issue = error.localizedDescription }
    }

    func refreshLanguages() async {
        installed = Set(await SpeechTranscriber.installedLocales.map { $0.identifier(.bcp47) })
        languages = await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }.sorted()
    }

    func installLanguage() {
        guard !locked else { return }
        work = "Installing speech language…"
        Task {
            defer { work = "" }
            do { try await Intelligence.install(language) }
            catch { issue = error.localizedDescription }
            await refreshLanguages()
        }
    }

    func select(_ id: UUID?) {
        guard !locked else { return }
        stopPlayback()
        selectedID = id
        notice = nil
        find = ""
        notesPage = false
        speakerFilter = nil
    }

    func save(_ meeting: Meeting, new: Bool = false) throws {
        try library.save(meeting, new: new)
        if let index = meetings.firstIndex(where: { $0.id == meeting.id }) {
            meetings[index] = meeting
        } else {
            meetings.insert(meeting, at: 0)
        }
    }

    func update(_ change: (inout Meeting) -> Void) {
        guard !locked, var m = selected else { return }
        change(&m)
        do { try save(m) } catch { issue = error.localizedDescription }
    }

    func remove() {
        guard !locked, let m = selected else { return }
        stopPlayback()
        do {
            try FileManager.default.trashItem(at: library.folder(m), resultingItemURL: nil)
            meetings.removeAll { $0.id == m.id }
            select(meetings.first?.id)
        } catch { issue = error.localizedDescription }
    }

    func start() {
        guard !locked, !editing else { return }
        refreshInputs()
        guard let input else { issue = "Connect a microphone and try again."; return }
        let m = Meeting.recording(title: title, language: language, automaticMix: source == .automatic)
        search = ""
        select(m.id)
        starting = true
        elapsed = 0
        meter = Array(repeating: 0, count: 100)
        signal = RecordingStatus()
        live = LiveTranscript()
        issue = nil
        let capture = Capture(automatic: compareInputs ? AutomaticInputs() : nil)
        Task { [self] in
            do {
                try prepareRecording(m, requestedMac: source != .microphone)
                try await capture.start(in: library.folder(m), source: source, input: input, language: m.language, models: models) { [weak self] preview in
                    Task { @MainActor in
                        guard let self, self.selectedID == m.id, self.recording else { return }
                        if preview.turns.isEmpty, let error = preview.issue {
                            self.live.issue = error
                        } else {
                            self.live = preview
                        }
                    }
                }
                didStart(capture)
            } catch {
                await capture.stop()
                starting = false
                session = nil
                // Only discard an empty setup folder, never a started recording.
                if journal != nil, !["microphone.caf", "mac.caf"].contains(where: {
                    FileManager.default.fileExists(atPath: library.file(m, $0).path)
                }) {
                    try? FileManager.default.trashItem(at: library.folder(m), resultingItemURL: nil)
                }
                meetings.removeAll { $0.id == m.id }
                select(meetings.first?.id)
                journal = nil
                issue = error.localizedDescription
            }
        }
    }

    func prepareRecording(_ meeting: Meeting, requestedMac: Bool) throws {
        journal = try RecordingJournal(meeting, in: library, requestedMac: requestedMac)
        meetings.insert(meeting, at: 0)
    }

    func didStart(_ capture: Capture) {
        session = capture
        starting = false
        recording = true
        title = ""
        tick()
    }

    func requestQuit(reply: @escaping () -> Void) -> NSApplication.TerminateReply {
        if starting { return .terminateCancel }
        guard recording || savingAudio else { return .terminateNow }
        quitReply = reply
        if recording { stop() }
        return .terminateLater
    }

    func stop() {
        guard recording, let capture = session, var m = selected else { return }
        recording = false
        live = LiveTranscript()
        savingAudio = true
        work = "Saving audio…"
        let saved = capture.finish()
        saved.apply(to: &m)
        Task {
            await capture.stop()
            session = nil
            await journal?.drain()
            do {
                try save(m, new: journal != nil)
                journal?.committed()
            } catch {
                // A rename of the unsaved placeholder would mask the draft or
                // replace a document that won a concurrent publication.
                meetings.removeAll { $0.id == m.id }
                selectedID = nil
                issue = "Couldn’t finish saving this meeting. Its files are still in the library. Reopen Open Scribe to retry. " + error.localizedDescription
            }
            journal = nil
            work = ""
            savingAudio = false
            if let reply = quitReply {
                quitReply = nil
                reply()
                return
            }
            guard saved.mic || saved.mac, issue == nil else { return }
            process()
        }
    }

    func tick() {
        if recording, let session {
            elapsed = session.duration
            signal = session.poll()
            if signal.shouldStop { stop(); return }
            journal?.checkpoint(session, at: elapsed)
            meter.removeFirst()
            meter.append(signal.power)
        } else if let player, playing {
            playhead = player.currentTime
            if !player.isPlaying {
                playing = false
                playhead = 0
                player.currentTime = 0
            }
        }
    }

    func chooseFile() {
        guard !locked else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie]
        panel.prompt = "Import"
        panel.begin { [weak self] answer in
            if answer == .OK, let url = panel.url { self?.bringIn(url) }
        }
    }

    func bringIn(_ url: URL) {
        guard !locked, url.isFileURL else { return }
        let m = Meeting.importing(url, language: language)
        let target = library.file(m, m.source)
        stopPlayback()
        work = "Copying recording…"
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                        throw Problem("Choose an audio or movie file.")
                    }
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try FileManager.default.copyItem(at: url, to: target)
                }.value
                try save(m)
                work = ""
                search = ""
                select(m.id)
                process()
            } catch {
                issue = error.localizedDescription
                work = ""
            }
        }
    }

    func cancel() {
        job?.cancel()
        canCancel = false
        progress = nil
        work = "Stopping…"
    }

    func process(notesOnly: Bool = false) {
        guard !locked, let original = selected else { return }
        stopPlayback()
        speakerFilter = nil
        find = ""
        notesPage = notesOnly
        let token = UUID()
        jobID = token
        work = notesOnly ? "Writing notes…" : "Preparing audio…"
        progress = nil
        notice = nil
        canCancel = true
        // Give each stage a share of one bar, close to its share of the time on
        // a three-hour file. It never reaches the end here, because the job is
        // only complete once the result is saved.
        func report(_ start: Double, _ end: Double) -> Report {
            { [weak self] message, done in
                Task { @MainActor in
                    guard let self, self.jobID == token, self.canCancel else { return }
                    let overall = done.map { start + (end - start) * min(1, max(0, $0)) }
                    // Updates can arrive out of order. Drop the older one.
                    if let shown = self.progress, (overall ?? 0) < shown { return }
                    self.work = message
                    self.progress = overall
                }
            }
        }
        let count = people
        let locale = language
        job = Task {
            defer { work = ""; progress = nil; canCancel = false; job = nil }
            do {
                var m = original
                if notesOnly {
                    m.notes = try await Intelligence.notes(m, progress: report(0, 0.98))
                } else {
                    var map = SourceMap()
                    // Rebuild the source map from the original channels, even
                    // when the cached mono playback file is available.
                    if FileManager.default.fileExists(atPath: library.file(m, m.source).path) {
                        (m, map) = try await Audio.render(m, library: library, progress: report(0, 0.05))
                        if original.turns.isEmpty { try save(m) }
                    }
                    let url = library.speech(m)
                    let phrases = try await Intelligence.phrases(audio: url, language: locale, sources: map, progress: report(0.05, 0.7))
                    try Task.checkCancellation()
                    let models = self.models
                    do {
                        m.turns = try await Self.assign(phrases, count, url, models, map, report(0.7, 0.98))
                        m.names = [:]
                    } catch {
                        try Task.checkCancellation()
                        guard original.turns.isEmpty else { throw error }
                        m.turns = phrases.map { Turn(start: $0.start, end: $0.end, voice: 0, text: $0.text) }
                        m.names = [0: "Unassigned"]
                        issue = "Transcript saved. Speaker comparison failed. \(error.localizedDescription)"
                    }
                    m.notes = ""
                    m.language = locale
                }
                try Task.checkCancellation()
                // Past this point the result is kept, so Cancel is no longer offered.
                canCancel = false
                progress = nil
                work = notesOnly ? "Saving notes…" : "Saving transcript…"
                if notesOnly {
                    try save(m)
                } else {
                    try library.archiveTranscript(original)
                    try await saveTranscript(m)
                }
            } catch {
                if Task.isCancelled {
                    notice = notesOnly ? "Notes cancelled. Nothing was changed."
                        : original.turns.isEmpty ? "Transcription cancelled. The recording is saved, without a transcript."
                        : "Transcription cancelled. The recording and earlier transcript are unchanged."
                } else {
                    issue = notesOnly ? "Apple Intelligence could not write notes. The transcript is saved. Try again later. " + error.localizedDescription : error.localizedDescription
                }
            }
        }
    }

    func saveTranscript(_ meeting: Meeting) async throws {
        // Commit speech before optional naming. Re-read the current document
        // after analysis so a rename or correction always takes precedence.
        try save(meeting)
        guard meeting.pendingTitle == true,
              let title = await MeetingTitle.suggest(meeting.turns, language: meeting.language),
              !Task.isCancelled, var current = meetings.first(where: { $0.id == meeting.id }),
              current.pendingTitle == true, current.turns == meeting.turns else { return }
        current.title = title
        try? save(current)
    }

    @concurrent static func assign(_ phrases: [Phrase], _ count: Int, _ url: URL, _ models: URL, _ map: SourceMap,
                                   _ progress: @escaping Report) async throws -> [Turn] {
        try Voices(models: models).label(phrases, audio: url, count: count, sources: map, progress: progress)
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playing = false
        playhead = 0
    }

    func seek(_ seconds: Double, play: Bool = false) {
        guard !locked, let m = selected else { return }
        if player == nil && library.needsListeningMix(m) {
            work = "Preparing playback…"
            canCancel = true
            job = Task {
                do {
                    _ = try await Audio.render(m, library: library, listeningOnly: true)
                    try Task.checkCancellation()
                } catch {
                    if !Task.isCancelled {
                        issue = "Full-quality playback unavailable. Using the saved audio. Reopen the meeting to try again. " + error.localizedDescription
                    }
                }
                work = ""
                canCancel = false
                job = nil
                guard !Task.isCancelled, selectedID == m.id else { return }
                openPlayer(m, seconds: seconds, play: play)
            }
            return
        }
        openPlayer(m, seconds: seconds, play: play)
    }

    private func openPlayer(_ m: Meeting, seconds: Double, play: Bool) {
        do {
            if player == nil {
                let url = library.audio(m)
                let audio: AVAudioPlayer
                do {
                    audio = try AVAudioPlayer(contentsOf: url)
                } catch {
                    guard library.speech(m) != url else { throw error }
                    audio = try AVAudioPlayer(contentsOf: library.speech(m))
                    issue = "Using the speech copy because the original could not be played."
                }
                audio.enableRate = true
                player = audio
            }
            guard let player else { return }
            player.currentTime = max(0, min(seconds, player.duration))
            playhead = player.currentTime
            player.rate = speed
            if play && !player.isPlaying {
                guard player.play() else { throw Problem("Could not play the recording.") }
                playing = true
            }
        } catch { issue = error.localizedDescription }
    }

    func playOrPause() {
        if playing {
            player?.pause()
            playing = false
        } else { seek(playhead, play: true) }
    }

    func export(_ format: String) {
        guard let m = selected else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = m.exportName(format)
        panel.allowedContentTypes = [UTType(filenameExtension: format) ?? .data]
        panel.begin { [weak self] result in
            guard result == .OK, let url = panel.url else { return }
            do {
                let body = format == "srt" ? m.subtitles : (format == "md" ? m.markdown : m.transcript)
                try body.write(to: url, atomically: true, encoding: .utf8)
            } catch { self?.issue = error.localizedDescription }
        }
    }
}
